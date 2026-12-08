import Foundation
import ScreenshotFeature
import TouchFeatureAPI
import XCTest
@testable import 触达

@MainActor
final class ScreenshotCoordinatorTests: XCTestCase {
    func testAlreadyCancelledRequestNeverShowsPreparation() async {
        let preparation = PreparationPresenterStub()
        let coordinator = makeCoordinator(capture: CaptureStub {}, preparation: preparation)
        let task = Task { try await coordinator.route(.captureDefaultMode) }
        task.cancel()
        _ = try? await task.value
        XCTAssertEqual(preparation.showCount, 0)
        XCTAssertFalse(coordinator.isCaptureActive)
    }

    func testPreparationStaysVisibleThroughDecodingAndClosesBeforeSelection() async throws {
        let preparation = PreparationPresenterStub()
        let selection = PreparingSelectionStub()
        selection.onPrepare = { XCTAssertTrue(preparation.isVisible) }
        selection.onSelect = { XCTAssertFalse(preparation.isVisible) }
        let coordinator = makeCoordinator(capture: CaptureStub {}, preparation: preparation, selection: selection)
        _ = try await coordinator.route(.captureDefaultMode)
        XCTAssertEqual(preparation.showCount, 1)
        XCTAssertFalse(preparation.isVisible)
        XCTAssertEqual(selection.selectCount, 1)
    }

    func testCancellingPreparationCannotPresentSelectionLater() async throws {
        let preparation = PreparationPresenterStub()
        let selection = PreparingSelectionStub()
        let gate = CaptureGate()
        selection.onPrepare = { try await gate.wait() }
        let coordinator = makeCoordinator(capture: CaptureStub {}, preparation: preparation, selection: selection)
        let task = Task { try await coordinator.route(.captureDefaultMode) }
        await gate.waitUntilStarted()
        preparation.onCancel?()
        _ = try await task.value
        XCTAssertEqual(selection.selectCount, 0)
        XCTAssertFalse(preparation.isVisible)
        XCTAssertFalse(coordinator.isCaptureActive)
    }

    func testInteractiveCaptureReusesFrozenContentAndCleansTemporaryFrame() async throws {
        let frozen = makeArtifact(relativePath: "Frozen/frozen.png")
        let content = ScreenshotSelectionContent(displays: frozen.displays, windows: [], frozenArtifacts: [frozen])
        let capture = CaptureStub(content: content)
        let coordinator = makeCoordinator(capture: capture)
        _ = try await coordinator.route(.captureDefaultMode)
        XCTAssertEqual(capture.lastRequest?.frozenContent, content)
        XCTAssertEqual(capture.deletedArtifacts, [frozen])
    }

    func testCancelledSelectionCleansFrozenContentWithoutFinalCapture() async throws {
        let frozen = makeArtifact(relativePath: "Frozen/cancelled.png")
        let content = ScreenshotSelectionContent(displays: frozen.displays, windows: [], frozenArtifacts: [frozen])
        let capture = CaptureStub(content: content)
        let coordinator = makeCoordinator(capture: capture, selection: SelectionStub(target: nil))
        _ = try await coordinator.route(.captureDefaultMode)
        XCTAssertEqual(capture.captureCount, 0)
        XCTAssertEqual(capture.deletedArtifacts, [frozen])
    }

    func testSuccessfulCaptureHidesLauncherBeforeFallbackAndDoesNotStealFocusAfterward() async throws {
        let events = EventRecorder()
        let launcher = LauncherStub(isVisible: true, events: events)
        let selection = SelectionStub {
            XCTAssertEqual(events.values(), ["hide"])
        }
        let capture = CaptureStub {
            XCTAssertEqual(events.values(), ["hide"])
        }
        let coordinator = makeCoordinator(capture: capture, selection: selection)
        coordinator.attachLauncher(launcher)

        let result = try await coordinator.route(.captureDefaultMode)

        XCTAssertEqual(result, .completed)
        XCTAssertEqual(events.values(), ["hide"])
        XCTAssertFalse(launcher.isLauncherVisible)
    }

    func testDefaultCaptureFreezesExternalDisplayBeforeStartingAsyncSelection() async throws {
        var factoryDisplayID: UInt32?
        let coordinator = makeCoordinator(
            capture: CaptureStub {},
            onSelectionFactory: { factoryDisplayID = $0 }
        )

        let result = try await TouchScreenPlacement.$hotKeyDisplayID.withValue(2) {
            try await coordinator.route(.captureDefaultMode)
        }

        XCTAssertEqual(result, .completed)
        XCTAssertEqual(factoryDisplayID, 2)
    }

    func testFailureAndCancellationLeaveLauncherHidden() async {
        struct ExpectedFailure: Error {}
        let failureEvents = EventRecorder()
        let failureLauncher = LauncherStub(isVisible: true, events: failureEvents)
        let failingCoordinator = makeCoordinator(capture: CaptureStub { throw ExpectedFailure() })
        failingCoordinator.attachLauncher(failureLauncher)

        do {
            _ = try await failingCoordinator.route(.captureDefaultMode)
            XCTFail("失败的捕获不应成功")
        } catch { }
        XCTAssertEqual(failureEvents.values(), ["hide"])
        XCTAssertFalse(failureLauncher.isLauncherVisible)

        let hiddenEvents = EventRecorder()
        let hiddenLauncher = LauncherStub(isVisible: false, events: hiddenEvents)
        let hiddenCoordinator = makeCoordinator(capture: CaptureStub { throw ExpectedFailure() })
        hiddenCoordinator.attachLauncher(hiddenLauncher)
        _ = try? await hiddenCoordinator.route(.captureDefaultMode)
        XCTAssertEqual(hiddenEvents.values(), [])
        XCTAssertFalse(hiddenLauncher.isLauncherVisible)

        let gate = CaptureGate()
        let cancellationEvents = EventRecorder()
        let cancellationLauncher = LauncherStub(isVisible: true, events: cancellationEvents)
        let cancellationCoordinator = makeCoordinator(capture: CaptureStub { try await gate.wait() })
        cancellationCoordinator.attachLauncher(cancellationLauncher)
        let task = Task { try await cancellationCoordinator.route(.captureDefaultMode) }
        await gate.waitUntilStarted()
        task.cancel()
        let cancellationResult = try? await task.value
        XCTAssertEqual(cancellationResult, .completed)
        XCTAssertEqual(cancellationEvents.values(), ["hide"])
        XCTAssertFalse(cancellationLauncher.isLauncherVisible)
    }

    func testPermissionIsRequestedOnceFromUserActionAndRetryCanRecover() async throws {
        let authorization = AuthorizationStub(status: .notRequested, requestResult: .denied)
        let capture = CaptureStub {}
        let coordinator = makeCoordinator(authorization: authorization, capture: capture)

        XCTAssertEqual(coordinator.featureState(), .available)
        let firstPermissionResult = try await coordinator.route(.captureDefaultMode)
        XCTAssertEqual(firstPermissionResult, .requiresSetup(message: "请允许一念录制屏幕"))
        let secondPermissionResult = try await coordinator.route(.captureDefaultMode)
        XCTAssertEqual(secondPermissionResult, .requiresSetup(message: "请允许一念录制屏幕"))
        XCTAssertEqual(authorization.requestCount, 1)
        XCTAssertEqual(coordinator.featureState(), .restricted(message: "需要配置屏幕录制权限"))
        XCTAssertEqual(capture.captureCount, 0)

        authorization.status = .authorized
        XCTAssertEqual(coordinator.featureState(), .available)
        let recoveredResult = try await coordinator.route(.captureDefaultMode)
        XCTAssertEqual(recoveredResult, .completed)
        XCTAssertEqual(capture.captureCount, 1)
    }

    func testWindowShadowChoiceFromSelectionIsForwardedToCaptureRequest() async throws {
        let capture = CaptureStub {}
        let selection = SelectionStub(
            target: .window(windowID: 42),
            windowShadow: .excluded
        )
        let coordinator = makeCoordinator(capture: capture, selection: selection)

        _ = try await coordinator.route(.captureDefaultMode)

        XCTAssertEqual(capture.lastRequest?.mode, .window)
        XCTAssertEqual(capture.lastRequest?.target, .window(windowID: 42))
        XCTAssertEqual(capture.lastRequest?.windowShadow, .excluded)
    }

    func testAllDisplaysShortcutCapturesEveryAdvertisedDisplayAndCopiesArtifact() async throws {
        let capture = CaptureStub(
            content: ScreenshotSelectionContent(
                displays: [
                    .init(
                        id: 1,
                        frame: .init(x: 0, y: 0, width: 1440, height: 900),
                        pixelSize: .init(width: 2880, height: 1800),
                        scaleFactor: 2
                    ),
                    .init(
                        id: 2,
                        frame: .init(x: 1440, y: 0, width: 1920, height: 1080),
                        pixelSize: .init(width: 1920, height: 1080),
                        scaleFactor: 1
                    )
                ],
                windows: []
            ),
            artifact: makeArtifact(relativePath: "Captures/all.png"),
            handler: {}
        )
        let clipboard = ClipboardWriterStub()
        let configuration = ScreenshotFeatureConfiguration(
            history: .init(isEnabled: true, retentionDays: 7, maximumItemCount: 50)
        )
        let coordinator = makeCoordinator(
            capture: capture,
            clipboardWriter: clipboard,
            configuration: configuration
        )

        let result = try await coordinator.route(.captureAllDisplays)
        XCTAssertEqual(result, .completed)
        XCTAssertEqual(
            capture.lastRequest?.target,
            .allDisplays(displayIDs: [1, 2])
        )
        XCTAssertEqual(capture.lastRequest?.mode, .allDisplays)
        XCTAssertEqual(capture.lastRequest?.history, configuration.history)
        XCTAssertEqual(clipboard.artifacts.count, 1)
    }

    func testToolbarExtensionActionsAreRoutedWithoutCapturingAStillImage() async throws {
        let router = CaptureExtensionRouterStub()
        let scrollingCapture = CaptureStub {}
        let scrollingCoordinator = makeCoordinator(
            capture: scrollingCapture,
            extensionRouter: router,
            selection: SelectionStub(completionAction: .scrollingCapture)
        )

        let scrollingResult = try await scrollingCoordinator.route(.captureDefaultMode)
        XCTAssertEqual(scrollingResult, .completed)
        XCTAssertEqual(router.requests.map(\.kind), [.scrollingCapture])
        XCTAssertEqual(scrollingCapture.captureCount, 0)

        let gifRouter = CaptureExtensionRouterStub()
        let gifCapture = CaptureStub {}
        let gifCoordinator = makeCoordinator(
            capture: gifCapture,
            extensionRouter: gifRouter,
            selection: SelectionStub(completionAction: .gifRecording)
        )
        let gifResult = try await gifCoordinator.route(.captureDefaultMode)
        XCTAssertEqual(gifResult, .completed)
        XCTAssertEqual(gifRouter.requests.map(\.kind), [.gifRecording])
        XCTAssertEqual(gifCapture.captureCount, 0)
    }

