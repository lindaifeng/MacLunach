import AppKit
import ClipboardFeature
import CryptoKit
import Combine
import DailyTaskFeature
import ImageIO
import Foundation
import OCRFeature
import SwiftUI
import TouchCore
import TouchFeatureAPI
import XCTest
@testable import 触达

private actor StoreTestPlugin: FeaturePlugin, FeatureLifecycleHandling {
    enum Action: Sendable {
        case complete
        case fail
        case requiresSetup
    }

    nonisolated let manifest: FeatureManifest
    private let state: FeatureState
    private let action: Action
    private var performCallCount = 0
    private var enableCallCount = 0
    private var disableCallCount = 0

    init(
        id: String,
        state: FeatureState = .available,
        action: Action = .complete,
        primaryAction: FeaturePrimaryAction = .perform,
        shortcutKey: String = "1"
    ) {
        manifest = FeatureManifest(
            id: id,
            name: id,
            summary: "测试功能",
            symbolName: "hammer",
            defaultOrder: 0,
            defaultShortcut: .init(modifiers: [.command], key: shortcutKey),
            primaryAction: primaryAction
        )
        self.state = state
        self.action = action
    }

    func initialState() async -> FeatureState { state }

    func perform() async throws -> FeatureActionResult {
        performCallCount += 1
        switch action {
        case .complete:
            return .completed
        case .fail:
            struct ExpectedFailure: Error {}
            throw ExpectedFailure()
        case .requiresSetup:
            return .requiresSetup(message: "需要设置")
        }
    }

    func callCount() -> Int { performCallCount }
    func lifecycleCounts() -> (enabled: Int, disabled: Int) {
        (enableCallCount, disableCallCount)
    }

    func featureDidEnable() async { enableCallCount += 1 }
    func featureDidDisable() async { disableCallCount += 1 }
}

private final class SettingsDestinationCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var destinations: [TouchSettingsDestination] = []

    func record(_ notification: Notification) {
        guard let destination = notification.object as? TouchSettingsDestination else { return }
        lock.withLock { destinations.append(destination) }
    }

    func featureIDs() -> [String] {
        lock.withLock {
            destinations.compactMap { destination in
                guard destination.section == .featureArea else { return nil }
                return destination.featureID
            }
        }
    }

    func sections() -> [TouchSettingsSection] {
        lock.withLock { destinations.map(\.section) }
    }
}

@MainActor
private final class SettingsProviderStub: FeatureSettingsProvider {
    private(set) var makeViewCallCount = 0

    func makeSettingsView(context: FeatureSettingsContext) -> AnyView {
        makeViewCallCount += 1
        return AnyView(EmptyView())
    }
}

private struct SettingsHostTestPlugin: FeaturePlugin, @unchecked Sendable {
    let manifest = FeatureManifest(
        id: "me.touch.test-provider",
        name: "测试设置提供器",
        summary: "验证通用设置宿主",
        symbolName: "gearshape",
        defaultOrder: 0,
        defaultShortcut: .init(modifiers: [], key: "")
    )
    let provider: SettingsProviderStub

    @MainActor
    var settingsProvider: (any FeatureSettingsProvider)? { provider }

    func initialState() async -> FeatureState { .available }
    func perform() async throws -> FeatureActionResult { .completed }
}

@MainActor
private final class WorkspaceTextCaptureStub: WorkspaceTextCapturing {
    private let result: Result<ScreenTextCaptureResult, Error>
    private(set) var captureCallCount = 0

    init(result: Result<ScreenTextCaptureResult, Error>) {
        self.result = result
    }

    func captureTextForWorkspace(preferredDisplayID: UInt32? = nil) async throws -> ScreenTextCaptureResult {
        captureCallCount += 1
        return try result.get()
    }

    func cancelWorkspaceTextCapture() {}
}

@MainActor
private final class OCRCopyRecorder {
    private(set) var texts: [String] = []
    var succeeds = true

    func write(_ text: String) -> Bool {
        texts.append(text)
        return succeeds
    }
}

@MainActor
final class FeatureAreaStoreTests: XCTestCase {
    func testAssigningAnOccupiedKeyboardKeySwapsFeatureAssignments() {
        let first = StoreTestPlugin(id: "me.touch.first", shortcutKey: "1")
        let second = StoreTestPlugin(id: "me.touch.second", shortcutKey: "2")
        let store = makeStore(plugins: [first, second])

        XCTAssertNil(store.assignKeyboardKey("2", to: first.manifest.id))

        XCTAssertEqual(store.shortcut(for: first.manifest.id).key, "2")
        XCTAssertEqual(store.shortcut(for: second.manifest.id).key, "1")
        XCTAssertTrue(store.shortcut(for: first.manifest.id).modifiers.isEmpty)
        XCTAssertTrue(store.shortcut(for: second.manifest.id).modifiers.isEmpty)
    }

    func testLauncherKeyFindsVisibleFeatureWithoutCommandModifier() {
        let visible = StoreTestPlugin(id: "me.touch.visible", shortcutKey: "7")
        let hidden = StoreTestPlugin(id: "me.touch.hidden", shortcutKey: "8")
        let store = makeStore(plugins: [visible, hidden])
        store.setHidden(true, for: hidden.manifest.id)

        XCTAssertEqual(store.featureID(forLauncherKey: "7"), visible.manifest.id)
        XCTAssertNil(store.featureID(forLauncherKey: "8"))
        XCTAssertTrue(store.shortcut(for: visible.manifest.id).modifiers.isEmpty)
    }

    func testCustomWebActionClaimsKeyAndRelocatesExistingFeature() {
        let first = StoreTestPlugin(id: "me.touch.first", shortcutKey: "1")
        let second = StoreTestPlugin(id: "me.touch.second", shortcutKey: "2")
        let store = makeStore(plugins: [first, second])
        let action = LauncherCustomAction(
            kind: .webPage,
            title: "OpenAI",
            target: "openai.com"
        )

        XCTAssertNil(store.assignCustomAction(action, to: "1"))

        XCTAssertEqual(store.customAction(forLauncherKey: "1"), action)
        XCTAssertNil(store.featureID(forLauncherKey: "1"))
        XCTAssertEqual(store.shortcut(for: first.manifest.id).key, "3")
        XCTAssertEqual(store.featureID(forLauncherKey: "3"), first.manifest.id)
        XCTAssertEqual(store.featureID(forLauncherKey: "2"), second.manifest.id)
    }

    func testAssigningBuiltInFeatureToCustomKeyRemovesCustomAction() {
        let plugin = StoreTestPlugin(id: "me.touch.first", shortcutKey: "1")
        let store = makeStore(plugins: [plugin])
        let action = LauncherCustomAction(
            kind: .shortcut,
            title: "开始专注",
            target: "开始专注"
        )
        XCTAssertNil(store.assignCustomAction(action, to: "q"))

        XCTAssertNil(store.assignKeyboardKey("q", to: plugin.manifest.id))

        XCTAssertNil(store.customAction(forLauncherKey: "q"))
        XCTAssertEqual(store.featureID(forLauncherKey: "q"), plugin.manifest.id)
    }

    func testRemovingCustomActionRestoresFeatureWithMatchingDefaultKey() {
        let plugin = StoreTestPlugin(id: "me.touch.first", shortcutKey: "1")
        let store = makeStore(plugins: [plugin])
        let action = LauncherCustomAction(kind: .webPage, title: "设计参考", target: "example.com")
        XCTAssertNil(store.assignCustomAction(action, to: "1"))
        XCTAssertEqual(store.shortcut(for: plugin.manifest.id).key, "2")

        store.removeCustomAction(for: "1")

        XCTAssertNil(store.customAction(forLauncherKey: "1"))
        XCTAssertEqual(store.shortcut(for: plugin.manifest.id).key, "1")
    }

    func testCustomKeyActionPersistsInUserDefaults() {
        let suiteName = "FeatureAreaStoreCustomActionTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let action = LauncherCustomAction(kind: .shellScript, title: "刷新环境", target: "echo ready")
        let plugin = StoreTestPlugin(id: "me.touch.first", shortcutKey: "1")
        let firstStore = FeatureAreaStore(defaults: defaults, plugins: [plugin])
        XCTAssertNil(firstStore.assignCustomAction(action, to: "k"))

        let restoredStore = FeatureAreaStore(defaults: defaults, plugins: [plugin])

        XCTAssertEqual(restoredStore.customAction(forLauncherKey: "k"), action)
    }

