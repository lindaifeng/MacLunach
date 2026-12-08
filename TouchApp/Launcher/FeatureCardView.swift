import AppKit
import SwiftUI
import TouchFeatureAPI

struct FeatureCardView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false
    let plugin: any FeaturePlugin
    let shortcut: TouchFeatureAPI.KeyboardShortcut
    let state: FeatureState
    let panelPresence: FeaturePanelPresence?
    let panelStatusText: String?
    let theme: ThemeDefinition
    let action: () -> Void
    let edit: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                LauncherFeatureIcon(
                    pluginID: plugin.manifest.id,
                    fallbackSymbolName: plugin.manifest.symbolName,
                    size: 38,
                    fallbackColor: theme.icon.primary.color,
                    isActive: isHovered,
                    neutralColor: theme.icon.neutral.color,
                    tileColor: theme.card.fill.color
                )
                VStack(alignment: .leading, spacing: 3) {
                    Text(plugin.manifest.name)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(theme.text.primary.color)
                    if let statusLabel {
                        Label(statusLabel.text, systemImage: statusLabel.symbol)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(statusLabel.color)
                    }
                }
                Spacer(minLength: 6)
                Text(shortcut.key.uppercased())
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundStyle(theme.shortcut.text.color)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(
                        theme.shortcut.fill.color,
                        in: shortcutShape
                    )
                    .overlay(shortcutShape.stroke(theme.shortcut.border.color, lineWidth: 1))
            }
            .foregroundStyle(theme.text.secondary.color)
            .padding(.horizontal, 16)
            .frame(width: 260, height: 72)
            .background(
                (isHovered ? theme.card.selectedFill : theme.card.fill).color,
                in: cardShape
            )
            .overlay {
                cardShape
                    .strokeBorder(
                        LinearGradient(
                            colors: [
                                theme.panel.highlight.color.opacity(isHovered ? 1 : 0.55),
                                Color.clear
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 1
                    )
            }
            .overlay {
                cardShape
                    .stroke(
                        isHovered ? theme.accent.color.opacity(0.6) : theme.card.border.color,
                        lineWidth: 1
                    )
            }
            .shadow(
                color: (isHovered ? theme.card.hoverShadow : theme.card.shadow).color.color,
                radius: (isHovered ? theme.card.hoverShadow : theme.card.shadow).radius,
                x: (isHovered ? theme.card.hoverShadow : theme.card.shadow).x,
                y: (isHovered ? theme.card.hoverShadow : theme.card.shadow).y
            )
        }
        .buttonStyle(ThemePressButtonStyle(theme: theme, reduceMotion: reduceMotion))
        .offset(y: isHovered ? theme.motion.hoverOffset : 0)
        .animation(reduceMotion ? nil : .easeOut(duration: theme.motion.duration), value: isHovered)
        .onHover { isHovered = $0 }
        .accessibilityLabel(accessibilityDescription)
        .accessibilityIdentifier("feature.\(plugin.manifest.id)")
    }

    private var cardShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: theme.card.cornerRadius, style: .continuous)
    }

    private var shortcutShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: theme.shortcut.cornerRadius, style: .continuous)
    }

    private var statusLabel: (text: String, symbol: String, color: Color)? {
        switch state {
        case .unloaded:
            return ("正在载入", "ellipsis", .secondary)
        case .available:
            switch panelPresence {
            case .retained:
                return (panelStatusText ?? "后台待命", "rectangle.on.rectangle", theme.text.secondary.color)
            case .running:
                return (panelStatusText ?? "进行中", "timer", theme.accent.color)
            case .attentionRequired:
                return (panelStatusText ?? "待确认", "bell.badge.fill", theme.accent.color)
            case nil:
                return nil
            }
        case .running:
            return ("执行中", "hourglass", theme.accent.color)
        case .restricted:
            return ("需要授权", "lock.fill", theme.text.permission.color)
        case .failed:
            return ("执行故障 · 点击重试", "exclamationmark.triangle.fill", theme.text.failure.color)
        case .disabled:
            return ("已停用", "pause.circle.fill", .secondary)
        }
    }

    private var accessibilityDescription: String {
        var description = "\(plugin.manifest.name)，键位 \(shortcut.key.uppercased())"
        if let statusLabel {
            description += "，\(statusLabel.text)"
        }
        return description + "，右键可修改"
    }
}

