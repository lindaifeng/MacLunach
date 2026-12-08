import AppKit
import CoreGraphics
import TouchFeatureAPI
import XCTest
@testable import 触达

@MainActor
final class LauncherPanelTests: XCTestCase {
    func testHotKeyTimingRejectsExpiredAndInvalidEvents() {
        XCTAssertTrue(GlobalHotKeyEventTiming.isFresh(timestamp: 10, now: 10.49))
        XCTAssertFalse(GlobalHotKeyEventTiming.isFresh(timestamp: 10, now: 10.51))
        XCTAssertFalse(GlobalHotKeyEventTiming.isFresh(timestamp: 10, now: 11))
        XCTAssertFalse(GlobalHotKeyEventTiming.isFresh(timestamp: .nan, now: 11))
        XCTAssertFalse(GlobalHotKeyEventTiming.isFresh(timestamp: 12, now: 11))
    }

    func testLauncherUsesTheSameNormalWindowLevelAsUnpinnedFeatureWindows() {
        let panels = NSApp.windows.compactMap { $0 as? LauncherPanel }
        XCTAssertFalse(panels.isEmpty)
        for panel in panels {
            XCTAssertEqual(panel.level, .normal)
            XCTAssertFalse(panel.isFloatingPanel)
        }
    }

    func testFinderInlineRenameWaitsForOnlyTheCreatedItemToBeSelected() {
        let created = URL(fileURLWithPath: "/tmp/TouchRename/未命名文件夹", isDirectory: true)
        let other = URL(fileURLWithPath: "/tmp/TouchRename/其他文件夹", isDirectory: true)

        XCTAssertTrue(FinderInlineRenameController.shouldBeginEditing(
            targetURL: created, selectedURLs: [created], hasEditableFocus: false
        ))
        for selection in [[], [other], [created, other]] {
            XCTAssertFalse(FinderInlineRenameController.shouldBeginEditing(
                targetURL: created, selectedURLs: selection, hasEditableFocus: false
            ))
        }
    }

    func testFinderInlineRenameDoesNotSubmitAnExistingNameEditorOrSearchField() {
        let created = URL(fileURLWithPath: "/tmp/TouchRename/未命名文件夹", isDirectory: true)
        XCTAssertFalse(FinderInlineRenameController.shouldBeginEditing(
            targetURL: created, selectedURLs: [created], hasEditableFocus: true
        ))
    }

    func testLauncherUses2160By1120RetinaDesignCanvas() {
        XCTAssertEqual(LauncherPanelController.contentSize, NSSize(width: 1_080, height: 560))
    }

    func testWindowPlacementFitsActualVisibleWorkspace() {
        let workspaces = [
            NSRect(x: 0, y: 58, width: 1280, height: 638),
            NSRect(x: 0, y: 78, width: 1440, height: 798),
            NSRect(x: -1920, y: 36, width: 1920, height: 1020),
            NSRect(x: 1440, y: -180, width: 820, height: 480)
        ]
        for workspace in workspaces {
            for size in [NSSize(width: 1080, height: 560),
                         NSSize(width: 1220, height: 760),
                         NSSize(width: 800, height: 540)] {
                let frame = TouchScreenPlacement.fittingFrame(size: size, in: workspace)
                XCTAssertTrue(workspace.contains(frame), "\(workspace): \(frame)")
                XCTAssertEqual(frame.midX, workspace.midX)
                XCTAssertEqual(frame.midY, workspace.midY)
                XCTAssertEqual(frame.width, min(size.width, workspace.width))
                XCTAssertEqual(frame.height, min(size.height, workspace.height))
            }
            let minimum = TouchScreenPlacement.fittingSize(NSSize(width: 900, height: 560), in: workspace)
            XCTAssertLessThanOrEqual(minimum.width, workspace.width)
            XCTAssertLessThanOrEqual(minimum.height, workspace.height)
        }
    }

    func testCardColumnsFitTheirAvailableWidthAndKeepThreeOnNormalScreens() {
        for width: CGFloat in [260, 400, 535, 536, 600, 811, 812, 860, 1200] {
            let columns = ThemedScrollMetrics.columnCount(availableWidth: width)
            XCTAssertTrue((1...3).contains(columns))
            XCTAssertLessThanOrEqual(CGFloat(columns) * 260 + CGFloat(columns - 1) * 16, width)
        }
        XCTAssertEqual(ThemedScrollMetrics.columnCount(availableWidth: 812), 3)
        XCTAssertEqual(ThemedScrollMetrics.columnCount(availableWidth: 600), 2)
        XCTAssertEqual(ThemedScrollMetrics.columnCount(availableWidth: 400), 1)
    }

