import Foundation
import ScreenshotServiceProtocol
import Testing
@testable import ScreenshotFeature

@Test func serviceProcessorReturnsStructuredFailuresWithMatchingRequestID() throws {
    let processor = ScreenshotServiceRequestProcessor(processID: 4242)
    let incompatible = ScreenshotServiceRequest(
        protocolVersion: ScreenshotServiceProtocolVersion.current + 1,
        action: .ping
    )

    let incompatibleResponse = try JSONDecoder().decode(
        ScreenshotServiceResponse.self,
        from: processor.process(try JSONEncoder().encode(incompatible))
    )
    #expect(incompatibleResponse.requestID == incompatible.id)
    #expect(incompatibleResponse.payload == .failure(.incompatibleProtocol(
        expected: ScreenshotServiceProtocolVersion.current,
        received: ScreenshotServiceProtocolVersion.current + 1
    )))

    let unsupported = ScreenshotServiceRequest(action: .custom(name: "capture", isIdempotent: false))
    let unsupportedResponse = try JSONDecoder().decode(
        ScreenshotServiceResponse.self,
        from: processor.process(try JSONEncoder().encode(unsupported))
    )
    #expect(unsupportedResponse.requestID == unsupported.id)
    #expect(unsupportedResponse.payload == .failure(.unsupportedAction("capture")))
}

@Test func screenshotClientIgnoresDuplicateReplies() async throws {
    let connection = MockScreenshotServiceConnection { _, data, reply, _ in
        let response = try! makeResponse(for: data, payload: .pong(.init(processID: 11)))
        reply(response)
        reply(response)
    }
    let factory = MockScreenshotConnectionFactory([connection])
    let client = ScreenshotClient(connectionFactory: { factory.makeConnection() })

    let pong = try await client.ping(timeout: .seconds(1))

    #expect(pong.processID == 11)
    #expect(connection.performCount == 1)
}

@Test func screenshotClientRejectsMismatchedResponseID() async {
    let connection = MockScreenshotServiceConnection { _, _, reply, _ in
        let response = ScreenshotServiceResponse(
            requestID: UUID(),
            payload: .pong(.init(processID: 12))
        )
        reply(try! JSONEncoder().encode(response))
    }
    let client = ScreenshotClient(connectionFactory: { connection })

    do {
        _ = try await client.ping(timeout: .seconds(1))
        Issue.record("响应 ID 不一致时不应成功")
    } catch let error as ScreenshotFeatureError {
        guard case .responseMismatch = error else {
            Issue.record("收到非预期错误：\(error)")
            return
        }
    } catch {
        Issue.record("收到非预期错误类型：\(error)")
    }
}

@Test func screenshotClientTimeoutOnlyEndsThatRequestAndKeepsConnection() async throws {
    let connection = MockScreenshotServiceConnection { connection, data, reply, _ in
        // 第一条请求故意不回复以触发超时；后续请求正常回复，
        // 用于验证单请求超时不会击毙整条连接、连累并发或后续请求。
        guard connection.performCount > 1 else { return }
        reply(try! makeResponse(for: data, payload: .pong(.init(processID: 56))))
    }
    let client = ScreenshotClient(connectionFactory: { connection })

    do {
        _ = try await client.ping(timeout: .milliseconds(20))
        Issue.record("超时请求不应成功")
    } catch let error as ScreenshotFeatureError {
        #expect(error == .serviceTimedOut)
    } catch {
        Issue.record("收到非预期错误类型：\(error)")
    }

    #expect(connection.cancelledRequestIDs.count == 1)
    #expect(connection.invalidateCount == 0)
    #expect(!(await client.isIsolated))

    let pong = try await client.ping(timeout: .seconds(1))
    #expect(pong.processID == 56)
    #expect(connection.performCount == 2)
    #expect(connection.invalidateCount == 0)
}

@Test func screenshotClientCountsTimeoutsSeparatelyFromHardFailures() async {
    let connection = MockScreenshotServiceConnection { _, _, _, _ in }
    let client = ScreenshotClient(connectionFactory: { connection })

    for _ in 0..<4 {
        _ = try? await client.ping(timeout: .milliseconds(30))
    }
    // 4 次超时仍视为服务可用：超时只代表某次调用慢，不应触发熔断。
    #expect(!(await client.isIsolated))

    _ = try? await client.ping(timeout: .milliseconds(30))
    // 第 5 次超时达到超时阈值后才熔断。
    #expect(await client.isIsolated)
}

