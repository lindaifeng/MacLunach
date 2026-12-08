import AppKit
import SwiftUI
import TouchCore
import TouchFeatureAPI

@MainActor
private final class KeyEventRecordingMonitor: ObservableObject {
    private static weak var activeMonitor: KeyEventRecordingMonitor?

    @Published private(set) var isRecording = false
    nonisolated(unsafe) private var keyMonitor: Any?
    nonisolated(unsafe) private var mouseMonitor: Any?
    nonisolated(unsafe) private var observerTokens: [NSObjectProtocol] = []

    deinit {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        for token in observerTokens {
            NotificationCenter.default.removeObserver(token)
        }
    }

    func toggle(handler: @escaping (NSEvent) -> Bool) {
        if isRecording {
            stop()
        } else {
            start(handler: handler)
        }
    }

    func start(handler: @escaping (NSEvent) -> Bool) {
        Self.activeMonitor?.stop()
        stop()
        Self.activeMonitor = self
        isRecording = true
        let targetWindow = NSApp.keyWindow

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak targetWindow] event in
            guard let self, self.isRecording else { return event }
            if let targetWindow, (!targetWindow.isVisible || !targetWindow.isKeyWindow || event.window !== targetWindow) {
                Task { @MainActor [weak self] in self?.stop() }
                return event
            }
            if event.keyCode == 53 {
                Task { @MainActor [weak self] in self?.stop() }
                return nil
            }
            let consumed = handler(event)
            return consumed ? nil : event
        }

        let center = NotificationCenter.default
        observerTokens.append(
            center.addObserver(
                forName: NSApplication.willResignActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.stop()
                }
            }
        )
        for name in [NSWindow.willCloseNotification, NSWindow.didResignKeyNotification] {
            observerTokens.append(
                center.addObserver(
                    forName: name,
                    object: targetWindow,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.stop()
                    }
                }
            )
        }
    }

    func stop() {
        isRecording = false
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        if let mouseMonitor {
            NSEvent.removeMonitor(mouseMonitor)
            self.mouseMonitor = nil
        }
        for token in observerTokens {
            NotificationCenter.default.removeObserver(token)
        }
        observerTokens.removeAll()
        if Self.activeMonitor === self {
            Self.activeMonitor = nil
        }
    }
}

struct ShortcutRecorderView: View {
    var title = "快捷键"
    var detail: String?
    var requiresExactlyOneModifier = false
    var allowedModifierCounts: ClosedRange<Int>?
    var emptyTitle = "未设置"
    let shortcut: TouchFeatureAPI.KeyboardShortcut
    let errorMessage: String?
    let theme: ThemeDefinition
    var onClear: (() -> Void)?
    let onCapture: (TouchFeatureAPI.KeyboardShortcut) -> Void

    @StateObject private var recorder = KeyEventRecordingMonitor()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(theme.text.primary.color)
                    if recorder.isRecording || detail != nil {
                        Text(recorder.isRecording ? recordingHint : detail ?? "")
                            .font(.system(size: 11))
                            .foregroundStyle(theme.text.secondary.color)
                    }
                }
                Spacer()
                HStack(spacing: 6) {
                    if !shortcut.key.isEmpty, let onClear {
                        Button(action: {
                            recorder.stop()
                            onClear()
                        }) {
                            Image(systemName: "xmark")
                                .font(.system(size: 10.5, weight: .bold))
                                .foregroundStyle(theme.text.weak.color)
                                .frame(width: 26, height: 26)
                                .background(
                                    theme.shortcut.fill.color,
                                    in: RoundedRectangle(
                                        cornerRadius: theme.shortcut.cornerRadius,
                                        style: .continuous
                                    )
                                )
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("清除\(title)")
                    }

                    Button(recorder.isRecording ? "请按下组合键…" : shortcutButtonTitle) {
                        recorder.toggle { event in
                            guard let captured = TouchFeatureAPI.KeyboardShortcut(
                                globalEvent: event,
                                allowedModifierCounts: effectiveModifierCounts
                            ), (try? HotKeyMapping.carbonValue(for: captured)) != nil else {
                                return true
                            }
                            Task { @MainActor in
                                onCapture(captured)
                                recorder.stop()
                            }
                            return true
                        }
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(recorder.isRecording ? theme.interactiveAccent.color : theme.shortcut.text.color)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                    .background(
                        recorder.isRecording ? theme.interactiveAccent.color.opacity(0.14) : theme.shortcut.fill.color,
                        in: RoundedRectangle(cornerRadius: theme.shortcut.cornerRadius, style: .continuous)
                    )
                    .overlay {
                        RoundedRectangle(cornerRadius: theme.shortcut.cornerRadius, style: .continuous)
                            .stroke(recorder.isRecording ? theme.interactiveAccent.color.opacity(0.7) : theme.shortcut.border.color, lineWidth: 1)
                    }
                    .buttonStyle(ThemePressButtonStyle(theme: theme, reduceMotion: reduceMotion))
                    .accessibilityIdentifier("settings.shortcut-recorder")
                }
            }
            if let errorMessage {
                Text(errorMessage)
                    .font(.system(size: 11))
                    .foregroundStyle(theme.text.failure.color)
            }
        }
        .onDisappear { recorder.stop() }
    }

    private var recordingHint: String {
        if effectiveModifierCounts == 1...1 {
            return "请按下一个修饰键与一个主键，Esc 取消。"
        }
        if effectiveModifierCounts == 1...2 {
            return "请按下一至两个修饰键与一个主键，Esc 取消。"
        }
        return "快捷键需包含 Command、Option、Control 或 Shift，Esc 取消。"
    }

    private var effectiveModifierCounts: ClosedRange<Int> {
        allowedModifierCounts ?? (requiresExactlyOneModifier ? 1...1 : 1...4)
    }

    private var shortcutButtonTitle: String {
        shortcut.key.isEmpty ? emptyTitle : shortcut.displayValue
    }
}