    func testLauncherActionSearchDoesNotSubsequenceMatchHiddenURL() {
        let store = makeStore(plugins: [])
        XCTAssertNil(store.assignCustomAction(
            .init(kind: .webPage, title: "百度", target: "https://www.baidu.com/"),
            to: "="
        ))

        XCTAssertTrue(store.searchLauncherActions(query: "do").isEmpty)
        XCTAssertEqual(
            store.searchLauncherActions(query: "baidu").map(\.title),
            ["百度"]
        )
    }

    func testCardLayoutUsesKeyboardOrderForCustomActions() {
        let plugin = StoreTestPlugin(id: "me.touch.first", shortcutKey: "1")
        let store = makeStore(plugins: [plugin])

        XCTAssertNil(store.assignCustomAction(
            .init(kind: .webPage, title: "文档", target: "example.com"),
            to: "q"
        ))
        XCTAssertNil(store.assignCustomAction(
            .init(kind: .shellScript, title: "构建", target: "echo build"),
            to: "2"
        ))

        XCTAssertEqual(store.launcherCustomActionKeys, ["2", "q"])
    }

    func testFeatureGlobalShortcutPersistsAndRejectsConflicts() {
        let suiteName = "FeatureGlobalShortcutTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let first = StoreTestPlugin(id: "me.touch.first", shortcutKey: "1")
        let second = StoreTestPlugin(id: "me.touch.second", shortcutKey: "2")
        let firstStore = FeatureAreaStore(defaults: defaults, plugins: [first, second])
        let shortcut = TouchFeatureAPI.KeyboardShortcut(modifiers: [.option, .shift], key: "f")

        XCTAssertNil(firstStore.updateGlobalShortcut(shortcut, for: first.manifest.id))
        XCTAssertEqual(
            firstStore.updateGlobalShortcut(shortcut, for: second.manifest.id),
            "与“me.touch.first”的快捷键冲突"
        )
        XCTAssertEqual(
            firstStore.updateGlobalShortcut(
                .init(modifiers: [.command, .option, .shift], key: "g"),
                for: second.manifest.id
            ),
            "快捷键需要一个主键和一至两个修饰键"
        )

        let restoredStore = FeatureAreaStore(defaults: defaults, plugins: [first, second])
        XCTAssertEqual(restoredStore.globalShortcut(for: first.manifest.id), shortcut)
        XCTAssertNil(restoredStore.globalShortcut(for: second.manifest.id))
    }

    func testFeatureGlobalShortcutsDefaultToEmpty() {
        let first = StoreTestPlugin(id: "me.touch.first", shortcutKey: "1")
        let second = StoreTestPlugin(id: "me.touch.second", shortcutKey: "q")
        let store = makeStore(plugins: [first, second])

        XCTAssertNil(store.globalShortcut(for: first.manifest.id))
        XCTAssertNil(store.globalShortcut(for: second.manifest.id))
    }

    func testFeatureGlobalShortcutRemainsNilWhenLauncherKeyChanges() throws {
        let suiteName = "FeatureGlobalShortcutCurrentKeyTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let plugin = StoreTestPlugin(id: "me.touch.first", shortcutKey: "1")
        try FeaturePreferencesStore(defaults: defaults).save(
            .init(shortcuts: [
                plugin.manifest.id: .init(modifiers: [], key: "q")
            ])
        )

        let store = FeatureAreaStore(defaults: defaults, plugins: [plugin])
        XCTAssertNil(store.globalShortcut(for: plugin.manifest.id))
    }

    func testChangingLauncherKeyDoesNotCreateGlobalShortcut() {
        let plugin = StoreTestPlugin(id: "me.touch.first", shortcutKey: "t")
        let store = makeStore(plugins: [plugin])

        XCTAssertNil(
            store.updateShortcut(
                .init(modifiers: [], key: "s"),
                for: plugin.manifest.id
            )
        )

        XCTAssertNil(store.globalShortcut(for: plugin.manifest.id))
    }

    func testChangingLauncherKeyRetainsExistingCustomGlobalShortcut() {
        let plugin = StoreTestPlugin(id: "me.touch.first", shortcutKey: "t")
        let store = makeStore(plugins: [plugin])
        let customizedShortcut = TouchFeatureAPI.KeyboardShortcut(modifiers: [.control, .option], key: "t")
        XCTAssertNil(store.updateGlobalShortcut(customizedShortcut, for: plugin.manifest.id))

        XCTAssertNil(
            store.updateShortcut(
                .init(modifiers: [], key: "s"),
                for: plugin.manifest.id
            )
        )

        XCTAssertEqual(
            store.globalShortcut(for: plugin.manifest.id),
            customizedShortcut
        )
    }

    func testLegacyAutoSeededOptionDefaultIsCleanedUpOnMigration() throws {
        let suiteName = "FeatureGlobalShortcutLegacyMigrationTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let plugin = StoreTestPlugin(id: "me.touch.first", shortcutKey: "1")
        let customPlugin = StoreTestPlugin(id: "me.touch.custom", shortcutKey: "2")
        let legacyAutoShortcut = TouchFeatureAPI.KeyboardShortcut(modifiers: [.option], key: "1")
        let userCustomShortcut = TouchFeatureAPI.KeyboardShortcut(modifiers: [.option, .shift], key: "c")
        let data = try JSONEncoder().encode([
            plugin.manifest.id: legacyAutoShortcut,
            customPlugin.manifest.id: userCustomShortcut
        ])

        defaults.set(data, forKey: "feature.global-shortcuts.v1")

        let store = FeatureAreaStore(defaults: defaults, plugins: [plugin, customPlugin])

        // 默认自动注入的 Option + 1 被自动清理
        XCTAssertNil(store.globalShortcut(for: plugin.manifest.id))
        // 用户自定义的 Option + Shift + C 予以保留
        XCTAssertEqual(store.globalShortcut(for: customPlugin.manifest.id), userCustomShortcut)
    }

    func testLegacyCommandDefaultIsCleanedUpOnMigration() throws {
        let suiteName = "FeatureGlobalShortcutCommandResetTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let plugin = StoreTestPlugin(id: "me.touch.first", shortcutKey: "1")
        let legacyCommandShortcut = TouchFeatureAPI.KeyboardShortcut(modifiers: [.command], key: "1")

        defaults.set(
            try JSONEncoder().encode([plugin.manifest.id: legacyCommandShortcut]),
            forKey: "feature.global-shortcuts.v1"
        )

        let store = FeatureAreaStore(defaults: defaults, plugins: [plugin])

        XCTAssertNil(store.globalShortcut(for: plugin.manifest.id))
    }

    func testClearedCustomGlobalShortcutStaysClearedAfterReload() {
        let suiteName = "FeatureGlobalShortcutClearTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let plugin = StoreTestPlugin(id: "me.touch.first", shortcutKey: "1")
        let firstStore = FeatureAreaStore(defaults: defaults, plugins: [plugin])
        let shortcut = TouchFeatureAPI.KeyboardShortcut(modifiers: [.option, .shift], key: "k")
        XCTAssertNil(firstStore.updateGlobalShortcut(shortcut, for: plugin.manifest.id))
        XCTAssertEqual(firstStore.globalShortcut(for: plugin.manifest.id), shortcut)

        firstStore.removeGlobalShortcut(for: plugin.manifest.id)
        let restoredStore = FeatureAreaStore(defaults: defaults, plugins: [plugin])

        XCTAssertNil(restoredStore.globalShortcut(for: plugin.manifest.id))
    }

    func testFeatureGlobalShortcutRejectsLauncherShortcut() {
        let plugin = StoreTestPlugin(id: "me.touch.first", shortcutKey: "1")
        let store = makeStore(plugins: [plugin])

        XCTAssertEqual(
            store.updateGlobalShortcut(
                LauncherShortcutPreferences.defaultShortcut,
                for: plugin.manifest.id
            ),
            "与启动器呼出快捷键冲突"
        )
    }

    func testFeatureSettingsHostUsesRegisteredProviderWithoutInspectingPluginID() {
        let provider = SettingsProviderStub()
        let plugin = SettingsHostTestPlugin(provider: provider)

        _ = FeatureSettingsHost(
            plugin: plugin,
            context: FeatureSettingsContext(openPermissions: {})
        ).body

        XCTAssertEqual(provider.makeViewCallCount, 1)
    }