    func testScrollbarDragMapsFullTrackTravelToLastContentAndClamps() {
        let metrics = ThemedScrollMetrics(contentHeight: 1800, viewportHeight: 300, offset: 750)
        let travel = metrics.viewportHeight - metrics.thumbHeight
        XCTAssertEqual(metrics.contentOffset(forThumbOffset: 0), 0)
        XCTAssertEqual(metrics.contentOffset(forThumbOffset: travel / 2), 750, accuracy: 0.001)
        XCTAssertEqual(metrics.contentOffset(forThumbOffset: travel), 1500, accuracy: 0.001)
        XCTAssertEqual(metrics.contentOffset(forThumbOffset: -80), 0)
        XCTAssertEqual(metrics.contentOffset(forThumbOffset: travel + 80), 1500)
        XCTAssertEqual(metrics.thumbOffset, travel / 2, accuracy: 0.001)
        let shortTrack = ThemedScrollMetrics(contentHeight: 500, viewportHeight: 20)
        XCTAssertLessThanOrEqual(shortTrack.thumbHeight, shortTrack.viewportHeight)
        XCTAssertEqual(shortTrack.contentOffset(forThumbOffset: 20), 0)
        let empty = ThemedScrollMetrics()
        XCTAssertFalse(empty.isScrollable)
        XCTAssertEqual(empty.thumbHeight, 0)
        XCTAssertEqual(empty.contentOffset(forThumbOffset: 10), 0)
    }

    func testLauncherCentersAgainstCompleteScreenFrame() {
        let screenFrame = NSRect(x: -1_920, y: 120, width: 1_920, height: 1_080)

        let origin = LauncherPanelController.centeredOrigin(
            panelSize: NSSize(width: 1_080, height: 560),
            in: screenFrame
        )

        XCTAssertEqual(origin, NSPoint(x: -1_500, y: 380))
    }

    func testSettingsCenterAgainstCompleteScreenFrame() {
        let screenFrame = NSRect(x: -1_920, y: 120, width: 1_920, height: 1_080)

        let origin = SettingsWindowController.centeredOrigin(
            windowSize: NSSize(width: 800, height: 540),
            in: screenFrame
        )

        XCTAssertEqual(origin, NSPoint(x: -1_360, y: 390))
    }

    func testMouseScreenResolutionSupportsExternalDisplaysOnEitherSide() {
        let frames = [
            CGRect(x: 0, y: 0, width: 1_440, height: 900),
            CGRect(x: 1_440, y: -120, width: 2_560, height: 1_440),
            CGRect(x: -1_920, y: 80, width: 1_920, height: 1_080)
        ]

        XCTAssertEqual(
            TouchScreenPlacement.frameIndex(
                containing: CGPoint(x: 2_300, y: 600),
                frames: frames
            ),
            1
        )
        XCTAssertEqual(
            TouchScreenPlacement.frameIndex(
                containing: CGPoint(x: -800, y: 500),
                frames: frames
            ),
            2
        )
    }

    func testGlobalShortcutFreezesQuartzDisplayBeforeMainActorDispatch() {
        var displayIDs = [CGDirectDisplayID](repeating: 0, count: 16)
        var displayCount: UInt32 = 0
        XCTAssertEqual(
            CGGetActiveDisplayList(
                UInt32(displayIDs.count),
                &displayIDs,
                &displayCount
            ),
            .success
        )

        let activeIDs = Array(displayIDs.prefix(Int(displayCount)))
        XCTAssertFalse(activeIDs.isEmpty)
        for displayID in activeIDs {
            let bounds = CGDisplayBounds(displayID)
            let midpoint = CGPoint(x: bounds.midX, y: bounds.midY)
            let overlappingIDs = activeIDs.filter {
                CGDisplayBounds($0).contains(midpoint)
            }
            guard overlappingIDs.count == 1 else { continue }
            XCTAssertEqual(
                GlobalHotKeyController.displayID(atQuartzPoint: midpoint),
                displayID
            )
        }
    }