private extension TouchFeatureAPI.KeyboardShortcut {
    init?(globalEvent event: NSEvent, allowedModifierCounts: ClosedRange<Int>) {
        var modifiers: Set<Modifier> = []
        if event.modifierFlags.contains(.command) { modifiers.insert(.command) }
        if event.modifierFlags.contains(.option) { modifiers.insert(.option) }
        if event.modifierFlags.contains(.control) { modifiers.insert(.control) }
        if event.modifierFlags.contains(.shift) { modifiers.insert(.shift) }
        guard allowedModifierCounts.contains(modifiers.count) else { return nil }
        let key: String
        if event.keyCode == 49 {
            key = "space"
        } else if let characters = event.charactersIgnoringModifiers,
                  let character = characters.first,
                  !character.isWhitespace {
            key = String(character)
        } else {
            return nil
        }
        self.init(modifiers: modifiers, key: key)
    }
}

struct SingleKeyRecorderView: View {
    var title = "功能键位"
    let shortcut: TouchFeatureAPI.KeyboardShortcut
    let errorMessage: String?
    let theme: ThemeDefinition
    let onCapture: (TouchFeatureAPI.KeyboardShortcut) -> Void

    @StateObject private var recorder = KeyEventRecordingMonitor()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(theme.text.primary.color)
                    Text(recorder.isRecording ? "请按下一个字母、数字或符号键，Esc 取消。" : "启动器打开且搜索框为空时，按此键直接执行。")
                        .font(.system(size: 11))
                        .foregroundStyle(theme.text.secondary.color)
                }
                Spacer()
                Button(recorder.isRecording ? "请按键…" : shortcut.key.uppercased()) {
                    recorder.toggle { event in
                        let blockedModifiers: NSEvent.ModifierFlags = [.command, .option, .control]
                        guard event.modifierFlags.intersection(blockedModifiers).isEmpty,
                              let characters = event.charactersIgnoringModifiers,
                              let character = characters.first,
                              Self.isValidSingleKeyCharacter(character) else {
                            return true
                        }
                        Task { @MainActor in
                            onCapture(.init(modifiers: [], key: String(character).lowercased()))
                            recorder.stop()
                        }
                        return true
                    }
                }
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(recorder.isRecording ? theme.interactiveAccent.color : theme.shortcut.text.color)
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .background(
                    recorder.isRecording ? theme.interactiveAccent.color.opacity(0.14) : theme.shortcut.fill.color,
                    in: RoundedRectangle(cornerRadius: theme.shortcut.cornerRadius, style: .continuous)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: theme.shortcut.cornerRadius, style: .continuous)
                        .stroke(recorder.isRecording ? theme.interactiveAccent.color.opacity(0.7) : theme.shortcut.border.color, lineWidth: 1)
                }
                .buttonStyle(ThemePressButtonStyle(theme: theme, reduceMotion: reduceMotion))
                .accessibilityIdentifier("settings.single-key-recorder")
            }
            if let errorMessage {
                Text(errorMessage)
                    .font(.system(size: 11))
                    .foregroundStyle(theme.text.failure.color)
            }
        }
        .onDisappear { recorder.stop() }
    }

    private static func isValidSingleKeyCharacter(_ character: Character) -> Bool {
        guard character.unicodeScalars.count == 1,
              let scalar = character.unicodeScalars.first else {
            return false
        }
        // 仅允许可见 ASCII 字母、数字与常见标点，排除空格、退格(0x7F)、控制字符及 F1/方向键等私用区键值。
        return scalar.value >= 0x21 && scalar.value <= 0x7E
    }
}

struct ShortcutEditorView: View {
    @EnvironmentObject private var featureStore: FeatureAreaStore
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.dismiss) private var dismiss
    @State private var errorMessage: String?
    let featureID: String

    private var theme: ThemeDefinition {
        ThemeRegistry.shared.definition(for: themeStore.theme)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("修改快捷键")
                .font(.system(size: 18, weight: .semibold))
            SingleKeyRecorderView(
                shortcut: featureStore.shortcut(for: featureID),
                errorMessage: errorMessage,
                theme: theme
            ) { shortcut in
                errorMessage = featureStore.updateShortcut(shortcut, for: featureID)
                if errorMessage == nil { dismiss() }
            }
            Button("取消", action: dismiss.callAsFunction)
                .foregroundStyle(theme.text.secondary.color)
                .keyboardShortcut(.cancelAction)
        }
        .padding(24)
        .frame(width: 340)
    }
}