    func testPerformExecutesThroughRegistryAndRestoresAvailableState() async {
        let plugin = StoreTestPlugin(id: "me.touch.finder")
        let store = makeStore(plugins: [plugin])

        await store.perform(plugin.manifest.id)

        let callCount = await plugin.callCount()
        XCTAssertEqual(callCount, 1)
        XCTAssertEqual(store.states[plugin.manifest.id], .available)
    }

    func testRestrictedOpenSettingsFeatureRoutesToPermissionsCenter() async {
        let plugin = StoreTestPlugin(
            id: "me.touch.test-settings",
            state: .restricted(message: "需要启用扩展"),
            primaryAction: .openSettings
        )
        let center = NotificationCenter()
        let capture = SettingsDestinationCapture()
        let token = center.addObserver(forName: .openTouchSettings, object: nil, queue: nil) {
            capture.record($0)
        }
        defer { center.removeObserver(token) }
        let store = makeStore(plugins: [plugin], notificationCenter: center)
        await waitForState(of: plugin.manifest.id, in: store)

        await store.perform(plugin.manifest.id)

        XCTAssertEqual(capture.sections(), [.permissions])
        XCTAssertTrue(capture.featureIDs().isEmpty)
        let callCount = await plugin.callCount()
        XCTAssertEqual(callCount, 0)
    }

    func testRestrictedTranslationRoutesToItsFeatureSettingsInsteadOfPermissions() async {
        let plugin = StoreTestPlugin(
            id: "me.touch.translation",
            state: .restricted(message: "需要 macOS 15 才能使用系统离线翻译")
        )
        let center = NotificationCenter()
        let capture = SettingsDestinationCapture()
        let token = center.addObserver(forName: .openTouchSettings, object: nil, queue: nil) {
            capture.record($0)
        }
        defer { center.removeObserver(token) }
        let store = makeStore(plugins: [plugin], notificationCenter: center)
        await waitForState(of: plugin.manifest.id, in: store)

        await store.perform(plugin.manifest.id)

        XCTAssertEqual(capture.sections(), [.featureArea])
        XCTAssertEqual(capture.featureIDs(), [plugin.manifest.id])
        let callCount = await plugin.callCount()
        XCTAssertEqual(callCount, 0)
    }

    func testRestrictedPermissionFeatureStillRoutesToPermissionsCenter() async {
        let plugin = StoreTestPlugin(
            id: "me.touch.screenshot",
            state: .restricted(message: "需要屏幕录制权限")
        )
        let center = NotificationCenter()
        let capture = SettingsDestinationCapture()
        let token = center.addObserver(forName: .openTouchSettings, object: nil, queue: nil) {
            capture.record($0)
        }
        defer { center.removeObserver(token) }
        let store = makeStore(plugins: [plugin], notificationCenter: center)
        await waitForState(of: plugin.manifest.id, in: store)

        await store.perform(plugin.manifest.id)

        XCTAssertEqual(capture.sections(), [.permissions])
        XCTAssertTrue(capture.featureIDs().isEmpty)
        let callCount = await plugin.callCount()
        XCTAssertEqual(callCount, 0)
    }

    func testFailedPluginPublishesFailureAndRetryReloadsOnlyItsState() async {
        let failing = StoreTestPlugin(id: "me.touch.test-failing", action: .fail)
        let healthy = StoreTestPlugin(id: "me.touch.test-healthy")
        let store = makeStore(plugins: [failing, healthy])

        await store.perform(failing.manifest.id)

        XCTAssertEqual(store.states[failing.manifest.id], .failed(message: "功能执行失败，请重试。"))
        await store.retry(failing.manifest.id)
        XCTAssertEqual(store.states[failing.manifest.id], .available)

        await store.perform(healthy.manifest.id)
        let healthyCallCount = await healthy.callCount()
        XCTAssertEqual(healthyCallCount, 1)
        XCTAssertEqual(store.states[healthy.manifest.id], .available)
    }

    func testRequiresSetupResultOpensTheMatchingFeatureSettings() async {
        let plugin = StoreTestPlugin(id: "me.touch.test-setup", action: .requiresSetup)
        let center = NotificationCenter()
        let capture = SettingsDestinationCapture()
        let token = center.addObserver(forName: .openTouchSettings, object: nil, queue: nil) {
            capture.record($0)
        }
        defer { center.removeObserver(token) }
        let store = makeStore(plugins: [plugin], notificationCenter: center)

        await store.perform(plugin.manifest.id)

        XCTAssertEqual(capture.featureIDs(), [plugin.manifest.id])
        XCTAssertEqual(store.states[plugin.manifest.id], .available)
    }

    func testHidingCardDoesNotDisablePluginButDisableOnlyStopsRequestedFeature() async {
        let screenshot = StoreTestPlugin(id: "me.touch.screenshot")
        let finder = StoreTestPlugin(id: "me.touch.finder")
        let store = makeStore(plugins: [screenshot, finder])
        await waitForState(of: screenshot.manifest.id, in: store)

        store.setHidden(true, for: screenshot.manifest.id)
        XCTAssertFalse(store.visiblePlugins.contains { $0.manifest.id == screenshot.manifest.id })
        XCTAssertTrue(store.isEnabled(screenshot.manifest.id))
        let lifecycleCountsAfterHiding = await screenshot.lifecycleCounts()
        XCTAssertEqual(lifecycleCountsAfterHiding.disabled, 0)

        await store.setEnabled(false, for: screenshot.manifest.id)
        XCTAssertFalse(store.isEnabled(screenshot.manifest.id))
        XCTAssertEqual(store.states[screenshot.manifest.id], .disabled)
        let screenshotCountsAfterDisabling = await screenshot.lifecycleCounts()
        XCTAssertEqual(screenshotCountsAfterDisabling.disabled, 1)
        XCTAssertEqual(store.states[finder.manifest.id], .available)
        let finderCountsAfterDisablingScreenshot = await finder.lifecycleCounts()
        XCTAssertEqual(finderCountsAfterDisablingScreenshot.disabled, 0)

        await store.setEnabled(true, for: screenshot.manifest.id)
        XCTAssertTrue(store.isEnabled(screenshot.manifest.id))
        XCTAssertEqual(store.states[screenshot.manifest.id], .available)
        let screenshotCountsAfterReenabling = await screenshot.lifecycleCounts()
        let finderCountsAfterReenablingScreenshot = await finder.lifecycleCounts()
        XCTAssertEqual(screenshotCountsAfterReenabling.enabled, 2)
        XCTAssertEqual(finderCountsAfterReenablingScreenshot.enabled, 1)
    }

    func testRejectedPluginIsHiddenAndItsRegistrationErrorIsSurfaced() {
        let valid = StoreTestPlugin(id: "me.touch.test-valid", shortcutKey: "1")
        let rejected = StoreTestPlugin(id: "invalid", shortcutKey: "2")
        let store = makeStore(plugins: [valid, rejected])

        XCTAssertEqual(store.plugins.map { $0.manifest.id }, [valid.manifest.id])
        XCTAssertFalse(store.visiblePlugins.contains { $0.manifest.id == rejected.manifest.id })
        XCTAssertEqual(
            store.registrationErrors,
            [.invalidManifest(pluginID: "invalid", issues: [.invalidID])]
        )
        XCTAssertEqual(store.registrationErrorSummaries.count, 1)
    }

    func testMovingFeatureStaysAlignedWhenAPluginWasRejected() async {
        let first = StoreTestPlugin(id: "me.touch.test-first", shortcutKey: "1")
        let second = StoreTestPlugin(id: "me.touch.test-second", shortcutKey: "2")
        let rejected = StoreTestPlugin(id: "invalid", shortcutKey: "3")
        let store = makeStore(plugins: [rejected, first, second])
        await waitForState(of: first.manifest.id, in: store)

        store.move(second.manifest.id, before: first.manifest.id, animated: false)

        XCTAssertEqual(
            store.plugins.map { $0.manifest.id },
            [second.manifest.id, first.manifest.id]
        )
        XCTAssertEqual(store.preferences.order, [second.manifest.id, first.manifest.id])
    }

