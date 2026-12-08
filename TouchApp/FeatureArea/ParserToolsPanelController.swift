import AppKit
import ParserToolsFeature
import SwiftUI

@MainActor
final class ParserToolsPanelController: NSObject, NSWindowDelegate, FeaturePanelSessionController {
    private let panel: ParserToolsPanel
    private let model = ParserToolsModel()
    private let onClose: () -> Void

    init(themeStore: ThemeStore, onClose: @escaping () -> Void) {
        self.onClose = onClose
        panel = ParserToolsPanel(
            contentRect: NSRect(x: 0, y: 0, width: 1220, height: 760),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        super.init()
        panel.delegate = self
        panel.isReleasedWhenClosed = false
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.standardWindowButton(.closeButton)?.identifier = .init("parser-tools.window.close")
        panel.standardWindowButton(.miniaturizeButton)?.identifier = .init("parser-tools.window.minimize")
        panel.standardWindowButton(.zoomButton)?.identifier = .init("parser-tools.window.zoom")
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isFloatingPanel = false
        panel.level = .normal
        panel.isMovableByWindowBackground = false
        panel.hidesOnDeactivate = false
        panel.minSize = NSSize(width: 900, height: 560)
        panel.contentView = NSHostingView(
            rootView: ParserToolsPanelView(model: model)
                .environmentObject(themeStore)
        )
        installWindowTopDragRegion(in: panel)
    }

    var sessionWindow: NSWindow { panel }
    var remainsVisibleWhenApplicationIsInactive: Bool { true }

    func show() {
        cancelFeaturePanelDismissal(panel)
        if let screen = TouchScreenPlacement.mouseScreen ?? panel.screen {
            panel.minSize = TouchScreenPlacement.fittingSize(NSSize(width: 900, height: 560), in: screen.visibleFrame)
            TouchScreenPlacement.center(panel, on: screen)
        }
        presentFeaturePanelWindow(panel)
    }

    func windowWillClose(_ notification: Notification) {
        model.cancelPendingWork()
        onClose()
    }

    func windowDidResignKey(_ notification: Notification) {
        dismissFeaturePanelAfterResigningKey(panel, keepsVisible: remainsVisibleWhenApplicationIsInactive)
    }
}

private final class ParserToolsPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

@MainActor
private final class ParserToolsModel: ObservableObject {
    @Published var input = "" { didSet { inputDidChange() } }
    @Published private(set) var output = ""
    @Published private(set) var errorMessage: String?
    @Published var selectedTool: ParserTool = .json {
        didSet {
            selectedOperation = selectedTool.operations[0]
            resetResult()
            refreshIfAutomatic()
        }
    }
    @Published var selectedOperation: ParserOperation = .format {
        didSet {
            resetResult()
            refreshIfAutomatic()
        }
    }
    @Published var secret = "" { didSet { resetResult() } }
    private var transformTask: Task<Void, Never>?
    private var workerTask: Task<Void, Never>?
    private var pendingTransform: TransformRequest?
    private var revision = 0
    private var inputByteCount = 0
    @Published private(set) var inputStatistics = "0 字符 · 1 行"
    private struct TransformRequest: Sendable {
        let source: String
        let tool: ParserTool
        let operation: ParserOperation
        let secret: String
        let revision: Int
    }

    var requiresExplicitRun: Bool { selectedTool == .base64 || selectedTool == .jwt || inputByteCount > 64 * 1024 }

    var canRun: Bool {
        guard inputByteCount <= 5 * 1024 * 1024, !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        if selectedTool == .jwt, selectedOperation == .signHS256 { return !secret.isEmpty }
        return true
    }

    var outputStatistics: String {
        output.isEmpty ? "" : "\(output.count) 字符"
    }

    func clear() { input = "" }

    func pasteInput() {
        guard let value = NSPasteboard.general.string(forType: .string) else { return }
        input = value
    }

    func useOutputAsInput() {
        guard !output.isEmpty else { return }
        input = output
    }

