import AppKit
import SwiftUI
import Carbon
import CoreGraphics
import Foundation
import TouchCore
import TouchFeatureAPI

enum LauncherShortcutPreferences {
    static let defaultShortcut = TouchFeatureAPI.KeyboardShortcut(modifiers: [.option], key: "space")
    private static let storageKey = "launcher.global-shortcut.v1"

    static func load(defaults: UserDefaults = .standard) -> TouchFeatureAPI.KeyboardShortcut {
        guard let data = defaults.data(forKey: storageKey),
              let shortcut = try? JSONDecoder().decode(TouchFeatureAPI.KeyboardShortcut.self, from: data),
              shortcut.modifiers.count == 1,
              !shortcut.key.isEmpty else {
            return defaultShortcut
        }
        return shortcut
    }

    static func save(_ shortcut: TouchFeatureAPI.KeyboardShortcut, defaults: UserDefaults = .standard, notifies: Bool = true) {
        guard shortcut.modifiers.count == 1,
              !shortcut.key.isEmpty,
              let data = try? JSONEncoder().encode(shortcut) else { return }
        defaults.set(data, forKey: storageKey)
        if notifies { NotificationCenter.default.post(name: .launcherShortcutDidChange, object: shortcut) }
    }
}

enum GlobalHotKeyError: LocalizedError, Equatable {
    case conflictWithSystemOrOtherApp
    case handlerInstallationFailed(OSStatus)
    case registrationFailed(OSStatus)
    case invalidMapping

    var errorDescription: String? {
        switch self {
        case .conflictWithSystemOrOtherApp:
            return "该快捷键已被系统或其他应用占用，请更换快捷键"
        case let .handlerInstallationFailed(status):
            return "全局快捷键事件监听安装失败（错误码：\(status)）"
        case let .registrationFailed(status):
            return "全局快捷键注册失败（错误码：\(status)）"
        case .invalidMapping:
            return "该按键组合暂不支持设置为全局快捷键"
        }
    }
}

extension Notification.Name {
    static let launcherShortcutDidChange = Notification.Name("me.touch.launcher-shortcut-did-change")
}

enum GlobalHotKeyEventTiming {
    static func isFresh(timestamp: TimeInterval, now: TimeInterval, maximumAge: TimeInterval = 0.5) -> Bool {
        timestamp.isFinite && now.isFinite && timestamp > 0 && now >= timestamp && now - timestamp <= maximumAge
    }
}

@MainActor
final class GlobalHotKeyController {
    static var onExpired: (@MainActor () -> Void)?
    private static let hotKeySignature = OSType(0x544F5543)
    private let identifier: UInt32
    nonisolated(unsafe) private var eventHandler: EventHandlerRef?
    nonisolated(unsafe) private var hotKey: EventHotKeyRef?
    private(set) var registeredShortcut: TouchFeatureAPI.KeyboardShortcut?
    private var onPress: (@MainActor (_ triggerDisplayID: UInt32?) -> Void)?

    init(identifier: UInt32 = 1) {
        self.identifier = identifier
    }

    deinit {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        if let eventHandler { RemoveEventHandler(eventHandler) }
    }

    func start(
        shortcut: TouchFeatureAPI.KeyboardShortcut,
        onPress: @escaping @MainActor (_ triggerDisplayID: UInt32?) -> Void
    ) throws {
        if registeredShortcut == shortcut {
            self.onPress = onPress
            return
        }

        let value: CarbonHotKeyValue
        do {
            value = try HotKeyMapping.carbonValue(for: shortcut)
        } catch {
            throw GlobalHotKeyError.invalidMapping
        }
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let needsHandler = eventHandler == nil
        let installStatus = needsHandler ? InstallEventHandler(
            GetEventDispatcherTarget(),
            Self.handleHotKey,
            1,
            &eventType,
            Unmanaged.passUnretained(self).toOpaque(),
            &eventHandler
        ) : noErr
        guard installStatus == noErr else {
            throw GlobalHotKeyError.handlerInstallationFailed(installStatus)
        }

        let hotKeyIdentifier = EventHotKeyID(signature: Self.hotKeySignature, id: identifier)
        var replacement: EventHotKeyRef?
        let registerStatus = RegisterEventHotKey(value.keyCode, value.modifiers, hotKeyIdentifier, GetEventDispatcherTarget(), 0, &replacement)
        guard registerStatus == noErr else {
            if needsHandler, let eventHandler {
                RemoveEventHandler(eventHandler)
                self.eventHandler = nil
            }
            if registerStatus == OSStatus(eventHotKeyExistsErr) {
                throw GlobalHotKeyError.conflictWithSystemOrOtherApp
            } else {
                throw GlobalHotKeyError.registrationFailed(registerStatus)
            }
        }
        // 新组合注册成功才释放旧绑定。失败时旧键及其回调保持可用。
        if let hotKey { UnregisterEventHotKey(hotKey) }
        hotKey = replacement
        registeredShortcut = shortcut
        self.onPress = onPress
    }

    func stop() {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        if let eventHandler { RemoveEventHandler(eventHandler) }
        hotKey = nil
        eventHandler = nil
        onPress = nil
        registeredShortcut = nil
    }