    func testFeaturePanelSessionTracksOpenOrderPromotionAndClose() {
        var session = FeaturePanelSessionState()

        session.open("pomodoro")
        session.open("daily-task")
        XCTAssertEqual(session.openFeatureIDs, ["pomodoro", "daily-task"])
        XCTAssertEqual(session.frontmostFeatureID, "daily-task")

        session.promote("pomodoro")
        XCTAssertEqual(session.openFeatureIDs, ["daily-task", "pomodoro"])
        XCTAssertEqual(session.frontmostFeatureID, "pomodoro")

        session.close("pomodoro")
        XCTAssertEqual(session.openFeatureIDs, ["daily-task"])
        XCTAssertEqual(session.frontmostFeatureID, "daily-task")
    }

    func testFeaturePanelSessionRetainsPanelsWithoutImplicitBulkRestoration() {
        var session = FeaturePanelSessionState()
        session.open("pomodoro")
        session.open("daily-task")

        // 窗口回到后台后仅保留会话记录；是否恢复由用户从启动器显式选择。
        XCTAssertEqual(session.openFeatureIDs, ["pomodoro", "daily-task"])
        XCTAssertEqual(session.frontmostFeatureID, "daily-task")
    }

    func testPanelPresenceIsIndependentFromPluginLifecycleState() {
        let plugin = StoreTestPlugin(id: "me.touch.panel-presence")
        let store = makeStore(plugins: [plugin])

        store.setPanelPresence(.retained, for: plugin.manifest.id)
        XCTAssertEqual(store.panelPresence(for: plugin.manifest.id), .retained)

        store.setPanelPresence(.running, for: plugin.manifest.id)
        XCTAssertEqual(store.panelPresence(for: plugin.manifest.id), .running)

        store.setPanelStatusText("00:18:42 · 进行中", for: plugin.manifest.id)
        XCTAssertEqual(store.panelStatusText(for: plugin.manifest.id), "00:18:42 · 进行中")

        store.setPanelPresence(nil, for: plugin.manifest.id)
        store.setPanelStatusText(nil, for: plugin.manifest.id)
        XCTAssertNil(store.panelPresence(for: plugin.manifest.id))
        XCTAssertNil(store.panelStatusText(for: plugin.manifest.id))
    }

    func testPomodoroCompletionHoldsAtZeroUntilAcknowledged() {
        let model = PomodoroPanelModel()
        model.setTargetPomodoros(2)
        var completionCount = 0
        model.onCompletion = { completionCount += 1 }

        model.completeCurrentPhase(playSound: false)

        XCTAssertEqual(model.phase, .work)
        XCTAssertEqual(model.state, .completed)
        XCTAssertEqual(model.remainingSeconds, 0)
        XCTAssertEqual(model.completedPomodoros, 1)
        XCTAssertEqual(completionCount, 1)

        model.completeCurrentPhase(playSound: false)
        XCTAssertEqual(model.completedPomodoros, 1)
        XCTAssertEqual(completionCount, 1)

        model.stopCompletionAlertForUser()
        XCTAssertEqual(model.state, .completed)
        XCTAssertEqual(model.remainingSeconds, 0)

        model.acknowledgeCompletion()
        XCTAssertEqual(model.phase, .shortBreak)
        XCTAssertEqual(model.state, .ready)
        XCTAssertEqual(model.remainingSeconds, 5 * 60)

        model.completeCurrentPhase(playSound: false)
        XCTAssertEqual(model.phase, .shortBreak)
        XCTAssertEqual(model.state, .completed)
        XCTAssertEqual(model.remainingSeconds, 0)

        model.acknowledgeCompletion()
        XCTAssertEqual(model.phase, .work)
        XCTAssertEqual(model.state, .ready)
        XCTAssertEqual(model.remainingSeconds, 25 * 60)
    }

    func testPomodoroTargetCanBeAdjustedAndStopsAtTheGoal() {
        let model = PomodoroPanelModel()

        model.setTargetPomodoros(0)
        XCTAssertEqual(model.targetPomodoros, 1)
        model.completeCurrentPhase(playSound: false)

        XCTAssertEqual(model.completedPomodoros, 1)
        XCTAssertEqual(model.phase, .work)
        XCTAssertEqual(model.state, .completed)
        XCTAssertEqual(model.remainingSeconds, 0)

        model.acknowledgeCompletion()
        XCTAssertEqual(model.state, .ready)
        XCTAssertEqual(model.remainingSeconds, 25 * 60)

        model.setTargetPomodoros(99)
        XCTAssertEqual(model.targetPomodoros, 12)
    }

    func testPomodoroCustomizedTargetSurvivesDurationChangesForPlannedTask() {
        let model = PomodoroPanelModel()
        model.prepare(.init(title: "测试任务", plannedMinutes: 75))
        XCTAssertEqual(model.targetPomodoros, 3)

        model.setTargetPomodoros(5)
        model.configureWork(minutes: 45)

        XCTAssertEqual(model.targetPomodoros, 5)
    }

    func testPomodoroCompletionAlertDurationIsTenSeconds() {
        XCTAssertEqual(PomodoroPanelModel.completionAlertDuration, .seconds(10))
        XCTAssertEqual(PomodoroPanelModel.completionAlertRepeatInterval, .milliseconds(1_250))
        XCTAssertEqual(PomodoroPanelModel.completionAlertRepeatCount, 8)
    }

    func testPomodoroUsesWallClockAfterDelayedTimerDelivery() {
        var now = Date(timeIntervalSince1970: 1_000)
        let model = PomodoroPanelModel(nowProvider: { now })
        model.configureWork(minutes: 1)
        model.scrub(toElapsedProgress: 11.0 / 12.0)
        var completionCount = 0
        model.onCompletion = { completionCount += 1 }

        model.startOrResume()
        now.addTimeInterval(10)
        model.synchronizeRunningSession()

        XCTAssertEqual(model.state, .completed)
        XCTAssertEqual(model.remainingSeconds, 0)
        XCTAssertEqual(model.sessionFocusSeconds, 5)
        XCTAssertEqual(completionCount, 1)
    }

    func testPomodoroPauseAccountsForActualElapsedTime() {
        var now = Date(timeIntervalSince1970: 2_000)
        let model = PomodoroPanelModel(nowProvider: { now })
        model.configureWork(minutes: 1)

        model.startOrResume()
        now.addTimeInterval(17)
        model.pause()

        XCTAssertEqual(model.state, .paused)
        XCTAssertEqual(model.remainingSeconds, 43)
        XCTAssertEqual(model.sessionFocusSeconds, 17)
    }

    func testClipboardHistoryMonitoringSurvivesWorkspaceWindowClose() {
        let controller = ClipboardPanelController(themeStore: ThemeStore(), onClose: {})

        XCTAssertTrue(controller.isMonitoring)

        controller.windowWillClose(Notification(name: NSWindow.willCloseNotification))

        XCTAssertTrue(controller.isMonitoring)
    }

    func testClipboardHistoryStorageMigratesLegacyDatabaseIntoFeatureNamespace() throws {
        let applicationSupportURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ClipboardHistoryStorageTests-\(UUID().uuidString)", isDirectory: true)
        let legacyDirectory = applicationSupportURL
            .appendingPathComponent("一念", isDirectory: true)
            .appendingPathComponent("Clipboard", isDirectory: true)
        let legacyDatabaseURL = legacyDirectory.appendingPathComponent("history.sqlite", isDirectory: false)
        try FileManager.default.createDirectory(at: legacyDirectory, withIntermediateDirectories: true)
        try Data("legacy-history".utf8).write(to: legacyDatabaseURL)
        defer { try? FileManager.default.removeItem(at: applicationSupportURL) }

        let databaseURL = try ClipboardHistoryStorage.prepareDatabaseURL(
            applicationSupportURL: applicationSupportURL
        )

        XCTAssertEqual(
            databaseURL,
            applicationSupportURL
                .appendingPathComponent("Touch", isDirectory: true)
                .appendingPathComponent("Features", isDirectory: true)
                .appendingPathComponent("me.touch.clipboard", isDirectory: true)
                .appendingPathComponent("history.sqlite", isDirectory: false)
        )
        XCTAssertEqual(try Data(contentsOf: databaseURL), Data("legacy-history".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyDirectory.path))
    }