    func copyOutput() {
        guard !output.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(output, forType: .string)
    }

    func runTransform() { scheduleTransform(delay: nil) }

    private func inputDidChange() {
        inputByteCount = input.utf8.count
        let lines = input.utf8.reduce(1) { $1 == 10 ? $0 + 1 : $0 }
        inputStatistics = "\(input.count) 字符 · \(lines) 行"
        if inputByteCount > 5 * 1024 * 1024 {
            resetResult()
            errorMessage = "输入超过 5 MiB，请缩小内容后重试。原输入已保留。"
            return
        }
        if requiresExplicitRun {
            resetResult()
        } else {
            scheduleTransform(delay: .milliseconds(80))
        }
    }

    private func refreshIfAutomatic() {
        guard !requiresExplicitRun else { return }
        scheduleTransform(delay: .milliseconds(80))
    }

    private func resetResult() {
        transformTask?.cancel()
        pendingTransform = nil
        revision += 1
        output = ""
        errorMessage = nil
    }

    func cancelPendingWork() { resetResult() }

    private func scheduleTransform(delay: Duration?) {
        resetResult()
        guard canRun else { return }
        let request = TransformRequest(source: input, tool: selectedTool, operation: selectedOperation, secret: secret, revision: revision)
        transformTask = Task { [weak self] in
            if let delay {
                do { try await Task.sleep(for: delay) } catch { return }
            }
            guard !Task.isCancelled else { return }
            self?.enqueue(request)
        }
    }

    private func enqueue(_ request: TransformRequest) {
        pendingTransform = request
        guard workerTask == nil else { return }
        workerTask = Task { [weak self] in
            while let request = self?.pendingTransform {
                self?.pendingTransform = nil
                do {
                    let result = try await Task.detached(priority: .userInitiated) {
                        try ParserTransformer.transform(request.source, tool: request.tool, operation: request.operation, secret: request.secret)
                    }.value
                    if self?.revision == request.revision {
                        self?.output = result
                        self?.errorMessage = nil
                    }
                } catch {
                    if self?.revision == request.revision {
                        self?.output = ""
                        self?.errorMessage = error.localizedDescription
                    }
                }
            }
            self?.workerTask = nil
        }
    }
}

private struct ParserToolsPanelView: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var model: ParserToolsModel
    @State private var splitRatio: CGFloat = 0.5
    @State private var splitStartRatio: CGFloat?

    private var theme: ThemeDefinition { ThemeRegistry.shared.definition(for: themeStore.theme) }

