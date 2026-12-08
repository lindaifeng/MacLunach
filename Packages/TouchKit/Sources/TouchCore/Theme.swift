/// 三套配色家族：钛灰 × 冰川蓝、暖石 × 古铜、墨岩 × 鼠尾草。
public enum TouchThemeFamily: String, Codable, CaseIterable, Hashable, Sendable {
    case glacier
    case bronze
    case sage
}

/// 每个家族各有深色、浅色两种外观，共 6 个主题。
public enum TouchTheme: String, Codable, CaseIterable, Hashable, Sendable {
    case glacierDark = "glacier-dark"
    case glacierLight = "glacier-light"
    case bronzeDark = "bronze-dark"
    case bronzeLight = "bronze-light"
    case sageDark = "sage-dark"
    case sageLight = "sage-light"

    public static let `default`: Self = .glacierDark

    public var family: TouchThemeFamily {
        switch self {
        case .glacierDark, .glacierLight: .glacier
        case .bronzeDark, .bronzeLight: .bronze
        case .sageDark, .sageLight: .sage
        }
    }

    public var isDark: Bool {
        switch self {
        case .glacierDark, .bronzeDark, .sageDark: true
        case .glacierLight, .bronzeLight, .sageLight: false
        }
    }

    public var next: Self {
        let values = Self.allCases
        guard let index = values.firstIndex(of: self) else { return .default }
        return values[(index + 1) % values.count]
    }

    /// 同一家族内切换深浅。
    public var toggledAppearance: Self {
        switch self {
        case .glacierDark: .glacierLight
        case .glacierLight: .glacierDark
        case .bronzeDark: .bronzeLight
        case .bronzeLight: .bronzeDark
        case .sageDark: .sageLight
        case .sageLight: .sageDark
        }
    }

    /// 同一家族的深色主题。
    public var darkVariant: Self { isDark ? self : toggledAppearance }

    public init?(persistedValue: String) {
        if let current = Self(rawValue: persistedValue) {
            self = current
            return
        }

        // 旧版四套主题迁移到钛灰 × 冰川蓝的对应深浅。
        switch persistedValue {
        case "default", "crystal", "day", "amber": self = .glacierLight
        case "night", "obsidian", "graphite", "graphite-gray": self = .glacierDark
        default: return nil
        }
    }
}
