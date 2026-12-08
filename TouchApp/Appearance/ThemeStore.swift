import AppKit
import Foundation
import TouchCore

@MainActor
final class ThemeStore: ObservableObject {
    nonisolated static let storageKey = "appearance.theme.v2"
    static let legacyStorageKey = "appearance.theme.v1"
    static let themeColorOpacityStorageKey = "appearance.theme-color-opacity.v1"
    static let themeColorOpacityRange: ClosedRange<Double> = 0...1

    @Published private(set) var theme: TouchTheme
    @Published private(set) var themeColorOpacity: Double
    private let defaults: UserDefaults

    init(
        defaults: UserDefaults = .standard,
        arguments: [String] = CommandLine.arguments
    ) {
        self.defaults = defaults
        themeColorOpacity = Self.storedThemeColorOpacity(in: defaults)
        if let override = Self.themeOverride(in: arguments) {
            theme = override
        } else if let stored = defaults.string(forKey: Self.storageKey)
            .flatMap({ TouchTheme(persistedValue: $0) }) {
            theme = stored
        } else if let legacy = defaults.string(forKey: Self.legacyStorageKey)
            .flatMap({ TouchTheme(persistedValue: $0) }) {
            theme = legacy
            defaults.set(legacy.rawValue, forKey: Self.storageKey)
        } else {
            theme = .default
        }
    }

    /// 供不持有 `ThemeStore` 的独立窗口读取当前已保存主题。
    nonisolated static func persistedTheme(defaults: UserDefaults = .standard) -> TouchTheme {
        defaults.string(forKey: storageKey).flatMap { TouchTheme(persistedValue: $0) } ?? .default
    }

    func cycle() {
        theme = theme.next
        defaults.set(theme.rawValue, forKey: Self.storageKey)
    }

    func select(_ theme: TouchTheme) {
        self.theme = theme
        defaults.set(theme.rawValue, forKey: Self.storageKey)
    }

    func setThemeColorOpacity(_ opacity: Double) {
        themeColorOpacity = Self.clampedThemeColorOpacity(opacity)
        defaults.set(themeColorOpacity, forKey: Self.themeColorOpacityStorageKey)
    }

    static func themeOverride(in arguments: [String]) -> TouchTheme? {
        let prefix = "--appearance-theme="
        return arguments.first(where: { $0.hasPrefix(prefix) })
            .map { String($0.dropFirst(prefix.count)) }
            .flatMap { TouchTheme(persistedValue: $0) }
    }

    private static func storedThemeColorOpacity(in defaults: UserDefaults) -> Double {
        guard let number = defaults.object(forKey: themeColorOpacityStorageKey) as? NSNumber else {
            return themeColorOpacityRange.upperBound
        }
        return clampedThemeColorOpacity(number.doubleValue)
    }

    private static func clampedThemeColorOpacity(_ opacity: Double) -> Double {
        guard opacity.isFinite else { return themeColorOpacityRange.upperBound }
        return min(max(opacity, themeColorOpacityRange.lowerBound), themeColorOpacityRange.upperBound)
    }
}

/// 截图框选工具条（AppKit 绘制）使用的主题色，随当前已保存主题变化。
@MainActor
enum ScreenshotChromePalette {
    private static var theme: ThemeDefinition {
        ThemeRegistry.shared.definition(for: ThemeStore.persistedTheme())
    }

    static var surface: NSColor { theme.panel.fallback.nsColor }
    static var border: NSColor { theme.card.hoverBorder.nsColor }
    static var shadow: NSColor { NSColor.black }
    static var text: NSColor { theme.text.primary.nsColor }
    static var mutedText: NSColor { theme.text.secondary.nsColor }
    static var accent: NSColor { theme.accent.nsColor }
    static var accentFill: NSColor { theme.interactiveAccent.nsColor }
    /// 固定深色浮层（倒计时 HUD、取色放大镜）使用的强调色与警示色。
    nonisolated static var hudAccent: NSColor {
        ThemeRegistry.shared.definition(for: ThemeStore.persistedTheme().darkVariant).accent.nsColor
    }
    nonisolated static var hudSurface: NSColor {
        ThemeRegistry.shared.definition(for: ThemeStore.persistedTheme().darkVariant).panel.fallback.nsColor
    }
    nonisolated static var hudWarn: NSColor {
        ThemeRegistry.shared.definition(for: ThemeStore.persistedTheme().darkVariant).text.permission.nsColor
    }
    static var selectedBackground: NSColor { theme.accent.nsColor.withAlphaComponent(0.18) }
}