    func testTranslationWorkspaceCapturesTextBeforeShowingItsResultWindow() async {
        let capture = WorkspaceTextCaptureStub(
            result: .success(.init(text: "Hello", recognizedLanguageCode: "en"))
        )
        var presentationCount = 0
        let controller = TranslationPanelController(
            screenshotCoordinator: capture,
            themeStore: ThemeStore(),
            onPresented: { presentationCount += 1 },
            onClose: {}
        )

        controller.show()

        XCTAssertFalse(controller.isPanelVisible)
        XCTAssertEqual(presentationCount, 0)
        await waitForPanelToAppear(controller.isPanelVisible)
        XCTAssertEqual(capture.captureCallCount, 1)
        XCTAssertTrue(controller.isPanelVisible)
        XCTAssertEqual(presentationCount, 1)
    }

    func testTranslationInitialCaptureFailureDoesNotOpenPanelAndCancelsCaptureSession() async {
        let capture = WorkspaceTextCaptureStub(result: .failure(ScreenTextCaptureError.noText))
        let cancelled = expectation(description: "初始框选失败结束捕获会话")
        var cancelCount = 0
        var closeCount = 0
        let controller = TranslationPanelController(
            screenshotCoordinator: capture,
            themeStore: ThemeStore(),
            onCancelCapture: { cancelCount += 1; cancelled.fulfill() },
            onClose: { closeCount += 1 }
        )
        controller.show()
        await fulfillment(of: [cancelled], timeout: 5)
        XCTAssertEqual(capture.captureCallCount, 1)
        XCTAssertFalse(controller.isPanelVisible)
        XCTAssertEqual(cancelCount, 1)
        // 捕获取消和原生关闭按钮有不同的恢复路径，不能混用回调。
        XCTAssertEqual(closeCount, 0)
    }