    func testNoHUDSpaceOffersReselectInsteadOfPermissionSetup() async throws {
        let router = CaptureExtensionRouterStub()
        router.error = ScreenshotCoordinatorError.noCaptureControlsSpace
        let feedback = TranslationFeedbackPresenterStub()
        let coordinator = makeCoordinator(
            capture: CaptureStub(),
            extensionRouter: router,
            selection: SelectionStub(completionAction: .scrollingCapture),
            captureFeedbackPresenter: feedback
        )
        let result = try await coordinator.route(.captureDefaultMode)
        XCTAssertEqual(result, .completed)
        XCTAssertEqual(feedback.messages, ["选区外没有控制栏空间，请缩小选区或连接另一块显示器后重新截图。"])
    }

    func testSelectionAnnotationsAreForwardedToCaptureRequest() async throws {
        let annotation = ScreenshotAnnotation(
            kind: .arrow,
            points: [.init(x: 5, y: 8), .init(x: 80, y: 60)],
            style: .init(color: .red, lineWidth: 3)
        )
        let capture = CaptureStub {}
        let selection = SelectionStub(annotations: [annotation])
        let coordinator = makeCoordinator(capture: capture, selection: selection)

        _ = try await coordinator.route(.captureDefaultMode)

        XCTAssertEqual(capture.lastRequest?.annotations, [annotation])
    }

    func testConfiguredDelayUsesVisibleCountdownThenCapturesImmediatelyWithConfiguredOutput() async throws {
        let capture = CaptureStub {}
        let countdown = CountdownPresenterStub()
        let configuration = ScreenshotFeatureConfiguration(
            defaultDelay: .fiveSeconds,
            output: .init(format: .jpeg, quality: 0.73),
            history: .init(
                isEnabled: true,
                retentionDays: 14,
                maximumItemCount: 120,
                trashRetentionHours: 12
            )
        )
        let coordinator = makeCoordinator(
            capture: capture,
            countdownPresenter: countdown,
            configuration: configuration
        )

        _ = try await coordinator.route(.captureDefaultMode)

        XCTAssertEqual(countdown.requestedDelays, [.fiveSeconds])
        XCTAssertEqual(capture.lastRequest?.delay, ScreenshotCaptureDelay.none)
        XCTAssertEqual(capture.lastRequest?.output, configuration.output)
        XCTAssertEqual(capture.lastRequest?.history, configuration.history)
    }

    func testNoDelaySkipsCountdown() async throws {
        let capture = CaptureStub {}
        let countdown = CountdownPresenterStub()
        let coordinator = makeCoordinator(
            capture: capture,
            countdownPresenter: countdown,
            configuration: .init(defaultDelay: .none)
        )

        _ = try await coordinator.route(.captureDefaultMode)

        XCTAssertTrue(countdown.requestedDelays.isEmpty)
        XCTAssertEqual(capture.captureCount, 1)
    }

    func testDeactivationCancelsVisibleCountdownBeforeAnyCaptureStarts() async {
        let capture = CaptureStub {}
        let countdown = BlockingCountdownPresenterStub()
        let coordinator = makeCoordinator(
            capture: capture,
            countdownPresenter: countdown,
            configuration: .init(defaultDelay: .tenSeconds)
        )
        let routeTask = Task { try await coordinator.route(.captureDefaultMode) }
        while !countdown.didStart {
            await Task.yield()
        }

        await coordinator.deactivate()
        _ = try? await routeTask.value

        XCTAssertGreaterThanOrEqual(countdown.cancelCount, 1)
        XCTAssertEqual(capture.captureCount, 0)
        XCTAssertEqual(coordinator.featureState(), .disabled)
    }

    func testCopyCompletionWritesReturnedCaptureArtifactToClipboard() async throws {
        let artifact = makeArtifact(relativePath: "Captures/copied.png")
        let capture = CaptureStub(artifact: artifact) {}
        let clipboard = ClipboardWriterStub()
        let coordinator = makeCoordinator(capture: capture, clipboardWriter: clipboard)

        _ = try await coordinator.route(.captureDefaultMode)

        XCTAssertEqual(clipboard.artifacts, [artifact])
    }

    func testDefaultPostCaptureActionCopiesWithoutShowingThumbnail() async throws {
        let artifact = makeArtifact(relativePath: "Captures/default-without-thumbnail.png")
        let clipboard = ClipboardWriterStub()
        let thumbnail = FloatingThumbnailPresenterStub()
        let configuration = ScreenshotFeatureConfiguration()
        let coordinator = makeCoordinator(
            capture: CaptureStub(artifact: artifact),
            clipboardWriter: clipboard,
            floatingThumbnailPresenter: thumbnail,
            configuration: configuration
        )

        _ = try await coordinator.route(.captureDefaultMode)

        XCTAssertEqual(clipboard.artifacts, [artifact])
        XCTAssertTrue(thumbnail.artifacts.isEmpty)
    }

    func testConfiguredPostCaptureActionShowsThumbnailWithConfiguredTimeout() async throws {
        let artifact = makeArtifact(relativePath: "Captures/default-thumbnail.png")
        let clipboard = ClipboardWriterStub()
        let thumbnail = FloatingThumbnailPresenterStub()
        let configuration = ScreenshotFeatureConfiguration(showsFloatingThumbnail: true, thumbnailTimeout: .seconds(10))
        let coordinator = makeCoordinator(
            capture: CaptureStub(artifact: artifact),
            clipboardWriter: clipboard,
            floatingThumbnailPresenter: thumbnail,
            configuration: configuration
        )

        _ = try await coordinator.route(.captureDefaultMode)

        XCTAssertEqual(clipboard.artifacts, [artifact])
        XCTAssertEqual(thumbnail.artifacts, [artifact])
        XCTAssertEqual(thumbnail.timeouts, [.seconds(10)])
    }

    func testFloatingThumbnailActionsUseCoordinatorDependenciesAndCaptureService() async throws {
        let artifact = makeArtifact(relativePath: "Captures/thumbnail-actions.png")
        let recognition = ScreenshotRecognitionResult(
            artifactID: artifact.id,
            fullText: "缩略图识别结果",
            textBlocks: [],
            barcodes: []
        )
        let capture = CaptureStub(artifact: artifact, recognitionResult: recognition)
        let clipboard = ClipboardWriterStub()
        let pin = PinPresenterStub()
        let annotation = AnnotationPresenterStub()
        let recognitionPresenter = RecognitionPresenterStub()
        let thumbnail = FloatingThumbnailPresenterStub()
        let coordinator = makeCoordinator(
            capture: capture,
            clipboardWriter: clipboard,
            recognitionPresenter: recognitionPresenter,
            pinPresenter: pin,
            annotationPresenter: annotation,
            floatingThumbnailPresenter: thumbnail,
            configuration: .init(saveLocation: .desktop, namingTemplate: "thumbnail-actions", showsFloatingThumbnail: true)
        )

        _ = try await coordinator.route(.captureDefaultMode)
        let actions = try XCTUnwrap(thumbnail.actions.first)
        try actions.copy?(artifact)
        try actions.pin?(artifact)
        try actions.annotate?(artifact)
        actions.recognize?(artifact)
        await Task.yield()
        let explicitDestination = URL(fileURLWithPath: "/tmp/thumbnail-actions-export.png")
        let exported = try await actions.export?(artifact, explicitDestination)
        try await actions.save?(artifact)
        try await actions.delete?(artifact)

        XCTAssertEqual(clipboard.artifacts, [artifact, artifact])
        XCTAssertEqual(pin.artifacts, [artifact])
        XCTAssertEqual(annotation.artifacts, [artifact])
        XCTAssertEqual(recognitionPresenter.artifacts, [artifact])
        XCTAssertEqual(exported, explicitDestination)
        XCTAssertEqual(capture.exportedArtifacts, [artifact, artifact])
        XCTAssertEqual(capture.exportDestinations.first, explicitDestination)
        XCTAssertEqual(capture.exportDestinations.last?.lastPathComponent, "thumbnail-actions.png")
        XCTAssertEqual(capture.deletedArtifacts, [artifact])
    }

    func testExplicitSaveUsesChosenPathAndOriginalArtifact() async throws {
        var artifact = makeArtifact(relativePath: "Captures/original.png")
        artifact.thumbnailRelativePath = "Thumbnails/preview.png"
        let capture = CaptureStub(artifact: artifact)
        let destination = URL(fileURLWithPath: "/tmp/chosen-screenshot-folder/original.png")
        var offeredURLs: [URL] = []
        let coordinator = makeCoordinator(
            capture: capture,
            selection: SelectionStub(completionAction: .save),
            saveDestinationProvider: { suggestedURL, contentType in
                offeredURLs.append(suggestedURL)
                XCTAssertEqual(contentType, "public.png")
                return destination
            }
        )

        _ = try await coordinator.route(.captureDefaultMode)

        XCTAssertEqual(offeredURLs.count, 1)
        XCTAssertEqual(offeredURLs.first?.lastPathComponent, ScreenshotFeatureConfiguration().suggestedFileName(fileExtension: "png", at: artifact.createdAt))
        XCTAssertEqual(capture.exportDestinations, [destination])
        XCTAssertEqual(capture.exportedArtifacts, [artifact])
        XCTAssertEqual(capture.exportedArtifacts.first?.pixelSize, .init(width: 600, height: 400))
    }

    func testCancellingExplicitSaveDoesNotExportToDefaultDirectory() async throws {
        let artifact = makeArtifact(relativePath: "Captures/cancel-save.png")
        let capture = CaptureStub(artifact: artifact)
        var chooserCount = 0
        let coordinator = makeCoordinator(
            capture: capture,
            selection: SelectionStub(completionAction: .save),
            saveDestinationProvider: { _, _ in
                chooserCount += 1
                return nil
            }
        )

        let result = try await coordinator.route(.captureDefaultMode)

        XCTAssertEqual(result, .completed)
        XCTAssertEqual(chooserCount, 1)
        XCTAssertTrue(capture.exportedArtifacts.isEmpty)
        XCTAssertTrue(capture.exportDestinations.isEmpty)
    }

