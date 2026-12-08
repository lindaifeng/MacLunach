import SwiftUI

struct ThemePressButtonStyle: ButtonStyle {
    let theme: ThemeDefinition
    let reduceMotion: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? theme.motion.pressedScale : 1)
            .animation(
                reduceMotion ? nil : .easeOut(duration: theme.motion.duration),
                value: configuration.isPressed
            )
    }
}

struct ThemeIconControlStyle: ViewModifier {
    let theme: ThemeDefinition

    func body(content: Content) -> some View {
        content
            .frame(width: 34, height: 34)
            .background(
                theme.icon.container.color,
                in: Circle()
            )
            .overlay {
                Circle().stroke(theme.card.border.color, lineWidth: 1)
            }
    }
}

extension View {
    func themeIconControl(_ theme: ThemeDefinition) -> some View {
        modifier(ThemeIconControlStyle(theme: theme))
    }
}

struct ThemeIconButton: View {
    let systemName: String
    let tooltip: String
    let accessibilityLabel: String
    let theme: ThemeDefinition
    var tint: Color? = nil
    var isSelected = false
    let action: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(controlTint)
                .frame(width: 34, height: 34)
                .background(
                    controlTint.opacity(isSelected ? 0.18 : 0.10),
                    in: Circle()
                )
                .overlay {
                    Circle().stroke(
                        controlTint.opacity(isSelected ? 0.42 : 0.22),
                        lineWidth: 1
                    )
                }
        }
        .buttonStyle(ThemePressButtonStyle(theme: theme, reduceMotion: reduceMotion))
        .help(tooltip)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var controlTint: Color {
        tint ?? theme.interactiveAccent.color
    }
}

/// 文字类工作台使用的紧凑方形图标按钮。
///
/// 相比功能卡片中的圆形按钮，这一样式更接近速译参考界面的克制工具栏，
/// 同时保留主题化悬停、选中、按下、提示与辅助功能语义。
struct TextWorkspaceToolbarButton: View {
    private enum Icon {
        case system(String)
        case asset(String)
    }

    private let icon: Icon
    let tooltip: String
    let accessibilityLabel: String
    let theme: ThemeDefinition
    var isSelected = false
    var usesPrimaryForeground = false
    var size: CGFloat = 30
    var iconSize: CGFloat?
    let action: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovering = false

    init(
        systemName: String,
        tooltip: String,
        accessibilityLabel: String,
        theme: ThemeDefinition,
        isSelected: Bool = false,
        usesPrimaryForeground: Bool = false,
        size: CGFloat = 30,
        iconSize: CGFloat? = nil,
        action: @escaping () -> Void
    ) {
        icon = .system(systemName)
        self.tooltip = tooltip
        self.accessibilityLabel = accessibilityLabel
        self.theme = theme
        self.isSelected = isSelected
        self.usesPrimaryForeground = usesPrimaryForeground
        self.size = size
        self.iconSize = iconSize
        self.action = action
    }

    init(
        assetName: String,
        tooltip: String,
        accessibilityLabel: String,
        theme: ThemeDefinition,
        isSelected: Bool = false,
        usesPrimaryForeground: Bool = false,
        size: CGFloat = 30,
        iconSize: CGFloat? = nil,
        action: @escaping () -> Void
    ) {
        icon = .asset(assetName)
        self.tooltip = tooltip
        self.accessibilityLabel = accessibilityLabel
        self.theme = theme
        self.isSelected = isSelected
        self.usesPrimaryForeground = usesPrimaryForeground
        self.size = size
        self.iconSize = iconSize
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            iconView
                .foregroundStyle(foregroundColor)
                .frame(width: size, height: size)
                .background(
                    backgroundColor,
                    in: RoundedRectangle(cornerRadius: size * 0.32, style: .continuous)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: size * 0.32, style: .continuous)
                        .stroke(
                            isSelected
                                ? theme.interactiveAccent.color.opacity(0.40)
                                : (isHovering ? theme.interactiveAccent.color.opacity(0.26) : .clear),
                            lineWidth: 1
                        )
                }
                .contentShape(RoundedRectangle(cornerRadius: size * 0.32, style: .continuous))
        }
        .buttonStyle(ThemePressButtonStyle(theme: theme, reduceMotion: reduceMotion))
        .onHover { isHovering = $0 }
        .animation(
            reduceMotion ? nil : .easeOut(duration: theme.motion.duration),
            value: isHovering
        )
        .help(tooltip)
        .accessibilityLabel(accessibilityLabel)
    }

    @ViewBuilder
    private var iconView: some View {
        switch icon {
        case let .system(systemName):
            Image(systemName: systemName)
                .font(.system(size: iconSize ?? max(11, size * 0.42), weight: .semibold))
        case let .asset(assetName):
            Image(assetName)
                .resizable()
                .renderingMode(.template)
                .scaledToFit()
                .frame(
                    width: iconSize ?? size * 0.60,
                    height: iconSize ?? size * 0.60
                )
        }
    }

    private var backgroundColor: Color {
        if isSelected {
            return theme.interactiveAccent.color.opacity(0.18)
        }
        if isHovering {
            return theme.interactiveAccent.color.opacity(0.11)
        }
        // 参考速译工具栏：默认态只显示图标；悬停和选中时再出现承载面，
        // 避免多个工具按钮在紧凑窗口里形成一排深色方块。
        return .clear
    }

    private var foregroundColor: Color {
        if isSelected {
            return theme.interactiveAccent.color
        }
        return usesPrimaryForeground ? theme.text.primary.color : theme.interactiveAccent.color
    }
}