    func testFrozenHotKeyDisplayOverridesLaterMouseLookup() {
        TouchScreenPlacement.$hotKeyDisplayID.withValue(9_876) {
            XCTAssertEqual(TouchScreenPlacement.activeDisplayID, 9_876)
        }
    }

    func testLauncherShortcutPreferencesRoundTripExactlyOneModifierAndSpace() {
        let suiteName = "LauncherShortcutPreferencesTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let shortcut = TouchFeatureAPI.KeyboardShortcut(modifiers: [.control], key: "space")

        LauncherShortcutPreferences.save(shortcut, defaults: defaults)

        XCTAssertEqual(LauncherShortcutPreferences.load(defaults: defaults), shortcut)
        XCTAssertEqual(shortcut.displayValue, "⌃Space")
    }

    func testSearchTextViewAppliesReadableAppearance() {
        let textView = SearchTextView(frame: NSRect(x: 0, y: 0, width: 320, height: 32))
        let textColor = NSColor(calibratedWhite: 1, alpha: 1)
        let placeholderColor = NSColor(calibratedWhite: 1, alpha: 0.64)

        textView.applyAppearance(textColor: textColor, placeholderColor: placeholderColor)

        XCTAssertEqual(textView.textColor, textColor)
        XCTAssertEqual(textView.insertionPointColor, textColor)
        XCTAssertEqual(textView.placeholderColor, placeholderColor)
    }

    func testLauncherPanelConcealsBeforeOrderingOutAndRestoresForPresentation() {
        let panel = LauncherPanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 120),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )

        panel.alphaValue = 1
        panel.concealImmediately()

        XCTAssertEqual(panel.alphaValue, 0)
        XCTAssertFalse(panel.isVisible)

        panel.restorePresentationOpacity()

        XCTAssertEqual(panel.alphaValue, 1)
    }

    func testSearchTextViewSynchronizesFocusWhenItBecomesFirstResponder() {
        let panel = LauncherPanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 120),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        let textView = SearchTextView(frame: panel.contentView?.bounds ?? .zero)
        var focusChanges: [Bool] = []
        textView.onFocusChange = { focusChanges.append($0) }
        panel.contentView = textView

        XCTAssertTrue(panel.makeFirstResponder(textView))
        XCTAssertEqual(focusChanges.last, true)

        XCTAssertTrue(panel.makeFirstResponder(nil))
        XCTAssertEqual(focusChanges.last, false)
    }

    func testMarkedTextKeepsNavigationKeysInInputMethod() throws {
        let panel = LauncherPanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 120),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        let textView = SearchTextView(frame: panel.contentView?.bounds ?? .zero)
        panel.contentView = textView
        XCTAssertTrue(panel.makeFirstResponder(textView))
        textView.setMarkedText("design", selectedRange: NSRange(location: 6, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        let downArrow = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: panel.windowNumber,
                context: nil,
                characters: "\u{F701}",
                charactersIgnoringModifiers: "\u{F701}",
                isARepeat: false,
                keyCode: 125
            )
        )

        XCTAssertFalse(panel.shouldRouteToSearchKeyHandler(downArrow))
    }

    func testCommittedTextRoutesNavigationKeysToLauncher() throws {
        let panel = LauncherPanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 120),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        let textView = SearchTextView(frame: panel.contentView?.bounds ?? .zero)
        panel.contentView = textView
        XCTAssertTrue(panel.makeFirstResponder(textView))
        textView.string = "design"
        let downArrow = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: panel.windowNumber,
                context: nil,
                characters: "\u{F701}",
                charactersIgnoringModifiers: "\u{F701}",
                isARepeat: false,
                keyCode: 125
            )
        )

        XCTAssertTrue(panel.shouldRouteToSearchKeyHandler(downArrow))
    }

    func testSearchTextViewDoesNotRoutePrintableCharactersToLauncherShortcuts() throws {
        let panel = LauncherPanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 120),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        let textView = SearchTextView(frame: panel.contentView?.bounds ?? .zero)
        panel.contentView = textView
        XCTAssertTrue(panel.makeFirstResponder(textView))

        let character = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: panel.windowNumber,
                context: nil,
                characters: "d",
                charactersIgnoringModifiers: "d",
                isARepeat: false,
                keyCode: 2
            )
        )

        XCTAssertFalse(panel.shouldRouteToSearchKeyHandler(character))
    }

    func testSearchTextViewRoutesOptionShortcutsToLauncher() throws {
        let panel = LauncherPanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 120),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        let textView = SearchTextView(frame: panel.contentView?.bounds ?? .zero)
        panel.contentView = textView
        XCTAssertTrue(panel.makeFirstResponder(textView))

        let optionD = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [.option],
                timestamp: 0,
                windowNumber: panel.windowNumber,
                context: nil,
                characters: "∂",
                charactersIgnoringModifiers: "d",
                isARepeat: false,
                keyCode: 2
            )
        )

        XCTAssertTrue(panel.shouldRouteToSearchKeyHandler(optionD))
    }

    func testMouseClickDistinguishesSearchFieldFromOutsideContent() throws {
        let panel = LauncherPanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 120),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        let contentView = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 120))
        let textView = SearchTextView(frame: NSRect(x: 20, y: 40, width: 180, height: 32))
        contentView.addSubview(textView)
        let decorativeOverlay = NSView(frame: textView.frame)
        contentView.addSubview(decorativeOverlay)
        panel.contentView = contentView

        let insideEvent = try XCTUnwrap(
            NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: NSPoint(x: 40, y: 50),
                modifierFlags: [],
                timestamp: 0,
                windowNumber: panel.windowNumber,
                context: nil,
                eventNumber: 1,
                clickCount: 1,
                pressure: 1
            )
        )
        let outsideEvent = try XCTUnwrap(
            NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: NSPoint(x: 280, y: 50),
                modifierFlags: [],
                timestamp: 0,
                windowNumber: panel.windowNumber,
                context: nil,
                eventNumber: 2,
                clickCount: 1,
                pressure: 1
            )
        )

        XCTAssertTrue(panel.clickIsInsideSearchField(insideEvent))
        XCTAssertFalse(panel.clickIsInsideSearchField(outsideEvent))
    }

    func testCommandTabRemainsAvailableToSystemApplicationSwitcher() throws {
        let panel = LauncherPanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 120),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        let commandTab = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [.command],
                timestamp: 0,
                windowNumber: panel.windowNumber,
                context: nil,
                characters: "\t",
                charactersIgnoringModifiers: "\t",
                isARepeat: false,
                keyCode: 48
            )
        )

        XCTAssertFalse(panel.shouldRouteToSearchKeyHandler(commandTab))
    }
}