@Test func screenshotClientRecoversFromIsolationThroughHalfOpenProbe() async throws {
    let connection = MockScreenshotServiceConnection { _, data, reply, _ in
        let request = try! JSONDecoder().decode(ScreenshotServiceRequest.self, from: data)
        let payload: ScreenshotServiceResponsePayload
        if request.action == .health {
            payload = .health(.init(processID: 77, activeRequestCount: 0))
        } else if request.action == .ping {
            payload = .pong(.init(processID: 77))
        } else {
            payload = .failure(.internalFailure("fixture failure"))
        }
        reply(try! makeResponse(for: data, payload: payload))
    }
    let client = ScreenshotClient(connectionFactory: { connection })

    for _ in 0..<3 {
        _ = try? await client.perform(
            action: .custom(name: "unstable", isIdempotent: false),
            timeout: .seconds(1)
        )
    }
    #expect(await client.healthState == .isolated(consecutiveFailures: 3))

    // 熔断后的普通请求应自动先做一次半开探测；探测成功即恢复并继续完成请求。
    let pong = try await client.ping(timeout: .seconds(1))
    #expect(pong.processID == 77)
    #expect(await client.healthState == .healthy)
}

@Test func screenshotClientKeepsIsolationWhenHalfOpenProbeFails() async {
    let connection = MockScreenshotServiceConnection { _, data, reply, _ in
        reply(try! makeResponse(for: data, payload: .failure(.internalFailure("fixture failure"))))
    }
    let client = ScreenshotClient(connectionFactory: { connection })

    for _ in 0..<3 {
        _ = try? await client.perform(
            action: .custom(name: "unstable", isIdempotent: false),
            timeout: .seconds(1)
        )
    }
    #expect(await client.isIsolated)

    do {
        _ = try await client.ping(timeout: .seconds(1))
        Issue.record("服务仍未恢复时不应放行请求")
    } catch let error as ScreenshotFeatureError {
        #expect(error == .serviceIsolated)
    } catch {
        Issue.record("收到非预期错误类型：\(error)")
    }
    #expect(await client.isIsolated)
}

@Test func screenshotClientRetriesOneInterruptedIdempotentRequestOnly() async throws {
    let first = MockScreenshotServiceConnection { connection, _, _, _ in
        connection.interrupt()
    }
    let second = MockScreenshotServiceConnection { _, data, reply, _ in
        reply(try! makeResponse(for: data, payload: .pong(.init(processID: 22))))
    }
    let retryFactory = MockScreenshotConnectionFactory([first, second])
    let retryingClient = ScreenshotClient(connectionFactory: { retryFactory.makeConnection() })

    let pong = try await retryingClient.ping(timeout: .seconds(1))
    #expect(pong.processID == 22)
    #expect(retryFactory.makeCount == 2)

    let nonIdempotentConnection = MockScreenshotServiceConnection { connection, _, _, _ in
        connection.interrupt()
    }
    let nonIdempotentFactory = MockScreenshotConnectionFactory([nonIdempotentConnection])
    let nonRetryingClient = ScreenshotClient(connectionFactory: { nonIdempotentFactory.makeConnection() })

    do {
        _ = try await nonRetryingClient.perform(
            action: .custom(name: "mutate", isIdempotent: false),
            timeout: .seconds(1)
        )
        Issue.record("非幂等请求被中断后不应重放")
    } catch let error as ScreenshotFeatureError {
        #expect(error == .serviceInterrupted)
    }
    #expect(nonIdempotentFactory.makeCount == 1)
}

@Test func screenshotClientIsolatesAfterThreeFailuresAndHealthCheckRecovers() async throws {
    let connection = MockScreenshotServiceConnection { _, data, reply, _ in
        let request = try! JSONDecoder().decode(ScreenshotServiceRequest.self, from: data)
        let payload: ScreenshotServiceResponsePayload = request.action == .health
            ? .health(.init(processID: 33, activeRequestCount: 0))
            : .failure(.internalFailure("fixture failure"))
        reply(try! makeResponse(for: data, payload: payload))
    }
    let client = ScreenshotClient(connectionFactory: { connection })

    for _ in 0..<3 {
        do {
            _ = try await client.perform(
                action: .custom(name: "unstable", isIdempotent: false),
                timeout: .seconds(1)
            )
            Issue.record("服务失败响应不应成功")
        } catch { }
    }
    #expect(await client.healthState == .isolated(consecutiveFailures: 3))

    let health = try await client.healthCheck(timeout: .seconds(1))
    #expect(health.processID == 33)
    #expect(await client.healthState == .healthy)
}