    func testTranslationContinuousCaptureRetriggersCaptureWhenPanelIsVisible() async {
        let capture = WorkspaceTextCaptureStub(
            result: .success(.init(text: "Hello", recognizedLanguageCode: "en"))
        )
        let controller = TranslationPanelController(
            screenshotCoordinator: capture,
            themeStore: ThemeStore(),
            onClose: {}
        )

        // 第一次划词
        controller.show()
        await waitForPanelToAppear(controller.isPanelVisible)
        XCTAssertEqual(capture.captureCallCount, 1)
        XCTAssertTrue(controller.isPanelVisible)

        // 窗口处于激活状态时，再次按快捷键进行连续划词
        controller.show()
        // 应当隐藏旧窗口并启动第二次截图
        for _ in 0..<50 {
            if capture.captureCallCount >= 2 { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(capture.captureCallCount, 2)
    }

    func testTemporaryTextWorkspacesCloseWhenTheApplicationBecomesInactive() {
        let capture = WorkspaceTextCaptureStub(
            result: .success(.init(text: "Hello", recognizedLanguageCode: "en"))
        )
        let translation = TranslationPanelController(
            screenshotCoordinator: capture,
            themeStore: ThemeStore(),
            onClose: {}
        )
        let ocr = OCRPanelController(
            screenshotCoordinator: capture,
            themeStore: ThemeStore(),
            onTranslate: { _ in },
            onClose: {}
        )

        XCTAssertTrue(translation.closesWhenApplicationIsInactive)
        XCTAssertTrue(ocr.closesWhenApplicationIsInactive)
    }

    func testClosingTranslationWorkspaceDiscardsItsTemporarySession() {
        let model = TranslationWorkspaceModel()
        model.accept(
            .init(
                text: "Hello",
                source: .screenCapture,
                recognizedLanguageCode: "en"
            )
        )
        model.beginTranslation()
        XCTAssertTrue(model.hasSourceText)
        XCTAssertNotNil(model.sessionRequest)

        model.prepareForClose()

        XCTAssertFalse(model.hasSourceText)
        XCTAssertFalse(model.hasTranslatedText)
        XCTAssertNil(model.sessionRequest)
        XCTAssertFalse(model.isTranslating)
    }

    func testEnglishTextDefaultsToChineseTargetLanguage() {
        let model = TranslationWorkspaceModel()
        model.accept(
            .init(
                text: "Open Terminal in this folder",
                source: .screenCapture
            )
        )
        XCTAssertEqual(model.sourceChoice, .automatic)
        XCTAssertEqual(model.targetChoice, .chinese)
        XCTAssertEqual(model.sourceLanguageDisplayName, "自动：English")
    }

    func testChineseTextDefaultsToEnglishTargetLanguage() {
        let model = TranslationWorkspaceModel()
        model.accept(
            .init(
                text: "一念桌面启动器",
                source: .screenCapture
            )
        )
        XCTAssertEqual(model.sourceChoice, .automatic)
        XCTAssertEqual(model.targetChoice, .english)
        XCTAssertEqual(model.sourceLanguageDisplayName, "自动：中文简体")
    }

    func testShortEnglishWordDetectedAsEnglishAndDefaultsToChineseTarget() {
        let model = TranslationWorkspaceModel()
        model.accept(
            .init(
                text: "Settings",
                source: .screenCapture
            )
        )
        XCTAssertEqual(model.targetChoice, .chinese)
        model.beginTranslation()
        XCTAssertEqual(model.sessionRequest?.targetLanguageCode, "zh-Hans")
    }

    func testAutomaticSourceModeAutoAdjustsTargetWhenMatching() {
        let model = TranslationWorkspaceModel()
        model.accept(
            .init(
                text: "Hello World",
                source: .screenCapture,
                recognizedLanguageCode: "en"
            )
        )
        // 手动把 targetChoice 选为 english，测试自动模式在 beginTranslation 时能自纠
        model.targetChoice = .english
        model.beginTranslation()
        XCTAssertEqual(model.sessionRequest?.sourceLanguageCode, "en")
        XCTAssertEqual(model.sessionRequest?.targetLanguageCode, "zh-Hans")
    }

    func testRecapturingCancelsThePreviousTranslationRequest() throws {
        let model = TranslationWorkspaceModel()
        model.accept(
            .init(
                text: "Hello",
                source: .screenCapture,
                recognizedLanguageCode: "en"
            )
        )
        model.beginTranslation()
        XCTAssertNotNil(model.sessionRequest)

        model.prepareForRecapture()

        XCTAssertNil(model.sessionRequest)
        XCTAssertFalse(model.isTranslating)
        XCTAssertEqual(model.statusKind, .ready)
        XCTAssertTrue(model.canBeginTranslation)
    }

    func testInstalledLanguagePackClearsDownloadPromptAndIsCachedForLaterRequests() throws {
        let model = TranslationWorkspaceModel()
        let request = TextTranslationRequest(
            text: "Hello",
            source: .screenCapture,
            recognizedLanguageCode: "en"
        )

        model.accept(request)
        model.beginTranslation()
        let firstSessionRequest = try XCTUnwrap(model.sessionRequest)
        model.showLanguagePackPrompt(
            for: firstSessionRequest,
            title: "系统语言包未安装",
            message: "当前语言组合受支持，但本机尚未下载对应的离线语言包。"
        )
        model.markLanguagePackInstalled(for: firstSessionRequest)

        model.accept(request)
        model.beginTranslation()

        let laterSessionRequest = try XCTUnwrap(model.sessionRequest)
        XCTAssertTrue(model.hasKnownInstalledLanguagePack(for: laterSessionRequest))
        XCTAssertNil(model.languagePackPrompt)
        XCTAssertTrue(model.isTranslating)
    }

    func testTranslationTimeoutRecoveryInvalidatesCacheAndEnablesRetry() throws {
        let model = TranslationWorkspaceModel()
        let request = TextTranslationRequest(
            text: "Hello",
            source: .screenCapture,
            recognizedLanguageCode: "en"
        )
        model.accept(request)
        model.beginTranslation()
        let sessionRequest = try XCTUnwrap(model.sessionRequest)
        model.markLanguagePackInstalled(for: sessionRequest)

        model.invalidateKnownInstalledLanguagePack(for: sessionRequest)
        model.failTranslation(message: "系统翻译服务响应超时")

        XCTAssertNil(model.sessionRequest)
        XCTAssertFalse(model.isTranslating)
        XCTAssertFalse(model.hasKnownInstalledLanguagePack(for: sessionRequest))
        XCTAssertTrue(model.canBeginTranslation)
    }

    func testTranslationTaskStartWatchdogAutomaticallyResubmitsThenRecoversWhenSwiftUIDoesNotStartTheSession() async throws {
        let model = TranslationWorkspaceModel()
        model.accept(
            .init(
                text: "Hello",
                source: .screenCapture,
                recognizedLanguageCode: "en"
            )
        )
        model.beginTranslation()
        let initialRequest = try XCTUnwrap(model.sessionRequest)

        // 首次 action 漏投时先由模型无感补投一次；第二次仍未启动才回到可操作的
        // 错误状态，不能继续无限显示“正在使用已安装的系统语言包翻译”。
        try? await Task.sleep(for: .seconds(1.8))

        let retryRequest = try XCTUnwrap(model.sessionRequest)
        XCTAssertNotEqual(retryRequest.id, initialRequest.id)
        XCTAssertTrue(model.isTranslating)

        try? await Task.sleep(for: .seconds(1.8))

        XCTAssertNil(model.sessionRequest)
        XCTAssertFalse(model.isTranslating)
        XCTAssertEqual(model.targetEmptyMessage, "系统翻译会话未能启动，请点击重新翻译。")
        XCTAssertTrue(model.canBeginTranslation)
    }

    func testTranslationTaskSuppressesDuplicateSystemDownloadActionsForTheSameRequest() throws {
        let model = TranslationWorkspaceModel()
        model.accept(
            .init(
                text: "需要下载日语语言包",
                source: .screenCapture,
                recognizedLanguageCode: "zh-Hans"
            )
        )
        model.targetChoice = .japanese
        model.beginTranslation()
        let request = try XCTUnwrap(model.sessionRequest)

        XCTAssertTrue(model.beginTranslationTask(for: request))
        XCTAssertFalse(model.beginTranslationTask(for: request))

        model.failTranslation(message: "测试结束")
    }

    func testConfirmLanguagePackDownloadCreatesANewDownloadEnabledSessionRequest() throws {
        let model = TranslationWorkspaceModel()
        model.accept(
            .init(
                text: "Hello",
                source: .screenCapture,
                recognizedLanguageCode: "en"
            )
        )
        model.beginTranslation()
        let initialRequest = try XCTUnwrap(model.sessionRequest)

        model.showLanguagePackPrompt(
            for: initialRequest,
            title: "系统语言包未安装",
            message: "当前语言组合受支持，但本机尚未下载对应的离线语言包。"
        )
        model.confirmLanguagePackDownload()

        let downloadRequest = try XCTUnwrap(model.sessionRequest)
        XCTAssertNotEqual(downloadRequest.id, initialRequest.id)
        XCTAssertTrue(downloadRequest.allowsLanguagePackDownload)
        XCTAssertNil(model.languagePackPrompt)
        XCTAssertTrue(model.isTranslating)
        XCTAssertTrue(model.requiresSystemLanguagePackDownload)
    }

    func testLanguagePackPromptKeepsTheCurrentTranslationSessionAliveForConfigurationInvalidation() throws {
        let model = TranslationWorkspaceModel()
        model.accept(
            .init(
                text: "Hello",
                source: .screenCapture,
                recognizedLanguageCode: "en"
            )
        )
        model.beginTranslation()
        let activeRequest = try XCTUnwrap(model.sessionRequest)

        model.showLanguagePackPrompt(
            for: activeRequest,
            title: "系统语言包未安装",
            message: "当前语言组合受支持，但本机尚未下载对应的离线语言包。"
        )

        XCTAssertEqual(model.sessionRequest?.id, activeRequest.id)
        XCTAssertNotNil(model.languagePackPrompt)
        XCTAssertFalse(model.isTranslating)
    }

    func testBackgroundGlobalShortcutIsNotDeferredBecauseOfAStaleLauncherVisibilityState() {
        XCTAssertTrue(
            GlobalShortcutDispatchPolicy.shouldDeferToVisibleLauncher(
                isApplicationActive: true,
                isLauncherVisible: true
            )
        )
        XCTAssertFalse(
            GlobalShortcutDispatchPolicy.shouldDeferToVisibleLauncher(
                isApplicationActive: false,
                isLauncherVisible: true
            )
        )
        XCTAssertFalse(
            GlobalShortcutDispatchPolicy.shouldDeferToVisibleLauncher(
                isApplicationActive: true,
                isLauncherVisible: false
            )
        )
    }

    func testApplicationActivationAfterDismissalDoesNotReopenLauncher() throws {
        let delegate = try XCTUnwrap(NSApp.delegate as? AppDelegate)
        NotificationCenter.default.post(name: .dismissTouchLauncher, object: nil)
        var presentationCount = 0
        let observer = NotificationCenter.default.addObserver(
            forName: .touchLauncherWillDisplay, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { presentationCount += 1 }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        // 截图遮罩的激活和关闭会产生应用激活回调；它不能变成主动呼出启动器。
        delegate.applicationDidBecomeActive(Notification(name: NSApplication.didBecomeActiveNotification))
        delegate.applicationDidBecomeActive(Notification(name: NSApplication.didBecomeActiveNotification))
        XCTAssertEqual(presentationCount, 0)
    }

    func testFeaturePanelIsOrderedFrontBeforeApplicationActivation() {
        var events: [String] = []

        FeaturePanelPresentationSequence.perform(
            orderFront: { events.append("orderFront") },
            activateApplication: { events.append("activateApplication") },
            makeKeyAndOrderFront: { events.append("makeKeyAndOrderFront") }
        )

        XCTAssertEqual(
            events,
            ["orderFront", "activateApplication", "makeKeyAndOrderFront"]
        )
    }

    func testOCRWorkspaceCapturesTextBeforeShowingItsResultWindow() async {
        let capture = WorkspaceTextCaptureStub(
            result: .success(.init(text: "识别结果", recognizedLanguageCode: "zh-Hans"))
        )
        var presentationCount = 0
        let controller = OCRPanelController(
            screenshotCoordinator: capture,
            themeStore: ThemeStore(),
            onTranslate: { _ in },
            onPresented: { presentationCount += 1 },
            onClose: {}
        )

        controller.show()

        XCTAssertFalse(controller.isPanelVisible)
        XCTAssertEqual(presentationCount, 0)
        await waitForPanelToAppear(controller.isPanelVisible)
        XCTAssertEqual(capture.captureCallCount, 1)
        XCTAssertTrue(controller.isPanelVisible)
        XCTAssertEqual(presentationCount, 1)
    }

    func testOCRWorkspaceAutomaticallyCopiesRecognizedTextAndKeepsPreview() {
        let preview = Data([0x01, 0x02, 0x03])
        let recorder = OCRCopyRecorder()
        let controller = OCRPanelController(
            screenshotCoordinator: WorkspaceTextCaptureStub(
                result: .success(.init(text: "未使用"))
            ),
            themeStore: ThemeStore(),
            configurationProvider: {
                .init(automaticallyCopiesRecognizedText: true)
            },
            copyWriter: recorder.write,
            onTranslate: { _ in },
            onClose: {}
        )

        controller.applyResultForTesting(.init(
            text: "识别结果",
            recognizedLanguageCode: "zh-Hans",
            previewImageData: preview
        ))

        XCTAssertEqual(recorder.texts, ["识别结果"])
        XCTAssertEqual(controller.recognizedTextForTesting, "识别结果")
        XCTAssertEqual(controller.previewImageDataForTesting, preview)
        XCTAssertEqual(controller.copyConfirmationForTesting, "拷贝成功")
        XCTAssertEqual(controller.windowSizeForTesting.width, 390, accuracy: 0.5)
        XCTAssertEqual(controller.windowSizeForTesting.height, 252, accuracy: 0.5)
    }

    func testOCRWorkspaceDoesNotAutomaticallyCopyWhenSettingIsDisabled() {
        let recorder = OCRCopyRecorder()
        let controller = OCRPanelController(
            screenshotCoordinator: WorkspaceTextCaptureStub(
                result: .success(.init(text: "未使用"))
            ),
            themeStore: ThemeStore(),
            configurationProvider: {
                .init(automaticallyCopiesRecognizedText: false)
            },
            copyWriter: recorder.write,
            onTranslate: { _ in },
            onClose: {}
        )

        controller.applyResultForTesting(.init(text: "不自动复制"))

        XCTAssertTrue(recorder.texts.isEmpty)
        XCTAssertNil(controller.copyConfirmationForTesting)
    }

    func testOCRWorkspaceManualCopyStillWorksWhenAutomaticCopyIsDisabled() {
        let recorder = OCRCopyRecorder()
        let controller = OCRPanelController(
            screenshotCoordinator: WorkspaceTextCaptureStub(
                result: .success(.init(text: "未使用"))
            ),
            themeStore: ThemeStore(),
            configurationProvider: {
                .init(automaticallyCopiesRecognizedText: false)
            },
            copyWriter: recorder.write,
            onTranslate: { _ in },
            onClose: {}
        )
        controller.applyResultForTesting(.init(text: "手动复制内容"))

        controller.copyRecognizedTextForTesting()

        XCTAssertEqual(recorder.texts, ["手动复制内容"])
        XCTAssertEqual(controller.copyConfirmationForTesting, "拷贝成功")
    }

    func testPomodoroDialScrubsRemainingTimeClockwise() {
        let model = PomodoroPanelModel()
        model.configureWork(minutes: 20)

        model.scrub(toElapsedProgress: 0.25)
        XCTAssertEqual(model.remainingSeconds, 15 * 60)

        model.scrub(toElapsedProgress: 0.75)
        XCTAssertEqual(model.remainingSeconds, 5 * 60)
    }

    func testPlannedPomodoroStopsAfterTheRequestedCountAndResetsSessionStatistics() {
        let model = PomodoroPanelModel()
        model.prepare(.init(title: "测试任务", plannedMinutes: 25))

        model.completeCurrentPhase(playSound: false)

        XCTAssertEqual(model.phase, .work)
        XCTAssertEqual(model.state, .completed)
        XCTAssertEqual(model.remainingSeconds, 0)
        XCTAssertEqual(model.completedPomodoros, 1)
        XCTAssertEqual(model.taskCompletedPomodoros, 1)

        model.prepare(.init(title: "下一任务", plannedMinutes: 50))

        XCTAssertEqual(model.completedPomodoros, 0)
        XCTAssertEqual(model.taskCompletedPomodoros, 0)
        XCTAssertEqual(model.sessionFocusSeconds, 0)
    }

    private func waitForState(of featureID: String, in store: FeatureAreaStore) async {
        for _ in 0..<100 where store.states[featureID] == nil {
            await Task.yield()
        }
    }

    private func waitForPanelToAppear(_ isVisible: @autoclosure @escaping () -> Bool) async {
        for _ in 0..<100 where !isVisible() {
            await Task.yield()
        }
    }

    private func makeStore(
        plugins: [any FeaturePlugin],
        notificationCenter: NotificationCenter = NotificationCenter()
    ) -> FeatureAreaStore {
        let suiteName = "FeatureAreaStoreTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return FeatureAreaStore(
            defaults: defaults,
            plugins: plugins,
            notificationCenter: notificationCenter
        )
    }
}


private final class UXFaultingStorage: FeatureStorage, @unchecked Sendable {
    let pluginID = "daily-tasks"
    private let lock = NSLock()
    private var snapshot: FeatureConfigurationSnapshot?
    private var failsLoad = false
    private var failsSave = false
    private(set) var saveCount = 0
    func setFailures(load: Bool, save: Bool) { lock.withLock { failsLoad = load; failsSave = save } }
    func loadConfiguration() throws -> FeatureConfigurationSnapshot? {
        try lock.withLock {
            if failsLoad { throw FeatureStorageError.corruptConfiguration }
            return snapshot
        }
    }
    func saveConfiguration(_ value: FeatureConfigurationSnapshot) throws {
        try lock.withLock {
            if failsSave { throw FeatureStorageError.corruptConfiguration }
            snapshot = value
            saveCount += 1
        }
    }
    func backupConfiguration(reason: String) throws {}
    func configurationBackups() throws -> [FeatureConfigurationBackup] { [] }
    func resetConfiguration() throws { lock.withLock { snapshot = nil } }
}

@MainActor
final class WorkspaceUXRegressionTests: XCTestCase {
    func testUnpinnedFeatureWindowsUseNormalApplicationWindowLevel() {
        let themeStore = ThemeStore()
        let capture = WorkspaceTextCaptureStub(result: .failure(ScreenTextCaptureError.noText))
        let controllers: [any FeaturePanelSessionController] = [
            MarkdownPreviewPanelController(themeStore: themeStore, onClose: {}),
            ParserToolsPanelController(themeStore: themeStore, onClose: {}),
            DailyTaskPanelController(
                repository: DailyTaskRepository(storage: UXFaultingStorage()),
                themeStore: themeStore, onStartFocus: { _ in }, onClose: {}
            ),
            HolidayCalendarPanelController(themeStore: themeStore, onClose: {}),
            ClipboardPanelController(themeStore: themeStore, usesFixtureData: true, onClose: {}),
            PomodoroPanelController(themeStore: themeStore, onClose: {}),
            OCRPanelController(
                screenshotCoordinator: capture, themeStore: themeStore,
                onTranslate: { _ in }, onClose: {}
            ),
            TranslationPanelController(
                screenshotCoordinator: capture, themeStore: themeStore, onClose: {}
            )
        ]

        for controller in controllers {
            XCTAssertEqual(controller.sessionWindow.level, .normal, "\(type(of: controller))")
            XCTAssertFalse((controller.sessionWindow as? NSPanel)?.isFloatingPanel ?? false)
        }
    }

    func testMarkdownKeepsNormalWindowLevelAcrossApplicationActivationChanges() {
        let controller = MarkdownPreviewPanelController(themeStore: ThemeStore(), onClose: {})

        for name in [NSApplication.didResignActiveNotification, NSApplication.didBecomeActiveNotification] {
            NotificationCenter.default.post(name: name, object: NSApp)
            XCTAssertEqual(controller.sessionWindow.level, .normal)
        }
    }

    func testMarkdownDirtyStateOnlyClearsOnSuccessfulSaveOrExplicitReplacement() {
        let model = MarkdownPreviewModel()
        XCTAssertFalse(model.hasUnsavedChanges)
        model.source = "用户未保存的内容"
        XCTAssertTrue(model.hasUnsavedChanges)
        model.markSaved(at: URL(fileURLWithPath: "/tmp/touch-ux-document.md"))
        XCTAssertFalse(model.hasUnsavedChanges)
        model.source += "修改"
        XCTAssertTrue(model.hasUnsavedChanges)
        model.discardChanges()
        XCTAssertFalse(model.hasUnsavedChanges)
        XCTAssertEqual(model.source, "用户未保存的内容")
        model.load(content: "其他文档", from: URL(fileURLWithPath: "/tmp/touch-ux-other.md"))
        XCTAssertFalse(model.hasUnsavedChanges)
        model.source += "修改"
        XCTAssertTrue(model.hasUnsavedChanges)
        model.createDocument()
        XCTAssertFalse(model.hasUnsavedChanges)
    }

    func testTaskReadFailureCannotOverwriteStoredTasks() throws {
        let storage = UXFaultingStorage()
        let repository = DailyTaskRepository(storage: storage)
        let task = DailyTask(title: "必须保留", scheduledDate: .now)
        try repository.save(.init(tasks: [task]))
        storage.setFailures(load: true, save: false)
        let model = DailyTaskPanelModel(repository: repository)
        XCTAssertNotNil(model.persistenceError)
        var draft = DailyTaskDraft()
        draft.title = "读取失败时的新任务"
        model.add(draft)
        XCTAssertEqual(storage.saveCount, 1)
        storage.setFailures(load: false, save: false)
        model.retryPersistence()
        XCTAssertEqual(model.configuration.tasks.map(\.title), ["必须保留"])
        XCTAssertNil(model.persistenceError)
    }

    func testTaskSaveFailureKeepsChangesAndRetriesWithoutReloading() throws {
        let storage = UXFaultingStorage()
        let repository = DailyTaskRepository(storage: storage)
        let model = DailyTaskPanelModel(repository: repository)
        storage.setFailures(load: false, save: true)
        var draft = DailyTaskDraft()
        draft.title = "不能静默丢失"
        model.add(draft)
        XCTAssertTrue(model.hasUnsavedChanges)
        XCTAssertNotNil(model.persistenceError)
        model.reload()
        XCTAssertEqual(model.configuration.tasks.map(\.title), ["不能静默丢失"])
        storage.setFailures(load: false, save: false)
        model.retryPersistence()
        XCTAssertFalse(model.hasUnsavedChanges)
        XCTAssertNil(model.persistenceError)
        XCTAssertEqual(try repository.load().tasks.map(\.title), ["不能静默丢失"])
    }

    func testTIFFClipboardHistoryIsReencodedAsPNG() throws {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 3,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 8, bitsPerPixel: 32))
        let tiff = try XCTUnwrap(bitmap.tiffRepresentation)
        let png = try XCTUnwrap(ClipboardWorkspaceModel.normalizedPNGData(tiff))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(png as CFData, nil))
        XCTAssertEqual(CGImageSourceGetType(source) as String?, "public.png")
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(image.width, 2)
        XCTAssertEqual(image.height, 3)
        XCTAssertNil(ClipboardWorkspaceModel.normalizedPNGData(Data("not an image".utf8)))
    }
}