    var body: some View {
        ZStack(alignment: .topLeading) {
            PanelThemeBackground(
                theme: theme,
                reduceTransparency: reduceTransparency,
                themeColorOpacity: themeStore.themeColorOpacity
            )

            GeometryReader { geometry in
                VStack(spacing: 0) {
                    header
                    Rectangle()
                        .fill(theme.card.border.color.opacity(0.42))
                        .frame(height: 1)
                    HStack(spacing: 0) {
                        toolSidebar
                            .frame(width: geometry.size.width < 1040 ? 164 : 196)
                        Rectangle()
                            .fill(theme.card.border.color.opacity(0.42))
                            .frame(width: 1)
                        workspace
                    }
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: theme.panel.cornerRadius, style: .continuous))
        .preferredColorScheme(theme.preferredColorScheme)
        .overlay {
            RoundedRectangle(cornerRadius: theme.panel.cornerRadius, style: .continuous)
                .stroke(theme.panel.edgeBorder.color, lineWidth: 0.5)
        }
        .ignoresSafeArea(.container, edges: .top)
    }

    private var header: some View {
        VStack(spacing: 0) {
            // 为原生红黄绿窗口按钮保留独立标题带，工具栏从下一行开始。
            Color.clear
                .frame(height: 28)
                .allowsHitTesting(false)

            HStack(spacing: 14) {
                Text(model.selectedTool.title)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(theme.text.primary.color)
                    .accessibilityIdentifier("parser-tools.tool-selector")

                if model.selectedTool.operations.count > 1 {
                    Rectangle()
                        .fill(theme.card.border.color.opacity(0.42))
                        .frame(width: 1, height: 24)
                    operationSelector
                }

                Spacer(minLength: 12)
            }
            .padding(.horizontal, 22)
            .frame(height: 52)
        }
        .frame(height: 80)
        .background(theme.card.fill.color.opacity(0.2))
        .animation(reduceMotion ? nil : .easeOut(duration: theme.motion.duration), value: model.selectedTool)
        .zIndex(4)
    }

    private var operationSelector: some View {
        HStack(spacing: 3) {
            ForEach(model.selectedTool.operations) { operation in
                Button {
                    model.selectedOperation = operation
                } label: {
                    Text(operation.title)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(
                            model.selectedOperation == operation
                                ? theme.interactiveAccent.color
                                : theme.text.primary.color
                        )
                        .padding(.horizontal, 11)
                        .frame(height: 28)
                        .background(
                            model.selectedOperation == operation
                                ? theme.card.fill.color.opacity(0.94)
                                : Color.clear,
                            in: Capsule()
                        )
                        .overlay {
                            if model.selectedOperation == operation {
                                Capsule().stroke(theme.interactiveAccent.color.opacity(0.26), lineWidth: 1)
                            }
                        }
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("parser-tools.operation.\(operation.rawValue)")
            }
        }
        .padding(3)
        .background(theme.panel.fallback.color.opacity(0.3), in: Capsule())
    }

    /// 常驻左侧工具栏：直接点选，不再用下拉菜单。
    private var toolSidebar: some View {
        ScrollView(.vertical, showsIndicators: false) {
        VStack(spacing: 4) {
            ForEach(ParserTool.allCases) { tool in
                let isSelected = tool == model.selectedTool
                Button {
                    model.selectedTool = tool
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: tool.symbolName)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(isSelected ? theme.accent.color : theme.icon.neutral.color)
                            .frame(width: 22)
                        Text(tool.title)
                            .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                            .foregroundStyle(isSelected ? theme.text.primary.color : theme.text.secondary.color)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 36)
                    .frame(maxWidth: .infinity)
                    .background(
                        isSelected ? theme.card.selectedFill.color : Color.clear,
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("parser-tools.tool.\(tool.rawValue)")
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        }
        .frame(maxHeight: .infinity)
        .background(theme.card.fill.color.opacity(0.5))
    }

    private var workspace: some View {
        Group {
            if model.requiresExplicitRun {
                GeometryReader { geometry in
                    if geometry.size.height < 360 {
                        ScrollView(.vertical, showsIndicators: false) {
                            explicitWorkspace
                        }
                    } else {
                        explicitWorkspace
                    }
                }
            } else {
                automaticWorkspace
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: model.selectedTool)
    }

    private var automaticWorkspace: some View {
        GeometryReader { proxy in
            let handleWidth: CGFloat = 8
            let gaps: CGFloat = 20
            let available = max(1, proxy.size.width - 36 - handleWidth - gaps)
            HStack(spacing: 10) {
                editorPane
                    .frame(width: available * splitRatio)
                splitHandle(contentWidth: available)
                resultPane
                    .frame(width: available * (1 - splitRatio))
            }
            .padding(18)
        }
    }

    private var explicitWorkspace: some View {
        VStack(spacing: 14) {
            HStack(spacing: 14) {
                if model.selectedTool == .jwt {
                    HStack(spacing: 10) {
                        Image(systemName: "key.horizontal")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(theme.interactiveAccent.color)
                        SecureField(jwtSecretPlaceholder, text: $model.secret)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(theme.text.primary.color)
                    }
                    .padding(.horizontal, 14)
                    .frame(maxWidth: 320)
                    .frame(height: 40)
                    .background(theme.card.fill.color.opacity(0.72), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(theme.card.border.color.opacity(0.54), lineWidth: 1)
                    }
                    .accessibilityIdentifier("parser-tools.jwt-secret")
                }

                Spacer()
                runButton
            }
            .frame(height: 42)

            editorPane
                .frame(minHeight: 120, maxHeight: .infinity)
            resultPane
                .frame(minHeight: 120, maxHeight: .infinity)
        }
        .padding(18)
    }

    private var runButton: some View {
        Button(action: model.runTransform) {
            HStack(spacing: 7) {
                Image(systemName: model.selectedTool == .base64 ? "arrow.triangle.2.circlepath" : "play.fill")
                    .font(.system(size: 10, weight: .bold))
                Text(runButtonTitle)
                    .font(.system(size: 11.5, weight: .semibold))
                Text("⌘↵")
                    .font(.system(size: 10.5, weight: .medium))
                    .opacity(0.8)
            }
            .foregroundStyle(Color.white)
            .padding(.horizontal, 18)
            .frame(height: 40)
            .background(
                model.canRun ? theme.interactiveAccent.color : theme.text.weak.color.opacity(0.28),
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
        }
        .buttonStyle(ThemePressButtonStyle(theme: theme, reduceMotion: reduceMotion))
        .disabled(!model.canRun)
        .keyboardShortcut(.return, modifiers: .command)
        .help("执行转换 (⌘↵)")
        .accessibilityIdentifier("parser-tools.run")
    }

    private var runButtonTitle: String {
        switch model.selectedTool {
        case .base64:
            model.selectedOperation == .encode ? "编码" : "解码"
        case .jwt:
            model.selectedOperation == .signHS256 ? "生成签名" : "解析"
        default:
            "转换"
        }
    }

    private var jwtSecretPlaceholder: String {
        model.selectedOperation == .signHS256
            ? "HS256 密钥"
            : "校验密钥（可选）"
    }

    private var editorPane: some View {
        VStack(spacing: 0) {
            paneHeader(
                title: inputTitle,
                detail: model.inputStatistics,
                actions: [
                    PaneAction(title: "粘贴", symbol: "doc.on.clipboard", enabled: true, action: model.pasteInput),
                    PaneAction(title: "清空", symbol: "trash", enabled: !model.input.isEmpty, action: model.clear)
                ]
            )
            Rectangle().fill(theme.card.border.color.opacity(0.34)).frame(height: 1)
            ZStack(alignment: .topLeading) {
                ParserTextView(
                    text: $model.input,
                    isEditable: true,
                    theme: theme,
                    highlightsSyntax: false
                )
                if model.input.isEmpty {
                    Text(model.selectedTool.inputHint)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(theme.text.weak.color)
                        .padding(.leading, 24)
                        .padding(.top, 24)
                    .allowsHitTesting(false)
                }
            }
            .background(theme.card.fill.color.opacity(0.3))
        }
        .background(theme.card.fill.color.opacity(0.18), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(theme.card.border.color.opacity(0.58), lineWidth: 1)
        }
    }

    private var inputTitle: String {
        if model.selectedTool == .jwt {
            return model.selectedOperation == .signHS256 ? "Payload" : "Token"
        }
        return "输入"
    }

    private var resultPane: some View {
        VStack(spacing: 0) {
            paneHeader(
                title: "结果",
                detail: model.outputStatistics,
                actions: [
                    PaneAction(title: "复制", symbol: "doc.on.doc", enabled: !model.output.isEmpty, action: model.copyOutput)
                ]
            )
            Rectangle().fill(theme.card.border.color.opacity(0.34)).frame(height: 1)
            ZStack(alignment: .topLeading) {
                ParserTextView(
                    text: .constant(model.output),
                    isEditable: false,
                    theme: theme,
                    highlightsSyntax: model.selectedTool != .base64 && model.selectedTool != .javascript
                )
                if let error = model.errorMessage {
                    errorState(error)
                } else if model.output.isEmpty {
                    emptyResult
                }
            }
            .background(theme.card.fill.color.opacity(0.25))
            .accessibilityIdentifier("parser-tools.result")
            .accessibilityValue(model.output)
        }
        .background(theme.card.fill.color.opacity(0.2), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(theme.card.border.color.opacity(0.58), lineWidth: 1)
        }
    }

    private func paneHeader(
        title: String,
        detail: String,
        actions: [PaneAction]
    ) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(theme.text.primary.color)
            if !detail.isEmpty {
                Text(detail)
                    .font(.system(size: 11, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(theme.text.weak.color)
            }
            Spacer()
            ForEach(actions) { item in
                Button(action: item.action) {
                    Label(item.title, systemImage: item.symbol)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(item.enabled ? theme.interactiveAccent.color : theme.text.weak.color.opacity(0.45))
                        .padding(.horizontal, 10)
                        .frame(height: 26)
                        .background(theme.card.fill.color.opacity(item.enabled ? 0.52 : 0.2), in: Capsule())
                }
                .buttonStyle(ThemePressButtonStyle(theme: theme, reduceMotion: reduceMotion))
                .disabled(!item.enabled)
            }
        }
        .padding(.horizontal, 18)
        .frame(height: 40)
        .background(theme.card.fill.color.opacity(0.3))
    }

    private func splitHandle(contentWidth: CGFloat) -> some View {
        Rectangle()
            .fill(Color.clear)
            .frame(width: 12)
            .overlay {
                ZStack {
                    Rectangle()
                        .fill(theme.card.border.color.opacity(0.45))
                        .frame(width: 1)
                    Capsule()
                        .fill(theme.interactiveAccent.color.opacity(0.65))
                        .frame(width: 3, height: 32)
                }
            }
            .contentShape(Rectangle())
            .highPriorityGesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        if splitStartRatio == nil { splitStartRatio = splitRatio }
                        splitRatio = min(0.75, max(0.25, (splitStartRatio ?? splitRatio) + value.translation.width / contentWidth))
                    }
                    .onEnded { _ in splitStartRatio = nil }
            )
            .onTapGesture(count: 2) {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) { splitRatio = 0.5 }
            }
            .onContinuousHover { phase in
                switch phase {
                case .active: NSCursor.resizeLeftRight.set()
                case .ended: NSCursor.arrow.set()
                }
            }
            .accessibilityIdentifier("parser-tools.split-divider")
            .accessibilityLabel("拖动调整输入和结果宽度，双击恢复等宽")
    }

    private func errorState(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 12))
                .foregroundStyle(theme.text.failure.color)
            Text(message)
                .font(.system(size: 11.5))
                .foregroundStyle(theme.text.secondary.color)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(24)
        .allowsHitTesting(false)
    }

    private var emptyResult: some View {
        HStack(spacing: 8) {
            Image(systemName: "sparkles")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(theme.interactiveAccent.color.opacity(0.6))
            Text("等待输入数据后生成解析结果")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(theme.text.weak.color)
        }
        .padding(24)
        .allowsHitTesting(false)
    }
}

private struct PaneAction: Identifiable {
    let id = UUID()
    let title: String
    let symbol: String
    let enabled: Bool
    let action: () -> Void
}

private struct ParserTextView: NSViewRepresentable {
    @Binding var text: String
    let isEditable: Bool
    let theme: ThemeDefinition
    let highlightsSyntax: Bool

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.borderType = .noBorder