@Test func screenshotClientCountsOnlyConsecutiveFailures() async {
    let connection = MockScreenshotServiceConnection { _, data, reply, _ in
        let request = try! JSONDecoder().decode(ScreenshotServiceRequest.self, from: data)
        let payload: ScreenshotServiceResponsePayload = request.action == .ping
            ? .pong(.init(processID: 44))
            : .failure(.internalFailure("fixture failure"))
        reply(try! makeResponse(for: data, payload: payload))
    }
    let client = ScreenshotClient(connectionFactory: { connection })

    await performExpectedFailure(on: client)
    await performExpectedFailure(on: client)
    _ = try? await client.ping(timeout: .seconds(1))
    await performExpectedFailure(on: client)
    await performExpectedFailure(on: client)
    #expect(await client.healthState == .healthy)

    await performExpectedFailure(on: client)
    #expect(await client.healthState == .isolated(consecutiveFailures: 3))
}

@Test func screenshotClientTreatsUnexpectedTypedPayloadAsFailure() async {
    let connection = MockScreenshotServiceConnection { _, data, reply, _ in
        reply(try! makeResponse(
            for: data,
            payload: .health(.init(processID: 45, activeRequestCount: 0))
        ))
    }
    let client = ScreenshotClient(connectionFactory: { connection })

    for _ in 0..<3 {
        do {
            _ = try await client.ping(timeout: .seconds(1))
            Issue.record("ping 收到 health payload 时不应成功")
        } catch let error as ScreenshotFeatureError {
            #expect(error == .serviceFailed(message: "ping returned an unexpected payload"))
        } catch {
            Issue.record("收到非预期错误类型：\(error)")
        }
    }

    #expect(await client.healthState == .isolated(consecutiveFailures: 3))
}

@Test func screenshotClientCancellationCancelsPendingRequest() async {
    let connection = MockScreenshotServiceConnection { _, _, _, _ in }
    let client = ScreenshotClient(connectionFactory: { connection })
    let request = Task {
        try await client.ping(timeout: .seconds(1))
    }

    request.cancel()
    do {
        _ = try await request.value
        Issue.record("取消后的请求不应成功")
    } catch let error as ScreenshotFeatureError {
        #expect(error == .cancelled)
    } catch {
        Issue.record("收到非预期错误类型：\(error)")
    }
    #expect(connection.cancelledRequestIDs.count == 1)
    #expect(await client.healthState == .healthy)
}

@Test func screenshotClientShutdownCancelsPendingRequestsAndAllowsFreshConnection() async throws {
    let pendingConnection = MockScreenshotServiceConnection { _, _, _, _ in }
    let freshConnection = MockScreenshotServiceConnection { _, data, reply, _ in
        reply(try! makeResponse(for: data, payload: .pong(.init(processID: 55))))
    }
    let factory = MockScreenshotConnectionFactory([pendingConnection, freshConnection])
    let client = ScreenshotClient(connectionFactory: { factory.makeConnection() })
    let pendingRequest = Task {
        try await client.ping(timeout: .seconds(1))
    }

    for _ in 0..<1_000 where pendingConnection.performCount == 0 {
        await Task.yield()
    }
    #expect(pendingConnection.performCount == 1)

    await client.shutdown()

    do {
        _ = try await pendingRequest.value
        Issue.record("关闭客户端后，未完成请求不应成功")
    } catch let error as ScreenshotFeatureError {
        #expect(error == .cancelled)
    } catch {
        Issue.record("收到非预期错误类型：\(error)")
    }
    #expect(pendingConnection.invalidateCount == 1)
    #expect(await client.healthState == .healthy)

    let pong = try await client.ping(timeout: .seconds(1))
    #expect(pong.processID == 55)
    #expect(factory.makeCount == 2)
    #expect(freshConnection.performCount == 1)
}