// MARK: Clipboard image preview
@MainActor
final class ClipboardImagePreviewTests: XCTestCase {
    func testProductionHistoryLoadsBoundedSummariesAndOriginalOnlyOnDemand() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let repository = try EncryptedClipboardRepository(databaseURL: directory.appendingPathComponent("history.sqlite"),
                                                        keyProvider: ClipboardUIKeyProvider())
        let originalText = String(repeating: "正文", count: 500)
        let original = try await repository.record(.text(originalText))
        try await repository.setFavorite(true, id: original.id)
        for index in 0..<45 {
            let entry = try await repository.record(.text("收藏-\(index)"))
            try await repository.setFavorite(true, id: entry.id)
        }
        let image = try await repository.record(.image(Data([1, 2, 3])))
        let model = ClipboardWorkspaceModel(repository: repository)
        let firstPage = expectation(description: "首批摘要读取完成")
        let firstObservation = model.$isLoadingHistory.dropFirst().filter { !$0 }.prefix(1).sink { _ in firstPage.fulfill() }
        model.refresh()
        await fulfillment(of: [firstPage], timeout: 5)
        withExtendedLifetime(firstObservation) {}
        XCTAssertFalse(model.isLoadingHistory)
        XCTAssertEqual(model.items.count, 40)
        XCTAssertTrue(model.items.allSatisfy { $0.content == nil })
        XCTAssertTrue(model.hasMoreHistory)
        let imageSummary = try XCTUnwrap(model.items.first { $0.id == image.id })
        let imageContent = try await model.loadContent(for: imageSummary)
        XCTAssertEqual(imageContent, .image(Data([1, 2, 3])))
        XCTAssertNil(imageSummary.content)

