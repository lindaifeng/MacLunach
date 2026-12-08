import AppKit
import SwiftUI
import ScreenshotFeature
import TouchFeatureAPI

enum CaptureCountdownTimeline {
    static func seconds(for delay: ScreenshotCaptureDelay) -> [Int] {
        guard delay.rawValue > 0 else { return [] }
        return Array(stride(from: delay.rawValue, through: 1, by: -1))
    }
}

@MainActor
protocol ScreenshotCaptureCountdownPresenting: AnyObject, Sendable {
    func wait(for delay: ScreenshotCaptureDelay) async throws
    func cancel()
}

/// 延时截图期间显示的轻量 HUD。
///
/// 选区层已经关闭后才显示倒计时；倒计时结束先关闭面板，再请求 XPC 立即捕获，
/// 避免 HUD 自身进入最终截图。等待使用结构化并发，Esc/停用插件取消时不会阻塞主线程。
@MainActor
final class CaptureCountdownPanel: ScreenshotCaptureCountdownPresenting {
    typealias Sleep = @Sendable (Duration) async throws -> Void

    private let sleep: Sleep
    private var panel: NSPanel?
    private var label: NSTextField?
    private var activeTask: Task<Void, any Error>?
    private var keyMonitor: Any?
    private var inactiveEscapeHotKey: GlobalHotKeyController?

    init(sleep: @escaping Sleep = { try await Task.sleep(for: $0) }) {
        self.sleep = sleep
    }

    func wait(for delay: ScreenshotCaptureDelay) async throws {
        let values = CaptureCountdownTimeline.seconds(for: delay)
        guard !values.isEmpty else { return }

        cancel()
        showPanel(initialValue: values[0])

        let sleep = self.sleep
        let task = Task { @MainActor [weak self] in
            for value in values {
                try Task.checkCancellation()
                self?.update(value)
                try await sleep(.seconds(1))
            }
        }
        activeTask = task

        do {
            try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                Task { @MainActor [weak self] in self?.cancel() }
            }
            finish()
        } catch {
            finish()
            throw error
        }
    }

    func cancel() {
        activeTask?.cancel()
        activeTask = nil
        closePanel()
    }

    private func showPanel(initialValue: Int) {
        let size = CGSize(width: 196, height: 116)
        let screenFrame = TouchScreenPlacement.mouseScreen?.visibleFrame
            ?? CGRect(x: 0, y: 0, width: 800, height: 600)
        let origin = CGPoint(
            x: screenFrame.midX - size.width / 2,
            y: screenFrame.midY - size.height / 2
        )
        let panel = CaptureCountdownNSPanel(
            contentRect: CGRect(origin: origin, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.identifier = NSUserInterfaceItemIdentifier("screenshot.capture.countdown")
        panel.setAccessibilityIdentifier("screenshot.capture.countdown")
        panel.setAccessibilityLabel("延时截图倒计时")
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true

        let effect = NSVisualEffectView(frame: CGRect(origin: .zero, size: size))
        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 18
        effect.layer?.masksToBounds = true

        let label = NSTextField(labelWithString: String(initialValue))
        label.identifier = NSUserInterfaceItemIdentifier("screenshot.capture.countdown.value")
        label.setAccessibilityIdentifier("screenshot.capture.countdown.value")
        label.setAccessibilityLabel("剩余秒数")
        label.font = .monospacedDigitSystemFont(ofSize: 58, weight: .semibold)
        label.textColor = .white
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(label)

        let hint = NSTextField(labelWithString: "按 Esc 取消")
        hint.font = .systemFont(ofSize: 12, weight: .medium)
        hint.textColor = .secondaryLabelColor
        hint.alignment = .center
        hint.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(hint)

        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: effect.centerXAnchor),
            label.topAnchor.constraint(equalTo: effect.topAnchor, constant: 12),
            hint.centerXAnchor.constraint(equalTo: effect.centerXAnchor),
            hint.bottomAnchor.constraint(equalTo: effect.bottomAnchor, constant: -11)
        ])

        panel.contentView = effect
        self.panel = panel
        self.label = label
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53 else { return event }
            Task { @MainActor [weak self] in self?.cancel() }
            return nil
        }
        if !NSApp.isActive,
           ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil,
           NSClassFromString("XCTestCase") == nil {
            let hotKey = GlobalHotKeyController(identifier: 9_904)
            try? hotKey.start(shortcut: .init(modifiers: [], key: "escape")) { [weak self] _ in
                self?.cancel()
            }
            inactiveEscapeHotKey = hotKey
        }
        panel.orderFrontRegardless()
        panel.makeKey()
    }

    private func update(_ value: Int) {
        label?.stringValue = String(value)
        label?.setAccessibilityValue("剩余 \(value) 秒")
    }

    private func finish() {
        activeTask = nil
        closePanel()
    }

    private func closePanel() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        inactiveEscapeHotKey?.stop()
        inactiveEscapeHotKey = nil
        panel?.orderOut(nil)
        panel = nil
        label = nil
    }
}