@Test func xpcInterfaceAllowListContainsOnlyApprovedFoundationClasses() {
    let approved = Set(["NSData", "NSString", "NSNumber", "NSArray", "NSDictionary"])
    #expect(ScreenshotXPCInterface.allowedSecureCodingClassNames.isSubset(of: approved))
    #expect(!ScreenshotXPCInterface.allowedSecureCodingClassNames.contains("NSURL"))
}

private func performExpectedFailure(on client: ScreenshotClient) async {
    do {
        _ = try await client.perform(
            action: .custom(name: "unstable", isIdempotent: false),
            timeout: .seconds(1)
        )
        Issue.record("服务失败响应不应成功")
    } catch { }
}

private func makeResponse(
    for requestData: Data,
    payload: ScreenshotServiceResponsePayload
) throws -> Data {
    let request = try JSONDecoder().decode(ScreenshotServiceRequest.self, from: requestData)
    return try JSONEncoder().encode(
        ScreenshotServiceResponse(requestID: request.id, payload: payload)
    )
}

private final class MockScreenshotConnectionFactory: @unchecked Sendable {
    private let lock = NSLock()
    private var connections: [MockScreenshotServiceConnection]
    private(set) var makeCount = 0

    init(_ connections: [MockScreenshotServiceConnection]) {
        self.connections = connections
    }

    func makeConnection() -> any ScreenshotServiceConnection {
        lock.withLock {
            makeCount += 1
            precondition(!connections.isEmpty, "测试连接工厂已耗尽")
            return connections.removeFirst()
        }
    }
}

private final class MockScreenshotServiceConnection: ScreenshotServiceConnection, @unchecked Sendable {
    typealias Handler = @Sendable (
        MockScreenshotServiceConnection,
        Data,
        @escaping @Sendable (Data) -> Void,
        @escaping @Sendable (Error) -> Void
    ) -> Void

    private let lock = NSLock()
    private let handler: Handler
    private var storedInterruptionHandler: (@Sendable () -> Void)?
    private var storedInvalidationHandler: (@Sendable () -> Void)?
    private var storedCancelledRequestIDs: [String] = []
    private var storedPerformCount = 0
    private var storedInvalidateCount = 0

    init(handler: @escaping Handler) {
        self.handler = handler
    }

    var interruptionHandler: (@Sendable () -> Void)? {
        get { lock.withLock { storedInterruptionHandler } }
        set { lock.withLock { storedInterruptionHandler = newValue } }
    }

    var invalidationHandler: (@Sendable () -> Void)? {
        get { lock.withLock { storedInvalidationHandler } }
        set { lock.withLock { storedInvalidationHandler = newValue } }
    }

    var performCount: Int { lock.withLock { storedPerformCount } }
    var invalidateCount: Int { lock.withLock { storedInvalidateCount } }
    var cancelledRequestIDs: [String] { lock.withLock { storedCancelledRequestIDs } }

    func resume() { }

    func perform(
        requestData: Data,
        reply: @escaping @Sendable (Data) -> Void,
        failure: @escaping @Sendable (Error) -> Void
    ) {
        lock.withLock { storedPerformCount += 1 }
        handler(self, requestData, reply, failure)
    }

    func cancel(requestID: String) {
        lock.withLock { storedCancelledRequestIDs.append(requestID) }
    }

    func invalidate() {
        lock.withLock { storedInvalidateCount += 1 }
    }

    func interrupt() {
        let handler = lock.withLock { storedInterruptionHandler }
        handler?()
    }
}

@Test func screenshotClientSendsCapturePayloadAndDecodesArtifactMetadata() async throws {
    let artifact = ScreenshotArtifact(
        id: UUID(uuidString: "44444444-4444-4444-4444-444444444444")!,
        createdAt: Date(timeIntervalSince1970: 1_700_000_000),
        captureMode: .fullScreen,
        relativePath: "Captures/2026/07/capture.png",
        thumbnailRelativePath: nil,
        pointSize: .init(width: 100, height: 50),
        pixelSize: .init(width: 200, height: 100),
        uniformTypeIdentifier: "public.png",
        sha256: "abc123",
        displays: []
    )
    let request = ScreenshotCaptureRequest(
        mode: .fullScreen,
        target: .display(displayID: 9)
    )
    let connection = MockScreenshotServiceConnection { _, data, reply, _ in
        let serviceRequest = try! JSONDecoder().decode(ScreenshotServiceRequest.self, from: data)
        #expect(serviceRequest.action.name == "capture")
        #expect(serviceRequest.action.isIdempotent == false)
        let decodedRequest = try! JSONDecoder().decode(
            ScreenshotCaptureRequest.self,
            from: serviceRequest.action.payload!
        )
        #expect(decodedRequest == request)
        reply(try! makeResponse(
            for: data,
            payload: .capture(try! JSONEncoder().encode(artifact))
        ))
    }
    let client = ScreenshotClient(connectionFactory: { connection })

    let received = try await client.capture(request, timeout: .seconds(1))

    #expect(received == artifact)
}

