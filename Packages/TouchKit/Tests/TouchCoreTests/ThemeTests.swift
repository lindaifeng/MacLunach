import Testing
@testable import TouchCore

@Test func themesCycleInProductOrder() {
    #expect(TouchTheme.glacierDark.next == .glacierLight)
    #expect(TouchTheme.glacierLight.next == .bronzeDark)
    #expect(TouchTheme.bronzeDark.next == .bronzeLight)
    #expect(TouchTheme.bronzeLight.next == .sageDark)
    #expect(TouchTheme.sageDark.next == .sageLight)
    #expect(TouchTheme.sageLight.next == .glacierDark)
}

@Test func themeRoundTripsThroughRawValue() throws {
    for theme in TouchTheme.allCases {
        #expect(TouchTheme(rawValue: theme.rawValue) == theme)
    }
}

@Test func themeAppearanceAndFamilyAreConsistent() {
    #expect(TouchTheme.glacierDark.isDark)
    #expect(!TouchTheme.bronzeLight.isDark)
    #expect(TouchTheme.sageLight.family == .sage)
    for theme in TouchTheme.allCases {
        #expect(theme.toggledAppearance.family == theme.family)
        #expect(theme.toggledAppearance.isDark != theme.isDark)
    }
}

@Test func legacyThemeValuesMigrateToNewProductThemes() {
    #expect(TouchTheme(persistedValue: "crystal") == .glacierLight)
    #expect(TouchTheme(persistedValue: "default") == .glacierLight)
    #expect(TouchTheme(persistedValue: "amber") == .glacierLight)
    #expect(TouchTheme(persistedValue: "day") == .glacierLight)
    #expect(TouchTheme(persistedValue: "obsidian") == .glacierDark)
    #expect(TouchTheme(persistedValue: "night") == .glacierDark)
    #expect(TouchTheme(persistedValue: "graphite-gray") == .glacierDark)
    #expect(TouchTheme(persistedValue: "unknown") == nil)
}

@Test func darkVariantStaysInFamilyAndIsDark() {
    for theme in TouchTheme.allCases {
        #expect(theme.darkVariant.isDark)
        #expect(theme.darkVariant.family == theme.family)
    }
}
