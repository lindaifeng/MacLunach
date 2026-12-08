import SwiftUI

struct SearchResultsView: View {
    @ObservedObject var coordinator: SearchCoordinator
    let theme: ThemeDefinition

    var body: some View {
        Group {
            switch coordinator.state.phase {
            case .idle:
                EmptyView()
            case .searching:
                VStack(spacing: 10) {
                    SearchActivityIndicator(color: theme.interactiveAccent.color)
                    Text("正在搜索…")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(theme.text.secondary.color)
                }
                .frame(maxWidth: .infinity, minHeight: 180)
            case .results:
                ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(Array(coordinator.state.results.enumerated()), id: \.element.id) { index, result in
                            SearchResultRow(
                                result: result,
                                query: coordinator.query,
                                isSelected: coordinator.state.selectedIndex == index,
                                theme: theme
                            ) {
                                coordinator.moveSelection(by: index - (coordinator.state.selectedIndex ?? 0))
                                coordinator.activateSelected()
                            }
                            .id(result.id)
                        }
                    }
                    .padding(.vertical, 4)
                }
                .scrollIndicators(.hidden)
                .scrollFadeMask(top: 8, bottom: 8)
                .frame(maxHeight: 260)
                .onChange(of: coordinator.state.selectedIndex) { _, _ in
                    guard let result = coordinator.selectedResult else { return }
                    proxy.scrollTo(result.id, anchor: .center)
                }
                .onChange(of: coordinator.state.results.map(\.id)) { _, _ in
                    guard let result = coordinator.selectedResult else { return }
                    proxy.scrollTo(result.id, anchor: .center)
                }
                }
            case .noResults:
                emptyState(
                    title: noResultsTitle,
                    message: noResultsMessage
                )
            case let .failed(message):
                emptyState(title: "操作未完成", message: message)
            }
        }
        .animation(.easeOut(duration: 0.12), value: coordinator.state.phase)
    }

    private var noResultsTitle: String {
        switch coordinator.mode {
        case .actions: "没有找到匹配的动作"
        case .applications: "没有找到匹配的应用"
        case .files: "没有找到匹配的文件"
        }
    }

    private var noResultsMessage: String {
        switch coordinator.mode {
        case .actions: "请尝试功能名称或自定义动作名称。"
        case .applications: "请尝试应用全名、拼音或首字母拼写。"
        case .files: "未在当前已索引的目录中找到该文件。"
        }
    }

    private func emptyState(title: String, message: String) -> some View {
        ThemedEmptyStateView(
            systemImage: "magnifyingglass",
            title: title,
            message: message,
            theme: theme,
            actionTitle: coordinator.mode == .files ? "检查索引范围" : nil,
            action: coordinator.mode == .files ? {
                NotificationCenter.default.post(name: .openTouchSettings, object: TouchSettingsSection.search)
            } : nil
        )
        .accessibilityIdentifier(coordinator.mode == .files ? "search.empty.index-settings" : "search.empty")
    }
}

extension Notification.Name {
    static let rebuildTouchSearchIndex = Notification.Name("me.touch.rebuild-search-index")
}

private struct SearchActivityIndicator: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let color: Color
    @State private var isSpinning = false

    var body: some View {
        Circle()
            .trim(from: 0.16, to: 0.84)
            .stroke(color, style: StrokeStyle(lineWidth: 2, lineCap: .round))
            .frame(width: 18, height: 18)
            .rotationEffect(.degrees(isSpinning && !reduceMotion ? 360 : 0))
            .animation(
                reduceMotion ? nil : .linear(duration: 0.85).repeatForever(autoreverses: false),
                value: isSpinning
            )
            .onAppear { isSpinning = true }
            .accessibilityHidden(true)
    }
}
