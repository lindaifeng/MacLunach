import AppKit
import SwiftUI
import TouchFeatureAPI
import UniformTypeIdentifiers

/// Markdown 阅读与编辑工作区的插件入口；具体窗口由宿主负责提供。
public struct MarkdownPreviewFeaturePlugin: FeaturePlugin {
    public static let id = "me.touch.markdown-preview"

    public init() {}

    public let manifest = FeatureManifest(
        id: MarkdownPreviewFeaturePlugin.id,
        name: "Markdown",
        summary: "舒适阅读 Markdown，随时编辑",
        symbolName: "text.document",
        defaultOrder: 6,
        defaultShortcut: .init(modifiers: [], key: "7"),
        executionMode: .inProcess,
        primaryAction: .perform,
        settingsPresentation: .firstPartyProvider
    )

    @MainActor
    public var settingsProvider: (any FeatureSettingsProvider)? { MarkdownReaderSettingsProvider() }

    public func initialState() async -> FeatureState { .available }
    public func perform() async throws -> FeatureActionResult { .presentPanel(featureID: Self.id) }
}

public enum MarkdownReaderResources {
    public static var directoryURL: URL {
        Bundle.module.url(forResource: "Reader", withExtension: nil, subdirectory: "Resources")
            ?? Bundle.module.bundleURL.appendingPathComponent("Resources/Reader", isDirectory: true)
    }
}

public enum MarkdownDocuments {
    public static let typeIdentifier = "net.daringfireball.markdown"

    public static func accepts(_ url: URL) -> Bool {
        url.isFileURL && ["md", "markdown"].contains(url.pathExtension.lowercased())
    }

    public static func resourceBaseURL(for document: URL?) -> URL {
        var components = URLComponents()
        components.scheme = "touch-markdown"
        components.host = "document"
        components.path = (document?.deletingLastPathComponent().path ?? "/") + "/"
        return components.url!
    }

    /// 资源处理器只提供图像，不允许预览脚本读取任意本地文本。
    public static func imageURL(for resource: URL) -> URL? {
        guard resource.scheme == "touch-markdown", resource.host == "document",
              let type = UTType(filenameExtension: resource.pathExtension), type.conforms(to: .image) else { return nil }
        return URL(fileURLWithPath: resource.path).standardizedFileURL
    }
}

@MainActor
private struct MarkdownReaderSettingsProvider: FeatureSettingsProvider {
    func makeSettingsView(context: FeatureSettingsContext) -> AnyView {
        AnyView(MarkdownReaderSettingsView(appearance: context.appearance))
    }
}

@MainActor
private struct MarkdownReaderSettingsView: View {
    let appearance: FeatureSettingsAppearance
    @State private var currentApplication = "正在检测…"
    @State private var isDefault = false
    @State private var isUpdating = false
    @State private var message: String?

    private var markdownType: UTType { UTType(importedAs: MarkdownDocuments.typeIdentifier, conformingTo: .plainText) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .center, spacing: 16) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Markdown 默认打开应用")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(appearance.text)
                    Text("当前：\(currentApplication)")
                        .font(.system(size: 11.5))
                        .foregroundStyle(appearance.secondaryText)
                        .accessibilityIdentifier("markdown.settings.default-application")
                }
                Spacer(minLength: 8)
                Button(isUpdating ? "正在设置…" : (isDefault ? "已设为默认" : "设为一念")) {
                    setDefaultApplication()
                }
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(appearance.accent)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(appearance.accent.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
                .buttonStyle(.plain)
                .disabled(isUpdating || isDefault)
                .accessibilityIdentifier("markdown.settings.set-default")
            }
            Text("设置后，双击 .md 或 .markdown 文件即可在一念中阅读。也可在 Finder 右键 → 打开方式中选择一念。")
                .font(.system(size: 11.5)).lineSpacing(3)
                .foregroundStyle(appearance.secondaryText)
            HStack {
                if let message {
                    Text(message).font(.system(size: 11.5)).foregroundStyle(appearance.secondaryText)
                }
                Spacer()
                Button("重新检测", action: refresh)
                    .buttonStyle(.plain).font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(appearance.accent)
                    .disabled(isUpdating)
            }
        }
        .onAppear(perform: refresh)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
    }

    private func refresh() {
        guard let application = NSWorkspace.shared.urlForApplication(toOpen: markdownType) else {
            currentApplication = "尚未设置"
            isDefault = false
            return
        }
        currentApplication = FileManager.default.displayName(atPath: application.path)
        isDefault = Bundle(url: application)?.bundleIdentifier == Bundle.main.bundleIdentifier
    }

    private func setDefaultApplication() {
        guard !isUpdating else { return }
        isUpdating = true
        message = nil
        NSWorkspace.shared.setDefaultApplication(at: Bundle.main.bundleURL, toOpen: markdownType) { error in
            let errorMessage = error?.localizedDescription
            Task { @MainActor in
                isUpdating = false
                refresh()
                if let errorMessage {
                    message = "设置失败：\(errorMessage)。可在 Finder「显示简介 → 打开方式 → 全部更改」中设置。"
                } else {
                    message = isDefault ? "已设置，后续双击 Markdown 文件即可打开。" : "系统尚未更新关联，请重新检测或在 Finder 中设置。"
                }
            }
        }
    }
}
