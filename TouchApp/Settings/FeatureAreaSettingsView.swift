import SwiftUI
import TouchFeatureAPI

struct FeatureAreaSettingsView: View {
    @EnvironmentObject private var featureStore: FeatureAreaStore
    let theme: ThemeDefinition
    let onSelect: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SettingsPageHeader(
                title: "功能区",
                subtitle: "每个功能独立加载，单项故障不会影响其他功能。",
                theme: theme
            )

            if !featureStore.registrationErrors.isEmpty {
                registrationErrorCard
            }

            SettingsCard(theme: theme) {
                VStack(spacing: 0) {
                    ForEach(Array(featureStore.plugins.enumerated()), id: \.element.manifest.id) { index, plugin in
                        featureCard(plugin)
                            .padding(.vertical, 9)
                        if index < featureStore.plugins.count - 1 {
                            SettingsDivider(theme: theme)
                        }
                    }
                }
            }
        }
    }

    /// 插件注册失败不再静默丢弃：把原因显示在功能区列表上方，同时由 store 写入日志。
    private var registrationErrorCard: some View {
        SettingsCard(theme: theme) {
            VStack(alignment: .leading, spacing: 8) {
                Label(
                    "有 \(featureStore.registrationErrors.count) 个插件未能注册，已从功能区与启动页隐藏",
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(theme.text.failure.color)
                .accessibilityIdentifier("settings.featureArea.registrationErrors")

                ForEach(featureStore.registrationErrorSummaries, id: \.self) { summary in
                    Text(summary)
                        .font(.system(size: 11))
                        .foregroundStyle(theme.text.secondary.color)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Text("请确认插件与当前宿主版本兼容，或更新到最新版本。")
                    .font(.system(size: 11))
                    .foregroundStyle(theme.text.weak.color)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func featureCard(_ plugin: FeaturePlugin) -> some View {
        let manifest = plugin.manifest
        let state = featureStore.states[manifest.id] ?? .unloaded

        return HStack(spacing: 12) {
            HStack(spacing: 12) {
                Button {
                    onSelect(manifest.id)
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: manifest.symbolName)
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(theme.icon.neutral.color)
                            .frame(width: 36, height: 36)
                            .background(theme.shortcut.fill.color, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        VStack(alignment: .leading, spacing: 3) {
                            Text(manifest.name)
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(theme.text.primary.color)
                            Text(manifest.summary)
                                .font(.system(size: 11))
                                .foregroundStyle(theme.text.secondary.color)
                            if let status = statusPresentation(for: state) {
                                Label(status.text, systemImage: status.symbol)
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(status.color)
                                    .accessibilityIdentifier("settings.feature.\(manifest.id).status")
                            }
                        }
                        Spacer(minLength: 12)
                        Text(featureStore.shortcut(for: manifest.id).key.uppercased())
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(theme.shortcut.text.color)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(theme.shortcut.fill.color, in: RoundedRectangle(cornerRadius: theme.shortcut.cornerRadius, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: theme.shortcut.cornerRadius, style: .continuous).stroke(theme.shortcut.border.color, lineWidth: 1))
                        if featureStore.preferences.hidden.contains(manifest.id) {
                            Text("已隐藏")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(theme.text.weak.color)
                        }
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(theme.text.weak.color)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("settings.feature.\(manifest.id)")

                if case .failed = state {
                    SettingsActionButton("重试", symbol: "arrow.clockwise", theme: theme) {
                        Task { await featureStore.retry(manifest.id) }
                    }
                    .accessibilityIdentifier("settings.feature.\(manifest.id).retry")
                }
            }
        }
    }

    private func statusPresentation(for state: FeatureState) -> (text: String, symbol: String, color: Color)? {
        switch state {
        case .unloaded:
            return ("正在载入", "ellipsis", theme.text.secondary.color)
        case .available:
            return nil
        case .running:
            return ("执行中", "hourglass", theme.accent.color)
        case .restricted:
            return ("需授权", "lock.fill", theme.text.permission.color)
        case .failed:
            return ("故障", "exclamationmark.triangle.fill", theme.text.failure.color)
        case .disabled:
            return ("已停用", "pause.circle.fill", theme.text.secondary.color)
        }
    }
}