private final class CaptureCountdownNSPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class TouchFeedbackHUD {
    static let shared = TouchFeedbackHUD()

    private var panel: NSPanel?
    private var dismissTask: Task<Void, Never>?
    private var clickHandler: (() -> Void)?

    private init() {}

    func show(
        symbolName: String? = nil,
        symbolColor: NSColor? = nil,
        message: String,
        actionTitle: String? = nil,
        duration: TimeInterval = 2.2,
        action: (() -> Void)? = nil
    ) {
        dismissTask?.cancel()
        dismissTask = nil
        closePanel()

        self.clickHandler = action

        let paddingH: CGFloat = 18
        let iconSize: CGFloat = 16
        let iconSpacing: CGFloat = 10
        let totalHeight: CGFloat = 42

        let label = NSTextField(labelWithString: message)
        label.font = .systemFont(ofSize: 13.5, weight: .semibold)
        label.textColor = NSColor(white: 0.98, alpha: 1.0)
        label.sizeToFit()

        var totalWidth = paddingH * 2 + label.frame.width
        if symbolName != nil {
            totalWidth += iconSize + iconSpacing
        }

        var actionLabel: NSTextField?
        var chevronView: NSImageView?
        if let actionTitle {
            let act = NSTextField(labelWithString: actionTitle)
            act.font = .systemFont(ofSize: 12.5, weight: .semibold)
            act.textColor = ScreenshotChromePalette.hudAccent
            act.sizeToFit()
            actionLabel = act
            totalWidth += act.frame.width + 12

            if let chevron = NSImage(systemSymbolName: "chevron.forward", accessibilityDescription: nil) {
                let config = NSImage.SymbolConfiguration(pointSize: 11, weight: .bold)
                let configured = chevron.withSymbolConfiguration(config) ?? chevron
                let iv = NSImageView(image: configured)
                iv.contentTintColor = ScreenshotChromePalette.hudAccent.withAlphaComponent(0.8)
                chevronView = iv
                totalWidth += 14
            }
        }

        totalWidth = max(totalWidth, 140)
        let size = CGSize(width: totalWidth, height: totalHeight)

        let shadowMargin: CGFloat = 16
        let windowSize = CGSize(width: size.width + shadowMargin * 2, height: size.height + shadowMargin * 2)

        let screenFrame = TouchScreenPlacement.mouseScreen?.visibleFrame
            ?? CGRect(x: 0, y: 0, width: 800, height: 600)
        let origin = CGPoint(
            x: screenFrame.midX - windowSize.width / 2,
            y: screenFrame.maxY - windowSize.height - 40
        )

        let panel = NSPanel(
            contentRect: CGRect(origin: origin, size: windowSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.identifier = NSUserInterfaceItemIdentifier("touch.feedback.hud")
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        // 彻底关闭系统矩形窗口阴影，杜绝四个角出现方形暗角
        panel.hasShadow = false
        panel.ignoresMouseEvents = (action == nil)

        // 统一锁定深色外观，杜绝浅色系统下毛玻璃变浅灰导致的白底白字
        panel.appearance = NSAppearance(named: .darkAqua)

        let container = NSView(frame: CGRect(origin: .zero, size: windowSize))
        container.wantsLayer = true

        // 胶囊宿主视图：根据胶囊精确圆角生成真实平滑阴影
        let capsuleHost = NSView(frame: CGRect(x: shadowMargin, y: shadowMargin, width: size.width, height: size.height))
        capsuleHost.wantsLayer = true
        capsuleHost.layer?.shadowColor = NSColor.black.cgColor
        capsuleHost.layer?.shadowOpacity = 0.35
        capsuleHost.layer?.shadowRadius = 12
        capsuleHost.layer?.shadowOffset = CGSize(width: 0, height: -3)
        capsuleHost.layer?.shadowPath = CGPath(
            roundedRect: CGRect(origin: .zero, size: size),
            cornerWidth: totalHeight / 2,
            cornerHeight: totalHeight / 2,
            transform: nil
        )

        let effect = NSVisualEffectView(frame: CGRect(origin: .zero, size: size))
        effect.appearance = NSAppearance(named: .darkAqua)
        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = totalHeight / 2
        effect.layer?.masksToBounds = true
        effect.layer?.borderWidth = 0.8
        effect.layer?.borderColor = NSColor(white: 1.0, alpha: 0.22).cgColor

        // 在毛玻璃上叠加一层高纯度黑曜岩半透明底色，确保高对比度
        let tintLayer = CALayer()
        tintLayer.frame = CGRect(origin: .zero, size: size)
        tintLayer.backgroundColor = ScreenshotChromePalette.hudSurface.withAlphaComponent(0.78).cgColor
        effect.layer?.insertSublayer(tintLayer, at: 0)

        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.spacing = iconSpacing
        stack.alignment = .centerY
        stack.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(stack)

        if let symbolName,
           let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil) {
            let config = NSImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
            let configuredImage = image.withSymbolConfiguration(config) ?? image
            let iconView = NSImageView(image: configuredImage)
            iconView.contentTintColor = symbolColor ?? NSColor(white: 0.95, alpha: 1.0)
            stack.addArrangedSubview(iconView)
        }

        stack.addArrangedSubview(label)

        if let actionLabel {
            stack.addArrangedSubview(actionLabel)
        }
        if let chevronView {
            stack.addArrangedSubview(chevronView)
        }

        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: effect.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: effect.centerYAnchor)
        ])

        if action != nil {
            let button = NSButton(frame: CGRect(origin: .zero, size: size))
            button.isTransparent = true
            button.target = self
            button.action = #selector(handleHUDClick)
            effect.addSubview(button)
        }

        capsuleHost.addSubview(effect)
        container.addSubview(capsuleHost)
        panel.contentView = container
        panel.alphaValue = 0
        panel.orderFrontRegardless()

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            panel.animator().alphaValue = 1
        }

        self.panel = panel

        dismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.dismiss()
        }
    }

    @objc private func handleHUDClick() {
        let action = clickHandler
        dismiss()
        action?()
    }

    func dismiss() {
        dismissTask?.cancel()
        dismissTask = nil
        guard let panel else { return }
        self.panel = nil
        self.clickHandler = nil
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.22
            panel.animator().alphaValue = 0
        }, completionHandler: {
            panel.orderOut(nil)
        })
    }

    private func closePanel() {
        panel?.orderOut(nil)
        panel = nil
        clickHandler = nil
    }
}

