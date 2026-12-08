import AppKit
import SwiftUI

struct GlassBackground: NSViewRepresentable {
    let theme: ThemeDefinition
    let reduceTransparency: Bool
    let themeColorOpacity: Double

    init(
        theme: ThemeDefinition,
        reduceTransparency: Bool,
        themeColorOpacity: Double = 1
    ) {
        self.theme = theme
        self.reduceTransparency = reduceTransparency
        self.themeColorOpacity = themeColorOpacity
    }

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.blendingMode = .behindWindow
        view.state = .active
        view.isEmphasized = true
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.material = reduceTransparency ? .windowBackground : material
        let effectiveOpacity = max(0.32, themeColorOpacity)
        view.alphaValue = reduceTransparency
            ? 1
            : theme.panel.effectOpacity * effectiveOpacity
    }

    private var material: NSVisualEffectView.Material {
        switch theme.panel.material {
        case .underWindowBackground: .underWindowBackground
        case .popover: .popover
        case .hudWindow: .hudWindow
        case .sidebar: .sidebar
        }
    }
}

struct PanelThemeBackground: View {
    let theme: ThemeDefinition
    let reduceTransparency: Bool
    let themeColorOpacity: Double
    /// 是否自带背后模糊。已单独叠加 `GlassBackground` 的调用方传 false。
    let includesBlur: Bool
    /// 窗口色之下的实色垫底强度，保证功能面板文字不被背后内容干扰。
    let underlay: Double

    init(
        theme: ThemeDefinition,
        reduceTransparency: Bool,
        themeColorOpacity: Double = 1,
        includesBlur: Bool = true,
        underlay: Double = 0.4
    ) {
        self.theme = theme
        self.reduceTransparency = reduceTransparency
        self.themeColorOpacity = themeColorOpacity
        self.includesBlur = includesBlur
        self.underlay = underlay
    }

    var body: some View {
        ZStack {
            if reduceTransparency {
                theme.panel.fallback.color
            } else {
                if includesBlur {
                    GlassBackground(
                        theme: theme,
                        reduceTransparency: false,
                        themeColorOpacity: themeColorOpacity
                    )
                }
                theme.panel.fallback.color.opacity(max(0.28, underlay * themeColorOpacity))
                theme.panel.gradient.gradient.opacity(themeColorOpacity)
                theme.panel.tint.color.opacity(themeColorOpacity)
            }

            RadialGradient(
                colors: [theme.panel.reflection.color, .clear],
                center: .topTrailing,
                startRadius: 0,
                endRadius: 420
            )
            .opacity(reduceTransparency ? 1 : themeColorOpacity)
        }
        .allowsHitTesting(false)
    }
}

struct FeatureWorkspaceBackground: View {
    let theme: ThemeDefinition
    let reduceTransparency: Bool
    let themeColorOpacity: Double