@Test func screenshotClientSendsColorSamplePayloadAndDecodesSample() async throws {
    let request = ScreenshotColorSampleRequest(
        displayID: 9,
        desktopPoint: .init(x: 42.5, y: 18.25),
        loupePixelDiameter: 11
    )
    let sample = ScreenshotColorSample(
        color: .init(red: 12, green: 34, blue: 56),
        loupeRGBA: Data([12, 34, 56, 255]),
        loupePixelSize: .init(width: 1, height: 1),
        centerPixel: .init(x: 0, y: 0)
    )
    let connection = MockScreenshotServiceConnection { _, data, reply, _ in
        let serviceRequest = try! JSONDecoder().decode(ScreenshotServiceRequest.self, from: data)
        #expect(serviceRequest.action.name == "sampleColor")
        #expect(serviceRequest.action.isIdempotent)
        #expect(try! JSONDecoder().decode(
            ScreenshotColorSampleRequest.self,
            from: serviceRequest.action.payload!
        ) == request)
        reply(try! makeResponse(
            for: data,
            payload: .colorSample(try! JSONEncoder().encode(sample))
        ))
    }
    let client = ScreenshotClient(connectionFactory: { connection })

    #expect(try await client.sampleColor(request, timeout: .seconds(1)) == sample)
}

@Test func screenshotClientSendsRecognitionPayloadAndDecodesResult() async throws {
    let artifact = ScreenshotArtifact(
        id: UUID(uuidString: "99999999-9999-9999-9999-999999999999")!,
        createdAt: Date(timeIntervalSince1970: 1_700_000_100),
        captureMode: .ocrRegion,
        relativePath: "Captures/2026/07/ocr.png",
        thumbnailRelativePath: nil,
        pointSize: .init(width: 500, height: 300),
        pixelSize: .init(width: 1_000, height: 600),
        uniformTypeIdentifier: "public.png",
        sha256: "ocr-fixture",
        displays: []
    )
    let request = ScreenshotRecognitionRequest(
        artifact: artifact,
        configuration: .init(recognitionLanguages: ["zh-Hans", "en-US"], minimumTextConfidence: 0.4)
    )
    let result = ScreenshotRecognitionResult(
        artifactID: artifact.id,
        fullText: "你好 Touch",
        textBlocks: [.init(
            text: "你好 Touch",
            confidence: 0.95,
            normalizedBounds: .init(x: 0.1, y: 0.2, width: 0.8, height: 0.2)
        )],
        barcodes: []
    )
    let connection = MockScreenshotServiceConnection { _, data, reply, _ in
        let serviceRequest = try! JSONDecoder().decode(ScreenshotServiceRequest.self, from: data)
        #expect(serviceRequest.action.name == "recognize")
        #expect(serviceRequest.action.isIdempotent)
        #expect(try! JSONDecoder().decode(
            ScreenshotRecognitionRequest.self,
            from: serviceRequest.action.payload!
        ) == request)
        reply(try! makeResponse(
            for: data,
            payload: .recognition(try! JSONEncoder().encode(result))
        ))
    }
    let client = ScreenshotClient(connectionFactory: { connection })

    #expect(try await client.recognize(request, timeout: .seconds(1)) == result)
}