@MainActor
func presentTextCaptureErrorHUD(_ error: Error) {
    if let captureError = error as? ScreenTextCaptureError {
        switch captureError {
        case .cancelled:
            return
        case .permissionRequired:
            TouchFeedbackHUD.shared.show(
                symbolName: "lock.fill",
                symbolColor: ScreenshotChromePalette.hudWarn,
                message: "需要屏幕录制权限",
                actionTitle: "前往设置",
                duration: 3.2,
                action: {
                    NotificationCenter.default.post(
                        name: .openTouchSettings,
                        object: TouchSettingsDestination(section: .permissions)
                    )
                }
            )
        case .noText:
            TouchFeedbackHUD.shared.show(
                symbolName: "text.viewfinder",
                symbolColor: NSColor(white: 0.85, alpha: 1.0),
                message: "未识别到文字",
                duration: 1.8
            )
        case .busy:
            TouchFeedbackHUD.shared.show(
                symbolName: "clock.arrow.circlepath",
                symbolColor: ScreenshotChromePalette.hudAccent,
                message: "已有截图任务进行中",
                duration: 1.8
            )
        case .timedOut:
            TouchFeedbackHUD.shared.show(
                symbolName: "exclamationmark.circle.fill",
                symbolColor: ScreenshotChromePalette.hudWarn,
                message: "识别超时，请重试",
                duration: 2.0
            )
        case let .unavailable(message):
            TouchFeedbackHUD.shared.show(
                symbolName: "exclamationmark.triangle.fill",
                symbolColor: ScreenshotChromePalette.hudWarn,
                message: message,
                duration: 2.2
            )
        }
    } else {
        TouchFeedbackHUD.shared.show(
            symbolName: "exclamationmark.triangle.fill",
            symbolColor: ScreenshotChromePalette.hudWarn,
            message: error.localizedDescription,
            duration: 2.2
        )
    }
}