struct CustomActionCardView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false
    let key: String
    let action: LauncherCustomAction
    let theme: ThemeDefinition
    let perform: () -> Void

    var body: some View {
        Button(action: perform) {
            HStack(spacing: 12) {
                actionIcon
                    .frame(width: 38, height: 38)
                    .background(
                        theme.icon.container.color,
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                    )
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 3) {
                    Text(action.displayTitle)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(theme.text.primary.color)
                        .lineLimit(1)
                    Text(action.kind.title)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(theme.text.secondary.color)
                }

                Spacer(minLength: 6)

                Text(key.uppercased())
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundStyle(theme.shortcut.text.color)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(theme.shortcut.fill.color, in: shortcutShape)
                    .overlay(shortcutShape.stroke(theme.shortcut.border.color, lineWidth: 1))
            }
            .padding(.horizontal, 16)
            .frame(width: 260, height: 72)
            .background(
                (isHovered ? theme.card.hoverFill : theme.card.fill).color,
                in: cardShape
            )
            .overlay {
                cardShape
                    .strokeBorder(
                        LinearGradient(
                            colors: [
                                theme.panel.highlight.color.opacity(isHovered ? 1 : 0.55),
                                Color.clear
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 1
                    )
            }
            .overlay {
                cardShape
                    .stroke(
                        (isHovered ? theme.card.hoverBorder : theme.card.border).color,
                        lineWidth: 1
                    )
            }
            .shadow(
                color: (isHovered ? theme.card.hoverShadow : theme.card.shadow).color.color,
                radius: (isHovered ? theme.card.hoverShadow : theme.card.shadow).radius,
                x: (isHovered ? theme.card.hoverShadow : theme.card.shadow).x,
                y: (isHovered ? theme.card.hoverShadow : theme.card.shadow).y
            )
        }
        .buttonStyle(ThemePressButtonStyle(theme: theme, reduceMotion: reduceMotion))
        .offset(y: isHovered ? theme.motion.hoverOffset : 0)
        .animation(reduceMotion ? nil : .easeOut(duration: theme.motion.duration), value: isHovered)
        .onHover { isHovered = $0 }
        .help("\(action.displayTitle) · \(action.kind.title)")
        .accessibilityLabel(
            "\(action.displayTitle)，\(action.kind.title)，键位 \(key.uppercased())"
        )
        .accessibilityIdentifier("launcher.custom-card.\(key.lowercased())")
    }

    @ViewBuilder
    private var actionIcon: some View {
        if [.application, .file, .folder].contains(action.kind),
           FileManager.default.fileExists(atPath: action.target) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: action.target))
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .padding(5)
        } else {
            Image(systemName: action.kind.symbolName)
                .font(.system(size: 19, weight: .semibold))
                .foregroundStyle(theme.icon.primary.color)
        }
    }

    private var cardShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: theme.card.cornerRadius, style: .continuous)
    }

    private var shortcutShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: theme.shortcut.cornerRadius, style: .continuous)
    }
}

struct LauncherFeatureIcon: View {
    let pluginID: String
    let fallbackSymbolName: String
    let size: CGFloat
    /// 强调色：只在 `isActive`（悬停/选中）时使用。
    let fallbackColor: Color
    var isActive: Bool = false
    /// 非激活状态使用的中性灰；为空时沿用强调色（兼容旧调用点）。
    var neutralColor: Color?
    var tileColor: Color?

    /// 搜索结果等位置只给了占位符号时，按功能 ID 取对应的系统符号。
    private var symbolName: String {
        guard fallbackSymbolName == "bolt.fill" else { return fallbackSymbolName }
        return Self.symbols[pluginID] ?? fallbackSymbolName
    }

    private static let symbols = [
        "me.touch.finder": "face.smiling",
        "me.touch.screenshot": "crop",
        "me.touch.super-right": "ellipsis",
        "me.touch.daily-tasks": "checklist",
        "me.touch.pomodoro": "timer",
        "me.touch.holiday-calendar": "calendar.badge.clock",
        "me.touch.markdown-preview": "text.document",
        "me.touch.parser-tools": "curlybraces.square",
        "me.touch.clipboard": "clipboard",
        "me.touch.translation": "character.book.closed",
        "me.touch.ocr": "text.viewfinder"
    ]

    var body: some View {
        let tint = isActive ? fallbackColor : (neutralColor ?? fallbackColor)
        let tile = isActive ? fallbackColor.opacity(0.20) : (tileColor ?? fallbackColor.opacity(0.10))
        Image(systemName: symbolName)
            .font(.system(size: size * 0.5, weight: .medium))
            .foregroundStyle(tint)
            .frame(width: size, height: size)
            .background(tile, in: RoundedRectangle(cornerRadius: size * 0.27, style: .continuous))
            .accessibilityHidden(true)
    }
}
