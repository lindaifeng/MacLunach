import Foundation
import TouchCore

/// 三套配色（钛灰×冰川蓝 / 暖石×古铜 / 墨岩×鼠尾草）× 深浅，共 6 个主题。
///
/// 令牌直接来自设计原型：半透明窗口 + 顶部渐变微光 + 内描边高光 + 细边框 + 低饱和状态色。
/// 强调色只用于选中、进度与主按钮，图标默认使用中性灰。
struct ThemePalette {
    struct Fill {
        let hex: UInt32
        let alpha: Double
        var token: ThemeColorToken { .init(hex: hex, opacity: alpha) }
    }

    let window: Fill
    let windowSolid: UInt32
    let glow: Fill
    let field: Fill
    let card: Fill
    let cardHover: Fill
    let border: Fill
    let highlight: Fill
    let edge: Fill
    let separator: Fill
    let text1: UInt32
    let text2: UInt32
    let text3: UInt32
    let accent: UInt32
    let fill: UInt32
    let ok: UInt32
    let warn: UInt32
    let err: UInt32
    let shadowAlpha: Double
    let isDark: Bool
}

enum PaletteThemes {
    static func definition(for id: TouchTheme) -> ThemeDefinition {
        switch id {
        case .glacierDark: build(id, "钛灰 · 深色", glacierDark)
        case .glacierLight: build(id, "钛灰 · 浅色", glacierLight)
        case .bronzeDark: build(id, "暖石 · 深色", bronzeDark)
        case .bronzeLight: build(id, "暖石 · 浅色", bronzeLight)
        case .sageDark: build(id, "墨岩 · 深色", sageDark)
        case .sageLight: build(id, "墨岩 · 浅色", sageLight)
        }
    }

    static var all: [ThemeDefinition] { TouchTheme.allCases.map(definition(for:)) }

    // MARK: Builder

    private static func build(_ id: TouchTheme, _ name: String, _ p: ThemePalette) -> ThemeDefinition {
        let shadowColor = ThemeColorToken(hex: p.isDark ? 0x000000 : 0x1E222C, opacity: p.shadowAlpha)
        let softShadow = ThemeShadowToken(
            color: .init(hex: 0x000000, opacity: p.isDark ? 0.20 : 0.06), radius: 8, x: 0, y: 4
        )
        let hoverShadow = ThemeShadowToken(
            color: .init(hex: 0x000000, opacity: p.isDark ? 0.30 : 0.10), radius: 14, x: 0, y: 8
        )
        let hoverBorder = ThemeColorToken(
            hex: p.isDark ? 0xFFFFFF : 0x000000, opacity: p.isDark ? 0.16 : 0.14
        )
        return ThemeDefinition(
            id: id,
            displayName: name,
            panel: .init(
                material: p.isDark ? .hudWindow : .popover,
                effectOpacity: 1,
                gradient: .init(
                    colors: [p.glow.token, .init(hex: p.glow.hex, opacity: 0)],
                    direction: .topToBottom
                ),
                tint: p.window.token,
                reflection: .init(hex: p.accent, opacity: p.isDark ? 0.05 : 0.04),
                fallback: .init(hex: p.windowSolid),
                border: p.border.token,
                edgeBorder: p.edge.token,
                highlight: p.highlight.token,
                cornerRadius: 22,
                shadow: .init(color: shadowColor, radius: 40, x: 0, y: 24)
            ),
            search: .init(
                fill: p.field.token,
                border: p.border.token,
                focusedBorder: .init(hex: p.accent, opacity: 0.70),
                focusRing: .init(hex: p.accent, opacity: 0.14),
                placeholder: .init(hex: p.text3),
                cornerRadius: 16,
                shadow: .init(color: .init(hex: 0x000000, opacity: p.isDark ? 0.18 : 0.05), radius: 10, x: 0, y: 6)
            ),
            card: .init(
                fill: p.card.token,
                hoverFill: p.cardHover.token,
                border: p.border.token,
                hoverBorder: hoverBorder,
                selectedFill: .init(hex: p.accent, opacity: p.isDark ? 0.16 : 0.12),
                cornerRadius: 14,
                shadow: softShadow,
                hoverShadow: hoverShadow
            ),
            text: .init(
                primary: .init(hex: p.text1),
                secondary: .init(hex: p.text2),
                weak: .init(hex: p.text3),
                permission: .init(hex: p.warn),
                failure: .init(hex: p.err),
                success: .init(hex: p.ok)
            ),
            icon: .init(
                brandGradient: .init(
                    colors: [.init(hex: p.accent), .init(hex: p.fill)],
                    direction: .topLeadingToBottomTrailing
                ),
                container: p.card.token,
                primary: .init(hex: p.accent),
                secondary: .init(hex: p.text2),
                neutral: .init(hex: p.text2)
            ),
            shortcut: .init(
                fill: p.field.token,
                border: p.border.token,
                text: .init(hex: p.text2),
                cornerRadius: 8
            ),
            tooltip: .init(
                fill: .init(hex: 0x1C1D20, opacity: 0.94),
                text: .init(hex: 0xFFFFFF, opacity: 0.96),
                shadow: .init(hex: 0x000000, opacity: p.isDark ? 0.34 : 0.20)
            ),
            accent: .init(hex: p.accent),
            auxiliaryAccent: .init(hex: p.fill),
            interactiveAccent: .init(hex: p.fill),
            motion: .init(duration: 0.18, hoverOffset: -1, pressedScale: 0.98)
        )
    }

