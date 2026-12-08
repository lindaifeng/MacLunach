import Foundation
import Darwin
import ScreenshotFeature
import ScreenshotServiceCore
import ScreenshotServiceProtocol

final class ScreenshotServiceEndpoint: NSObject, ScreenshotXPCProtocol, @unchecked Sendable {
    private final class ReplyBox: @unchecked Sendable {
        let reply: (Data) -> Void
        init(_ reply: @escaping (Data) -> Void) { self.reply = reply }
    }

    private static let continuousSessions: ContinuousCaptureSessions = {
        let support = Result { try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true) }
        let root = ScreenshotServiceStorageRoot(applicationSupport: support, temporaryDirectory: FileManager.default.temporaryDirectory).url
        return ContinuousCaptureSessions(fileStore: ScreenshotFileStore(rootURL: root))
    }()
    private var captureWatchdogs: [UUID: Task<Void, Never>] = [:]

    private let lock = NSLock()
    private let engine: ScreenCaptureEngine
    private let recognitionEngine: ScreenshotRecognitionEngine
    private let retentionController: ScreenshotRetentionController?
    private let artifactFileController: ScreenshotArtifactFileController
    private let annotationFileStore: ScreenshotFileStore
    private var activeRequestIDs: Set<UUID> = []
    private var captureTasks: [UUID: Task<Void, Never>] = [:]
    private var pendingCancellationRequestIDs: Set<UUID> = []

    override convenience init() {
        let applicationSupport: Result<URL, any Error>
        do {
            applicationSupport = .success(try FileManager.default.url(
                for: .applicationSupportDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            ))
        } catch {
            NSLog(
                "ScreenshotService Application Support unavailable; using temporary storage: %@",
                String(describing: error)
            )
            applicationSupport = .failure(error)
        }
        let storageRoot = ScreenshotServiceStorageRoot(
            applicationSupport: applicationSupport,
            temporaryDirectory: FileManager.default.temporaryDirectory
        )
        let root = storageRoot.url
        let retentionController: ScreenshotRetentionController?
        do {
            let store = try ScreenshotHistoryStore(rootURL: root)
            retentionController = ScreenshotRetentionController(rootURL: root, store: store)
        } catch {
            NSLog("ScreenshotService history initialization failed: %@", String(describing: error))
            retentionController = nil
        }
        let annotationFileStore = ScreenshotFileStore(rootURL: root)
        self.init(
            engine: ScreenCaptureEngine(fileStore: annotationFileStore),
            recognitionEngine: ScreenshotRecognitionEngine(rootURL: root),
            retentionController: retentionController,
            artifactFileController: ScreenshotArtifactFileController(rootURL: root),
            annotationFileStore: annotationFileStore
        )
        Task {
            await annotationFileStore.purgeStaleFrozenImages(maxAge: 0)
            guard let retentionController else { return }
            do {
                _ = try await retentionController.purgeExpiredTrash(
                    retentionHours: ScreenshotHistoryConfiguration().trashRetentionHours
                )
            } catch {
                NSLog("ScreenshotService startup trash cleanup failed: %@", String(describing: error))
            }
            do {
                // 上次运行遗留在磁盘上的临时产物（关闭历史且不保留文件的截图、
                // 无历史记录的回收区目录）在服务启动时统一回收。
                _ = try await retentionController.sweepExpiredTransients()
            } catch {
                NSLog("ScreenshotService startup transient cleanup failed: %@", String(describing: error))
            }
        }
    }

    init(
        engine: ScreenCaptureEngine,
        recognitionEngine: ScreenshotRecognitionEngine,
        retentionController: ScreenshotRetentionController? = nil,
        artifactFileController: ScreenshotArtifactFileController,
        annotationFileStore: ScreenshotFileStore
    ) {
        self.engine = engine
        self.recognitionEngine = recognitionEngine
        self.retentionController = retentionController
        self.artifactFileController = artifactFileController
        self.annotationFileStore = annotationFileStore
        super.init()
    }

    func perform(requestData: Data, reply: @escaping (Data) -> Void) {
        let request: ScreenshotServiceRequest
        do {
            request = try JSONDecoder().decode(ScreenshotServiceRequest.self, from: requestData)
        } catch {
            let response = ScreenshotServiceResponse(
                requestID: UUID(),
                payload: .failure(.malformedRequest(String(describing: error)))
            )
            reply(encode(response))
            return
        }

        let isAsynchronousAction = (
            request.action.name == "capture"
                || request.action.name == "beginContinuous"
                || request.action.name == "nextContinuous"
                || request.action.name == "endContinuous"
                || request.action.name == "sampleColor"
                || request.action.name == "recognize"
                || request.action.name == "exportArtifact"
                || request.action.name == "deleteArtifact"
                || request.action.name == "registerArtifact"
                || request.action.name == "saveAnnotationProject"
                || request.action.name == "loadAnnotationProject"
                || request.action.name == "exportAnnotationDocument"
        ) && request.action.payload != nil
            || request.action.name == ScreenshotServiceAction.availableContent.name
            || request.action.name == ScreenshotServiceAction.freezeContent.name
            || request.action.name == ScreenshotServiceAction.recentArtifacts.name
        guard request.protocolVersion == ScreenshotServiceProtocolVersion.current,
              isAsynchronousAction else {
            _ = lock.withLock { activeRequestIDs.insert(request.id) }
            defer { _ = lock.withLock { activeRequestIDs.remove(request.id) } }
            let processor = ScreenshotServiceRequestProcessor(
                activeRequestCount: { [weak self] in
                    self?.lock.withLock { self?.activeRequestIDs.count ?? 0 } ?? 0
                }
            )
            reply(processor.process(requestData))
            return
        }

        _ = lock.withLock { activeRequestIDs.insert(request.id) }
        let replyBox = ReplyBox(reply)
        let task = Task { [weak self] in
            guard let self else { return }
            let response: ScreenshotServiceResponse
            if ["beginContinuous", "nextContinuous", "endContinuous"].contains(request.action.name) {
                response = await processContinuous(request)
            } else if request.action.name == "capture" {
                response = await processCapture(request)
            } else if request.action.name == "sampleColor" {
                response = await processColorSample(request)
            } else if request.action.name == "recognize" {
                response = await processRecognition(request)
            } else if request.action.name == "exportArtifact" {
                response = await processArtifactExport(request)
            } else if request.action.name == "deleteArtifact" {
                response = await processArtifactDeletion(request)
            } else if request.action.name == "registerArtifact" {
                response = await processArtifactRegistration(request)
            } else if request.action.name == "saveAnnotationProject" {
                response = await processAnnotationProjectSave(request)
            } else if request.action.name == "loadAnnotationProject" {
                response = await processAnnotationProjectLoad(request)
            } else if request.action.name == "exportAnnotationDocument" {
                response = await processAnnotationDocumentExport(request)
            } else {
                response = await processAvailableContent(request)
            }
            finishCapture(request.id)
            replyBox.reply(encode(response))
        }
        if request.action.name == "beginContinuous" || request.action.name == "nextContinuous" {
            let limit: Duration = request.action.name == "beginContinuous" ? .seconds(12) : .seconds(3)
            let watchdog = Task { [weak self] in
                do { try await Task.sleep(for: limit) } catch { return }
                guard let self, lock.withLock({ activeRequestIDs.contains(request.id) }) else { return }
                // 系统捕获无法协作取消时，退出隔离服务让 launchd 重建，主应用不等待挂起任务。
                NSLog("连续截图服务捕获未返回，正在隔离重启")
                Darwin._exit(75)
            }
            let keep = lock.withLock { () -> Bool in
                guard activeRequestIDs.contains(request.id) else { return false }
                captureWatchdogs[request.id] = watchdog
                return true
            }
            if !keep { watchdog.cancel() }
        }
        let shouldKeepTask = lock.withLock { () -> Bool in
            guard activeRequestIDs.contains(request.id) else {
                pendingCancellationRequestIDs.remove(request.id)
                return false
            }
            guard pendingCancellationRequestIDs.remove(request.id) == nil else {
                return false
            }
            captureTasks[request.id] = task
            return true
        }
        if !shouldKeepTask { task.cancel() }
    }

    private func processContinuous(_ request: ScreenshotServiceRequest) async -> ScreenshotServiceResponse {
        do {
            guard let data = request.action.payload else { throw ScreenshotFeatureError.targetUnavailable }
            let payload: ScreenshotServiceResponsePayload
            switch request.action.name {
            case "beginContinuous":
                let input = try JSONDecoder().decode(ScreenshotContinuousCaptureRequest.self, from: data)
                let descriptor = try await Self.continuousSessions.begin(input)
                payload = .continuousSession(try JSONEncoder().encode(descriptor))
            case "nextContinuous":
                let id = try JSONDecoder().decode(UUID.self, from: data)
                let frame = try await Self.continuousSessions.next(id: id)
                payload = .continuousFrame(try JSONEncoder().encode(frame))
            default:
                let id = try JSONDecoder().decode(UUID.self, from: data)
                await Self.continuousSessions.end(id: id)
                payload = .continuousEnded
            }
            return .init(requestID: request.id, payload: payload)
        } catch is CancellationError {
            return .init(requestID: request.id, payload: .failure(.cancelled))
        } catch let error as ScreenshotFeatureError {
            return .init(requestID: request.id, payload: .failure(map(error)))
        } catch {
            return .init(requestID: request.id, payload: .failure(.internalFailure(String(describing: error))))
        }
    }

    private func processColorSample(
        _ serviceRequest: ScreenshotServiceRequest
    ) async -> ScreenshotServiceResponse {
        do {
            try Task.checkCancellation()
            guard let payload = serviceRequest.action.payload else {
                return .init(
                    requestID: serviceRequest.id,
                    payload: .failure(.malformedRequest("sampleColor action is missing its payload"))
                )
            }
            let request = try JSONDecoder().decode(ScreenshotColorSampleRequest.self, from: payload)
            let sample = try await engine.sampleColor(request)
            return .init(
                requestID: serviceRequest.id,
                payload: .colorSample(try JSONEncoder().encode(sample))
            )
        } catch is CancellationError {
            return .init(requestID: serviceRequest.id, payload: .failure(.cancelled))
        } catch let error as ScreenshotFeatureError {
            return .init(requestID: serviceRequest.id, payload: .failure(map(error)))
        } catch {
            return .init(
                requestID: serviceRequest.id,
                payload: .failure(.internalFailure(String(describing: error)))
            )
        }
    }

    private func processRecognition(
        _ serviceRequest: ScreenshotServiceRequest
    ) async -> ScreenshotServiceResponse {
        do {
            try Task.checkCancellation()
            guard let payload = serviceRequest.action.payload else {
                return .init(
                    requestID: serviceRequest.id,
                    payload: .failure(.malformedRequest("recognize action is missing its payload"))
                )
            }
            let request = try JSONDecoder().decode(ScreenshotRecognitionRequest.self, from: payload)
            let result = try await recognitionEngine.recognize(request)
            if let retentionController {
                do {
                    try await retentionController.updateOCRSummary(
                        artifactID: request.artifact.id,
                        summary: result.fullText
                    )
                } catch ScreenshotHistoryStoreError.recordNotFound {
                    // 历史功能可能已关闭；识别结果本身不应因此失败。
                } catch {
                    NSLog("ScreenshotService OCR history update failed: %@", String(describing: error))
                }
            }
            return .init(
                requestID: serviceRequest.id,
                payload: .recognition(try JSONEncoder().encode(result))
            )
        } catch is CancellationError {
            return .init(requestID: serviceRequest.id, payload: .failure(.cancelled))
        } catch let error as ScreenshotFeatureError {
            return .init(requestID: serviceRequest.id, payload: .failure(map(error)))
        } catch {
            return .init(
                requestID: serviceRequest.id,
                payload: .failure(.recognitionFailed(String(describing: error)))
            )
        }
    }

    private func processArtifactExport(
        _ serviceRequest: ScreenshotServiceRequest
    ) async -> ScreenshotServiceResponse {
        do {
            try Task.checkCancellation()
            guard let payload = serviceRequest.action.payload else {
                return .init(
                    requestID: serviceRequest.id,
                    payload: .failure(.malformedRequest("exportArtifact action is missing its payload"))
                )
            }
            let request = try JSONDecoder().decode(ScreenshotArtifactExportRequest.self, from: payload)
            let result = try artifactFileController.export(request)
            return .init(
                requestID: serviceRequest.id,
                payload: .artifactExport(try JSONEncoder().encode(result))
            )
        } catch is CancellationError {
            return .init(requestID: serviceRequest.id, payload: .failure(.cancelled))
        } catch let error as ScreenshotFeatureError {
            return .init(requestID: serviceRequest.id, payload: .failure(map(error)))
        } catch {
            return .init(
                requestID: serviceRequest.id,
                payload: .failure(.storageFailed(String(describing: error)))
            )
        }
    }

    private func processArtifactRegistration(
        _ serviceRequest: ScreenshotServiceRequest
    ) async -> ScreenshotServiceResponse {
        do {
            try Task.checkCancellation()
            guard let payload = serviceRequest.action.payload else {
                return .init(
                    requestID: serviceRequest.id,
                    payload: .failure(.malformedRequest(
                        "registerArtifact action is missing its payload"
                    ))
                )
            }
            let request = try JSONDecoder().decode(
                ScreenshotArtifactRegistrationRequest.self,
                from: payload
            )
            // 滚动截图的 PNG 已由主进程写入同一插件根目录；历史服务负责校验
            // 相对路径、写入 SQLite 和执行保留策略。关闭历史且不保留文件时，
            // 产物会被登记为受 TTL 管理的临时文件，而不是永久留在磁盘上。
            if let retentionController {
                try await retentionController.recordCapture(
                    request.artifact,
                    configuration: request.history
                )
            }
            return .init(requestID: serviceRequest.id, payload: .artifactRegistered)
        } catch is CancellationError {
            return .init(requestID: serviceRequest.id, payload: .failure(.cancelled))
        } catch let error as ScreenshotFeatureError {
            return .init(requestID: serviceRequest.id, payload: .failure(map(error)))
        } catch {
            return .init(
                requestID: serviceRequest.id,
                payload: .failure(.storageFailed(String(describing: error)))
            )
        }
    }

    private func processArtifactDeletion(
        _ serviceRequest: ScreenshotServiceRequest
    ) async -> ScreenshotServiceResponse {
        do {
            try Task.checkCancellation()
            guard let payload = serviceRequest.action.payload else {
                return .init(
                    requestID: serviceRequest.id,
                    payload: .failure(.malformedRequest("deleteArtifact action is missing its payload"))
                )
            }
            let request = try JSONDecoder().decode(ScreenshotArtifactDeletionRequest.self, from: payload)
            if request.artifact.relativePath.hasPrefix("Frozen/") {
                try await annotationFileStore.discardFrozenImages([request.artifact])
                return .init(requestID: serviceRequest.id, payload: .artifactDeleted)
            }
            guard let retentionController else {
                return .init(requestID: serviceRequest.id, payload: .failure(.storageFailed("截图回收区不可用")))
            }
            try await retentionController.discard(request.artifact)
            return .init(requestID: serviceRequest.id, payload: .artifactDeleted)
        } catch is CancellationError {
            return .init(requestID: serviceRequest.id, payload: .failure(.cancelled))
        } catch let error as ScreenshotFeatureError {
            return .init(requestID: serviceRequest.id, payload: .failure(map(error)))
        } catch {
            return .init(
                requestID: serviceRequest.id,
                payload: .failure(.storageFailed(String(describing: error)))
            )
        }
    }

    private func processAnnotationProjectSave(
        _ serviceRequest: ScreenshotServiceRequest
    ) async -> ScreenshotServiceResponse {
        do {
            try Task.checkCancellation()
            guard let payload = serviceRequest.action.payload else {
                return .init(
                    requestID: serviceRequest.id,
                    payload: .failure(.malformedRequest(
                        "saveAnnotationProject action is missing its payload"
                    ))
                )
            }
            let request = try JSONDecoder().decode(AnnotationProjectSaveRequest.self, from: payload)
            let relativePath = try await annotationFileStore.saveAnnotationProject(request.document)
            let result = AnnotationProjectSaveResult(relativePath: relativePath)
            return .init(
                requestID: serviceRequest.id,
                payload: .annotationProjectSaved(try JSONEncoder().encode(result))
            )
        } catch is CancellationError {
            return .init(requestID: serviceRequest.id, payload: .failure(.cancelled))
        } catch let error as ScreenshotFeatureError {
            return .init(requestID: serviceRequest.id, payload: .failure(map(error)))
        } catch {
            return .init(
                requestID: serviceRequest.id,
                payload: .failure(.storageFailed(String(describing: error)))
            )
        }
    }

    private func processAnnotationProjectLoad(
        _ serviceRequest: ScreenshotServiceRequest
    ) async -> ScreenshotServiceResponse {
        do {
            try Task.checkCancellation()
            guard let payload = serviceRequest.action.payload else {
                return .init(
                    requestID: serviceRequest.id,
                    payload: .failure(.malformedRequest(
                        "loadAnnotationProject action is missing its payload"
                    ))
                )
            }
            let request = try JSONDecoder().decode(AnnotationProjectLoadRequest.self, from: payload)
            let result = try await annotationFileStore.loadAnnotationProject(
                relativePath: request.relativePath,
                fallbackDocument: request.fallbackDocument
            )
            return .init(
                requestID: serviceRequest.id,
                payload: .annotationProjectLoaded(try JSONEncoder().encode(result))
            )
        } catch is CancellationError {
            return .init(requestID: serviceRequest.id, payload: .failure(.cancelled))
        } catch let error as ScreenshotFeatureError {
            return .init(requestID: serviceRequest.id, payload: .failure(map(error)))
        } catch {
            return .init(
                requestID: serviceRequest.id,
                payload: .failure(.storageFailed(String(describing: error)))
            )
        }
    }

    private func processAnnotationDocumentExport(
        _ serviceRequest: ScreenshotServiceRequest
    ) async -> ScreenshotServiceResponse {
        do {
            try Task.checkCancellation()
            guard let payload = serviceRequest.action.payload else {
                return .init(
                    requestID: serviceRequest.id,
                    payload: .failure(.malformedRequest(
                        "exportAnnotationDocument action is missing its payload"
                    ))
                )
            }
            let request = try JSONDecoder().decode(
                AnnotationDocumentExportRequest.self,
                from: payload
            )
            let result = try await annotationFileStore.exportAnnotationDocument(request)
            return .init(
                requestID: serviceRequest.id,
                payload: .annotationDocumentExported(try JSONEncoder().encode(result))
            )
        } catch is CancellationError {
            return .init(requestID: serviceRequest.id, payload: .failure(.cancelled))
        } catch let error as ScreenshotFeatureError {
            return .init(requestID: serviceRequest.id, payload: .failure(map(error)))
        } catch {
            return .init(
                requestID: serviceRequest.id,
                payload: .failure(.storageFailed(String(describing: error)))
            )
        }
    }

    func cancel(requestID: String) {
        guard let requestID = UUID(uuidString: requestID) else { return }
        let task = lock.withLock { () -> Task<Void, Never>? in
            guard activeRequestIDs.contains(requestID) else { return nil }
            guard let task = captureTasks[requestID] else {
                pendingCancellationRequestIDs.insert(requestID)
                return nil
            }
            return task
        }
        task?.cancel()
    }

    private func processCapture(
        _ serviceRequest: ScreenshotServiceRequest
    ) async -> ScreenshotServiceResponse {
        do {
            try Task.checkCancellation()
            guard let payload = serviceRequest.action.payload else {
                return .init(
                    requestID: serviceRequest.id,
                    payload: .failure(.malformedRequest("capture action is missing its payload"))
                )
            }
            let request = try JSONDecoder().decode(ScreenshotCaptureRequest.self, from: payload)
            let artifact = try await engine.capture(request)
            await recordHistory(artifact, configuration: request.history)
            let artifactData = try JSONEncoder().encode(artifact)
            return .init(requestID: serviceRequest.id, payload: .capture(artifactData))
        } catch is CancellationError {
            return .init(requestID: serviceRequest.id, payload: .failure(.cancelled))
        } catch let error as ScreenshotFeatureError {
            return .init(requestID: serviceRequest.id, payload: .failure(map(error)))
        } catch {
            return .init(
                requestID: serviceRequest.id,
                payload: .failure(.internalFailure(String(describing: error)))
            )
        }
    }

    private func recordHistory(
        _ artifact: ScreenshotArtifact,
        configuration: ScreenshotHistoryConfiguration
    ) async {
        // 关闭历史时不能在 XPC 响应前删除捕获文件，否则主进程尚未来得及复制、标注或钉图。
        // 统一交给保留控制器：开启历史则入库，关闭且不保留文件则登记为受 TTL 管理的临时产物。
        guard let retentionController else { return }
        do {
            try await retentionController.recordCapture(
                artifact,
                configuration: configuration
            )
        } catch {
            // 截图产物已经成功生成；历史故障必须与捕获结果隔离，避免丢失用户截图。
            NSLog("ScreenshotService history update failed: %@", String(describing: error))
        }
    }

    private func processAvailableContent(
        _ serviceRequest: ScreenshotServiceRequest
    ) async -> ScreenshotServiceResponse {
        do {
            try Task.checkCancellation()
            if serviceRequest.action.name == ScreenshotServiceAction.recentArtifacts.name {
                guard let retentionController else { throw ScreenshotFeatureError.storageFailed(message: "截图历史不可用") }
                let artifacts = try await retentionController.recentArtifacts()
                return .init(requestID: serviceRequest.id, payload: .recentArtifacts(try JSONEncoder().encode(artifacts)))
            }
            let content: ScreenshotSelectionContent
            if serviceRequest.action.name == ScreenshotServiceAction.freezeContent.name {
                content = try await engine.freezeSelectionContent()
                if Task.isCancelled {
                    try? await annotationFileStore.discardFrozenImages(content.frozenArtifacts)
                    throw CancellationError()
                }
            } else {
                content = try await engine.availableSelectionContent()
            }
            let contentData = try JSONEncoder().encode(content)
            return .init(
                requestID: serviceRequest.id,
                payload: .availableContent(contentData)
            )
        } catch is CancellationError {
            return .init(requestID: serviceRequest.id, payload: .failure(.cancelled))
        } catch let error as ScreenshotFeatureError {
            return .init(requestID: serviceRequest.id, payload: .failure(map(error)))
        } catch {
            return .init(
                requestID: serviceRequest.id,
                payload: .failure(.internalFailure(String(describing: error)))
            )
        }
    }

    private func finishCapture(_ requestID: UUID) {
        let watchdog = lock.withLock { captureWatchdogs.removeValue(forKey: requestID) }
        watchdog?.cancel()
        lock.withLock {
            activeRequestIDs.remove(requestID)
            captureTasks.removeValue(forKey: requestID)
            pendingCancellationRequestIDs.remove(requestID)
        }
    }

    private func map(_ error: ScreenshotFeatureError) -> ScreenshotServiceFailure {
        switch error {
        case .permissionDenied:
            .permissionDenied
        case .cancelled:
            .cancelled
        case .noDisplayAvailable:
            .noDisplayAvailable
        case .targetUnavailable:
            .targetUnavailable
        case .encodingFailed:
            .encodingFailed
        case let .recognitionFailed(message):
            .recognitionFailed(message)
        case let .storageFailed(message):
            .storageFailed(message)
        default:
            .internalFailure(String(describing: error))
        }
    }

    private func encode(_ response: ScreenshotServiceResponse) -> Data {
        (try? JSONEncoder().encode(response)) ?? Data()
    }
}