    private static let handleHotKey: EventHandlerUPP = { _, event, userData in
        guard let userData else { return noErr }
        let controller = Unmanaged<GlobalHotKeyController>.fromOpaque(userData).takeUnretainedValue()

        // Every controller listens for the same kEventHotKeyPressed event
        // class on the application target. Read the event's identifier before
        // dispatching so pressing one shortcut cannot trigger all actions.
        var hotKeyIdentifier = EventHotKeyID()
        let parameterStatus = GetEventParameter(
            event,
            EventParamName(kEventParamDirectObject),
            EventParamType(typeEventHotKeyID),
            nil,
            MemoryLayout<EventHotKeyID>.size,
            nil,
            &hotKeyIdentifier
        )
        guard parameterStatus == noErr,
              hotKeyIdentifier.signature == GlobalHotKeyController.hotKeySignature,
              hotKeyIdentifier.id == controller.identifier else {
            // Other controllers listen on the same target. Let the event
            // continue through the handler chain until its owner sees it.
            return OSStatus(eventNotHandledErr)
        }

        // 必须在 Carbon 回调收到按键的这一刻冻结显示器。若等到主线程 Task
        // 执行、应用激活或截图内容枚举后才读取，macOS 可能已经把 main/key
        // screen 切回内建屏，导致外接屏上的快捷键错误地显示在主屏。
        let triggerDisplayID = GlobalHotKeyController.currentPointerDisplayID()
        let timestamp = GetEventTime(event)
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                guard GlobalHotKeyEventTiming.isFresh(timestamp: timestamp, now: GetCurrentEventTime()) else {
                    GlobalHotKeyController.onExpired?()
                    return
                }
                controller.onPress?(triggerDisplayID)
            }
        } else {
            // 使用 DispatchQueue.main.async 显式唤醒睡眠在 mach_msg2_trap 的主线程 RunLoop，
            // 避免纯 Swift Concurrency Task 丢失 Mach Port 唤醒信号导致后台 1-2 秒延迟或不响应
            DispatchQueue.main.async {
                guard GlobalHotKeyEventTiming.isFresh(timestamp: timestamp, now: GetCurrentEventTime()) else {
                    GlobalHotKeyController.onExpired?()
                    return
                }
                controller.onPress?(triggerDisplayID)
            }
        }
        return noErr
    }

    nonisolated static func displayID(
        atQuartzPoint point: CGPoint
    ) -> UInt32? {
        var displayID = CGDirectDisplayID()
        var displayCount: UInt32 = 0
        let result = CGGetDisplaysWithPoint(
            point,
            1,
            &displayID,
            &displayCount
        )
        if result == .success, displayCount > 0 {
            return displayID
        }

        // 边缘贴边容差处理：若多屏边缘或外接屏缝隙未精确命中，通过在线屏幕列表做外扩判定与就近吸附
        var onlineCount: UInt32 = 0
        CGGetOnlineDisplayList(0, nil, &onlineCount)
        guard onlineCount > 0 else { return nil }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(onlineCount))
        CGGetOnlineDisplayList(onlineCount, &displays, &onlineCount)

        for d in displays {
            let bounds = CGDisplayBounds(d)
            if bounds.insetBy(dx: -4, dy: -4).contains(point) {
                return d
            }
        }

        var closestID: CGDirectDisplayID?
        var minDistance = CGFloat.greatestFiniteMagnitude
        for d in displays {
            let bounds = CGDisplayBounds(d)
            let dx = bounds.midX - point.x
            let dy = bounds.midY - point.y
            let dist = dx * dx + dy * dy
            if dist < minDistance {
                minDistance = dist
                closestID = d
            }
        }
        return closestID
    }

    private nonisolated static func currentPointerDisplayID() -> UInt32? {
        if let point = CGEvent(source: nil)?.location,
           let id = displayID(atQuartzPoint: point) {
            return id
        }
        return nil
    }
}

@MainActor
final class ShortcutFeedbackPresenter {
    private var panel: NSPanel?
    private var dismissal: Task<Void, Never>?

    func show(message: String, theme: ThemeDefinition, action: (() -> Void)? = nil) {
        dismiss()
        let area = TouchScreenPlacement.mouseScreen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? .init(x: 0, y: 0, width: 800, height: 600)
        let size = CGSize(width: min(420, max(240, area.width - 24)), height: min(144, area.height))
        let panel = ShortcutFeedbackPanel(contentRect: .init(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = true
        panel.level = .floating; panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = NSHostingView(rootView: ShortcutFeedbackView(message: message, theme: theme, close: { [weak self] in self?.dismiss() }, action: action.map { callback in { [weak self] in self?.dismiss(); callback() } }))
        panel.setFrameOrigin(.init(x: area.maxX - size.width - 12, y: area.maxY - size.height - 12))
        self.panel = panel
        panel.orderFrontRegardless()
        dismissal = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(action == nil ? 3 : 8)) } catch { return }
            self?.dismiss()
        }
    }

    func dismiss() { dismissal?.cancel(); dismissal = nil; panel?.orderOut(nil); panel = nil }
}

private final class ShortcutFeedbackPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private struct ShortcutFeedbackView: View {
    let message: String
    let theme: ThemeDefinition
    let close: () -> Void
    let action: (() -> Void)?
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("快捷键提示", systemImage: "keyboard")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Button(action: close) { Image(systemName: "xmark").font(.system(size: 11, weight: .semibold)) }
                    .buttonStyle(ThemePressButtonStyle(theme: theme, reduceMotion: reduceMotion))
                    .accessibilityLabel("关闭快捷键提示")
            }
            Text(message).font(.system(size: 12)).lineLimit(3).fixedSize(horizontal: false, vertical: true)
            if let action {
                Button("前往快捷键设置", action: action)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(theme.accent.color)
                    .buttonStyle(ThemePressButtonStyle(theme: theme, reduceMotion: reduceMotion))
            }
        }
        .foregroundStyle(theme.text.primary.color)
        .padding(16).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background { GlassBackground(theme: theme, reduceTransparency: reduceTransparency) }
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .accessibilityElement(children: .contain)
    }
}