@Test func screenshotClientSendsArtifactExportPayloadAndDecodesDestination() async throws {
    let artifact = ScreenshotArtifact(
        id: UUID(uuidString: "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa")!,
        createdAt: Date(timeIntervalSince1970: 1_700_000_200),
        captureMode: .region,
        relativePath: "Captures/2026/07/export.png",
        thumbnailRelativePath: "Thumbnails/export.png",
        pointSize: .init(width: 200, height: 100),
        pixelSize: .init(width: 400, height: 200),
        uniformTypeIdentifier: "public.png",
        sha256: "export-fixture",
        displays: []
    )
    let destination = URL(fileURLWithPath: "/tmp/Touch Export/export.png")
    let connection = MockScreenshotServiceConnection { _, data, reply, _ in
        let serviceRequest = try! JSONDecoder().decode(ScreenshotServiceRequest.self, from: data)
        #expect(serviceRequest.action.name == "exportArtifact")
        #expect(serviceRequest.action.isIdempotent == false)
        let decoded = try! JSONDecoder().decode(
            ScreenshotArtifactExportRequest.self,
            from: serviceRequest.action.payload!
        )
        #expect(decoded.artifact == artifact)
        #expect(decoded.destinationURL == destination)
        let result = ScreenshotArtifactExportResult(destinationURL: destination)
        reply(try! makeResponse(
            for: data,
            payload: .artifactExport(try! JSONEncoder().encode(result))
        ))
    }
    let client = ScreenshotClient(connectionFactory: { connection })

    #expect(try await client.exportArtifact(artifact, to: destination, timeout: .seconds(1)) == destination)
}

@Test func screenshotClientSendsArtifactDeletionPayloadAndAcceptsAcknowledgement() async throws {
    let artifact = ScreenshotArtifact(
        id: UUID(uuidString: "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb")!,
        createdAt: Date(timeIntervalSince1970: 1_700_000_300),
        captureMode: .window,
        relativePath: "Captures/2026/07/delete.png",
        thumbnailRelativePath: nil,
        pointSize: .init(width: 200, height: 100),
        pixelSize: .init(width: 400, height: 200),
        uniformTypeIdentifier: "public.png",
        sha256: "delete-fixture",
        displays: []
    )
    let connection = MockScreenshotServiceConnection { _, data, reply, _ in
        let serviceRequest = try! JSONDecoder().decode(ScreenshotServiceRequest.self, from: data)
        #expect(serviceRequest.action.name == "deleteArtifact")
        #expect(serviceRequest.action.isIdempotent)
        let decoded = try! JSONDecoder().decode(
            ScreenshotArtifactDeletionRequest.self,
            from: serviceRequest.action.payload!
        )
        #expect(decoded.artifact == artifact)
        reply(try! makeResponse(for: data, payload: .artifactDeleted))
    }
    let client = ScreenshotClient(connectionFactory: { connection })

    try await client.deleteArtifact(artifact, timeout: .seconds(1))
}

@Test func screenshotClientSavesAndLoadsAnnotationProjects() async throws {
    let document = AnnotationDocument(
        id: UUID(uuidString: "dddddddd-dddd-dddd-dddd-dddddddddddd")!,
        sourceImageRelativePath: "Captures/2026/07/source.png",
        canvasSize: .init(width: 800, height: 600),
        layers: [],
        createdAt: Date(timeIntervalSince1970: 1_700_000_400),
        updatedAt: Date(timeIntervalSince1970: 1_700_000_500)
    )
    let projectPath = "Projects/dddddddd-dddd-dddd-dddd-dddddddddddd.touch-annotation.json"
    let connection = MockScreenshotServiceConnection { _, data, reply, _ in
        let serviceRequest = try! JSONDecoder().decode(ScreenshotServiceRequest.self, from: data)
        switch serviceRequest.action.name {
        case "saveAnnotationProject":
            #expect(!serviceRequest.action.isIdempotent)
            let request = try! JSONDecoder().decode(
                AnnotationProjectSaveRequest.self,
                from: serviceRequest.action.payload!
            )
            #expect(request.document == document)
            reply(try! makeResponse(
                for: data,
                payload: .annotationProjectSaved(try! JSONEncoder().encode(
                    AnnotationProjectSaveResult(relativePath: projectPath)
                ))
            ))
        case "loadAnnotationProject":
            #expect(serviceRequest.action.isIdempotent)
            let request = try! JSONDecoder().decode(
                AnnotationProjectLoadRequest.self,
                from: serviceRequest.action.payload!
            )
            #expect(request.relativePath == projectPath)
            #expect(request.fallbackDocument == document)
            reply(try! makeResponse(
                for: data,
                payload: .annotationProjectLoaded(try! JSONEncoder().encode(
                    AnnotationProjectLoadResult(document: document, status: .loaded)
                ))
            ))
        default:
            Issue.record("收到非预期 action：\(serviceRequest.action.name)")
        }
    }
    let client = ScreenshotClient(connectionFactory: { connection })

    #expect(try await client.saveAnnotationProject(document, timeout: .seconds(1)) == projectPath)
    #expect(
        try await client.loadAnnotationProject(
            relativePath: projectPath,
            fallbackDocument: document,
            timeout: .seconds(1)
        ) == .init(document: document, status: .loaded)
    )
}