    // MARK: A 钛灰 × 冰川蓝

    private static let glacierDark = ThemePalette(
        window: .init(hex: 0x1C1D20, alpha: 0.88), windowSolid: 0x1C1D20,
        glow: .init(hex: 0xFFFFFF, alpha: 0.045),
        field: .init(hex: 0xFFFFFF, alpha: 0.07), card: .init(hex: 0xFFFFFF, alpha: 0.055),
        cardHover: .init(hex: 0xFFFFFF, alpha: 0.10), border: .init(hex: 0xFFFFFF, alpha: 0.08),
        highlight: .init(hex: 0xFFFFFF, alpha: 0.12), edge: .init(hex: 0x000000, alpha: 0.5),
        separator: .init(hex: 0xFFFFFF, alpha: 0.08),
        text1: 0xEDEDEF, text2: 0xA1A1A8, text3: 0x8E8E96,
        accent: 0x8AB0D8, fill: 0x4979AA, ok: 0x7FB596, warn: 0xD4AE6E, err: 0xDE8A80,
        shadowAlpha: 0.55, isDark: true
    )
    private static let glacierLight = ThemePalette(
        window: .init(hex: 0xF6F6F4, alpha: 0.90), windowSolid: 0xF6F6F4,
        glow: .init(hex: 0xFFFFFF, alpha: 0.5),
        field: .init(hex: 0xFFFFFF, alpha: 0.66), card: .init(hex: 0xFFFFFF, alpha: 0.55),
        cardHover: .init(hex: 0xFFFFFF, alpha: 0.9), border: .init(hex: 0x000000, alpha: 0.07),
        highlight: .init(hex: 0xFFFFFF, alpha: 0.9), edge: .init(hex: 0x000000, alpha: 0.12),
        separator: .init(hex: 0x000000, alpha: 0.07),
        text1: 0x1D1D1F, text2: 0x636368, text3: 0x6F6F74,
        accent: 0x3F6E9F, fill: 0x3F6E9F, ok: 0x387C58, warn: 0x94671C, err: 0xB8483E,
        shadowAlpha: 0.20, isDark: false
    )

    // MARK: B 暖石 × 古铜