    var body: some View {
        ZStack {
            GlassBackground(
                theme: theme,
                reduceTransparency: reduceTransparency,
                themeColorOpacity: themeColorOpacity
            )
            PanelThemeBackground(
                theme: theme,
                reduceTransparency: reduceTransparency,
                themeColorOpacity: themeColorOpacity,
                includesBlur: false
            )
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// 翻译与文字识别共用的文字工作台背景。
///
/// 参考工作台的主体不是从亮灰过渡到近黑，而是稳定在约 `#424242` 的
/// 中性石墨表面。这里仍从石墨主题的面板令牌取色，再用极轻的中性遮罩
/// 把明度收敛到参考范围；不为翻译或 OCR 另起一套硬编码颜色。其他主题
/// 仍完全沿用各自的材质与颜色令牌。
struct TextWorkflowWorkspaceBackground: View {
    let theme: ThemeDefinition
    let reduceTransparency: Bool
    let themeColorOpacity: Double

    var body: some View {
        ZStack {
            FeatureWorkspaceBackground(
                theme: theme,
                reduceTransparency: reduceTransparency,
                themeColorOpacity: themeColorOpacity
            )
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

extension ThemeDefinition {
    var preferredColorScheme: ColorScheme? {
        id.isDark ? .dark : .light
    }
}

/// 所有由用户主动触发的窗口统一跟随触发瞬间鼠标所在的显示器。
///
/// 不使用 `NSScreen.main`：它代表带菜单栏的主显示器，并不代表用户当前正在操作的显示器。
@MainActor
enum TouchScreenPlacement {
    /// 由全局快捷键回调冻结的触发屏幕。TaskLocal 会随异步截图/插件派发链路
    /// 传播，同时不会污染之后由鼠标点击打开的普通窗口。
    @TaskLocal static var hotKeyDisplayID: UInt32?

    static func screen(
        containing point: CGPoint = NSEvent.mouseLocation,
        screens: [NSScreen] = NSScreen.screens
    ) -> NSScreen? {
        if let screen = screen(displayID: hotKeyDisplayID, screens: screens) {
            return screen
        }
        if let matched = screens.first(where: { $0.frame.contains(point) }) {
            return matched
        }
        if let matched = screens.first(where: { $0.frame.insetBy(dx: -4, dy: -4).contains(point) }) {
            return matched
        }
        // 若鼠标位于多显示器拼接边缘或外侧，寻找物理距离最近的屏幕，防止误判回主屏
        var closestScreen: NSScreen?
        var minDistance = CGFloat.greatestFiniteMagnitude
        for s in screens {
            let dx = s.frame.midX - point.x
            let dy = s.frame.midY - point.y
            let dist = dx * dx + dy * dy
            if dist < minDistance {
                minDistance = dist
                closestScreen = s
            }
        }
        return closestScreen ?? NSScreen.main ?? screens.first
    }

    static func screen(
        displayID: UInt32?,
        screens: [NSScreen] = NSScreen.screens
    ) -> NSScreen? {
        guard let displayID else { return nil }
        return screens.first { screen in
            guard let number = screen.deviceDescription[
                NSDeviceDescriptionKey("NSScreenNumber")
            ] as? NSNumber else {
                return false
            }
            return number.uint32Value == displayID
        }
    }

    static var mouseScreen: NSScreen? {
        screen(containing: NSEvent.mouseLocation)
    }

    static var mouseDisplayID: UInt32? {
        // 优先使用 Quartz 全局事件系统，能够精准识别外接副屏与多显示器绝对坐标
        if let quartzPoint = CGEvent(source: nil)?.location,
           let id = GlobalHotKeyController.displayID(atQuartzPoint: quartzPoint) {
            return id
        }
        if let screen = mouseScreen,
           let number = screen.deviceDescription[
             NSDeviceDescriptionKey("NSScreenNumber")
           ] as? NSNumber {
            return number.uint32Value
        }
        return nil
    }

    static var activeDisplayID: UInt32? {
        hotKeyDisplayID ?? mouseDisplayID
    }

    static func center(_ window: NSWindow, on screen: NSScreen? = nil) {
        guard let screen = screen ?? mouseScreen ?? window.screen else { return }
        let frame = screen.visibleFrame
        window.minSize = fittingSize(window.minSize, in: frame)
        window.setFrame(fittingFrame(size: window.frame.size, in: frame), display: false)
    }

    /// 使用实际工作区坐标，兼容副屏负坐标与 Dock 的不同位置。
    static func fittingSize(_ size: NSSize, in visibleFrame: NSRect) -> NSSize {
        NSSize(width: min(size.width, max(1, visibleFrame.width)),
               height: min(size.height, max(1, visibleFrame.height)))
    }

    static func fittingFrame(size: NSSize, in visibleFrame: NSRect) -> NSRect {
        let fitted = fittingSize(size, in: visibleFrame)
        return NSRect(x: visibleFrame.midX - fitted.width / 2,
                      y: visibleFrame.midY - fitted.height / 2,
                      width: fitted.width, height: fitted.height)
    }

    static func frameIndex(
        containing point: CGPoint,
        frames: [CGRect]
    ) -> Int? {
        frames.firstIndex { $0.contains(point) }
            ?? frames.firstIndex { $0.insetBy(dx: -1, dy: -1).contains(point) }
    }
}

@MainActor
func installWindowTopDragRegion(
    in window: NSWindow,
    height: CGFloat = 28,
    leadingInset: CGFloat = 0,
    trailingInset: CGFloat = 0
) {
    guard let contentView = window.contentView else { return }
    let dragRegion = WindowTopDragRegion(frame: .zero)
    dragRegion.translatesAutoresizingMaskIntoConstraints = false
    contentView.addSubview(dragRegion, positioned: .above, relativeTo: nil)
    NSLayoutConstraint.activate([
        dragRegion.leadingAnchor.constraint(
            equalTo: contentView.leadingAnchor,
            constant: leadingInset
        ),
        dragRegion.trailingAnchor.constraint(
            equalTo: contentView.trailingAnchor,
            constant: -trailingInset
        ),
        dragRegion.topAnchor.constraint(equalTo: contentView.topAnchor),
        dragRegion.heightAnchor.constraint(equalToConstant: height)
    ])
}

private final class WindowTopDragRegion: NSView {
    override var acceptsFirstResponder: Bool { false }
    override var mouseDownCanMoveWindow: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        bounds.contains(point) ? self : nil
    }

    override func mouseDown(with event: NSEvent) {
        window?.performDrag(with: event)
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .openHand)
    }
}