    func testHistorySaveAlsoUsesChosenPath() async throws {
        let artifact = makeArtifact(relativePath: "Captures/history-original.png")
        let capture = CaptureStub(artifact: artifact)
        let destination = URL(fileURLWithPath: "/tmp/chosen-history-folder/history-original.png")
        let coordinator = makeCoordinator(
            capture: capture,
            saveDestinationProvider: { _, _ in destination }
        )

        try await coordinator.recentScreenshotActions().save?(artifact)

        XCTAssertEqual(capture.exportedArtifacts, [artifact])
        XCTAssertEqual(capture.exportDestinations, [destination])
    }

    func testSaveOnlyPostCaptureActionDoesNotCopyOrShowThumbnail() async throws {
        let artifact = makeArtifact(relativePath: "Captures/save-only.png")
        let capture = CaptureStub(artifact: artifact)
        let clipboard = ClipboardWriterStub()
        let thumbnail = FloatingThumbnailPresenterStub()
        let coordinator = makeCoordinator(
            capture: capture,
            clipboardWriter: clipboard,
            floatingThumbnailPresenter: thumbnail,
            configuration: .init(afterCaptureAction: .saveOnly),
            saveDestinationProvider: { _, _ in
                XCTFail("设置中明确选择的自动保存不应弹出手动保存窗口")
                return nil
            }
        )

        _ = try await coordinator.route(.captureDefaultMode)

        XCTAssertTrue(clipboard.artifacts.isEmpty)
        XCTAssertTrue(thumbnail.artifacts.isEmpty)
        XCTAssertEqual(capture.exportedArtifacts, [artifact])
        XCTAssertEqual(capture.exportDestinations.last?.lastPathComponent, ScreenshotFeatureConfiguration().suggestedFileName(fileExtension: "png", at: artifact.createdAt))
    }

    func testCopyAndSaveOrDisabledFloatingThumbnailCopiesWithoutShowingThumbnail() async throws {
        for configuration in [
            ScreenshotFeatureConfiguration(afterCaptureAction: .copyAndSave),
            ScreenshotFeatureConfiguration(showsFloatingThumbnail: false)
        ] {
            let artifact = makeArtifact(relativePath: "Captures/copy-without-thumbnail.png")
            let clipboard = ClipboardWriterStub()
            let thumbnail = FloatingThumbnailPresenterStub()
            let capture = CaptureStub(artifact: artifact)
            let coordinator = makeCoordinator(
                capture: capture,
                clipboardWriter: clipboard,
                floatingThumbnailPresenter: thumbnail,
                configuration: configuration
            )

            _ = try await coordinator.route(.captureDefaultMode)

            XCTAssertEqual(clipboard.artifacts, [artifact])
            XCTAssertTrue(thumbnail.artifacts.isEmpty)
            XCTAssertEqual(
                capture.exportedArtifacts,
                configuration.afterCaptureAction == .copyAndSave ? [artifact] : []
            )
        }
    }