struct ThemeStatusToast: View {
    let title: String
    let detail: String?
    let systemName: String
    let theme: ThemeDefinition

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: systemName)
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(theme.panel.fallback.color)
                .frame(width: 30, height: 30)
                .background(theme.text.success.color, in: Circle())

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13.5, weight: .bold))
                    .foregroundStyle(theme.text.primary.color)
                if let detail {
                    Text(detail)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(theme.text.secondary.color)
                }
            }
        }
        .padding(.leading, 10)
        .padding(.trailing, 18)
        .frame(minHeight: 50)
        .background(theme.tooltip.fill.color, in: Capsule())
        .overlay {
            Capsule().stroke(theme.panel.highlight.color, lineWidth: 1)
        }
        .shadow(color: theme.tooltip.shadow.color, radius: 18, y: 10)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(detail.map { "\(title)，\($0)" } ?? title)
    }
}

struct ThemePrimaryActionButton: View {
    let title: String
    let systemName: String
    let theme: ThemeDefinition
    let action: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: systemName)
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(Color.white)
                .padding(.horizontal, 14)
                .frame(height: 34)
                .background(theme.accent.color, in: Capsule())
                .shadow(color: theme.accent.color.opacity(0.22), radius: 10, y: 5)
        }
        .buttonStyle(ThemePressButtonStyle(theme: theme, reduceMotion: reduceMotion))
    }
}

/// 滚动区域上下边缘线性平滑淡出蒙版，消除生硬硬切，赋予现代毛玻璃隐入感。
struct ScrollFadeMask: ViewModifier {
    var top: CGFloat = 12
    var bottom: CGFloat = 12

    func body(content: Content) -> some View {
        content
            .mask {
                VStack(spacing: 0) {
                    if top > 0 {
                        LinearGradient(
                            stops: [
                                .init(color: .clear, location: 0),
                                .init(color: .black, location: 1)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .frame(height: top)
                    }

                    Rectangle().fill(.black)

                    if bottom > 0 {
                        LinearGradient(
                            stops: [
                                .init(color: .black, location: 0),
                                .init(color: .clear, location: 1)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .frame(height: bottom)
                    }
                }
            }
    }
}

extension View {
    func scrollFadeMask(top: CGFloat = 12, bottom: CGFloat = 12) -> some View {
        modifier(ScrollFadeMask(top: top, bottom: bottom))
    }
}

/// 高质感主题化空状态与引导插画组件。
struct ThemedEmptyStateView: View {
    let systemImage: String
    let title: String
    let message: String
    let theme: ThemeDefinition
    var tipShortcut: String? = nil
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(theme.card.fill.color.opacity(0.85))
                    .frame(width: 52, height: 52)
                    .overlay {
                        Circle().stroke(theme.card.border.color.opacity(0.65), lineWidth: 1)
                    }
                    .shadow(color: theme.interactiveAccent.color.opacity(0.12), radius: 10, y: 4)

                Image(systemName: systemImage)
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(theme.interactiveAccent.color)
            }

            VStack(spacing: 4) {
                Text(title)
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(theme.text.primary.color)

                if !message.isEmpty {
                    Text(message)
                        .font(.system(size: 12.5, weight: .regular))
                        .foregroundStyle(theme.text.secondary.color)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 340)
                }
            }

            if let tipShortcut {
                HStack(spacing: 6) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(theme.interactiveAccent.color)
                    Text(tipShortcut)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(theme.text.secondary.color)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(theme.card.fill.color.opacity(0.6), in: Capsule())
                .overlay {
                    Capsule().stroke(theme.card.border.color.opacity(0.4), lineWidth: 1)
                }
            }

            if let actionTitle, let action {
                Button(action: action) {
                    Text(actionTitle)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(theme.interactiveAccent.color)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background(theme.interactiveAccent.color.opacity(0.12), in: Capsule())
                        .overlay {
                            Capsule().stroke(theme.interactiveAccent.color.opacity(0.28), lineWidth: 1)
                        }
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.vertical, 24)
        .frame(maxWidth: .infinity, minHeight: 180)
    }
}