@Test func screenshotClientExportsRenderedAnnotationDocument() async throws {
    let document = AnnotationDocument(
        id: UUID(uuidString: "eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee")!,
        sourceImageRelativePath: "Captures/2026/07/source.png",
        canvasSize: .init(width: 320, height: 180),
        layers: [],
        createdAt: Date(timeIntervalSince1970: 1_700_000_600),
        updatedAt: Date(timeIntervalSince1970: 1_700_000_700)
    )
    let destination = URL(fileURLWithPath: "/tmp/Touch Export/annotated.jpg")
    let output = ScreenshotOutputOptions(format: .jpeg, quality: 0.8)
    let connection = MockScreenshotServiceConnection { _, data, reply, _ in
        let serviceRequest = try! JSONDecoder().decode(ScreenshotServiceRequest.self, from: data)
        #expect(serviceRequest.action.name == "exportAnnotationDocument")
        #expect(!serviceRequest.action.isIdempotent)
        let decoded = try! JSONDecoder().decode(
            AnnotationDocumentExportRequest.self,
            from: serviceRequest.action.payload!
        )
        #expect(decoded.document == document)
        #expect(decoded.destinationURL == destination)
        #expect(decoded.output == output)
        #expect(decoded.allowsOverwrite)
        reply(try! makeResponse(
            for: data,
            payload: .annotationDocumentExported(try! JSONEncoder().encode(
                AnnotationDocumentExportResult(destinationURL: destination)
            ))
        ))
    }
    let client = ScreenshotClient(connectionFactory: { connection })

    #expect(try await client.exportAnnotationDocument(
        document,
        to: destination,
        output: output,
        allowsOverwrite: true,
        timeout: .seconds(1)
    ) == destination)
}

@Test func screenshotClientDecodesFreezeAndRecentArtifactsOverVersionedProtocol() async throws {
    let content = ScreenshotSelectionContent(displays: [], windows: [])
    let connection = MockScreenshotServiceConnection { _, data, reply, _ in
        let request = try! JSONDecoder().decode(ScreenshotServiceRequest.self, from: data)
        #expect(request.protocolVersion == ScreenshotServiceProtocolVersion.current)
        if request.action.name == "freezeContent" {
            #expect(request.action.isIdempotent)
            reply(try! makeResponse(for: data, payload: .availableContent(JSONEncoder().encode(content))))
        } else {
            #expect(request.action.name == "recentArtifacts")
            reply(try! makeResponse(for: data, payload: .recentArtifacts(JSONEncoder().encode([ScreenshotArtifact]()))))
        }
    }
    let client = ScreenshotClient(connectionFactory: { connection })
    #expect(try await client.freezeSelectionContent() == content)
    #expect(try await client.recentArtifacts().isEmpty)
}

@Test func screenshotClientRetriesFreezeSelectionContentAfterIdleServiceInterruption() async throws {
    let expected = ScreenshotSelectionContent(
        displays: [
            .init(
                id: 1,
                frame: .init(x: 0, y: 0, width: 1440, height: 900),
                pixelSize: .init(width: 2880, height: 1800),
                scaleFactor: 2
            )
        ],
        windows: []
    )
    let staleConnection = MockScreenshotServiceConnection { connection, _, _, _ in
        connection.interrupt()
    }
    let freshConnection = MockScreenshotServiceConnection { _, data, reply, _ in
        reply(try! makeResponse(
            for: data,
            payload: .availableContent(try! JSONEncoder().encode(expected))
        ))
    }
    let factory = MockScreenshotConnectionFactory([staleConnection, freshConnection])
    let client = ScreenshotClient(connectionFactory: { factory.makeConnection() })

    let content = try await client.freezeSelectionContent(timeout: .seconds(2))

    #expect(content == expected)
    #expect(factory.makeCount == 2)
    #expect(await client.healthState == .healthy)
}