    func testPinPlacementPreservesCaptureRegionOnItsDisplay() throws {
        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        let id = try XCTUnwrap(
            (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
        )
        let display = ScreenshotDisplayDescriptor(
            id: id,
            frame: .init(x: 0, y: 0, width: screen.frame.width, height: screen.frame.height),
            pixelSize: .init(width: screen.frame.width * 2, height: screen.frame.height * 2),
            scaleFactor: 2
        )
        let target = ScreenshotCaptureTarget.region(
            displayID: id,
            rect: .init(x: 100, y: 120, width: 300, height: 200)
        )

        let frame = try XCTUnwrap(ScreenshotCoordinator.pinFrame(
            for: target,
            content: .init(displays: [display], windows: []),
            screens: [screen]
        ))

        XCTAssertEqual(frame.origin.x, screen.frame.minX + 100, accuracy: 0.01)
        XCTAssertEqual(frame.origin.y, screen.frame.maxY - 320, accuracy: 0.01)
        XCTAssertEqual(frame.size, CGSize(width: 300, height: 200))
    }

    func testPinPlacementExpandsFractionalRegionToCapturedPixelBounds() throws {
        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        let id = try XCTUnwrap(
            (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
        )
        let display = ScreenshotDisplayDescriptor(
            id: id,
            frame: .init(x: 0, y: 0, width: screen.frame.width, height: screen.frame.height),
            pixelSize: .init(width: screen.frame.width * 2, height: screen.frame.height * 2),
            scaleFactor: 2
        )
        let target = ScreenshotCaptureTarget.region(
            displayID: id,
            rect: .init(x: 100.25, y: 120.25, width: 300.25, height: 200.25)
        )

        let frame = try XCTUnwrap(ScreenshotCoordinator.pinFrame(
            for: target,
            content: .init(displays: [display], windows: []),
            screens: [screen]
        ))

        XCTAssertEqual(frame.origin.x, screen.frame.minX + 100, accuracy: 0.01)
        XCTAssertEqual(frame.origin.y, screen.frame.maxY - 320.5, accuracy: 0.01)
        XCTAssertEqual(frame.size.width, 300.5, accuracy: 0.01)
        XCTAssertEqual(frame.size.height, 200.5, accuracy: 0.01)
        XCTAssertEqual(frame.width * 2, 601, accuracy: 0.01)
        XCTAssertEqual(frame.height * 2, 401, accuracy: 0.01)
    }

    func testAnnotatePostCaptureActionOpensArtifactWithoutCopyingOrShowingThumbnail() async throws {
        let artifact = makeArtifact(relativePath: "Captures/annotate.png")
        let clipboard = ClipboardWriterStub()
        let annotation = AnnotationPresenterStub()
        let thumbnail = FloatingThumbnailPresenterStub()
        let coordinator = makeCoordinator(
            capture: CaptureStub(artifact: artifact),
            clipboardWriter: clipboard,
            annotationPresenter: annotation,
            floatingThumbnailPresenter: thumbnail,
            configuration: .init(afterCaptureAction: .annotate)
        )

        _ = try await coordinator.route(.captureDefaultMode)

        XCTAssertEqual(annotation.artifacts, [artifact])
        XCTAssertTrue(clipboard.artifacts.isEmpty)
        XCTAssertTrue(thumbnail.artifacts.isEmpty)
    }

    func testDeactivationDismissesEveryFloatingThumbnail() async {
        let thumbnail = FloatingThumbnailPresenterStub()
        let coordinator = makeCoordinator(
            capture: CaptureStub(),
            floatingThumbnailPresenter: thumbnail
        )

        await coordinator.deactivate()

        XCTAssertEqual(thumbnail.dismissAllCount, 1)
    }

    func testPinCompletionPresentsArtifactWithoutOverwritingClipboard() async throws {
        let artifact = makeArtifact(relativePath: "Captures/pin.png")
        let capture = CaptureStub(artifact: artifact) {}
        let clipboard = ClipboardWriterStub()
        let pinPresenter = PinPresenterStub()
        let selection = SelectionStub(completionAction: .pin)
        let coordinator = makeCoordinator(
            capture: capture,
            clipboardWriter: clipboard,
            pinPresenter: pinPresenter,
            selection: selection,
            configuration: .init(output: .init(format: .jpeg, quality: 0.45))
        )

        _ = try await coordinator.route(.captureDefaultMode)

        XCTAssertTrue(clipboard.artifacts.isEmpty)
        XCTAssertEqual(pinPresenter.artifacts, [artifact])
        XCTAssertEqual(capture.lastRequest?.output, .init(format: .png, quality: 1))
    }

    func testCaptureServiceWithoutArtifactRemainsCompatibleAndDoesNotWriteClipboard() async throws {
        let capture = CaptureStub {}
        let clipboard = ClipboardWriterStub()
        let coordinator = makeCoordinator(capture: capture, clipboardWriter: clipboard)

        _ = try await coordinator.route(.captureDefaultMode)

        XCTAssertEqual(capture.captureCount, 1)
        XCTAssertTrue(clipboard.artifacts.isEmpty)
    }

    func testConcurrentCaptureReturnsBusyInsteadOfStackingFlows() async throws {
        let gate = CaptureGate()
        let coordinator = makeCoordinator(capture: CaptureStub { try await gate.wait() })
        let first = Task { try await coordinator.route(.captureDefaultMode) }
        await gate.waitUntilStarted()

        do {
            _ = try await coordinator.route(.captureDefaultMode)
            XCTFail("第二条并发截图流程不应启动")
        } catch let error as ScreenshotCoordinatorError {
            XCTAssertEqual(error, .busy)
        } catch {
            XCTFail("收到非预期错误：\(error)")
        }
        let startCount = await gate.startCount
        XCTAssertEqual(startCount, 1)

        await gate.release()
        let firstResult = try await first.value
        XCTAssertEqual(firstResult, .completed)
    }

    func testColorPickerUsesScreenRecordingAuthorization() async throws {
        let authorization = AuthorizationStub(status: .notRequested, requestResult: .denied)
        let picker = ColorPickerStub(color: .init(red: 12, green: 34, blue: 56))
        let coordinator = makeCoordinator(
            authorization: authorization,
            capture: CaptureStub(),
            colorPicker: picker
        )

        let result = try await coordinator.route(.pickColor)

        XCTAssertEqual(result, .requiresSetup(message: "请允许一念录制屏幕"))
        XCTAssertEqual(authorization.requestCount, 1)
        XCTAssertEqual(picker.pickCount, 0)
    }

    func testColorPickerCopiesSelectedColorAndLeavesLauncherHiddenAfterSuccess() async throws {
        let color = ScreenshotColor(red: 255, green: 128, blue: 0)
        let picker = ColorPickerStub(color: color)
        let clipboard = ColorClipboardWriterStub()
        let events = EventRecorder()
        let launcher = LauncherStub(isVisible: true, events: events)
        let coordinator = makeCoordinator(
            capture: CaptureStub(),
            colorClipboardWriter: clipboard,
            colorPicker: picker
        )
        coordinator.attachLauncher(launcher)

        let result = try await coordinator.route(.pickColor)

        XCTAssertEqual(result, .completed)
        XCTAssertEqual(picker.pickCount, 1)
        XCTAssertEqual(clipboard.colors, [color])
        XCTAssertEqual(events.values(), ["hide"])
        XCTAssertFalse(launcher.isLauncherVisible)
    }

    func testColorPickerCancellationDoesNotWriteClipboardOrReopenLauncher() async throws {
        let picker = ColorPickerStub(color: nil)
        let clipboard = ColorClipboardWriterStub()
        let events = EventRecorder()
        let launcher = LauncherStub(isVisible: true, events: events)
        let coordinator = makeCoordinator(
            capture: CaptureStub(),
            colorClipboardWriter: clipboard,
            colorPicker: picker
        )
        coordinator.attachLauncher(launcher)

        let result = try await coordinator.route(.pickColor)

        XCTAssertEqual(result, .completed)
        XCTAssertTrue(clipboard.colors.isEmpty)
        XCTAssertEqual(events.values(), ["hide"])
        XCTAssertFalse(launcher.isLauncherVisible)
    }

    func testDeactivationCancelsActiveColorPicker() async {
        let picker = BlockingColorPickerStub()
        let coordinator = makeCoordinator(capture: CaptureStub(), colorPicker: picker)
        let routeTask = Task { try await coordinator.route(.pickColor) }
        while !picker.didStart {
            await Task.yield()
        }

        await coordinator.deactivate()
        _ = try? await routeTask.value

        XCTAssertGreaterThanOrEqual(picker.cancelCount, 1)
        XCTAssertEqual(coordinator.featureState(), .disabled)
    }

    func testActiveColorPickerMakesOtherScreenshotActionsBusy() async {
        let picker = BlockingColorPickerStub()
        let coordinator = makeCoordinator(capture: CaptureStub(), colorPicker: picker)
        let routeTask = Task { try await coordinator.route(.pickColor) }
        while !picker.didStart {
            await Task.yield()
        }

        do {
            _ = try await coordinator.route(.captureDefaultMode)
            XCTFail("取色期间不应启动第二条截图流程")
        } catch let error as ScreenshotCoordinatorError {
            XCTAssertEqual(error, .busy)
        } catch {
            XCTFail("收到非预期错误：\(error)")
        }

        picker.cancel()
        _ = try? await routeTask.value
    }

    func testCancelledSelectionDoesNotCaptureOrReopenLauncher() async throws {
        let events = EventRecorder()
        let launcher = LauncherStub(isVisible: true, events: events)
        let capture = CaptureStub {}
        let coordinator = makeCoordinator(
            capture: capture,
            selection: SelectionStub(target: nil)
        )
        coordinator.attachLauncher(launcher)

        let result = try await coordinator.route(.captureDefaultMode)

        XCTAssertEqual(result, .completed)
        XCTAssertEqual(capture.captureCount, 0)
        XCTAssertEqual(events.values(), ["hide"])
        XCTAssertFalse(launcher.isLauncherVisible)
    }

    func testConcurrentCaptureIsBusyDuringSelectionAndDeactivationCancelsPresenter() async {
        let selection = BlockingSelectionStub()
        let capture = CaptureStub {}
        let coordinator = makeCoordinator(capture: capture, selection: selection)
        let routeTask = Task { try await coordinator.route(.captureDefaultMode) }
        while !selection.didStart {
            await Task.yield()
        }

        do {
            _ = try await coordinator.route(.captureDefaultMode)
            XCTFail("选择期间不应启动第二条截图流程")
        } catch let error as ScreenshotCoordinatorError {
            XCTAssertEqual(error, .busy)
        } catch {
            XCTFail("收到非预期错误：\(error)")
        }

        await coordinator.deactivate()
        _ = try? await routeTask.value

        XCTAssertGreaterThanOrEqual(selection.cancelCount, 1)
        XCTAssertEqual(capture.captureCount, 0)
        XCTAssertEqual(coordinator.featureState(), .disabled)
    }

    func testDeactivationCancelsFlowClosesServiceAndUnregistersShortcuts() async {
        let gate = CaptureGate()
        let service = LifecycleCounter()
        let shortcuts = ShortcutControllerStub()
        let coordinator = makeCoordinator(
            capture: CaptureStub { try await gate.wait() },
            invalidateService: { await service.increment() },
            registerShortcuts: { shortcuts.registerAll() },
            unregisterShortcuts: { shortcuts.unregisterAll() }
        )
        let task = Task { try await coordinator.route(.captureDefaultMode) }
        await gate.waitUntilStarted()

        await coordinator.deactivate()

        _ = try? await task.value
        let serviceCount = await service.count
        XCTAssertEqual(serviceCount, 1)
        XCTAssertEqual(shortcuts.unregisterCount, 1)
        XCTAssertEqual(coordinator.featureState(), .disabled)

        await coordinator.activate()
        XCTAssertEqual(shortcuts.registerCount, 1)
        XCTAssertEqual(coordinator.featureState(), .available)
        await gate.release()
        let recoveredResult = try? await coordinator.route(.captureDefaultMode)
        XCTAssertEqual(recoveredResult, .completed)
    }

    func testRecognizeTextCapturesOCRRegionAndCopiesRecognizedText() async throws {
        let artifact = makeArtifact(relativePath: "Captures/ocr-region.png")
        let recognition = ScreenshotRecognitionResult(
            artifactID: artifact.id,
            fullText: "你好 Touch",
            textBlocks: [.init(
                text: "你好 Touch",
                confidence: 0.96,
                normalizedBounds: .init(x: 0.1, y: 0.2, width: 0.8, height: 0.2)
            )],
            barcodes: []
        )
        let capture = CaptureStub(artifact: artifact, recognitionResult: recognition)
        let textWriter = RecognizedTextClipboardWriterStub()
        let recognitionPresenter = RecognitionPresenterStub()
        let selection = SelectionStub(completionAction: .recognizeText)
        let configuration = ScreenshotFeatureConfiguration(
            ocr: .init(
                recognitionLanguages: ["zh-Hans", "en-US"],
                copiesRecognizedText: true,
                minimumTextConfidence: 0.45
            )
        )
        let coordinator = makeCoordinator(
            capture: capture,
            recognizedTextClipboardWriter: textWriter,
            recognitionPresenter: recognitionPresenter,
            selection: selection,
            configuration: configuration
        )

        let result = try await coordinator.route(.captureDefaultMode)

        XCTAssertEqual(result, .completed)
        XCTAssertEqual(capture.lastRequest?.mode, .ocrRegion)
        XCTAssertEqual(capture.lastRecognitionRequest?.artifact.id, artifact.id)
        XCTAssertEqual(capture.lastRecognitionRequest?.configuration, configuration.ocr)
        XCTAssertEqual(textWriter.texts, ["你好 Touch"])
        XCTAssertEqual(recognitionPresenter.artifacts, [artifact])
        XCTAssertEqual(recognitionPresenter.presentations, [.result(recognition)])
    }

    func testTranslateCapturesAndRecognizesOnceThenRoutesTextWithoutPresentingOCRResult() async throws {
        let artifact = makeArtifact(relativePath: "Captures/translate-region.png")
        let recognition = ScreenshotRecognitionResult(
            artifactID: artifact.id,
            fullText: "  Hello Touch  ",
            textBlocks: [],
            barcodes: []
        )
        let capture = CaptureStub(artifact: artifact, recognitionResult: recognition)
        let recognitionPresenter = RecognitionPresenterStub()
        let translationHandler = TranslationRequestHandlerStub()
        let coordinator = makeCoordinator(
            capture: capture,
            recognitionPresenter: recognitionPresenter,
            selection: SelectionStub(completionAction: .translate),
            translationRequestHandler: { request in translationHandler.handle(request) }
        )

        let result = try await coordinator.route(.captureDefaultMode)

        XCTAssertEqual(result, .completed)
        XCTAssertEqual(capture.captureCount, 1)
        XCTAssertEqual(capture.lastRequest?.mode, .ocrRegion)
        XCTAssertEqual(capture.lastRequest?.history, .init(isEnabled: false, keepsFilesWhenDisabled: false))
        XCTAssertEqual(capture.recognitionCount, 1)
        XCTAssertEqual(translationHandler.requests, [
            .init(text: "Hello Touch", source: .screenCapture, recognizedLanguageCode: nil)
        ])
        XCTAssertTrue(recognitionPresenter.artifacts.isEmpty)
        XCTAssertTrue(recognitionPresenter.presentations.isEmpty)
        XCTAssertEqual(capture.deletedArtifacts, [artifact])
    }

    func testTranslateDoesNotRouteWhitespaceOnlyRecognitionOrPresentOCRResult() async throws {
        let artifact = makeArtifact(relativePath: "Captures/translate-empty.png")
        let recognition = ScreenshotRecognitionResult(
            artifactID: artifact.id,
            fullText: " \n\t ",
            textBlocks: [],
            barcodes: []
        )
        let capture = CaptureStub(artifact: artifact, recognitionResult: recognition)
        let recognitionPresenter = RecognitionPresenterStub()
        let translationHandler = TranslationRequestHandlerStub()
        let feedback = TranslationFeedbackPresenterStub()
        let coordinator = makeCoordinator(
            capture: capture,
            recognitionPresenter: recognitionPresenter,
            selection: SelectionStub(completionAction: .translate),
            translationRequestHandler: { request in translationHandler.handle(request) },
            translationFeedbackPresenter: feedback
        )

        let result = try await coordinator.route(.captureDefaultMode)

        XCTAssertEqual(result, .completed)
        XCTAssertEqual(capture.recognitionCount, 1)
        XCTAssertTrue(translationHandler.requests.isEmpty)
        XCTAssertTrue(recognitionPresenter.artifacts.isEmpty)
        XCTAssertEqual(capture.deletedArtifacts, [artifact])
        XCTAssertEqual(feedback.messages, ["未识别到可翻译的文字，请重新选择区域。"])
    }

    func testTranslateRecognitionFailureDoesNotPresentOCRResult() async throws {
        let artifact = makeArtifact(relativePath: "Captures/translate-failed.png")
        let capture = CaptureStub(
            artifact: artifact,
            recognitionError: .recognitionFailed(message: "Vision 暂时不可用")
        )
        let recognitionPresenter = RecognitionPresenterStub()
        let translationHandler = TranslationRequestHandlerStub()
        let feedback = TranslationFeedbackPresenterStub()
        let coordinator = makeCoordinator(
            capture: capture,
            recognitionPresenter: recognitionPresenter,
            selection: SelectionStub(completionAction: .translate),
            translationRequestHandler: { request in translationHandler.handle(request) },
            translationFeedbackPresenter: feedback
        )

        let result = try await coordinator.route(.captureDefaultMode)

        XCTAssertEqual(result, .completed)
        XCTAssertTrue(translationHandler.requests.isEmpty)
        XCTAssertTrue(recognitionPresenter.artifacts.isEmpty)
        XCTAssertEqual(capture.deletedArtifacts, [artifact])
        XCTAssertEqual(feedback.messages, ["Vision 暂时不可用，请重新选择区域。"])
    }

    func testTranslateCancellationWhileWaitingForOCRDeletesArtifactAndShowsRecoveryFeedback() async throws {
        let artifact = makeArtifact(relativePath: "Captures/translate-cancelled.png")
        let gate = RecognitionGate()
        let capture = CaptureStub(
            artifact: artifact,
            recognitionHandler: { try await gate.wait() }
        )
        let feedback = TranslationFeedbackPresenterStub()
        let coordinator = makeCoordinator(
            capture: capture,
            selection: SelectionStub(completionAction: .translate),
            translationFeedbackPresenter: feedback
        )

        let task = Task { try await coordinator.route(.captureDefaultMode) }
        await gate.waitUntilStarted()
        task.cancel()
        let result = try await task.value

        XCTAssertEqual(result, .completed)
        XCTAssertEqual(capture.deletedArtifacts, [artifact])
        XCTAssertEqual(feedback.messages, ["识别已取消，请重新选择区域。"])
    }

    func testCancelledTranslateSelectionDoesNotRouteTextOrPresentOCRResult() async throws {
        let capture = CaptureStub()
        let recognitionPresenter = RecognitionPresenterStub()
        let translationHandler = TranslationRequestHandlerStub()
        let coordinator = makeCoordinator(
            capture: capture,
            recognitionPresenter: recognitionPresenter,
            selection: SelectionStub(target: nil, completionAction: .translate),
            translationRequestHandler: { request in translationHandler.handle(request) }
        )

        let result = try await coordinator.route(.captureDefaultMode)

        XCTAssertEqual(result, .completed)
        XCTAssertEqual(capture.captureCount, 0)
        XCTAssertTrue(translationHandler.requests.isEmpty)
        XCTAssertTrue(recognitionPresenter.artifacts.isEmpty)
    }

    func testRecognitionFailureKeepsArtifactAndPresentsRetryableFailure() async throws {
        let artifact = makeArtifact(relativePath: "Captures/ocr-failed.png")
        let capture = CaptureStub(
            artifact: artifact,
            recognitionError: .recognitionFailed(message: "Vision 暂时不可用")
        )
        let recognitionPresenter = RecognitionPresenterStub()
        let coordinator = makeCoordinator(
            capture: capture,
            recognitionPresenter: recognitionPresenter,
            selection: SelectionStub(completionAction: .recognizeText)
        )

        let result = try await coordinator.route(.captureDefaultMode)

        XCTAssertEqual(result, .completed)
        XCTAssertEqual(capture.captureCount, 1)
        XCTAssertEqual(recognitionPresenter.artifacts, [artifact])
        guard case let .failure(message)? = recognitionPresenter.presentations.first else {
            return XCTFail("识别失败后应显示可重试结果面板")
        }
        XCTAssertTrue(message.contains("Vision 暂时不可用"))
        do {
            _ = try await recognitionPresenter.retry()
            XCTFail("失败后的重试应继续抛出识别错误")
        } catch {
            XCTAssertEqual(error as? ScreenshotFeatureError, .recognitionFailed(message: "Vision 暂时不可用"))
        }
    }

    func testRecognitionPanelRetryUsesOriginalArtifactAndCopiesNewResult() async throws {
        let artifact = makeArtifact(relativePath: "Captures/ocr-retry.png")
        let recognition = ScreenshotRecognitionResult(
            artifactID: artifact.id,
            fullText: "重试结果",
            textBlocks: [],
            barcodes: []
        )
        let capture = CaptureStub(artifact: artifact, recognitionResult: recognition)
        let textWriter = RecognizedTextClipboardWriterStub()
        let recognitionPresenter = RecognitionPresenterStub()
        let coordinator = makeCoordinator(
            capture: capture,
            recognizedTextClipboardWriter: textWriter,
            recognitionPresenter: recognitionPresenter,
            selection: SelectionStub(completionAction: .recognizeText)
        )

        _ = try await coordinator.route(.captureDefaultMode)
        let retried = try await recognitionPresenter.retry()

        XCTAssertEqual(retried, recognition)
        XCTAssertEqual(capture.recognitionCount, 2)
        XCTAssertEqual(capture.lastRecognitionRequest?.artifact, artifact)
        XCTAssertEqual(textWriter.texts, ["重试结果", "重试结果"])
    }

    func testWorkspaceTextCaptureReturnsPreviewAndDeletesTemporaryArtifactBeforeReturning() async throws {
        let artifact = makeArtifact(relativePath: "Captures/workspace-ocr.png")
        let recognition = ScreenshotRecognitionResult(
            artifactID: artifact.id,
            fullText: "  工作台识别结果\n",
            textBlocks: [],
            barcodes: []
        )
        let capture = CaptureStub(artifact: artifact, recognitionResult: recognition)
        let regularSelection = SelectionStub(target: .display(displayID: 1))
        let workspaceTarget = ScreenshotCaptureTarget.region(
            displayID: 9,
            rect: .init(x: 12, y: 24, width: 320, height: 180)
        )
        let workspaceSelection = SelectionStub(target: workspaceTarget)
        let preview = Data([0x89, 0x50, 0x4E, 0x47])
        let configuration = ScreenshotFeatureConfiguration(
            ocr: .init(
                recognitionLanguages: ["zh-Hans", "en-US"],
                copiesRecognizedText: false,
                minimumTextConfidence: 0.48
            )
        )
        let coordinator = makeCoordinator(
            capture: capture,
            selection: regularSelection,
            workspaceSelection: workspaceSelection,
            workspacePreviewLoader: { candidate in
                XCTAssertEqual(candidate, artifact)
                return preview
            },
            configuration: configuration
        )

        let result = try await coordinator.captureTextForWorkspace()

        XCTAssertEqual(result, .init(text: "工作台识别结果", previewImageData: preview))
        XCTAssertEqual(regularSelection.selectCount, 0)
        XCTAssertEqual(workspaceSelection.selectCount, 1)
        XCTAssertEqual(capture.lastRequest?.mode, .ocrRegion)
        XCTAssertEqual(capture.lastRequest?.target, workspaceTarget)
        XCTAssertEqual(capture.lastRequest?.history.isEnabled, false)
        XCTAssertEqual(capture.lastRequest?.history.keepsFilesWhenDisabled, false)
        XCTAssertEqual(capture.lastRecognitionRequest?.configuration, configuration.ocr)
        XCTAssertEqual(capture.deletedArtifacts, [artifact])
    }

    func testWorkspaceTextCaptureContinuesWhenPreviewCannotBeLoaded() async throws {
        let artifact = makeArtifact(relativePath: "Captures/workspace-preview-unavailable.png")
        let capture = CaptureStub(
            artifact: artifact,
            recognitionResult: .init(
                artifactID: artifact.id,
                fullText: "仍然返回文字",
                textBlocks: [],
                barcodes: []
            )
        )
        let coordinator = makeCoordinator(
            capture: capture,
            workspacePreviewLoader: { _ in nil }
        )

        let result = try await coordinator.captureTextForWorkspace()

        XCTAssertEqual(result.text, "仍然返回文字")
        XCTAssertNil(result.previewImageData)
        XCTAssertEqual(capture.deletedArtifacts, [artifact])
    }

    func testWorkspaceTextCaptureDeletesTemporaryArtifactWhenRecognitionFails() async {
        let artifact = makeArtifact(relativePath: "Captures/workspace-recognition-failed.png")
        let capture = CaptureStub(
            artifact: artifact,
            recognitionError: .recognitionFailed(message: "Vision 暂时不可用")
        )
        let coordinator = makeCoordinator(
            capture: capture,
            workspacePreviewLoader: { _ in Data([0x01]) }
        )

        do {
            _ = try await coordinator.captureTextForWorkspace()
            XCTFail("识别失败时不应返回工作台结果")
        } catch let error as ScreenTextCaptureError {
            guard case let .unavailable(message) = error else {
                return XCTFail("识别失败应映射为工作台不可用错误，实际为 \(error)")
            }
            XCTAssertTrue(message.contains("Vision 暂时不可用"), message)
        } catch {
            XCTFail("识别失败应映射为 ScreenTextCaptureError，实际为 \(error)")
        }

        XCTAssertEqual(capture.deletedArtifacts, [artifact])
    }

    private func makeCoordinator(
        authorization: AuthorizationStub = AuthorizationStub(status: .authorized),
        capture: CaptureStub,
        clipboardWriter: any ScreenshotClipboardWriting = ClipboardWriterStub(),
        colorClipboardWriter: any ScreenshotColorClipboardWriting = ColorClipboardWriterStub(),
        recognizedTextClipboardWriter: any ScreenshotRecognizedTextClipboardWriting = RecognizedTextClipboardWriterStub(),
        recognitionPresenter: any ScreenshotRecognitionPresenting = RecognitionPresenterStub(),
        pinPresenter: any ScreenshotPinPresenting = PinPresenterStub(),
        annotationPresenter: any ScreenshotArtifactAnnotationPresenting = AnnotationPresenterStub(),
        floatingThumbnailPresenter: any ScreenshotFloatingThumbnailPresenting = FloatingThumbnailPresenterStub(),
        countdownPresenter: any ScreenshotCaptureCountdownPresenting = CountdownPresenterStub(),
        preparation: PreparationPresenterStub = PreparationPresenterStub(),
        extensionRouter: any ScreenshotCaptureExtensionRouting = PendingScreenshotCaptureExtensionRouter(),
        selection: any ScreenshotSelectionPresenting = SelectionStub(),
        workspaceSelection: any ScreenshotSelectionPresenting = SelectionStub(),
        workspacePreviewLoader: @escaping ScreenshotCoordinator.WorkspacePreviewLoader = { _ in nil },
        colorPicker: any ScreenshotColorPickerPresenting = ColorPickerStub(color: nil),
        configuration: ScreenshotFeatureConfiguration = .init(),
        saveDestinationProvider: @escaping ScreenshotCoordinator.SaveDestinationProvider = { suggestedURL, _ in suggestedURL },
        translationRequestHandler: @escaping ScreenshotCoordinator.TranslationRequestHandler = { _ in },
        translationFeedbackPresenter: any ScreenshotTranslationFeedbackPresenting = TranslationFeedbackPresenterStub(),
        captureFeedbackPresenter: any ScreenshotTranslationFeedbackPresenting = TranslationFeedbackPresenterStub(),
        onSelectionFactory: @escaping @MainActor (UInt32?) -> Void = { _ in },
        invalidateService: @escaping @Sendable () async -> Void = {},
        registerShortcuts: @escaping @MainActor @Sendable () -> Void = {},
        unregisterShortcuts: @escaping @MainActor @Sendable () -> Void = {}
    ) -> ScreenshotCoordinator {
        ScreenshotCoordinator(
            authorization: authorization,
            captureService: capture,
            clipboardWriter: clipboardWriter,
            colorClipboardWriter: colorClipboardWriter,
            recognizedTextClipboardWriter: recognizedTextClipboardWriter,
            recognitionPresenter: recognitionPresenter,
            pinPresenter: pinPresenter,
            annotationPresenter: annotationPresenter,
            floatingThumbnailPresenter: floatingThumbnailPresenter,
            countdownPresenter: countdownPresenter,
            extensionRouter: extensionRouter,
            selectionFactory: { preferredDisplayID in
                onSelectionFactory(preferredDisplayID)
                return selection
            },
            workspaceSelectionFactory: { _ in workspaceSelection },
            preparationFactory: { preparation },
            workspacePreviewLoader: workspacePreviewLoader,
            colorPickerFactory: { colorPicker },
            configurationProvider: { configuration },
            saveDestinationProvider: saveDestinationProvider,
            translationRequestHandler: translationRequestHandler,
            translationFeedbackPresenter: translationFeedbackPresenter,
            captureFeedbackPresenter: captureFeedbackPresenter,
            invalidateService: invalidateService,
            registerShortcuts: registerShortcuts,
            unregisterShortcuts: unregisterShortcuts
        )
    }


    private func makeArtifact(relativePath: String) -> ScreenshotArtifact {
        ScreenshotArtifact(
            id: UUID(),
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            captureMode: .region,
            relativePath: relativePath,
            thumbnailRelativePath: nil,
            pointSize: .init(width: 300, height: 200),
            pixelSize: .init(width: 600, height: 400),
            uniformTypeIdentifier: "public.png",
            sha256: "test-sha",
            displays: []
        )
    }


    /// 滚动截图 / GIF 的控制面板不能压在选区上：面板压住的那块区域里，
    /// 滚轮会被面板吃掉，目标应用收不到滚动，表现为「滚不动」。
    func testCaptureExtensionControlsStayOutsideSelectionRegion() throws {
        let visible = CGRect(x: 0, y: 0, width: 1512, height: 900)
        let size = CGSize(width: 184, height: 326)

        // 常规选区：优先放在右侧。
        let region = CGRect(x: 200, y: 200, width: 600, height: 500)
        let rightOrigin = try XCTUnwrap(CaptureExtensionControlsPlacement.origin(for: region, size: size, visible: visible))
        XCTAssertFalse(CGRect(origin: rightOrigin, size: size).intersects(region))

        // 选区贴右侧：必须换到左侧或上下，不能压住选区。
        let rightRegion = CGRect(x: 1000, y: 150, width: 500, height: 600)
        let shifted = try XCTUnwrap(CaptureExtensionControlsPlacement.origin(for: rightRegion, size: size, visible: visible))
        XCTAssertFalse(CGRect(origin: shifted, size: size).intersects(rightRegion))

        // 无空间不能退回覆盖选区的角落。
        XCTAssertNil(CaptureExtensionControlsPlacement.origin(for: visible, size: size, visible: visible))
    }

    /// 隐藏态必须触发激活：只判 isActive 会漏掉「已隐藏但仍被判为活跃」的组合，
    /// 遮罩排在前面却不绘制，直到用户点 Dock 图标才出现。
    @MainActor
    func testCapturePresentationNeedsActivationWhenHidden() {
        XCTAssertTrue(CapturePresentationPolicy.needsActivation(
            isApplicationActive: true,
            isApplicationHidden: true
        ))
        XCTAssertTrue(CapturePresentationPolicy.needsActivation(
            isApplicationActive: false,
            isApplicationHidden: false
        ))
        XCTAssertFalse(CapturePresentationPolicy.needsActivation(
            isApplicationActive: true,
            isApplicationHidden: false
        ))
    }

    /// 滚动截图与普通截图共用保存位置语义：解析结果必须指向系统目录，且同名文件不覆盖。
    func testSaveDestinationResolvesSystemDirectories() throws {
        let downloads = try ScreenshotSaveDestination.resolve(.downloads)
        XCTAssertEqual(
            downloads.directory.standardizedFileURL,
            try FileManager.default.url(for: .downloadsDirectory, in: .userDomainMask, appropriateFor: nil, create: true).standardizedFileURL
        )
        // 旧配置的插件目录语义回退到下载目录。
        XCTAssertEqual(
            try ScreenshotSaveDestination.resolve(.pluginDirectory).directory.standardizedFileURL,
            downloads.directory.standardizedFileURL
        )
        XCTAssertEqual(
            try ScreenshotSaveDestination.resolve(.desktop).directory.standardizedFileURL,
            try FileManager.default.url(for: .desktopDirectory, in: .userDomainMask, appropriateFor: nil, create: true).standardizedFileURL
        )
    }

    func testSaveDestinationAvoidsOverwritingExistingFile() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("touch-save-destination-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        // 目录为空时用原名。
        XCTAssertEqual(
            ScreenshotSaveDestination.nextAvailableURL(in: directory, fileName: "滚动截图.png").lastPathComponent,
            "滚动截图.png"
        )

        try Data("x".utf8).write(to: directory.appendingPathComponent("滚动截图.png"))
        XCTAssertEqual(
            ScreenshotSaveDestination.nextAvailableURL(in: directory, fileName: "滚动截图.png").lastPathComponent,
            "滚动截图 (1).png"
        )

        try Data("x".utf8).write(to: directory.appendingPathComponent("滚动截图 (1).png"))
        XCTAssertEqual(
            ScreenshotSaveDestination.nextAvailableURL(in: directory, fileName: "滚动截图.png").lastPathComponent,
            "滚动截图 (2).png"
        )
    }

    func testInterruptedHiddenSelectionOverlayAutomaticallyRecoversOnNextCapture() async throws {
        let interruptedSelection = BlockingSelectionStub()
        let recoveredSelection = SelectionStub()
        var callIndex = 0
        let capture = CaptureStub {}
        let coordinator = ScreenshotCoordinator(
            authorization: AuthorizationStub(status: .authorized),
            captureService: capture,
            clipboardWriter: ClipboardWriterStub(),
            selectionFactory: { _ in
                defer { callIndex += 1 }
                return callIndex == 0 ? interruptedSelection : recoveredSelection
            }
        )

        let firstTask = Task { try await coordinator.route(.captureDefaultMode) }
        while !interruptedSelection.didStart {
            await Task.yield()
        }
        // 模拟系统将遮罩窗口隐藏导致选区被中断但 continuation 未被调用的异常残留。
        interruptedSelection.hasVisiblePanels = false

        let secondResult = try await coordinator.route(.captureDefaultMode)
        let firstResult = try await firstTask.value

        XCTAssertEqual(secondResult, .completed)
        XCTAssertEqual(firstResult, .completed)
        XCTAssertGreaterThanOrEqual(interruptedSelection.cancelCount, 1)
        XCTAssertEqual(recoveredSelection.selectCount, 1)
        XCTAssertEqual(capture.captureCount, 1)
    }

    func testGlobalShortcutPreparationCancelsUncommittedSelectionAndAllowsImmediateRecapture() async throws {
        let firstSelection = BlockingSelectionStub()
        let secondSelection = SelectionStub()
        var callIndex = 0
        let capture = CaptureStub {}
        let coordinator = ScreenshotCoordinator(
            authorization: AuthorizationStub(status: .authorized),
            captureService: capture,
            clipboardWriter: ClipboardWriterStub(),
            selectionFactory: { _ in
                defer { callIndex += 1 }
                return callIndex == 0 ? firstSelection : secondSelection
            }
        )

        let firstTask = Task { try await coordinator.route(.captureDefaultMode) }
        while !firstSelection.didStart {
            await Task.yield()
        }

        coordinator.prepareForGlobalShortcut()
        let secondResult = try await coordinator.route(.captureDefaultMode)
        let firstResult = try await firstTask.value

        XCTAssertEqual(secondResult, .completed)
        XCTAssertEqual(firstResult, .completed)
        XCTAssertGreaterThanOrEqual(firstSelection.cancelCount, 1)
        XCTAssertEqual(secondSelection.selectCount, 1)
        XCTAssertEqual(capture.captureCount, 1)
    }

    func testCancelledSelectionReleasesCaptureLockBeforeSlowTemporaryCleanupCompletes() async throws {
        let frozen = makeArtifact(relativePath: "Frozen/slow-cleanup.tiff")
        let content = ScreenshotSelectionContent(displays: frozen.displays, windows: [], frozenArtifacts: [frozen])
        let deleteGate = CaptureGate()
        let capture = SlowDeleteCaptureStub(content: content, deleteGate: deleteGate)
        let cancelledSelection = SelectionStub(target: nil)
        let freshSelection = SelectionStub()
        var callIndex = 0
        let coordinator = ScreenshotCoordinator(
            authorization: AuthorizationStub(status: .authorized),
            captureService: capture,
            clipboardWriter: ClipboardWriterStub(),
            selectionFactory: { _ in
                defer { callIndex += 1 }
                return callIndex == 0 ? cancelledSelection : freshSelection
            }
        )

        let firstTask = Task { try await coordinator.route(.captureDefaultMode) }
        await deleteGate.waitUntilStarted()

        // 即使上一轮取消后的临时冻结帧删除仍在进行，再次触发截图也必须立即进入新一轮。
        let secondTask = Task { try await coordinator.route(.captureDefaultMode) }
        await deleteGate.release()

        let firstResult = try await firstTask.value
        let secondResult = try await secondTask.value
        XCTAssertEqual(firstResult, .completed)
        XCTAssertEqual(secondResult, .completed)
        XCTAssertEqual(freshSelection.selectCount, 1)
        XCTAssertEqual(capture.captureCount, 1)
    }

    func testSelectionOverlayPanelsDisableHidesOnDeactivateAndRightClickCancelsUncommittedSelection() async throws {
        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        let displayID = try XCTUnwrap(
            (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
        )
        let content = ScreenshotSelectionContent(
            displays: [
                .init(
                    id: displayID,
                    frame: .init(x: 0, y: 0, width: screen.frame.width, height: screen.frame.height),
                    pixelSize: .init(width: screen.frame.width * 2, height: screen.frame.height * 2),
                    scaleFactor: 2
                )
            ],
            windows: []
        )
        let controller = SelectionOverlayController(preferredDisplayID: displayID)
        let selectTask = Task { await controller.select(from: content) }
        while !controller.hasVisiblePanels {
            await Task.yield()
        }

        let overlayPanels = NSApp.windows.compactMap { $0 as? SelectionOverlayPanel }.filter(\.isVisible)
        XCTAssertFalse(overlayPanels.isEmpty)
        for panel in overlayPanels {
            XCTAssertFalse(panel.hidesOnDeactivate)
            XCTAssertFalse(panel.isMovableByWindowBackground)
        }

        controller.rightMouseDown(on: displayID, at: .init(x: 80, y: 80))
        let result = await selectTask.value
        XCTAssertNil(result)
        XCTAssertFalse(controller.hasVisiblePanels)
    }
}

@MainActor
private final class CountdownPresenterStub: ScreenshotCaptureCountdownPresenting {
    private(set) var requestedDelays: [ScreenshotCaptureDelay] = []
    private(set) var cancelCount = 0

    func wait(for delay: ScreenshotCaptureDelay) async throws {
        requestedDelays.append(delay)
    }

    func cancel() {
        cancelCount += 1
    }
}

@MainActor
private final class BlockingCountdownPresenterStub: ScreenshotCaptureCountdownPresenting {
    private var continuation: CheckedContinuation<Void, any Error>?
    private(set) var didStart = false
    private(set) var cancelCount = 0

    func wait(for delay: ScreenshotCaptureDelay) async throws {
        didStart = true
        try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
        }
    }

    func cancel() {
        cancelCount += 1
        let continuation = continuation
        self.continuation = nil
        continuation?.resume(throwing: CancellationError())
    }
}

@MainActor
private final class AuthorizationStub: ScreenRecordingAuthorizing {
    var status: ScreenshotPermissionState
    var requestResult: ScreenshotPermissionState
    private(set) var requestCount = 0
    private(set) var openSettingsCount = 0

    init(status: ScreenshotPermissionState, requestResult: ScreenshotPermissionState? = nil) {
        self.status = status
        self.requestResult = requestResult ?? status
    }

    func requestAccess() -> ScreenshotPermissionState {
        requestCount += 1
        status = requestResult
        return status
    }

    func openSystemSettings() {
        openSettingsCount += 1
    }
}

private final class CaptureStub: ScreenshotCapturing, @unchecked Sendable {
    private let lock = NSLock()
    private let handler: @Sendable () async throws -> Void
    private let artifact: ScreenshotArtifact?
    private let recognitionResult: ScreenshotRecognitionResult?
    private let recognitionError: ScreenshotFeatureError?
    private let recognitionHandler: (@Sendable () async throws -> ScreenshotRecognitionResult)?
    private let content: ScreenshotSelectionContent
    private var storedCaptureCount = 0
    private var storedLastRequest: ScreenshotCaptureRequest?
    private var storedLastRecognitionRequest: ScreenshotRecognitionRequest?
    private var storedRecognitionCount = 0
    private var storedExportedArtifacts: [ScreenshotArtifact] = []
    private var storedExportDestinations: [URL] = []
    private var storedDeletedArtifacts: [ScreenshotArtifact] = []

    init(
        content: ScreenshotSelectionContent? = nil,
        artifact: ScreenshotArtifact? = nil,
        recognitionResult: ScreenshotRecognitionResult? = nil,
        recognitionError: ScreenshotFeatureError? = nil,
        handler: @escaping @Sendable () async throws -> Void = {},
        recognitionHandler: (@Sendable () async throws -> ScreenshotRecognitionResult)? = nil
    ) {
        self.content = content ?? ScreenshotSelectionContent(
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
        self.artifact = artifact
        self.recognitionResult = recognitionResult
        self.recognitionError = recognitionError
        self.recognitionHandler = recognitionHandler
        self.handler = handler
    }

    var captureCount: Int { lock.withLock { storedCaptureCount } }
    var lastRequest: ScreenshotCaptureRequest? { lock.withLock { storedLastRequest } }
    var lastRecognitionRequest: ScreenshotRecognitionRequest? {
        lock.withLock { storedLastRecognitionRequest }
    }
    var recognitionCount: Int { lock.withLock { storedRecognitionCount } }
    var exportedArtifacts: [ScreenshotArtifact] { lock.withLock { storedExportedArtifacts } }
    var exportDestinations: [URL] { lock.withLock { storedExportDestinations } }
    var deletedArtifacts: [ScreenshotArtifact] { lock.withLock { storedDeletedArtifacts } }

    func availableSelectionContent() async throws -> ScreenshotSelectionContent {
        content
    }

    func capture(_ request: ScreenshotCaptureRequest) async throws {
        lock.withLock {
            storedCaptureCount += 1
            storedLastRequest = request
        }
        try await handler()
    }

    func captureArtifact(_ request: ScreenshotCaptureRequest) async throws -> ScreenshotArtifact? {
        try await capture(request)
        return artifact
    }

    func recognize(_ request: ScreenshotRecognitionRequest) async throws -> ScreenshotRecognitionResult {
        lock.withLock {
            storedLastRecognitionRequest = request
            storedRecognitionCount += 1
        }
        if let recognitionError { throw recognitionError }
        if let recognitionHandler { return try await recognitionHandler() }
        guard let recognitionResult else { throw ScreenshotFeatureError.targetUnavailable }
        return recognitionResult
    }

    func exportArtifact(_ artifact: ScreenshotArtifact, to destinationURL: URL) async throws -> URL {
        lock.withLock {
            storedExportedArtifacts.append(artifact)
            storedExportDestinations.append(destinationURL)
        }
        return destinationURL
    }

    func deleteArtifact(_ artifact: ScreenshotArtifact) async throws {
        lock.withLock { storedDeletedArtifacts.append(artifact) }
    }

    func capturePrimaryDisplay() async throws {
        try await capture(.init(mode: .fullScreen, target: .display(displayID: 1)))
    }
}

@MainActor
private final class CaptureExtensionRouterStub: ScreenshotCaptureExtensionRouting {
    private(set) var requests: [ScreenshotCaptureExtensionRequest] = []
    var error: (any Error)?

    func start(_ request: ScreenshotCaptureExtensionRequest) async throws -> FeatureActionResult {
        requests.append(request)
        if let error { throw error }
        return .completed
    }

    func cancel() {}
}

@MainActor
private final class ClipboardWriterStub: ScreenshotClipboardWriting {
    private(set) var artifacts: [ScreenshotArtifact] = []

    func write(_ artifact: ScreenshotArtifact) throws {
        artifacts.append(artifact)
    }
}

@MainActor
private final class ColorClipboardWriterStub: ScreenshotColorClipboardWriting {
    private(set) var colors: [ScreenshotColor] = []

    func write(_ color: ScreenshotColor) throws {
        colors.append(color)
    }
}

@MainActor
private final class RecognizedTextClipboardWriterStub: ScreenshotRecognizedTextClipboardWriting {
    private(set) var texts: [String] = []

    func writeRecognizedText(_ text: String) throws {
        texts.append(text)
    }
}

@MainActor
private final class RecognitionPresenterStub: ScreenshotRecognitionPresenting {
    private(set) var artifacts: [ScreenshotArtifact] = []
    private(set) var presentations: [ScreenshotRecognitionPresentation] = []
    private(set) var dismissCount = 0
    private var retryAction: RetryAction?

    func present(
        artifact: ScreenshotArtifact,
        presentation: ScreenshotRecognitionPresentation,
        retry: @escaping RetryAction
    ) {
        artifacts.append(artifact)
        presentations.append(presentation)
        retryAction = retry
    }

    func dismiss() {
        dismissCount += 1
    }

    func retry() async throws -> ScreenshotRecognitionResult {
        guard let retryAction else { throw ScreenshotFeatureError.targetUnavailable }
        return try await retryAction()
    }
}

@MainActor
private final class TranslationRequestHandlerStub {
    private(set) var requests: [TextTranslationRequest] = []

    func handle(_ request: TextTranslationRequest) {
        requests.append(request)
    }
}

@MainActor
private final class TranslationFeedbackPresenterStub: ScreenshotTranslationFeedbackPresenting {
    private(set) var messages: [String] = []

    func present(message: String, retry: @escaping @MainActor @Sendable () -> Void) {
        messages.append(message)
    }
}

@MainActor
private final class ColorPickerStub: ScreenshotColorPickerPresenting {
    var color: ScreenshotColor?
    private(set) var pickCount = 0
    private(set) var cancelCount = 0

    init(color: ScreenshotColor?) {
        self.color = color
    }

    func pick(from content: ScreenshotSelectionContent) async -> ScreenshotColor? {
        pickCount += 1
        return color
    }

    func cancel() {
        cancelCount += 1
    }
}

@MainActor
private final class BlockingColorPickerStub: ScreenshotColorPickerPresenting {
    private var continuation: CheckedContinuation<ScreenshotColor?, Never>?
    private(set) var didStart = false
    private(set) var cancelCount = 0

    func pick(from content: ScreenshotSelectionContent) async -> ScreenshotColor? {
        didStart = true
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
        }
    }

    func cancel() {
        cancelCount += 1
        let continuation = continuation
        self.continuation = nil
        continuation?.resume(returning: nil)
    }
}

@MainActor
private final class PinPresenterStub: ScreenshotPinPresenting {
    private(set) var artifacts: [ScreenshotArtifact] = []
    private(set) var preferredFrames: [CGRect?] = []

    func pin(_ artifact: ScreenshotArtifact, preferredFrame: CGRect?) throws {
        artifacts.append(artifact)
        preferredFrames.append(preferredFrame)
    }
}

@MainActor
private final class AnnotationPresenterStub: ScreenshotArtifactAnnotationPresenting {
    private(set) var artifacts: [ScreenshotArtifact] = []

    func presentForAnnotation(_ artifact: ScreenshotArtifact) throws {
        artifacts.append(artifact)
    }
}

@MainActor
private final class FloatingThumbnailPresenterStub: ScreenshotFloatingThumbnailPresenting {
    private(set) var artifacts: [ScreenshotArtifact] = []
    private(set) var timeouts: [ScreenshotThumbnailTimeout] = []
    private(set) var actions: [FloatingThumbnailActions] = []
    private(set) var dismissAllCount = 0

    func present(
        artifact: ScreenshotArtifact,
        timeout: ScreenshotThumbnailTimeout,
        actions: FloatingThumbnailActions
    ) {
        artifacts.append(artifact)
        timeouts.append(timeout)
        self.actions.append(actions)
    }

    func dismissAll() {
        dismissAllCount += 1
    }
}

@MainActor
private final class SelectionStub: ScreenshotSelectionPresenting {
    var result: ScreenshotSelectionResult?
    private(set) var cancelCount = 0
    private(set) var selectCount = 0
    private let onSelect: @MainActor () -> Void

    init(target: ScreenshotCaptureTarget? = .region(
        displayID: 1,
        rect: .init(x: 10, y: 20, width: 300, height: 200)
    ), windowShadow: ScreenshotWindowShadow = .included,
         completionAction: ScreenshotSelectionCompletionAction = .copy,
         annotations: [ScreenshotAnnotation] = [],
         onSelect: @escaping @MainActor () -> Void = {}) {
        result = target.map {
            ScreenshotSelectionResult(
                target: $0,
                completionAction: completionAction,
                windowShadow: windowShadow,
                annotations: annotations
            )
        }
        self.onSelect = onSelect
    }

    func select(from content: ScreenshotSelectionContent) async -> ScreenshotSelectionResult? {
        selectCount += 1
        onSelect()
        return result
    }

    func cancel() {
        cancelCount += 1
    }
}

@MainActor
private final class BlockingSelectionStub: ScreenshotSelectionPresenting {
    var hasVisiblePanels = true
    private var continuation: CheckedContinuation<ScreenshotSelectionResult?, Never>?
    private(set) var didStart = false
    private(set) var cancelCount = 0

    func select(from content: ScreenshotSelectionContent) async -> ScreenshotSelectionResult? {
        didStart = true
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
        }
    }

    func cancel() {
        cancelCount += 1
        let continuation = continuation
        self.continuation = nil
        continuation?.resume(returning: nil)
    }
}

private final class SlowDeleteCaptureStub: ScreenshotCapturing, @unchecked Sendable {
    private let lock = NSLock()
    private let content: ScreenshotSelectionContent
    private let deleteGate: CaptureGate
    private var storedCaptureCount = 0