@MainActor
protocol ScreenshotPreparationPresenting: AnyObject {
    func show(onCancel: @escaping @MainActor () -> Void)
    func hide()
}

/// 独立会话的非激活准备提示；标题同时用于 ScreenCaptureKit 的窗口排除。
@MainActor
final class CapturePreparationPanel: ScreenshotPreparationPresenting {
    private var panel: NSPanel?
    private var keyMonitor: Any?
    private var escapeHotKey: GlobalHotKeyController?

    func show(onCancel: @escaping @MainActor () -> Void) {
        hide()
        let cancel: @MainActor () -> Void = { [weak self] in
            self?.hide()
            onCancel()
        }
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 330, height: 76),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.title = ScreenshotSelectionContent.preparationWindowTitle
        panel.identifier = .init(ScreenshotSelectionContent.preparationWindowTitle)
        panel.setAccessibilityIdentifier(ScreenshotSelectionContent.preparationWindowTitle)
        panel.setAccessibilityLabel("正在准备截图，按 Escape 取消")
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = false
        panel.contentView = NSHostingView(rootView: CapturePreparationView(onCancel: cancel))
        TouchScreenPlacement.center(panel)
        self.panel = panel
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.keyCode == 53 else { return event }
            cancel()
            return nil
        }
        if !NSApp.isActive {
            let hotKey = GlobalHotKeyController(identifier: 9_905)
            try? hotKey.start(shortcut: .init(modifiers: [], key: "escape")) { _ in cancel() }
            escapeHotKey = hotKey
        }
        panel.orderFrontRegardless()
    }

    func hide() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        escapeHotKey?.stop()
        escapeHotKey = nil
        panel?.orderOut(nil)
        panel = nil
    }
}

private struct CapturePreparationView: View {
    @StateObject private var themeStore = ThemeStore()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let onCancel: @MainActor () -> Void

    var body: some View {
        let theme = ThemeRegistry.shared.definition(for: themeStore.theme)
        HStack(spacing: 12) {
            Image(systemName: "viewfinder")
                .font(.system(size: 24, weight: .medium))
                .foregroundStyle(theme.interactiveAccent.color)
            VStack(alignment: .leading, spacing: 4) {
                Text("正在准备截图…").font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(theme.text.primary.color)
                Text("保留原始画质 · Esc 取消").font(.system(size: 11))
                    .foregroundStyle(theme.text.secondary.color)
            }
            Spacer()
            Button("取消", action: onCancel)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(theme.text.primary.color)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(theme.shortcut.fill.color, in: RoundedRectangle(cornerRadius: theme.shortcut.cornerRadius))
                .buttonStyle(ThemePressButtonStyle(theme: theme, reduceMotion: reduceMotion))
                .accessibilityIdentifier("screenshot.preparation.cancel")
        }
        .padding(16)
        .background(PanelThemeBackground(theme: theme, reduceTransparency: reduceTransparency,
                                        themeColorOpacity: themeStore.themeColorOpacity))
        .clipShape(RoundedRectangle(cornerRadius: theme.card.cornerRadius))
        .preferredColorScheme(theme.preferredColorScheme)
    }
}