        let nextPage = expectation(description: "后续摘要读取完成")
        let nextObservation = model.$isLoadingHistory.dropFirst().filter { !$0 }.prefix(1).sink { _ in nextPage.fulfill() }
        model.loadMoreHistory()
        await fulfillment(of: [nextPage], timeout: 5)
        withExtendedLifetime(nextObservation) {}
        XCTAssertEqual(model.items.count, 47)
        XCTAssertFalse(model.hasMoreHistory)
        let textSummary = try XCTUnwrap(model.items.first { $0.id == original.id })
        XCTAssertEqual(textSummary.textPreview.count, 240)
        let textContent = try await model.loadContent(for: textSummary)
        XCTAssertEqual(textContent, .text(originalText))
        model.releaseCachedHistoryIfNeeded()
        XCTAssertTrue(model.items.isEmpty)
        XCTAssertNil(model.imagePreviewItem)
    }

    func testQueryChangeImmediatelyInvalidatesPreviousPagination() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let repository = try EncryptedClipboardRepository(databaseURL: directory.appendingPathComponent("history.sqlite"),
                                                        keyProvider: ClipboardUIKeyProvider())
        for index in 0..<45 { _ = try await repository.record(.text("记录-\(index)")) }
        let model = ClipboardWorkspaceModel(repository: repository)
        let ready = expectation(description: "首批历史读取完成")
        let observation = model.$isLoadingHistory.dropFirst().filter { !$0 }.prefix(1).sink { _ in ready.fulfill() }
        model.refresh()
        await fulfillment(of: [ready], timeout: 5)
        withExtendedLifetime(observation) {}
        XCTAssertTrue(model.hasMoreHistory)
        model.query = "记录-44"
        XCTAssertFalse(model.hasMoreHistory)
        XCTAssertTrue(model.items.isEmpty)
        model.loadMoreHistory()
        XCTAssertFalse(model.isLoadingHistory)
        model.releaseCachedHistoryIfNeeded()
    }

    func testThumbnailIsBoundedWithoutChangingFullImageDecode() throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 1200, height: 2400, bitsPerComponent: 8,
            bytesPerRow: 4800, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let original = try XCTUnwrap(context.makeImage())
        let encoded = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(encoded, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, original, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let thumbnail = try ClipboardImagePreviewGeometry.thumbnail(encoded as Data, maximumPixelDimension: 384)
        XCTAssertEqual(thumbnail.width, 192)
        XCTAssertEqual(thumbnail.height, 384)
        let full = try ClipboardImagePreviewGeometry.decode(encoded as Data)
        XCTAssertEqual(full.width, 1200)
        XCTAssertEqual(full.height, 2400)
    }

    func testPreviewKeepsOriginalImageAndDoesNotCopy() throws {
        let items = ClipboardWorkspaceModel.makeFixtureItems()
        let item = try XCTUnwrap(items.first { $0.entry.kind == .image })
        let model = ClipboardWorkspaceModel(fixtureItems: items)
        let selectedIndex = model.selectedIndex
        model.showImagePreview(item)
        XCTAssertEqual(model.imagePreviewItem?.id, item.id)
        XCTAssertEqual(model.imagePreviewItem?.content, item.content)
        XCTAssertNil(model.copyConfirmation)
        XCTAssertEqual(model.selectedIndex, selectedIndex)
        XCTAssertFalse(model.isMonitoring)
        model.dismissImagePreview()
        XCTAssertNil(model.imagePreviewItem)
        XCTAssertEqual(model.items.count, items.count)
    }

    func testTextDoesNotOpenImagePreview() throws {
        let items = ClipboardWorkspaceModel.makeFixtureItems()
        let text = try XCTUnwrap(items.first { $0.entry.kind == .text })
        let model = ClipboardWorkspaceModel(fixtureItems: items)
        model.showImagePreview(text)
        XCTAssertNil(model.imagePreviewItem)
    }

    func testLongImageFitsWidthWithoutShrinkingEntireHeightIntoViewport() {
        let pixels = CGSize(width: 1200, height: 24000)
        let native = ClipboardImagePreviewGeometry.nativeSize(pixels: pixels, displayScale: 2)
        let zoom = ClipboardImagePreviewGeometry.fitWidthZoom(pixels: pixels, viewportWidth: 632, displayScale: 2)
        XCTAssertEqual(native, CGSize(width: 600, height: 12000))
        XCTAssertEqual(zoom, 1)
        XCTAssertEqual(native.width * zoom, 600)
        XCTAssertGreaterThan(native.height * zoom, 600)
    }

    func testZoomAndInvalidGeometryAreBounded() {
        XCTAssertEqual(ClipboardImagePreviewGeometry.clampedZoom(100), 8)
        XCTAssertEqual(ClipboardImagePreviewGeometry.clampedZoom(0), 0.01)
        XCTAssertEqual(ClipboardImagePreviewGeometry.clampedZoom(.nan), 1)
        XCTAssertEqual(ClipboardImagePreviewGeometry.nativeSize(pixels: .zero, displayScale: 2), .zero)
        XCTAssertEqual(ClipboardImagePreviewGeometry.fitWidthZoom(pixels: .zero, viewportWidth: 600, displayScale: 2), 1)
        XCTAssertEqual(ClipboardImagePreviewGeometry.fitWidthZoom(pixels: CGSize(width: 1, height: 1), viewportWidth: 600, displayScale: 2), 8)
    }

    func testCorruptImageProducesRecoverableDecodeFailure() {
        XCTAssertThrowsError(try ClipboardImagePreviewGeometry.decode(Data("not-image".utf8)))
    }

    func testLongOriginalImageDecodesAtFullPixelDimensions() throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 160, height: 8000, bitsPerComponent: 8,
                                             bytesPerRow: 160 * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 160, height: 8000))
        let image = try XCTUnwrap(context.makeImage())
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let decoded = try ClipboardImagePreviewGeometry.decode(data as Data)
        XCTAssertEqual(decoded.width, 160)
        XCTAssertEqual(decoded.height, 8000)
    }
}

private struct ClipboardUIKeyProvider: ClipboardKeyProviding {
    private let key = SymmetricKey(size: .bits256)
    func loadOrCreateKey() throws -> SymmetricKey { key }
    func existingKey() throws -> SymmetricKey? { key }
    func deleteKey() throws {}
}