    init(content: ScreenshotSelectionContent, deleteGate: CaptureGate) {
        self.content = content
        self.deleteGate = deleteGate
    }

    var captureCount: Int { lock.withLock { storedCaptureCount } }

    func freezeSelectionContent() async throws -> ScreenshotSelectionContent {
        content
    }

    func availableSelectionContent() async throws -> ScreenshotSelectionContent {
        content
    }

    func capture(_ request: ScreenshotCaptureRequest) async throws {
        lock.withLock { storedCaptureCount += 1 }
    }

    func deleteArtifact(_ artifact: ScreenshotArtifact) async throws {
        try await deleteGate.wait()
    }

    func capturePrimaryDisplay() async throws {}
}

@MainActor
private final class LauncherStub: ScreenshotLauncherPresenting {
    private(set) var isLauncherVisible: Bool
    private let events: EventRecorder

    init(isVisible: Bool, events: EventRecorder) {
        self.isLauncherVisible = isVisible
        self.events = events
    }

    func hideLauncher() {
        isLauncherVisible = false
        events.append("hide")
    }

    func showLauncher() {
        isLauncherVisible = true
        events.append("show")
    }
}

private final class EventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [String] = []

    func append(_ event: String) {
        lock.withLock { events.append(event) }
    }

    func values() -> [String] {
        lock.withLock { events }
    }
}

