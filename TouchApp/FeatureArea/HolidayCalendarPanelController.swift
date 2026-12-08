import AppKit
import HolidayCalendarFeature
import SwiftUI

@MainActor
final class HolidayCalendarPanelController: NSObject, NSWindowDelegate, FeaturePanelSessionController {
    private let panel: NSPanel
    private let onClose: () -> Void

    init(themeStore: ThemeStore, onClose: @escaping () -> Void) {
        self.onClose = onClose
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 920, height: 720),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        super.init()
        panel.delegate = self
        panel.isReleasedWhenClosed = false
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isFloatingPanel = false
        panel.level = .normal
        panel.isMovableByWindowBackground = false
        panel.hidesOnDeactivate = false
        panel.contentView = NSHostingView(rootView: HolidayCalendarPanelView().environmentObject(themeStore))
        installWindowTopDragRegion(in: panel, height: 28, leadingInset: 68)
    }

    var sessionWindow: NSWindow { panel }
    var remainsVisibleWhenApplicationIsInactive: Bool { true }

    func show() {
        cancelFeaturePanelDismissal(panel)
        TouchScreenPlacement.center(panel)
        presentFeaturePanelWindow(panel)
    }

    func windowWillClose(_ notification: Notification) { onClose() }

    func windowDidResignKey(_ notification: Notification) {
        dismissFeaturePanelAfterResigningKey(panel, keepsVisible: remainsVisibleWhenApplicationIsInactive)
    }
}