        let textView = NSTextView()
        textView.delegate = context.coordinator
        textView.isRichText = false
        textView.importsGraphics = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.allowsUndo = isEditable
        textView.isEditable = isEditable
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.backgroundColor = .clear
        textView.autoresizingMask = [.width]
        textView.textContainerInset = NSSize(width: 22, height: 22)
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(
            width: scrollView.contentSize.width,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.textContainer?.lineFragmentPadding = 0
        textView.minSize = NSSize(width: 0, height: scrollView.contentSize.height)
        textView.maxSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        scrollView.documentView = textView
        context.coordinator.textView = textView
        applyAppearance(to: textView)
        textView.string = text
        applyHighlighting(to: textView)
        return scrollView
    }

    private static let maximumHighlightUTF16Length = 100_000
    private static let stringRegex = try? NSRegularExpression(pattern: #"\"(?:\\.|[^\"\\])*\""#)
    private static let keyRegex = try? NSRegularExpression(pattern: #"\"(?:\\.|[^\"\\])*\"(?=\s*:)"#)
    private static let numberRegex = try? NSRegularExpression(pattern: #"(?<![A-Za-z])[-+]?\d+(?:\.\d+)?(?:[eE][-+]?\d+)?"#)
    private static let literalRegex = try? NSRegularExpression(pattern: #"\b(?:true|false|null)\b"#)

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? NSTextView else { return }
        context.coordinator.parent = self
        textView.isEditable = isEditable
        var textDidUpdate = false
        if textView.string != text {
            let selected = textView.selectedRange()
            textView.breakUndoCoalescing()
            textView.string = text
            textView.undoManager?.removeAllActions()
            textView.setSelectedRange(NSRange(location: min(selected.location, text.utf16.count), length: 0))
            textDidUpdate = true
        }
        let appearanceKey = "\(theme.id.rawValue)-\(highlightsSyntax)"
        guard textDidUpdate || context.coordinator.lastAppearanceKey != appearanceKey else { return }
        context.coordinator.lastAppearanceKey = appearanceKey
        applyAppearance(to: textView)
        applyHighlighting(to: textView)
    }

    private func applyAppearance(to textView: NSTextView) {
        textView.font = .monospacedSystemFont(ofSize: 12.5, weight: .regular)
        textView.textColor = NSColor(theme.text.primary.color)
        textView.insertionPointColor = NSColor(theme.interactiveAccent.color)
        textView.selectedTextAttributes = [
            .backgroundColor: NSColor(theme.interactiveAccent.color.opacity(0.24)),
            .foregroundColor: NSColor(theme.text.primary.color)
        ]
        textView.typingAttributes = baseAttributes
    }

    private var baseAttributes: [NSAttributedString.Key: Any] {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 3
        return [
            .font: NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular),
            .foregroundColor: NSColor(theme.text.primary.color),
            .paragraphStyle: paragraph
        ]
    }

    private func applyHighlighting(to textView: NSTextView) {
        let utf16Length = textView.string.utf16.count
        guard highlightsSyntax, utf16Length > 0, utf16Length <= Self.maximumHighlightUTF16Length else {
            textView.textStorage?.setAttributes(baseAttributes, range: NSRange(location: 0, length: utf16Length))
            return
        }
        let storage = textView.textStorage
        let range = NSRange(location: 0, length: utf16Length)
        storage?.beginEditing()
        storage?.setAttributes(baseAttributes, range: range)
        highlight(Self.stringRegex, color: theme.text.success.color, in: textView, range: range)
        highlight(Self.keyRegex, color: theme.auxiliaryAccent.color, in: textView, range: range)
        highlight(Self.numberRegex, color: theme.interactiveAccent.color, in: textView, range: range)
        highlight(Self.literalRegex, color: theme.text.permission.color, in: textView, range: range)
        storage?.endEditing()
    }

    private func highlight(_ regex: NSRegularExpression?, color: Color, in textView: NSTextView, range: NSRange) {
        guard let regex else { return }
        let nsColor = NSColor(color)
        for match in regex.matches(in: textView.string, range: range) {
            textView.textStorage?.addAttribute(.foregroundColor, value: nsColor, range: match.range)
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ParserTextView
        var textView: NSTextView?
        var lastAppearanceKey = ""

        init(parent: ParserTextView) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            guard parent.isEditable, let textView else { return }
            parent.text = textView.string
            if parent.highlightsSyntax {
                parent.applyHighlighting(to: textView)
            }
        }
    }
}