// MARK: Review fixes tests
@MainActor
final class GlobalHotKeyRegistrationTests: XCTestCase {
    func testFailedReplacementKeepsPreviouslyRegisteredShortcut() throws {
        let first = GlobalHotKeyController(identifier: 9001)
        let blocker = GlobalHotKeyController(identifier: 9002)
        defer { first.stop(); blocker.stop() }
        let previous = TouchFeatureAPI.KeyboardShortcut(modifiers: [.command, .option, .control, .shift], key: "y")
        let occupied = TouchFeatureAPI.KeyboardShortcut(modifiers: [.command, .option, .control, .shift], key: "z")
        try first.start(shortcut: previous) { _ in }
        try blocker.start(shortcut: occupied) { _ in }
        XCTAssertThrowsError(try first.start(shortcut: occupied) { _ in }) { error in
            XCTAssertEqual(error as? GlobalHotKeyError, .conflictWithSystemOrOtherApp)
        }
        XCTAssertEqual(first.registeredShortcut, previous)
        // 失败以后，旧组合依然占用着，证明不是只保留了一个状态变量。
        XCTAssertThrowsError(try blocker.start(shortcut: previous) { _ in })
        XCTAssertEqual(blocker.registeredShortcut, occupied)
        try first.start(shortcut: previous) { _ in }
    }

    func testInvalidMappingDoesNotReleaseExistingBinding() throws {
        let controller = GlobalHotKeyController(identifier: 9003)
        defer { controller.stop() }
        let previous = TouchFeatureAPI.KeyboardShortcut(modifiers: [.command, .option, .control, .shift], key: "x")
        try controller.start(shortcut: previous) { _ in }
        XCTAssertThrowsError(try controller.start(shortcut: .init(modifiers: [.option], key: "unsupported")) { _ in })
        XCTAssertEqual(controller.registeredShortcut, previous)
    }
}