private struct HolidayCalendarPanelView: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var selectedDate: Date? = Date.now
    @State private var focusedMonth = Self.firstDay(of: .now)
    @State private var anchorMonth = Self.firstDay(of: .now)
    @State private var scrollRequest: ScrollRequest? = nil
    @State private var isProgrammaticScrolling = false
    @State private var isShowingYearPicker = false
    @State private var isShowingMonthPicker = false
    @State private var yearPickerBase: Int = Calendar(identifier: .gregorian).component(.year, from: .now)
    @State private var todayAnchor: Date = Date.now

    private let calendar = Calendar(identifier: .gregorian)
    // 覆盖基准月份前后各 15 个月（共 31 个月），配合 anchorMonth 动态调整，可无缝跳转任意年份
    private let monthOffsets = Array(-15...15)

    private var theme: ThemeDefinition { ThemeRegistry.shared.definition(for: themeStore.theme) }
    private var holidayColors: HolidayColors { HolidayColors(theme: theme) }
    private var currentMonth: Date { Self.firstDay(of: todayAnchor) }
    private var months: [Date] {
        monthOffsets.compactMap { calendar.date(byAdding: .month, value: $0, to: anchorMonth).map(Self.firstDay(of:)) }
    }

    var body: some View {
        ZStack {
            PanelThemeBackground(theme: theme, reduceTransparency: reduceTransparency, themeColorOpacity: 0.97)
            VStack(spacing: 14) {
                Color.clear.frame(height: 24)
                header
                HStack(alignment: .top, spacing: 14) {
                    ScrollViewReader { proxy in
                        ZStack(alignment: .trailing) {
                            ScrollView(.vertical, showsIndicators: false) {
                                LazyVStack(spacing: 16) {
                                    ForEach(months, id: \.self) { month in
                                        VStack(spacing: 0) {
                                            Color.clear.frame(height: 4)
                                            monthSection(month, proxy: proxy)
                                        }
                                        .id(monthId(month))
                                        .background {
                                            GeometryReader { geo in
                                                let frame = geo.frame(in: .named("holiday-calendar-scroll"))
                                                Color.clear.preference(
                                                    key: MonthPositionPreferenceKey.self,
                                                    value: [MonthPosition(month: month, minY: frame.minY, maxY: frame.maxY)]
                                                )
                                            }
                                        }
                                    }
                                }
                                .padding(.horizontal, 4)
                                .padding(.bottom, 24)
                                .background {
                                    GeometryReader { geometry in
                                        let frame = geometry.frame(in: .named("holiday-calendar-scroll"))
                                        Color.clear.preference(
                                            key: CalendarScrollOffsetPreferenceKey.self,
                                            value: CalendarScrollMetrics(
                                                minY: frame.minY,
                                                contentHeight: frame.height
                                            )
                                        )
                                    }
                                }
                            }
                            .coordinateSpace(name: "holiday-calendar-scroll")
                            .scrollFadeMask(top: 8, bottom: 8)
                            .onAppear {
                                proxy.scrollTo(monthId(currentMonth), anchor: .top)
                            }
                            .onPreferenceChange(MonthPositionPreferenceKey.self) { positions in
                                guard !isProgrammaticScrolling else { return }
                                if let best = positions.first(where: { $0.minY >= -120 && $0.minY <= 180 }) {
                                    if !calendar.isDate(focusedMonth, equalTo: best.month, toGranularity: .month) {
                                        focusedMonth = best.month
                                    }
                                }
                            }
                            .onChange(of: scrollRequest) { _, newRequest in
                                guard let newRequest else { return }
                                let targetId = monthId(newRequest.month)
                                isProgrammaticScrolling = true
                                withAnimation(.easeInOut(duration: 0.22)) {
                                    proxy.scrollTo(targetId, anchor: .top)
                                }
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.24) {
                                    withAnimation(.easeOut(duration: 0.08)) {
                                        proxy.scrollTo(targetId, anchor: .top)
                                    }
                                }
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.38) {
                                    isProgrammaticScrolling = false
                                }
                            }

                            // 独立隔离、隐式显示的半透明主题滚动条
                            ImplicitVerticalScrollBar(theme: theme)
                                .padding(.trailing, 2)
                        }
                    }
                    .frame(maxWidth: .infinity)

                    if let selectedDate {
                        selectedDayPanel(selectedDate)
                            .transition(.move(edge: .trailing).combined(with: .opacity))
                    }
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 6)
            .padding(.bottom, 20)
        }
        .frame(minWidth: 920, minHeight: 720)
        .clipShape(RoundedRectangle(cornerRadius: theme.panel.cornerRadius, style: .continuous))
        .preferredColorScheme(theme.preferredColorScheme)
        .overlay { RoundedRectangle(cornerRadius: theme.panel.cornerRadius, style: .continuous).stroke(theme.panel.edgeBorder.color, lineWidth: 0.5) }
        .animation(.easeInOut(duration: 0.22), value: selectedDate)
        .ignoresSafeArea(.container, edges: .top)
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in
            todayAnchor = Date.now
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in
            HolidayCalendarDataCache.shared.invalidateAll()
            todayAnchor = Date.now
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in
            todayAnchor = Date.now
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    // 可点击编辑的年份
                    Button {
                        yearPickerBase = calendar.component(.year, from: focusedMonth)
                        isShowingYearPicker.toggle()
                        isShowingMonthPicker = false
                    } label: {
                        HStack(spacing: 3) {
                            Text("\(calendar.component(.year, from: focusedMonth)) 年")
                                .font(.system(size: 22, weight: .semibold))
                                .foregroundStyle(theme.text.primary.color)
                            Image(systemName: "chevron.down")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(theme.interactiveAccent.color)
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(
                            isShowingYearPicker
                                ? theme.card.fill.color.opacity(0.85)
                                : theme.card.fill.color.opacity(0.25),
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .stroke(theme.card.border.color.opacity(0.4), lineWidth: 0.8)
                        )
                    }
                    .buttonStyle(.plain)
                    .popover(isPresented: $isShowingYearPicker, arrowEdge: .bottom) {
                        yearPickerPopover
                            .presentationBackground(.clear)
                    }
                    .help("点击选择年份")

                    // 可点击编辑的月份
                    Button {
                        isShowingMonthPicker.toggle()
                        isShowingYearPicker = false
                    } label: {
                        HStack(spacing: 3) {
                            Text("\(calendar.component(.month, from: focusedMonth)) 月")
                                .font(.system(size: 22, weight: .semibold))
                                .foregroundStyle(theme.text.primary.color)
                            Image(systemName: "chevron.down")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(theme.interactiveAccent.color)
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(
                            isShowingMonthPicker
                                ? theme.card.fill.color.opacity(0.85)
                                : theme.card.fill.color.opacity(0.25),
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .stroke(theme.card.border.color.opacity(0.4), lineWidth: 0.8)
                        )
                    }
                    .buttonStyle(.plain)
                    .popover(isPresented: $isShowingMonthPicker, arrowEdge: .bottom) {
                        monthPickerPopover
                            .presentationBackground(.clear)
                    }
                    .help("点击选择月份")

                    if calendar.isDate(focusedMonth, equalTo: currentMonth, toGranularity: .month) {
                        Text("当月")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(theme.interactiveAccent.color)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2.5)
                            .background(theme.interactiveAccent.color.opacity(0.12), in: Capsule())
                            .overlay(Capsule().stroke(theme.interactiveAccent.color.opacity(0.28), lineWidth: 0.8))
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("holiday-calendar.month-title")
                .accessibilityLabel(monthTitle(focusedMonth))

                // 核心：醒目且高级的当前真实日期看板
                HStack(spacing: 6) {
                    Image(systemName: "calendar.badge.clock")
                        .font(.system(size: 11, weight: .medium))
                    Text("今天是 \(numericDateText(todayAnchor)) \(weekdayText(todayAnchor)) · 农历\(fullLunarText(for: todayAnchor))")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .foregroundStyle(theme.interactiveAccent.color)
                .padding(.horizontal, 10)
                .padding(.vertical, 3.5)
                .background(theme.interactiveAccent.color.opacity(0.08), in: Capsule())
                .overlay(Capsule().stroke(theme.interactiveAccent.color.opacity(0.20), lineWidth: 0.8))
            }

            Spacer()

            Button {
                // 回到当前的实时系统时间（真实今天）
                let realToday = Date.now
                let realThisMonth = Self.firstDay(of: realToday)
                isProgrammaticScrolling = true
                focusedMonth = realThisMonth
                selectedDate = realToday
                if !months.contains(where: { calendar.isDate($0, equalTo: realThisMonth, toGranularity: .month) }) {
                    anchorMonth = realThisMonth
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    scrollRequest = ScrollRequest(month: realThisMonth)
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "circle.circle.fill")
                        .font(.system(size: 10, weight: .bold))
                    Text("今天")
                        .font(.system(size: 11.5, weight: .semibold))
                }
                .foregroundStyle(theme.interactiveAccent.color)
                .padding(.horizontal, 11)
                .frame(height: 30)
                .background(theme.interactiveAccent.color.opacity(0.12), in: Capsule())
                .overlay(Capsule().stroke(theme.interactiveAccent.color.opacity(0.30), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .keyboardShortcut("t", modifiers: .command)
            .help("回到今天当前时间 (⌘T)")

            HStack(spacing: 3) {
                monthStep(symbol: "chevron.left", amount: -1)
                monthStep(symbol: "chevron.right", amount: 1)
            }
            .padding(3)
            .background(theme.card.fill.color.opacity(0.70), in: Capsule())
            .overlay(Capsule().stroke(theme.card.border.color.opacity(0.35), lineWidth: 0.8))
        }
    }

    private var yearPickerPopover: some View {
        let currentFocusYear = calendar.component(.year, from: focusedMonth)
        let availableYears = Array((yearPickerBase - 4)...(yearPickerBase + 4))
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("选择年份")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(theme.text.primary.color)
                Spacer()
                HStack(spacing: 4) {
                    Button {
                        yearPickerBase -= 9
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 10, weight: .bold))
                            .frame(width: 22, height: 22)
                            .foregroundStyle(theme.interactiveAccent.color)
                            .background(theme.card.fill.color.opacity(0.5), in: Circle())
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help("前一组年份")

                    Button {
                        yearPickerBase += 9
                    } label: {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .bold))
                            .frame(width: 22, height: 22)
                            .foregroundStyle(theme.interactiveAccent.color)
                            .background(theme.card.fill.color.opacity(0.5), in: Circle())
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help("后一组年份")
                }
            }
            .padding(.horizontal, 2)

            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 3), spacing: 6) {
                ForEach(availableYears, id: \.self) { y in
                    let isCurrent = y == currentFocusYear
                    Button {
                        isShowingYearPicker = false
                        jumpTo(year: y, month: calendar.component(.month, from: focusedMonth))
                    } label: {
                        Text("\(y)年")
                            .font(.system(size: 12, weight: isCurrent ? .bold : .medium))
                            .foregroundStyle(isCurrent ? Color.white : theme.text.primary.color)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 7)
                            .background(
                                isCurrent
                                    ? theme.interactiveAccent.color
                                    : theme.card.fill.color.opacity(0.5),
                                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .stroke(isCurrent ? Color.clear : theme.card.border.color.opacity(0.3), lineWidth: 0.8)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(14)
        .frame(width: 230)
        .background(theme.panel.fallback.color, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(theme.card.border.color.opacity(0.4), lineWidth: 1))
    }

    private var monthPickerPopover: some View {
        let currentFocusMonth = calendar.component(.month, from: focusedMonth)
        return VStack(alignment: .leading, spacing: 10) {
            Text("选择月份")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(theme.text.primary.color)
                .padding(.horizontal, 2)

            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 4), spacing: 6) {
                ForEach(1...12, id: \.self) { m in
                    let isCurrent = m == currentFocusMonth
                    Button {
                        isShowingMonthPicker = false
                        jumpTo(year: calendar.component(.year, from: focusedMonth), month: m)
                    } label: {
                        Text("\(m)月")
                            .font(.system(size: 12, weight: isCurrent ? .bold : .medium))
                            .foregroundStyle(isCurrent ? Color.white : theme.text.primary.color)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 7)
                            .background(
                                isCurrent
                                    ? theme.interactiveAccent.color
                                    : theme.card.fill.color.opacity(0.5),
                                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .stroke(isCurrent ? Color.clear : theme.card.border.color.opacity(0.3), lineWidth: 0.8)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(14)
        .frame(width: 230)
        .background(theme.panel.fallback.color, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(theme.card.border.color.opacity(0.4), lineWidth: 1))
    }

    private func jumpTo(year: Int, month: Int) {
        var comps = DateComponents()
        comps.year = year
        comps.month = month
        comps.day = 1
        guard let target = calendar.date(from: comps) else { return }
        let normalized = Self.firstDay(of: target)
        isProgrammaticScrolling = true
        focusedMonth = normalized

        // 若目标月份超出了当前预加载区间，动态调整基准月份，确保必定存在目标视图
        if !months.contains(where: { calendar.isDate($0, equalTo: normalized, toGranularity: .month) }) {
            anchorMonth = normalized
        }

        // 等待 Popover 完全关闭后再执行精准定位滚动，避免动画被打断
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
            scrollRequest = ScrollRequest(month: normalized)
        }
    }

    private func monthSection(_ month: Date, proxy: ScrollViewProxy) -> some View {
        let year = calendar.component(.year, from: month)
        let entries = HolidayCalendarDataCache.shared.entries(for: year)
        return VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(monthTitle(month))
                    .font(.system(size: 16.5, weight: .bold))
                    .foregroundStyle(theme.text.primary.color)
                if calendar.isDate(month, equalTo: currentMonth, toGranularity: .month) {
                    Text("当前月份")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(theme.interactiveAccent.color)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(theme.interactiveAccent.color.opacity(0.12), in: Capsule())
                        .overlay(Capsule().stroke(theme.interactiveAccent.color.opacity(0.25), lineWidth: 0.8))
                }
                Spacer()
                let monthly = entries.filter { calendar.isDate($0.date, equalTo: month, toGranularity: .month) }
                if !monthly.isEmpty {
                    Text(monthly.map(localizedHolidayName).uniqued().joined(separator: " · "))
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(theme.interactiveAccent.color.opacity(0.9))
                        .lineLimit(1)
                }
            }
            .frame(height: 26)

            weekdayHeader
                .frame(height: 18)

            LazyVGrid(columns: gridColumns, spacing: 5) {
                ForEach(gridDays(for: month), id: \.self) { date in
                    dayCell(date, month: month, proxy: proxy)
                }
            }
        }
        .padding(10)
        .background(theme.card.fill.color.opacity(0.50), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(theme.card.border.color.opacity(0.40), lineWidth: 0.8) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("holiday-calendar.month-section.\(calendar.component(.year, from: month))-\(calendar.component(.month, from: month))")
    }

    private var weekdayHeader: some View {
        LazyVGrid(columns: gridColumns, spacing: 5) {
            ForEach(["周日", "周一", "周二", "周三", "周四", "周五", "周六"], id: \.self) { day in
                let isWeekend = day == "周日" || day == "周六"
                Text(day)
                    .font(.system(size: 10.5, weight: isWeekend ? .semibold : .medium))
                    .foregroundStyle(isWeekend ? holidayColors.weekendText : theme.text.secondary.color)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 8)
            }
        }
    }

    @ViewBuilder
    private func dayCell(_ date: Date, month: Date, proxy: ScrollViewProxy) -> some View {
        let isCurrentMonth = calendar.isDate(date, equalTo: month, toGranularity: .month)
        if !isCurrentMonth {
            Color.clear
                .frame(maxWidth: .infinity)
                .frame(height: 74)
        } else {
            let dayEntries = HolidayCalendarDataCache.shared.entriesForDay(date)
            CalendarDayCell(
                date: date,
                isToday: calendar.isDate(date, inSameDayAs: todayAnchor),
                isSelected: selectedDate.map { calendar.isDate($0, inSameDayAs: date) } ?? false,
                matches: dayEntries,
                lunarInfo: HolidayCalendarDataCache.shared.lunarInfo(for: date),
                theme: theme,
                accessibilityLabel: dayAccessibilityLabel(date, matches: dayEntries),
                onSelect: {
                    selectedDate = date
                    let targetMonth = Self.firstDay(of: date)
                    isProgrammaticScrolling = true
                    focusedMonth = targetMonth
                    if !calendar.isDate(targetMonth, equalTo: month, toGranularity: .month) {
                        scrollRequest = ScrollRequest(month: targetMonth)
                    }
                }
            )
        }
    }

    private func selectedDayPanel(_ date: Date) -> some View {
        let matches = HolidayCalendarDataCache.shared.entriesForDay(date)
        let isToday = calendar.isDateInToday(date)
        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                HStack(spacing: 4) {
                    Image(systemName: isToday ? "clock.badge.checkmark" : "calendar")
                        .font(.system(size: 11, weight: .semibold))
                    Text("当天详情")
                        .font(.system(size: 12.5, weight: .bold))
                }
                .foregroundStyle(isToday ? theme.interactiveAccent.color : theme.text.secondary.color)

                if isToday {
                    Text("今天")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(theme.interactiveAccent.color)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(theme.interactiveAccent.color.opacity(0.12), in: Capsule())
                }

                Spacer()
                iconButton(symbol: "xmark", label: "关闭日期详情") { selectedDate = nil }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("\(calendar.component(.day, from: date))")
                    .font(.system(size: 48, weight: .bold))
                    .monospacedDigit()
                    .foregroundStyle(isToday ? theme.interactiveAccent.color : theme.text.primary.color)

                Text(numericDateText(date))
                    .font(.system(size: 14, weight: .bold))
                    .monospacedDigit()
                    .foregroundStyle(theme.text.primary.color)

                Text("\(weekdayText(date)) · 农历\(fullLunarText(for: date))")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(theme.text.secondary.color)
            }

            Rectangle()
                .fill(theme.card.border.color.opacity(0.50))
                .frame(height: 1)

            Text("节假日与日程安排")
                .font(.system(size: 11.5, weight: .bold))
                .foregroundStyle(theme.text.secondary.color)

            if matches.isEmpty {
                VStack(spacing: 6) {
                    Label("当天没有法定节假日或调休", systemImage: "calendar")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(theme.text.secondary.color)
                }
                .padding(.vertical, 6)
            } else {
                VStack(spacing: 8) {
                    ForEach(matches) { entry in
                        let badge = holidayBadgeInfo(for: entry.kind)
                        HStack(alignment: .top, spacing: 10) {
                            RoundedRectangle(cornerRadius: 2)
                                .fill(badge.text)
                                .frame(width: 3, height: 36)
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 5) {
                                    Text(localizedHolidayName(entry))
                                        .font(.system(size: 12, weight: .bold))
                                        .foregroundStyle(theme.text.primary.color)
                                    Text(badge.badgeText)
                                        .font(.system(size: 10, weight: .bold))
                                        .foregroundStyle(badge.text)
                                        .padding(.horizontal, 4)
                                        .padding(.vertical, 1)
                                        .background(badge.background, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(badge.border, lineWidth: 0.6))
                                }
                                Text(kindTitle(entry.kind))
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(theme.text.secondary.color)
                            }
                            Spacer()
                        }
                        .padding(8)
                        .background(badge.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(badge.border, lineWidth: 0.6))
                    }
                }
            }

            monthAgenda(for: date)

            Spacer()
            Text(sourceCaption(for: date))
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(theme.text.weak.color)
        }
        .padding(18)
        .frame(width: 250)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .background(theme.card.fill.color.opacity(0.75), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(theme.card.border.color.opacity(0.45), lineWidth: 0.8) }
    }

    /// 当月的节假日与调休概览（同名条目只显示起始日）。
    @ViewBuilder
    private func monthAgenda(for date: Date) -> some View {
        let rows = monthAgendaRows(for: date)
        if !rows.isEmpty {
            Rectangle()
                .fill(theme.card.border.color.opacity(0.50))
                .frame(height: 1)
            Text("本月安排")
                .font(.system(size: 11.5, weight: .bold))
                .foregroundStyle(theme.text.secondary.color)
            VStack(spacing: 6) {
                ForEach(rows) { row in
                    let badge = holidayBadgeInfo(for: row.entry.kind)
                    Button {
                        selectedDate = row.entry.date
                    } label: {
                        HStack(spacing: 8) {
                            Text(row.dateText)
                                .font(.system(size: 11, weight: .medium))
                                .monospacedDigit()
                                .foregroundStyle(theme.text.secondary.color)
                                .frame(width: 44, alignment: .leading)
                            Text(localizedHolidayName(row.entry))
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(theme.text.primary.color)
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            Text(badge.badgeText)
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(badge.text)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(badge.background, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func monthAgendaRows(for date: Date) -> [MonthAgendaRow] {
        guard let days = calendar.range(of: .day, in: .month, for: date),
              let first = calendar.date(from: calendar.dateComponents([.year, .month], from: date)) else { return [] }
        var seen = Set<String>()
        var rows: [MonthAgendaRow] = []
        for offset in 0..<days.count {
            guard let day = calendar.date(byAdding: .day, value: offset, to: first) else { continue }
            for entry in HolidayCalendarDataCache.shared.entriesForDay(day) {
                let key = "\(entry.name)-\(entry.kind)"
                guard seen.insert(key).inserted else { continue }
                let text = "\(calendar.component(.month, from: day))/\(calendar.component(.day, from: day))"
                rows.append(MonthAgendaRow(entry: entry, dateText: text))
            }
        }
        return Array(rows.prefix(6))
    }

    private func holidayBadgeInfo(for kind: HolidayKind) -> (text: Color, background: Color, border: Color, badgeText: String) {
        switch kind {
        case .chinaOfficial:
            return (
                text: holidayColors.officialRed,
                background: holidayColors.officialRedBg,
                border: holidayColors.officialRedBorder,
                badgeText: "休"
            )
        case .chinaWorkday:
            return (
                text: holidayColors.workdayAmber,
                background: holidayColors.workdayAmberBg,
                border: holidayColors.workdayAmberBorder,
                badgeText: "班"
            )
        case .international:
            return (
                text: theme.interactiveAccent.color,
                background: theme.interactiveAccent.color.opacity(0.10),
                border: theme.interactiveAccent.color.opacity(0.24),
                badgeText: "节"
            )
        }
    }

    private var gridColumns: [GridItem] { Array(repeating: GridItem(.flexible(), spacing: 4), count: 7) }

    private func gridDays(for month: Date) -> [Date] {
        let weekdayOffset = calendar.component(.weekday, from: month) - 1
        let totalCells = 42
        let start = calendar.date(byAdding: .day, value: -weekdayOffset, to: month) ?? month
        return (0..<totalCells).compactMap { calendar.date(byAdding: .day, value: $0, to: start) }
    }

    private func monthTitle(_ date: Date) -> String { "\(calendar.component(.year, from: date)) 年 \(calendar.component(.month, from: date)) 月" }
    private func monthId(_ date: Date) -> String {
        let year = calendar.component(.year, from: date)
        let month = calendar.component(.month, from: date)
        return String(format: "%04d-%02d", year, month)
    }
    private func sourceCaption(for date: Date) -> String {
        switch calendar.component(.year, from: date) {
        case 2026: "国内节假日数据 · 调休以官方公告为准"
        case 2027: "2027 预览节日 · 放假与调休以官方公告为准"
        default: "仅显示基础节日，不代表官方调休"
        }
    }

    private func monthStep(symbol: String, amount: Int) -> some View {
        Button {
            let target = calendar.date(byAdding: .month, value: amount, to: focusedMonth).map(Self.firstDay(of:)) ?? focusedMonth
            isProgrammaticScrolling = true
            focusedMonth = target
            if !months.contains(where: { calendar.isDate($0, equalTo: target, toGranularity: .month) }) {
                anchorMonth = target
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                scrollRequest = ScrollRequest(month: target)
            }
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(theme.interactiveAccent.color)
                .frame(width: 26, height: 26)
                .background(theme.interactiveAccent.color.opacity(0.10), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(amount < 0 ? "[" : "]", modifiers: .command)
        .accessibilityLabel(amount < 0 ? "上个月 (⌘[)" : "下个月 (⌘])")
        .help(amount < 0 ? "上个月 (⌘[)" : "下个月 (⌘])")
    }

    private func iconButton(symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(theme.interactiveAccent.color)
                .frame(width: 28, height: 28)
                .background(theme.interactiveAccent.color.opacity(0.12), in: Circle())
                .overlay(Circle().stroke(theme.interactiveAccent.color.opacity(0.25), lineWidth: 0.8))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .help(label)
    }

    private func fullLunarText(for date: Date) -> String {
        HolidayCalendarDataCache.shared.lunarInfo(for: date).fullText
    }
    private func shortHolidayName(_ entry: HolidayEntry) -> String { entry.kind == .chinaWorkday ? "调休上班" : localizedHolidayName(entry).replacingOccurrences(of: "假期", with: "") }
    private func localizedHolidayName(_ entry: HolidayEntry) -> String { ["New Year's Day": "元旦", "Valentine's Day": "情人节", "International Women's Day": "国际妇女节", "Earth Day": "世界地球日", "International Children's Day": "国际儿童节", "Halloween": "万圣节", "Christmas Day": "圣诞节"][entry.name] ?? entry.name }
    private func numericDateText(_ date: Date) -> String { "\(calendar.component(.year, from: date)) 年 \(calendar.component(.month, from: date)) 月 \(calendar.component(.day, from: date)) 日" }
    private func weekdayText(_ date: Date) -> String { ["星期日", "星期一", "星期二", "星期三", "星期四", "星期五", "星期六"][calendar.component(.weekday, from: date) - 1] }
    private func kindTitle(_ kind: HolidayKind) -> String { switch kind { case .chinaOfficial: "国内法定假期"; case .chinaWorkday: "调休工作日"; case .international: "国际节日" } }
    private func dayAccessibilityLabel(_ date: Date, matches: [HolidayEntry]) -> String { [numericDateText(date), "农历\(fullLunarText(for: date))", matches.map(localizedHolidayName).joined(separator: "、")].filter { !$0.isEmpty }.joined(separator: "，") }
    private func color(for kind: HolidayKind) -> Color { switch kind { case .chinaOfficial: theme.interactiveAccent.color; case .chinaWorkday: theme.auxiliaryAccent.color; case .international: theme.text.secondary.color } }
    private static func firstDay(of date: Date) -> Date { Calendar(identifier: .gregorian).date(from: Calendar(identifier: .gregorian).dateComponents([.year, .month], from: date)) ?? date }
}

/// 独立的单日卡片子视图：结构紧凑，消除编译时类型推导瓶颈，并提升滚动渲染性能
private struct CalendarDayCell: View {
    let date: Date
    let isToday: Bool
    let isSelected: Bool
    let matches: [HolidayEntry]
    let lunarInfo: (text: String, isFirstDay: Bool, fullText: String)
    let theme: ThemeDefinition
    private var holidayColors: HolidayColors { HolidayColors(theme: theme) }
    let accessibilityLabel: String
    let onSelect: () -> Void

    private let calendar = Calendar(identifier: .gregorian)

    var body: some View {
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 3) {
                topRow
                holidayBadges
            }
            .padding(6.5)
            .frame(maxWidth: .infinity)
            .frame(height: 74, alignment: .topLeading)
            .background(backgroundFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(borderStroke, lineWidth: isToday ? 1.2 : 0.8)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel)
    }

    private var topRow: some View {
        HStack(spacing: 3) {
            Text("\(calendar.component(.day, from: date))")
                .font(.system(size: 13.5, weight: isToday ? .bold : isSelected ? .bold : .semibold))
                .monospacedDigit()
                .foregroundStyle(isToday ? Color.white : theme.text.primary.color)
                .frame(width: 24, height: 24)
                .background(isToday ? theme.interactiveAccent.color : Color.clear, in: Circle())

            Spacer(minLength: 2)

            Text(lunarInfo.text)
                .font(.system(size: 10, weight: lunarInfo.isFirstDay ? .bold : .medium))
                .foregroundStyle(lunarInfo.isFirstDay ? theme.interactiveAccent.color : theme.text.secondary.color.opacity(0.85))
        }
    }

    private var holidayBadges: some View {
        let prefixEntries = Array(matches.prefix(2))
        return VStack(alignment: .leading, spacing: 2) {
            ForEach(prefixEntries) { entry in
                badgeItem(entry)
            }
            if matches.isEmpty {
                Color.clear.frame(height: 16)
            }
        }
        .frame(height: 34, alignment: .top)
    }

    private func badgeItem(_ entry: HolidayEntry) -> some View {
        let badge = badgeInfo(for: entry.kind)
        let name = entry.kind == .chinaWorkday ? "调休上班" : localizedHolidayName(entry).replacingOccurrences(of: "假期", with: "")
        return HStack(spacing: 3) {
            Text(badge.badgeText)
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(badge.text)
                .padding(.horizontal, 3.5)
                .padding(.vertical, 0.5)
                .background(badge.background, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(badge.border, lineWidth: 0.6))

            Text(name)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(badge.text)
                .lineLimit(1)
        }
        .padding(.horizontal, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: 16)
        .background(badge.background, in: Capsule())
        .overlay(Capsule().stroke(badge.border, lineWidth: 0.6))
    }

    private var backgroundFill: Color {
        if isToday { return theme.interactiveAccent.color.opacity(0.08) }
        if isSelected { return theme.interactiveAccent.color.opacity(0.14) }
        return theme.card.fill.color.opacity(0.50)
    }

    private var borderStroke: Color {
        if isToday { return theme.interactiveAccent.color.opacity(0.5) }
        if isSelected { return theme.interactiveAccent.color.opacity(0.6) }
        return theme.card.border.color.opacity(0.35)
    }

    private func localizedHolidayName(_ entry: HolidayEntry) -> String {
        ["New Year's Day": "元旦", "Valentine's Day": "情人节", "International Women's Day": "国际妇女节", "Earth Day": "世界地球日", "International Children's Day": "国际儿童节", "Halloween": "万圣节", "Christmas Day": "圣诞节"][entry.name] ?? entry.name
    }

    private func badgeInfo(for kind: HolidayKind) -> (text: Color, background: Color, border: Color, badgeText: String) {
        switch kind {
        case .chinaOfficial:
            return (text: holidayColors.officialRed, background: holidayColors.officialRedBg, border: holidayColors.officialRedBorder, badgeText: "休")
        case .chinaWorkday:
            return (text: holidayColors.workdayAmber, background: holidayColors.workdayAmberBg, border: holidayColors.workdayAmberBorder, badgeText: "班")
        case .international:
            return (text: theme.interactiveAccent.color, background: theme.interactiveAccent.color.opacity(0.10), border: theme.interactiveAccent.color.opacity(0.24), badgeText: "节")
        }
    }
}

/// 独立的隐式垂直滚动条：平日透明隐藏，滚动或悬停时平滑淡入，停止后平滑淡出隐匿
private struct ImplicitVerticalScrollBar: View {
    let theme: ThemeDefinition
    @State private var isVisible = false
    @State private var isHovered = false
    @State private var hideTask: Task<Void, Never>? = nil
    @State private var metrics = CalendarScrollMetrics(minY: 0, contentHeight: 0)

    var body: some View {
        GeometryReader { viewport in
            let viewHeight = viewport.size.height
            let contentHeight = max(metrics.contentHeight, viewHeight * 4.0)
            let thumbHeight = max(36, viewHeight * (viewHeight / max(1, contentHeight)))
            let maxTravel = max(0, viewHeight - thumbHeight)
            let scrollProgress = max(0, min(1, (-metrics.minY) / max(1, contentHeight - viewHeight)))
            let thumbOffset = scrollProgress * maxTravel

            ZStack(alignment: .topTrailing) {
                // 响应悬停区域
                Color.clear
                    .frame(width: 14)
                    .contentShape(Rectangle())
                    .onHover { hovering in
                        isHovered = hovering
                        updateVisibility(forceShow: hovering)
                    }

                // 隐式毛玻璃胶囊滑块
                Capsule()
                    .fill(theme.interactiveAccent.color.opacity(isHovered ? 0.75 : 0.45))
                    .frame(width: isHovered ? 5.5 : 4, height: thumbHeight)
                    .offset(y: thumbOffset)
                    .opacity(isVisible || isHovered ? 1.0 : 0.0)
                    .animation(.easeInOut(duration: 0.22), value: isVisible || isHovered)
                    .animation(.easeInOut(duration: 0.15), value: isHovered)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
        }
        .frame(width: 14)
        .onPreferenceChange(CalendarScrollOffsetPreferenceKey.self) { newMetrics in
            let moved = abs(newMetrics.minY - metrics.minY) > 0.5
            let resized = abs(newMetrics.contentHeight - metrics.contentHeight) > 1
            guard moved || resized else { return }
            metrics = newMetrics
            if moved {
                updateVisibility(forceShow: false)
            }
        }
    }

    private func updateVisibility(forceShow: Bool) {
        hideTask?.cancel()
        if forceShow {
            isVisible = true
            return
        }
        isVisible = true
        hideTask = Task {
            try? await Task.sleep(nanoseconds: 750_000_000)
            guard !Task.isCancelled else { return }
            if !isHovered {
                withAnimation(.easeOut(duration: 0.35)) {
                    isVisible = false
                }
            }
        }
    }
}

private struct CalendarScrollMetrics: Equatable {
    let minY: CGFloat
    let contentHeight: CGFloat
}

private struct CalendarScrollOffsetPreferenceKey: PreferenceKey {
    static let defaultValue = CalendarScrollMetrics(minY: 0, contentHeight: 0)
    static func reduce(value: inout CalendarScrollMetrics, nextValue: () -> CalendarScrollMetrics) {
        value = nextValue()
    }
}

private struct MonthPosition: Equatable {
    let month: Date
    let minY: CGFloat
    let maxY: CGFloat
}

private struct MonthPositionPreferenceKey: PreferenceKey {
    static let defaultValue: [MonthPosition] = []
    static func reduce(value: inout [MonthPosition], nextValue: () -> [MonthPosition]) {
        value.append(contentsOf: nextValue())
    }
}

private struct ScrollRequest: Equatable {
    let id = UUID()
    let month: Date
}

@MainActor
private final class HolidayCalendarDataCache {
    static let shared = HolidayCalendarDataCache()
    private var gregorian: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .autoupdatingCurrent
        return calendar
    }()
    private var chinese: Calendar = {
        var calendar = Calendar(identifier: .chinese)
        calendar.timeZone = .autoupdatingCurrent
        return calendar
    }()

    private var lunarCache: [Date: (text: String, isFirstDay: Bool, fullText: String)] = [:]
    private var entriesByYearCache: [Int: [HolidayEntry]] = [:]
    private var dayEntriesCache: [Date: [HolidayEntry]] = [:]

    func invalidateAll() {
        lunarCache.removeAll()
        entriesByYearCache.removeAll()
        dayEntriesCache.removeAll()
    }

    func lunarInfo(for date: Date) -> (text: String, isFirstDay: Bool, fullText: String) {
        let start = gregorian.startOfDay(for: date)
        if let cached = lunarCache[start] { return cached }
        let comps = chinese.dateComponents([.month, .day, .isLeapMonth], from: start)
        let m = comps.month ?? 1
        let d = comps.day ?? 1
        let isLeap = comps.isLeapMonth ?? false
        let mName = lunarMonthName(m, isLeap: isLeap)
        let dName = lunarDayName(d)
        let text = d == 1 ? mName : dName
        let isFirstDay = d == 1
        let full = mName + dName
        let result = (text: text, isFirstDay: isFirstDay, fullText: full)
        lunarCache[start] = result
        return result
    }

    func entries(for year: Int) -> [HolidayEntry] {
        if let cached = entriesByYearCache[year] { return cached }
        let list = HolidayCalendar.entries(for: year, calendar: gregorian)
        entriesByYearCache[year] = list
        return list
    }

    func entriesForDay(_ date: Date) -> [HolidayEntry] {
        let start = gregorian.startOfDay(for: date)
        if let cached = dayEntriesCache[start] { return cached }
        let year = gregorian.component(.year, from: start)
        let all = entries(for: year)
        let matches = all.filter { gregorian.isDate($0.date, inSameDayAs: start) }
        dayEntriesCache[start] = matches
        return matches
    }

    private func lunarMonthName(_ month: Int, isLeap: Bool) -> String {
        let names = ["正月", "二月", "三月", "四月", "五月", "六月", "七月", "八月", "九月", "十月", "冬月", "腊月"]
        guard names.indices.contains(month - 1) else { return "" }
        return (isLeap ? "闰" : "") + names[month - 1]
    }

    private func lunarDayName(_ day: Int) -> String {
        let names = ["初一", "初二", "初三", "初四", "初五", "初六", "初七", "初八", "初九", "初十", "十一", "十二", "十三", "十四", "十五", "十六", "十七", "十八", "十九", "二十", "廿一", "廿二", "廿三", "廿四", "廿五", "廿六", "廿七", "廿八", "廿九", "三十"]
        guard names.indices.contains(day - 1) else { return "" }
        return names[day - 1]
    }
}

private struct MonthAgendaRow: Identifiable {
    let entry: HolidayEntry
    let dateText: String
    var id: String { entry.id }
}

/// 假期/调休/周末颜色全部取自当前主题的语义状态色，随三套配色自动变化。
private struct HolidayColors {
    let theme: ThemeDefinition

    var officialRed: Color { theme.text.failure.color }
    var officialRedBg: Color { theme.text.failure.color.opacity(0.12) }
    var officialRedBorder: Color { theme.text.failure.color.opacity(0.24) }

    var workdayAmber: Color { theme.text.permission.color }
    var workdayAmberBg: Color { theme.text.permission.color.opacity(0.12) }
    var workdayAmberBorder: Color { theme.text.permission.color.opacity(0.24) }

    var weekendText: Color { theme.text.failure.color.opacity(0.78) }
}

private extension Array where Element: Hashable {
    func uniqued() -> [Element] { var seen = Set<Element>(); return filter { seen.insert($0).inserted } }
}