    private static let bronzeDark = ThemePalette(
        window: .init(hex: 0x1F1D1B, alpha: 0.88), windowSolid: 0x1F1D1B,
        glow: .init(hex: 0xFFF0DC, alpha: 0.05),
        field: .init(hex: 0xFFF6EB, alpha: 0.07), card: .init(hex: 0xFFF6EB, alpha: 0.05),
        cardHover: .init(hex: 0xFFF6EB, alpha: 0.095), border: .init(hex: 0xFFF0E1, alpha: 0.08),
        highlight: .init(hex: 0xFFF5EB, alpha: 0.12), edge: .init(hex: 0x000000, alpha: 0.5),
        separator: .init(hex: 0xFFF0E1, alpha: 0.08),
        text1: 0xEFEBE5, text2: 0xA8A29A, text3: 0x938D83,
        accent: 0xCC9A6C, fill: 0x9A6B44, ok: 0x94B38A, warn: 0xD6BE6A, err: 0xD98579,
        shadowAlpha: 0.55, isDark: true
    )
    private static let bronzeLight = ThemePalette(
        window: .init(hex: 0xF7F4EF, alpha: 0.90), windowSolid: 0xF7F4EF,
        glow: .init(hex: 0xFFFFFF, alpha: 0.5),
        field: .init(hex: 0xFFFDF9, alpha: 0.7), card: .init(hex: 0xFFFDF9, alpha: 0.58),
        cardHover: .init(hex: 0xFFFDF9, alpha: 0.92), border: .init(hex: 0x3C2814, alpha: 0.08),
        highlight: .init(hex: 0xFFFFFF, alpha: 0.9), edge: .init(hex: 0x3C2814, alpha: 0.12),
        separator: .init(hex: 0x3C2814, alpha: 0.07),
        text1: 0x23201C, text2: 0x6C655C, text3: 0x736D65,
        accent: 0x92643A, fill: 0x92643A, ok: 0x4C7944, warn: 0x876A18, err: 0xB04A3E,
        shadowAlpha: 0.20, isDark: false
    )

    // MARK: C 墨岩 × 鼠尾草

    private static let sageDark = ThemePalette(
        window: .init(hex: 0x1A1C1C, alpha: 0.88), windowSolid: 0x1A1C1C,
        glow: .init(hex: 0xE6FFF5, alpha: 0.04),
        field: .init(hex: 0xF0FFF8, alpha: 0.07), card: .init(hex: 0xF0FFF8, alpha: 0.05),
        cardHover: .init(hex: 0xF0FFF8, alpha: 0.095), border: .init(hex: 0xE6FFF5, alpha: 0.07),
        highlight: .init(hex: 0xF0FFF8, alpha: 0.11), edge: .init(hex: 0x000000, alpha: 0.5),
        separator: .init(hex: 0xE6FFF5, alpha: 0.08),
        text1: 0xE9ECEA, text2: 0xA0A7A3, text3: 0x8A918D,
        accent: 0x93B4A0, fill: 0x587D69, ok: 0xAEC27E, warn: 0xD6B06A, err: 0xD9877E,
        shadowAlpha: 0.55, isDark: true
    )
    private static let sageLight = ThemePalette(
        window: .init(hex: 0xF3F5F3, alpha: 0.90), windowSolid: 0xF3F5F3,
        glow: .init(hex: 0xFFFFFF, alpha: 0.5),
        field: .init(hex: 0xFFFFFF, alpha: 0.68), card: .init(hex: 0xFFFFFF, alpha: 0.55),
        cardHover: .init(hex: 0xFFFFFF, alpha: 0.9), border: .init(hex: 0x14281E, alpha: 0.08),
        highlight: .init(hex: 0xFFFFFF, alpha: 0.9), edge: .init(hex: 0x14281E, alpha: 0.12),
        separator: .init(hex: 0x14281E, alpha: 0.07),
        text1: 0x1B1F1D, text2: 0x5E6863, text3: 0x68706C,
        accent: 0x4E7560, fill: 0x4E7560, ok: 0x5B7826, warn: 0x8E6820, err: 0xB34A40,
        shadowAlpha: 0.20, isDark: false
    )
}