private actor CaptureGate {
    private(set) var startCount = 0
    private var isReleased = false

    func wait() async throws {
        startCount += 1
        while !isReleased {
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func waitUntilStarted() async {
        while startCount == 0 {
            await Task.yield()
        }
    }

    func release() {
        isReleased = true
    }
}

private actor RecognitionGate {
    private var didStart = false

    func wait() async throws -> ScreenshotRecognitionResult {
        didStart = true
        while true {
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func waitUntilStarted() async {
        while !didStart {
            await Task.yield()
        }
    }
}

private actor LifecycleCounter {
    private(set) var count = 0
    func increment() { count += 1 }
}

@MainActor
private final class ShortcutControllerStub {
    private(set) var registerCount = 0
    private(set) var unregisterCount = 0

    func registerAll() { registerCount += 1 }
    func unregisterAll() { unregisterCount += 1 }
}

// MARK: Review fixes tests
@MainActor
final class CaptureExtensionOutputTests: XCTestCase {
    func testFullScreenHUDUsesOtherDisplayOrReportsNoSpace() throws {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let size = CGSize(width: 210, height: 326)
        XCTAssertNil(CaptureExtensionControlsPlacement.layout(for: screen, fullSize: size, visibleFrames: [screen]))
        let other = CGRect(x: 1440, y: -200, width: 1920, height: 1080)
        let result = try XCTUnwrap(CaptureExtensionControlsPlacement.layout(for: screen, fullSize: size, visibleFrames: [screen, other]))
        XCTAssertFalse(result.frame.intersects(screen))
        XCTAssertTrue(other.contains(result.frame))
    }

    func testHUDCanUseCompactStripBelowLargeSelection() throws {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let target = CGRect(x: 0, y: 100, width: 1440, height: 800)
        let result = try XCTUnwrap(CaptureExtensionControlsPlacement.layout(for: target, fullSize: CGSize(width: 210, height: 326), visibleFrames: [screen]))
        XCTAssertTrue(result.isCompact)
        XCTAssertFalse(result.frame.intersects(target))
    }

    func testCancelSaveCopiesWithoutCreatingFileOrHistory() async throws {
        var events: [String] = []
        let finalizer = CaptureExtensionOutputFinalizer(
            export: { _, _ in events.append("export") }, register: { _, _ in events.append("history") }, remove: { _ in events.append("remove") }
        )
        let result = try await finalizer.finishScrolling(
            copy: { events.append("copy") }, chooseDestination: { nil },
            createArtifact: { events.append("create"); return self.artifact() }, history: .init()
        )
        XCTAssertNil(result)
        XCTAssertEqual(events, ["copy"])
    }

    func testExportFailureDoesNotRegisterHistoryAndAllowsRetry() async throws {
        var failed = true
        var events: [String] = []
        let finalizer = CaptureExtensionOutputFinalizer(
            export: { _, _ in events.append("export"); if failed { throw CocoaError(.fileWriteNoPermission) } },
            register: { _, _ in events.append("history") }, remove: { _ in events.append("remove") }
        )
        let destination = URL(fileURLWithPath: "/tmp/review-result.png")
        do {
            _ = try await finalizer.finishScrolling(copy: {}, chooseDestination: { destination }, createArtifact: { self.artifact() }, history: .init())
            XCTFail("导出失败必须传播")
        } catch { }
        XCTAssertEqual(events, ["export"])
        failed = false
        _ = try await finalizer.finishScrolling(copy: {}, chooseDestination: { destination }, createArtifact: { self.artifact() }, history: .init())
        XCTAssertEqual(events, ["export", "export", "history"])
    }

    func testGIFWithHistoryDisabledDeletesInternalFile() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("recording.gif")
        try Data("GIF89a".utf8).write(to: file)
        let finalizer = CaptureExtensionOutputFinalizer(
            export: { _, _ in XCTFail("GIF 无需自动导出") },
            register: { _, _ in XCTFail("关闭历史不登记") }, remove: { _ in try FileManager.default.removeItem(at: file) }
        )
        try await finalizer.finish(artifact(), destination: nil, history: .init(isEnabled: false, keepsFilesWhenDisabled: false))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testCancelledCompletionCannotCreateOrExportArtifact() async {
        var events: [String] = []
        let finalizer = CaptureExtensionOutputFinalizer(export: { _, _ in events.append("export") }, register: { _, _ in events.append("history") }, remove: { _ in })
        let task = Task {
            try await finalizer.finishScrolling(
                copy: { events.append("copy") }, chooseDestination: { URL(fileURLWithPath: "/tmp/cancelled.png") },
                createArtifact: {
                    withUnsafeCurrentTask { $0?.cancel() }
                    return self.artifact()
                }, history: .init()
            )
        }
        do { _ = try await task.value; XCTFail("取消必须传播") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(events, ["copy"])
    }

    func testRetentionFailureCannotReturnSuccess() async {
        let finalizer = CaptureExtensionOutputFinalizer(export: { _, _ in }, register: { _, _ in throw CocoaError(.fileWriteNoPermission) }, remove: { _ in throw CocoaError(.fileWriteNoPermission) })
        for history in [ScreenshotHistoryConfiguration(), .init(isEnabled: false, keepsFilesWhenDisabled: false)] {
            do { try await finalizer.finish(artifact(), destination: nil, history: history); XCTFail("登记或清理失败必须传播") }
            catch { }
        }
    }

    private func artifact() -> ScreenshotArtifact {
        .init(id: UUID(), createdAt: .now, captureMode: .region, relativePath: "Captures/review.gif", thumbnailRelativePath: nil,
              pointSize: .init(width: 10, height: 10), pixelSize: .init(width: 20, height: 20), uniformTypeIdentifier: "com.compuserve.gif", sha256: "test", displays: [])
    }
}

@MainActor
private final class PreparationPresenterStub: ScreenshotPreparationPresenting {
    var isVisible = false
    var showCount = 0
    var onCancel: (@MainActor () -> Void)?
    func show(onCancel: @escaping @MainActor () -> Void) {
        isVisible = true
        showCount += 1
        self.onCancel = onCancel
    }
    func hide() { isVisible = false }
}

@MainActor
private final class PreparingSelectionStub: ScreenshotSelectionPresenting {
    var onPrepare: @MainActor () async throws -> Void = {}
    var onSelect: @MainActor () -> Void = {}
    var selectCount = 0
    func prepare(from content: ScreenshotSelectionContent) async throws { try await onPrepare() }
    func select(from content: ScreenshotSelectionContent) async -> ScreenshotSelectionResult? {
        selectCount += 1
        onSelect()
        return nil
    }
    func cancel() {}
}
