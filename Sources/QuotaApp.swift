import AppKit
import QuartzCore
import SwiftUI
import ServiceManagement

enum QuotaTab: Hashable {
    case remaining, tokenUsage
}

@MainActor
final class QuotaStore: ObservableObject {
    @Published private(set) var snapshot: QuotaSnapshot?
    @Published private(set) var isRefreshing = false
    @Published private(set) var error: String?
    @Published private(set) var isUsingResetCredit = false
    @Published private(set) var resetCreditMessage: String?
    private var isConfirmingResetCredit = false
    @Published private(set) var activity: RunActivity
    @Published var selectedTab: QuotaTab = .remaining {
        didSet {
            guard oldValue != selectedTab else { return }
            onChange?()
            if selectedTab == .tokenUsage, tokenUsage == nil { refreshTokenUsage() }
        }
    }
    @Published private(set) var tokenUsage: TokenUsage?
    @Published private(set) var tokenUsageUpdatedAt: Date?
    @Published private(set) var tokenUsageError: String?
    @Published private var tokenUsageRequest: UUID?
    @Published private(set) var loginEnabled = SMAppService.mainApp.status == .enabled
    @Published private(set) var loginMessage: String?
    var onChange: (() -> Void)?
    var onActivityChange: (() -> Void)?
    private var timer: Timer?
    private var activityMonitor: RunMetricsMonitor?
    private var monitoringID: UUID?

    init(snapshot: QuotaSnapshot? = nil, activity: RunActivity = .empty) {
        self.snapshot = snapshot
        self.activity = activity
    }

    var needsSync: Bool { error != nil || snapshot?.hasExpiredWindow == true }
    var statusDescription: String {
        let five = snapshot?.fiveHour?.percentage(showUsed: false) ?? "未知"
        let week = snapshot?.weekly?.percentage(showUsed: false) ?? "未知"
        return "5 小时 \(five) · 每周 \(week)"
    }

    func start() {
        guard timer == nil else { return }
        let monitoringID = UUID()
        self.monitoringID = monitoringID
        activityMonitor = RunMetricsMonitor { [weak self] activity in
            MainActor.assumeIsolated {
                guard let self, self.monitoringID == monitoringID, !self.activity.hasSameDisplay(as: activity) else { return }
                self.activity = activity
                self.onActivityChange?()
            }
        }
        activityMonitor?.start()
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        if let timer { timer.tolerance = 6; RunLoop.main.add(timer, forMode: .common) }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        monitoringID = nil
        activityMonitor?.stop()
        activityMonitor = nil
    }

    func refresh() {
        guard !isRefreshing, !isUsingResetCredit, !isConfirmingResetCredit else { return }
        isRefreshing = true
        onChange?()
        let customPath = UserDefaults.standard.string(forKey: "codexPath")
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let result = Result { try CodexClient.fetch(customPath: customPath) }
            DispatchQueue.main.async {
                guard let self else { return }
                self.isRefreshing = false
                switch result {
                case .success(let snapshot):
                    self.snapshot = snapshot
                    self.error = nil
                case .failure(let error):
                    self.error = error.localizedDescription
                }
                self.onChange?()
            }
        }
    }

    var isRefreshingTokenUsage: Bool { tokenUsageRequest != nil }

    func refreshTokenUsage() {
        guard !isRefreshingTokenUsage else { return }
        let request = UUID()
        tokenUsageRequest = request
        tokenUsageError = nil
        onChange?()
        let customPath = UserDefaults.standard.string(forKey: "codexPath")
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let result = Result { try CodexClient.fetchTokenUsage(customPath: customPath) }
            DispatchQueue.main.async {
                guard let self, self.tokenUsageRequest == request else { return }
                self.tokenUsageRequest = nil
                switch result {
                case .success(let usage):
                    self.tokenUsage = usage
                    self.tokenUsageUpdatedAt = Date()
                case .failure(QuotaError.rpc(-32601, _)):
                    self.tokenUsageError = "当前 Codex 版本不支持查询 Token 消耗，请更新后重试。"
                case .failure(QuotaError.timedOut):
                    self.tokenUsageError = "查询超时，请稍后刷新。"
                case .failure:
                    self.tokenUsageError = "请检查 Codex 登录与网络连接，再刷新重试。"
                }
                self.onChange?()
            }
        }
    }

    private func refreshAfterChangingCodex() {
        tokenUsageRequest = nil
        tokenUsage = nil
        tokenUsageUpdatedAt = nil
        tokenUsageError = nil
        refresh()
        if selectedTab == .tokenUsage { refreshTokenUsage() }
    }

    func confirmResetCredit(_ credit: RateLimitResetCredit?) {
        guard !isRefreshing, !isUsingResetCredit, !isConfirmingResetCredit, !needsSync,
              let credits = snapshot?.resetCredits, credits.availableCount > 0 else { return }
        if let credit, !credits.availableDetails.contains(where: { $0.id == credit.id }) { return }
        isConfirmingResetCredit = true
        let alert = NSAlert()
        alert.messageText = "确认使用限额重置券？"
        var detail = "确认后将消耗 1 张券，用于重置符合条件的 Codex 限额。"
        if let credit {
            detail += "\n\n\(credit.title ?? "限额重置券")"
            if let expiration = credit.expirationDate {
                detail += "\n到期：\(expiration.formatted(date: .numeric, time: .shortened))"
            }
        } else {
            detail += "\n\n将由 Codex 选择一张可用券。"
        }
        alert.informativeText = detail
        alert.alertStyle = .warning
        alert.addButton(withTitle: "确认使用").keyEquivalent = ""
        alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
        let confirmed = alert.runModal() == .alertFirstButtonReturn
        isConfirmingResetCredit = false
        guard confirmed else { return }

        isUsingResetCredit = true
        resetCreditMessage = "正在使用重置券…"
        onChange?()
        // Keep the same key after an uncertain result, including across restarts.
        let attemptID = credit?.id ?? "automatic"
        var attempts = UserDefaults.standard.dictionary(forKey: "resetCreditAttempts") as? [String: String] ?? [:]
        let key = attempts[attemptID] ?? UUID().uuidString
        attempts[attemptID] = key
        UserDefaults.standard.set(attempts, forKey: "resetCreditAttempts")
        let customPath = snapshot?.executable.path
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let result = Result { try CodexClient.consumeResetCredit(creditID: credit?.id, idempotencyKey: key, customPath: customPath) }
            DispatchQueue.main.async {
                guard let self else { return }
                self.isUsingResetCredit = false
                switch result {
                case .success(let outcome):
                    var saved = UserDefaults.standard.dictionary(forKey: "resetCreditAttempts") as? [String: String] ?? [:]
                    saved.removeValue(forKey: attemptID)
                    UserDefaults.standard.set(saved, forKey: "resetCreditAttempts")
                    self.resetCreditMessage = outcome.message
                case .failure(let error):
                    self.resetCreditMessage = "未能确认使用结果：\(error.localizedDescription) 刷新后可重试同一张券。"
                }
                self.onChange?()
                self.refresh()
            }
        }
    }

    func setLogin(_ enabled: Bool) {
        defer { onChange?() }
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
            loginEnabled = SMAppService.mainApp.status == .enabled
            loginMessage = SMAppService.mainApp.status == .requiresApproval
                ? "请到系统设置 → 通用 → 登录项中允许 Codex Quota Bar。" : nil
        } catch {
            loginMessage = "无法修改登录项：\(error.localizedDescription)"
        }
    }

    func chooseCodex() {
        let panel = NSOpenPanel()
        panel.title = "选择 Codex 可执行文件"
        panel.message = "通常位于 /opt/homebrew/bin/codex 或 Codex 应用的 Contents/Resources 中。"
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.directoryURL = URL(fileURLWithPath: "/opt/homebrew/bin")
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, let url = panel.url {
            guard FileManager.default.isExecutableFile(atPath: url.path) else {
                error = "所选文件不可执行，请选择 Codex CLI 可执行文件。"
                onChange?()
                return
            }
            UserDefaults.standard.set(url.path, forKey: "codexPath")
            refreshAfterChangingCodex()
        }
    }

    func useAutomaticPath() {
        UserDefaults.standard.removeObject(forKey: "codexPath")
        refreshAfterChangingCodex()
    }
}

private struct LastRunCard: View {
    let activity: RunActivity
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("上一轮").font(.system(size: 11, weight: .medium))
                if let run = activity.lastCompleted {
                    Text(run.completedAt, format: .dateTime.hour().minute()).foregroundStyle(.secondary)
                }
                Spacer()
                Text(activity.activeCount > 1 ? "\(activity.activeCount) 个任务运行中" : activity.displayStatus.title)
                    .foregroundStyle(Color(MenuStatusPalette.indicator(activity.displayStatus, dark: colorScheme == .dark)))
            }
            .font(.system(size: 10))
            HStack(spacing: 12) {
                metric("平均速率", value: RunFormatting.rate(activity.lastCompleted?.averageRate))
                Divider().frame(height: 30)
                metric("首 Token 延迟", value: RunFormatting.latency(activity.lastCompleted?.firstTokenMilliseconds))
            }
            Text(activity.notice ?? "平均速率含等待与工具耗时 · 运行中保留上一轮")
                .font(.system(size: 9.5)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .background(Color.primary.opacity(0.025), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.5))
        .help("数值保留上一轮成功完成任务的统计。速率为输出 Token 数除以整轮耗时的估算平均值，包含等待与工具耗时。延迟采用 Codex 记录的首 Token 延迟，缺失时显示 —。多个任务运行时，菜单栏显示最近启动任务的速率。")
    }

    private func metric(_ title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.system(size: 10)).foregroundStyle(.secondary)
            Text(verbatim: value).font(.system(size: 19)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct WindowRingCard: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let title: String
    let subtitle: String
    let window: LimitWindow?

    private var fraction: Double { (window?.remaining ?? 0) / 100 }
    private var percentage: String { window?.percentage(showUsed: false) ?? "—" }

    private var color: Color {
        guard let remaining = window?.remaining else { return .secondary }
        return remaining <= 10 ? .red : remaining <= 25 ? .orange : Color(red: 0.12, green: 0.65, blue: 0.47)
    }

    var body: some View {
        VStack(spacing: 0) {
            Text(title).font(.system(size: 13, weight: .medium))
            Text(subtitle)
                .font(.system(size: 10)).foregroundStyle(.secondary)
                .padding(.top, 4)

            ZStack {
                Circle().stroke(Color.primary.opacity(0.08), lineWidth: 4)
                Circle()
                    .trim(from: 0, to: fraction)
                    .stroke(color, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: fraction)
                ZStack {
                    Text(verbatim: percentage)
                        .font(.system(size: 31, weight: .regular))
                        .monospacedDigit()
                        .lineLimit(1).minimumScaleFactor(0.65)
                        .frame(width: 74)
                        .id(percentage)
                        .transition(.opacity)
                }
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: percentage)
            }
            .padding(3)
            .frame(width: 92, height: 92)
            .padding(.top, 16)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(title)剩余 \(window?.percentage(showUsed: false) ?? "未知")")

            TimelineView(.periodic(from: .now, by: 1)) { context in
                VStack(spacing: 6) {
                    if let reset = window?.resetDate {
                        Text(countdown(to: reset, now: context.date))
                            .font(.system(size: 10.5))
                        Text(reset, format: .dateTime.month(.twoDigits).day(.twoDigits).hour().minute())
                            .font(.system(size: 10)).foregroundStyle(.secondary)
                            .help("本地时区的重置时间")
                    } else {
                        Text(window == nil ? "账户未提供此窗口" : "未提供重置时间")
                            .font(.system(size: 10.5)).foregroundStyle(.secondary)
                        Text("—").font(.system(size: 10)).foregroundStyle(.secondary)
                    }
                }
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 16)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity, minHeight: 219, alignment: .top)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Color.primary.opacity(0.025), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.5))
    }

    private func countdown(to reset: Date, now: Date) -> String {
        let seconds = Int(ceil(reset.timeIntervalSince(now)))
        guard seconds > 0 else { return "重置时间已到，等待同步" }
        let minutes = (seconds + 59) / 60
        if minutes >= 1440 { return "\(minutes / 1440)天 \(minutes % 1440 / 60)小时后重置" }
        if minutes >= 60 { return "\(minutes / 60)小时 \(minutes % 60)分钟后重置" }
        return "\(minutes)分钟后重置"
    }
}

private struct QuotaPressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled
    var showsBackground = false

    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed
        configuration.label
            .font(showsBackground ? .system(size: 11, weight: .medium) : nil)
            .padding(.horizontal, showsBackground ? 9 : 0)
            .padding(.vertical, showsBackground ? 5 : 0)
            .background(Color.primary.opacity(showsBackground ? 0.08 : 0), in: RoundedRectangle(cornerRadius: 6))
            .opacity(isEnabled ? (pressed ? 0.72 : 1) : 0.55)
            .scaleEffect(pressed && !reduceMotion ? 0.96 : 1)
            .contentShape(Rectangle())
            .animation(reduceMotion ? nil : .easeOut(duration: pressed ? 0.07 : 0.14), value: pressed)
    }
}

private struct ResetCreditsCard: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var store: QuotaStore
    let credits: RateLimitResetCredits

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "ticket").foregroundStyle(.secondary)
                Text("限额重置券").font(.system(size: 12, weight: .medium))
                Spacer()
                Text("\(credits.availableCount) 张可用")
                    .font(.system(size: 13, weight: .medium)).monospacedDigit()
            }
            if credits.availableDetails.isEmpty {
                Text("已取得可用数量，暂未提供有效期详情")
                    .font(.system(size: 10.5)).foregroundStyle(.secondary)
                useButton(nil)
            } else {
                VStack(alignment: .leading, spacing: 9) {
                    ForEach(credits.availableDetails) { credit in
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(credit.title ?? "限额重置券")
                                    .font(.system(size: 11))
                                if let expiration = credit.expirationDate {
                                    Text("到期：\(expiration.formatted(date: .numeric, time: .shortened))")
                                        .foregroundStyle(.secondary)
                                } else {
                                    Text("未提供到期时间").foregroundStyle(.secondary)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            useButton(credit)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .transition(.opacity)
                    }
                }
                .font(.system(size: 10))
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: credits.availableDetails.map(\.id))
        .fixedSize(horizontal: false, vertical: true)
        .padding(12)
        .background(Color.primary.opacity(0.025), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.5))
    }

    private func useButton(_ credit: RateLimitResetCredit?) -> some View {
        Button(credit == nil ? "使用一张" : "使用") { store.confirmResetCredit(credit) }
            .buttonStyle(QuotaPressStyle(showsBackground: true))
            .disabled(store.isUsingResetCredit || store.isRefreshing || store.needsSync)
            .accessibilityLabel("使用\(credit?.title ?? "限额重置券")，需要确认")
    }
}

private struct TokenCountText: View {
    let count: Int64?

    var body: some View {
        if let count {
            let fullCount = "\(count.formatted()) Token"
            Text(verbatim: Self.compact(count))
                .help(fullCount)
                .accessibilityLabel(Text(verbatim: fullCount))
        } else {
            Text("—")
        }
    }

    static func compact(_ count: Int64) -> String {
        let number = FloatingPointFormatStyle<Double>.number
            .precision(.fractionLength(0...2))
            .rounded(rule: .towardZero)
        if count >= 100_000_000 { return (Double(count) / 100_000_000).formatted(number) + " 亿" }
        if count >= 10_000 { return (Double(count) / 10_000).formatted(number) + " 万" }
        return count.formatted()
    }
}

private struct TokenUsageHeatmap: View {
    private static let weekdays = ["一", "二", "三", "四", "五", "六", "日"]
    private static let cellSize: CGFloat = 38
    private static let gap: CGFloat = 4
    private static let missingColor = Color.secondary.opacity(0.25)
    private static let zeroColor = Color.secondary.opacity(0.12)
    private static let palette = [0xAAD7AD, 0x6CBD72, 0x48A250, 0x33823A].map {
        Color(nsColor: MenuStatusPalette.color($0))
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var selectedMonth: Date?
    @State private var entryEdge: Edge = .trailing
    @State private var hoveredDay: Date?
    private let calendar: Calendar
    private let dateFormat: DateFormatter
    private let tokensByDay: [Date: Int64]
    private let firstMonth: Date
    private let lastMonth: Date
    private let peak: Double

    init?(days: [TokenUsage.Day]) {
        var calendar = Calendar(identifier: .gregorian)
        // Treat the API's date-only buckets as calendar labels.
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        calendar.firstWeekday = 2
        let dateFormat = DateFormatter()
        dateFormat.locale = Locale(identifier: "en_US_POSIX")
        dateFormat.calendar = calendar
        dateFormat.timeZone = calendar.timeZone
        dateFormat.dateFormat = "yyyy-MM-dd"
        var tokensByDay: [Date: Int64] = [:]
        for day in days where day.tokens >= 0 {
            guard let date = dateFormat.date(from: day.startDate),
                  dateFormat.string(from: date) == day.startDate else { continue }
            tokensByDay[date] = day.tokens
        }
        guard let firstDay = tokensByDay.keys.min(), let lastDay = tokensByDay.keys.max(),
              let firstMonth = calendar.dateInterval(of: .month, for: firstDay)?.start,
              let lastMonth = calendar.dateInterval(of: .month, for: lastDay)?.start else { return nil }
        self.calendar = calendar
        self.dateFormat = dateFormat
        self.tokensByDay = tokensByDay
        self.firstMonth = firstMonth
        self.lastMonth = lastMonth
        self.peak = Double(max(1, tokensByDay.values.max() ?? 0))
    }

    private var month: Date {
        min(lastMonth, max(firstMonth, selectedMonth ?? lastMonth))
    }

    private var monthTitle: String {
        let components = calendar.dateComponents([.year, .month], from: month)
        return "\(components.year ?? 0) 年 \(components.month ?? 0) 月"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                monthButton("上个月", icon: "chevron.left", offset: -1, disabled: month == firstMonth)
                Spacer()
                Text(verbatim: monthTitle).font(.system(size: 13, weight: .medium))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                monthButton("下个月", icon: "chevron.right", offset: 1, disabled: month == lastMonth)
            }
            HStack(spacing: Self.gap) {
                ForEach(Self.weekdays, id: \.self) { weekday in
                    Text(weekday).frame(width: Self.cellSize)
                }
            }
            .frame(maxWidth: .infinity)
            .font(.system(size: 10)).foregroundStyle(.secondary)
            .accessibilityHidden(true)

            ZStack {
                monthGrid(month)
                    .id(month)
                    .transition(reduceMotion ? .identity : .asymmetric(
                        insertion: .move(edge: entryEdge).combined(with: .opacity),
                        removal: .move(edge: entryEdge == .trailing ? .leading : .trailing).combined(with: .opacity)
                    ))
            }
            .clipped()
            hoverDetails
            HStack(spacing: 4) {
                missingTile.frame(width: 10, height: 10)
                Text("无记录")
                RoundedRectangle(cornerRadius: 2).fill(Self.zeroColor)
                    .frame(width: 10, height: 10).padding(.leading, 4)
                Text("0")
                Spacer()
                Text("少")
                ForEach(Self.palette.indices, id: \.self) { level in
                    RoundedRectangle(cornerRadius: 2).fill(Self.palette[level])
                        .frame(width: 10, height: 10)
                }
                Text("多")
            }
            .font(.system(size: 10)).foregroundStyle(.secondary)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("虚线表示无记录，灰色表示零消耗。绿色越深，消耗越高。")
        }
    }

    private var hoverDetails: some View {
        HStack(spacing: 8) {
            if let day = hoveredDay, calendar.isDate(day, equalTo: month, toGranularity: .month) {
                Text(verbatim: dateFormat.string(from: day))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Text(verbatim: tokensByDay[day].map { "\(TokenCountText.compact($0)) Token" } ?? "无记录")
                    .fontWeight(.medium)
                    .lineLimit(1).minimumScaleFactor(0.65)
            } else {
                Text("悬浮日期格查看消耗").foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
        }
        .font(.system(size: 11)).monospacedDigit()
        .padding(.horizontal, 9)
        .frame(height: 26)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 6))
        .accessibilityHidden(true)
    }

    private var missingTile: some View {
        RoundedRectangle(cornerRadius: 3).strokeBorder(Self.missingColor, style: StrokeStyle(lineWidth: 1, dash: [2, 2]))
    }

    private func monthButton(_ title: String, icon: String, offset: Int, disabled: Bool) -> some View {
        Button {
            guard let next = calendar.date(byAdding: .month, value: offset, to: month) else { return }
            hoveredDay = nil
            entryEdge = offset > 0 ? .trailing : .leading
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                selectedMonth = next == lastMonth ? nil : next
            }
        } label: {
            Image(systemName: icon).font(.system(size: 11, weight: .semibold))
                .frame(width: 26, height: 24)
        }
        .buttonStyle(QuotaPressStyle())
        .disabled(disabled)
        .help(title)
        .accessibilityLabel(Text(verbatim: title))
    }

    private func monthGrid(_ month: Date) -> some View {
        let leadingDays = (calendar.component(.weekday, from: month) - calendar.firstWeekday + 7) % 7
        let dayCount = calendar.range(of: .day, in: .month, for: month)?.count ?? 0
        return VStack(spacing: Self.gap) {
            ForEach(0..<6) { week in
                HStack(spacing: Self.gap) {
                    ForEach(0..<7) { weekday in
                        let offset = week * 7 + weekday - leadingDays
                        Group {
                            if (0..<dayCount).contains(offset),
                               let date = calendar.date(byAdding: .day, value: offset, to: month) {
                                tile(for: date)
                            } else {
                                Color.clear.accessibilityHidden(true)
                            }
                        }
                        .frame(width: Self.cellSize, height: Self.cellSize)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func usageText(for date: Date) -> String {
        tokensByDay[date].map { "\($0.formatted()) Token" } ?? "无记录"
    }

    private func tile(for date: Date) -> some View {
        let tokens = tokensByDay[date]
        let darkestLevel = Self.palette.count - 1
        let level = min(darkestLevel, Int(Double(tokens ?? 0) / peak * Double(Self.palette.count)))
        let dateColor = if level == darkestLevel {
            Color.white.opacity(0.95)
        } else if (tokens ?? 0) > 0 {
            Color(nsColor: MenuStatusPalette.color(0x14351B)).opacity(level == 2 ? 0.9 : 0.76)
        } else {
            Color.primary.opacity(tokens == nil ? 0.40 : 0.65)
        }
        let label = "\(dateFormat.string(from: date)) · \(usageText(for: date))"
        return ZStack {
            if let tokens {
                RoundedRectangle(cornerRadius: 3)
                    .fill(tokens == 0 ? Self.zeroColor : Self.palette[level])
            } else {
                missingTile
            }
            Text(calendar.component(.day, from: date).formatted())
                .font(.system(size: 10, weight: .medium)).monospacedDigit()
                .foregroundStyle(dateColor)
        }
        .overlay {
            if hoveredDay == date {
                RoundedRectangle(cornerRadius: 3)
                    .strokeBorder(level == darkestLevel ? Color.white.opacity(0.75) : Self.palette[darkestLevel], lineWidth: 1)
                    .allowsHitTesting(false)
            }
        }
        .contentShape(Rectangle())
        .onHover { inside in
            if inside, calendar.isDate(date, equalTo: month, toGranularity: .month) {
                hoveredDay = date
            } else if hoveredDay == date {
                hoveredDay = nil
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: label))
    }
}

private struct TokenUsageTab: View {
    let usage: TokenUsage?
    let isLoading: Bool
    let error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let error {
                VStack(alignment: .leading, spacing: 4) {
                    Label(usage == nil ? "暂未取得 Token 用量" : "刷新失败，显示上次用量", systemImage: "exclamationmark.triangle")
                        .font(.system(size: 12, weight: .medium))
                    Text(error).font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }
            if let usage {
                HStack(spacing: 10) {
                    metric("累计 Token", value: usage.summary?.lifetimeTokens)
                    metric("单日峰值", value: usage.summary?.peakDailyTokens)
                }
                if let heatmap = TokenUsageHeatmap(days: usage.dailyUsageBuckets ?? []) {
                    heatmap
                } else {
                    Text(usage.dailyUsageBuckets == nil ? "服务暂未提供每日用量" : "暂无每日用量记录")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }
            } else if error == nil {
                Text(isLoading ? "正在读取 Token 用量…" : "暂未取得 Token 用量")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 96)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func metric(_ title: String, value: Int64?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.system(size: 11)).foregroundStyle(.secondary)
            TokenCountText(count: value)
                .font(.system(size: 19, weight: .medium)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.5)
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10))
    }
}

struct QuotaPopover: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var store: QuotaStore
    private var hasCredits: Bool { (store.snapshot?.resetCredits?.availableCount ?? 0) > 0 }
    private var showingUsage: Bool { store.selectedTab == .tokenUsage }
    private var refreshingTab: Bool { showingUsage ? store.isRefreshingTokenUsage : store.isRefreshing }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 9) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(showingUsage ? "Codex Token 消耗" : "Codex 额度").font(.system(size: 17, weight: .medium))
                    Text(showingUsage ? "Codex 账户用量" : "\(store.snapshot?.bucket.planType?.capitalized ?? "ChatGPT") · 每分钟自动刷新")
                        .font(.system(size: 10.5)).foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    if showingUsage { store.refreshTokenUsage() } else { store.refresh() }
                } label: {
                    ZStack {
                        if refreshingTab { ProgressView().controlSize(.small).scaleEffect(0.75) }
                        else { Image(systemName: "arrow.clockwise").font(.system(size: 14)).foregroundStyle(.secondary) }
                    }.frame(width: 24, height: 24)
                }
                    .buttonStyle(QuotaPressStyle()).disabled(refreshingTab).help("立即刷新")
                    .accessibilityLabel("立即刷新")
            }
            .padding(.horizontal, 20)
            Picker("显示", selection: $store.selectedTab) {
                Text("剩余额度").tag(QuotaTab.remaining)
                Text("Token 消耗").tag(QuotaTab.tokenUsage)
            }.pickerStyle(.segmented).labelsHidden()
                .padding(.horizontal, 20)

            if showingUsage {
                TokenUsageTab(usage: store.tokenUsage, isLoading: store.isRefreshingTokenUsage, error: store.tokenUsageError)
                    .padding(.horizontal, 20)
            } else {
                quotaDetails
            }

            footer
        }
        .padding(.vertical, 20)
        .frame(width: 340)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var quotaDetails: some View {
        HStack(alignment: .top, spacing: 12) {
            WindowRingCard(title: "5 小时限额", subtitle: "当前窗口可用", window: store.snapshot?.fiveHour)
                .frame(width: 150)
            WindowRingCard(title: "每周限额", subtitle: "本周可用", window: store.snapshot?.weekly)
                .frame(width: 150)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 14)

        if hasCredits || store.resetCreditMessage != nil {
            VStack(alignment: .leading, spacing: 8) {
                if let credits = store.snapshot?.resetCredits, hasCredits {
                    ResetCreditsCard(store: store, credits: credits)
                        .padding(.horizontal, 14)
                        .transition(.opacity)
                }
                if let message = store.resetCreditMessage {
                    HStack(spacing: 6) {
                        if store.isUsingResetCredit {
                            ProgressView().controlSize(.small).scaleEffect(0.65)
                                .frame(width: 14, height: 14)
                        }
                        Text(message).id(message).transition(.opacity)
                    }
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 20)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: message)
                }
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: hasCredits ? 0.18 : 0.14), value: hasCredits)
        }

        LastRunCard(activity: store.activity)
            .padding(.horizontal, 14)

        if let error = store.error {
            HStack(alignment: .top, spacing: 7) {
                Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 4) {
                    Text(store.snapshot == nil ? "暂未取得额度" : "刷新失败，显示上次数据")
                    Text(error).font(.system(size: 10)).foregroundStyle(.secondary)
                }
            }
            .font(.system(size: 11))
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
            .padding(.horizontal, 16)
        }
    }

    @ViewBuilder private var footer: some View {
        VStack(spacing: 12) {
            Divider().overlay(Color.primary.opacity(0.025))
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    if showingUsage {
                        if let updated = store.tokenUsageUpdatedAt {
                            Text("\(store.tokenUsageError == nil ? "更新于" : "上次数据") \(updated.formatted(date: .omitted, time: .standard))")
                        }
                        Text("来源：Codex 账户统计")
                    } else if let snapshot = store.snapshot {
                        Text("\(store.needsSync ? "上次数据" : "更新于") \(snapshot.fetchedAt.formatted(date: .omitted, time: .standard))")
                    } else {
                        Text(store.isRefreshing ? "正在连接本机 Codex…" : "暂未取得额度")
                    }
                    if !showingUsage { Text("剩余百分比 · 共用本机 Codex 登录") }
                }.font(.system(size: 10)).foregroundStyle(.secondary)
                Spacer()
                Menu {
                    Toggle("登录时启动", isOn: Binding(get: { store.loginEnabled }, set: { store.setLogin($0) }))
                    Button("打开 Codex") { openCodex() }
                    Divider()
                    Button("选择 Codex 可执行文件…") { store.chooseCodex() }
                    Button("恢复自动查找") { store.useAutomaticPath() }
                    Divider()
                    Button("退出 Codex Quota Bar") { NSApp.terminate(nil) }
                } label: { Image(systemName: "gearshape") }
                .menuStyle(.borderlessButton).fixedSize().help("设置")
            }
        }
        .padding(.horizontal, 20)
        if let message = store.loginMessage {
            Text(message).font(.system(size: 10)).foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 20)
        }
    }

    private func openCodex() {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.openai.codex") {
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        }
    }
}

enum MenuStatusPalette {
    static func color(_ rgb: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((rgb >> 16) & 255) / 255,
                green: CGFloat((rgb >> 8) & 255) / 255, blue: CGFloat(rgb & 255) / 255, alpha: 1)
    }

    static func background(dark: Bool) -> NSColor { color(dark ? 0x202329 : 0xF6F7F9) }

    static func foreground(_ status: RunStatus) -> NSColor {
        status == .running ? .white : .labelColor
    }

    static func fill(_ status: RunStatus, dark: Bool) -> NSColor? {
        let rgb: UInt32
        switch status {
        case .idle: return nil
        case .running: rgb = dark ? 0x1D4ED8 : 0x2563EB
        case .completed: rgb = dark ? 0x173F2C : 0xDDF2E5
        case .cancelled: rgb = dark ? 0x493D13 : 0xFFF0BC
        case .failed: rgb = dark ? 0x4F2429 : 0xFCE0E2
        case .unavailable: rgb = dark ? 0x51351B : 0xFFE5CD
        }
        return color(rgb)
    }

    static func indicator(_ status: RunStatus, dark: Bool) -> NSColor {
        let rgb: UInt32
        switch status {
        case .idle: rgb = dark ? 0xABB3C0 : 0x707780
        case .running: rgb = dark ? 0x5CB1FF : 0x0066D6
        case .completed: rgb = dark ? 0x45DA84 : 0x118144
        case .cancelled: rgb = dark ? 0xFFD84D : 0x9C7200
        case .failed: rgb = dark ? 0xFF6A73 : 0xC52632
        case .unavailable: rgb = dark ? 0xFFAA4D : 0xBF5900
        }
        return color(rgb)
    }
}

@MainActor
final class StatusTextView: NSView {
    private struct Cell: Equatable {
        enum Kind { case missing, loadingQuota, quota, waitingForRate, rate }
        var kind: Kind = .missing
        var text = "—"

        var isWaiting: Bool { kind == .loadingQuota || kind == .waitingForRate }
    }

    private struct TimedTransition {
        let start: CFTimeInterval
        let duration: CFTimeInterval

        func progress(at time: CFTimeInterval) -> CGFloat {
            let t = CGFloat(min(1, max(0, (time - start) / duration)))
            return t * t * (3 - 2 * t)
        }
    }

    private struct CellLayer {
        var cell: Cell
        var opacity: CGFloat
        var offset: CGFloat
        var dots: [CGFloat]?
    }

    private struct Palette {
        let fill: NSColor
        let foreground: NSColor
    }

    private struct Interaction {
        var hover: CGFloat = 0
        var press: CGFloat = 0
        var selection: CGFloat = 0

        func interpolated(to target: Interaction, progress: CGFloat) -> Interaction {
            Interaction(hover: hover + (target.hover - hover) * progress,
                        press: press + (target.press - press) * progress,
                        selection: selection + (target.selection - selection) * progress)
        }
    }

    private let font = NSFont.systemFont(ofSize: 13, weight: .regular)
    private var values: [Double?] = [nil, nil]
    private var cells = [Cell(), Cell()]
    private var waitStarts: [CFTimeInterval?] = [nil, nil]
    private var cellTransitions: [TimedTransition?] = [nil, nil]
    private var outgoingLayers: [[CellLayer]] = [[], []]
    private var paletteTransition: TimedTransition?
    private var previousPalette: Palette?
    private var completionPulseStart: CFTimeInterval?
    private var animationTimer: Timer?
    private var interactionTransition: TimedTransition?
    private var interactionOrigin = Interaction()
    private var interactionTarget = Interaction()
    private var needsSync = false
    private var hoverArea: NSTrackingArea?
    private var isTrackingPress = false
    private(set) var isHovered = false { didSet { if isHovered != oldValue { updateInteraction() } } }
    private(set) var isPressed = false { didSet { if isPressed != oldValue { updateInteraction() } } }
    var isPanelOpen = false { didSet { if isPanelOpen != oldValue { updateInteraction() } } }
    private(set) var displayedStatus: RunStatus = .idle
    var displayedLabels: [String] { cells.map(\.text) }

    private func textSize(_ text: String) -> NSSize {
        (text as NSString).size(withAttributes: [.font: font])
    }

    private let columnWidth: CGFloat = 56

    func update(fiveHour: LimitWindow?, weekly: LimitWindow?, needsSync: Bool = false,
                activity: RunActivity = .empty, loadingQuota: Bool = false) {
        let now = CACurrentMediaTime()
        let animate = window != nil && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let windows = [fiveHour, weekly]
        values = windows.map { $0?.remaining }
        var nextCells = values.indices.map { index -> Cell in
            if values[index] != nil {
                return Cell(kind: .quota, text: windows[index]?.percentage(showUsed: false) ?? "—")
            }
            return loadingQuota ? Cell(kind: .loadingQuota, text: "…") : Cell()
        }
        if let rate = activity.menuLabel {
            nextCells[1] = Cell(kind: rate == "…" ? .waitingForRate : .rate, text: rate)
            values[1] = nil
        }

        for index in cells.indices where cells[index].kind != nextCells[index].kind {
            let oldCell = cells[index]
            let nextCell = nextCells[index]
            // Animate semantic changes, not each new percentage or speed sample.
            if animate && nextCell.kind != .loadingQuota && nextCell.kind != .missing {
                outgoingLayers[index] = layers(for: index, at: now).filter { $0.opacity > 0.02 }
                cellTransitions[index] = TimedTransition(start: now, duration: 0.16)
            } else {
                outgoingLayers[index] = []
                cellTransitions[index] = nil
            }
            waitStarts[index] = nextCell.isWaiting ? now + 0.2 : nil
            if oldCell.kind == .missing && nextCell.kind == .waitingForRate {
                outgoingLayers[index] = []
                cellTransitions[index] = nil
            }
        }
        cells = nextCells

        let nextStatus = activity.displayStatus
        if displayedStatus != nextStatus {
            if animate {
                previousPalette = displayedPalette(at: now, dark: isDark)
                let duration: CFTimeInterval
                switch nextStatus {
                case .running: duration = 0.20
                case .completed, .cancelled, .idle: duration = 0.18
                case .failed, .unavailable: duration = 0.16
                }
                paletteTransition = TimedTransition(start: now, duration: duration)
                completionPulseStart = nextStatus == .completed ? now + duration : nil
            }
            displayedStatus = nextStatus
        }
        self.needsSync = needsSync
        updateAnimation(at: now)
        needsDisplay = true
    }

    private var isDark: Bool {
        effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    }

    private func layers(for index: Int, at now: CFTimeInterval) -> [CellLayer] {
        let cell = cells[index]
        let dots: [CGFloat]?
        if let start = waitStarts[index], now >= start, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            dots = (0..<3).map { dot in
                let phase = (now - start) / 0.9 - Double(dot) / 3
                return CGFloat(0.28 + 0.72 * pow((1 + cos(2 * .pi * phase)) / 2, 3))
            }
        } else {
            dots = nil
        }
        let progress = cellTransitions[index]?.progress(at: now) ?? 1
        let fading = outgoingLayers[index].map {
            CellLayer(cell: $0.cell, opacity: $0.opacity * (1 - progress), offset: $0.offset, dots: $0.dots)
        }
        return fading + [CellLayer(cell: cell, opacity: progress, offset: -2 * (1 - progress), dots: dots)]
    }

    private func updateAnimation(at now: CFTimeInterval) {
        if window == nil || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            clearTransitions()
            animationTimer?.invalidate()
            animationTimer = nil
            return
        }
        for index in cellTransitions.indices where cellTransitions[index]?.progress(at: now) == 1 {
            cellTransitions[index] = nil
            outgoingLayers[index] = []
        }
        if paletteTransition?.progress(at: now) == 1 {
            paletteTransition = nil
            previousPalette = nil
        }
        if let start = completionPulseStart, now >= start + 0.22 { completionPulseStart = nil }
        if interactionTransition?.progress(at: now) == 1 { interactionTransition = nil }

        let isTransitioning = paletteTransition != nil || completionPulseStart != nil || interactionTransition != nil
            || cellTransitions.contains { $0 != nil }
        let nextWait = waitStarts.compactMap { $0 }.min()
        animationTimer?.invalidate()
        animationTimer = nil
        guard isTransitioning || nextWait != nil else { return }
        let delay = isTransitioning ? 1.0 / 60 : max(1.0 / 30, (nextWait ?? now) - now)
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.updateAnimation(at: CACurrentMediaTime())
                self?.needsDisplay = true
            }
        }
        animationTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func clearTransitions() {
        cellTransitions = [nil, nil]
        outgoingLayers = [[], []]
        paletteTransition = nil
        previousPalette = nil
        completionPulseStart = nil
        interactionTransition = nil
    }

    private func interaction(at now: CFTimeInterval) -> Interaction {
        guard let interactionTransition else { return interactionTarget }
        return interactionOrigin.interpolated(to: interactionTarget, progress: interactionTransition.progress(at: now))
    }

    private func updateInteraction() {
        let now = CACurrentMediaTime()
        interactionOrigin = interaction(at: now)
        interactionTarget = Interaction(hover: isHovered ? 1 : 0, press: isPressed ? 1 : 0,
                                        selection: isPanelOpen ? 1 : 0)
        let duration = isPressed ? 0.08 : (interactionOrigin.press > 0 ? 0.14 : 0.10)
        interactionTransition = TimedTransition(start: now, duration: duration)
        motionPreferenceDidChange()
    }

    func motionPreferenceDidChange() {
        updateAnimation(at: CACurrentMediaTime())
        needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        motionPreferenceDidChange()
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: 2 + 2 * columnWidth, height: NSStatusBar.system.thickness)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        hoverArea = area
        if let window {
            isHovered = bounds.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil))
            needsDisplay = true
        }
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }

    override func mouseDown(with event: NSEvent) {
        isTrackingPress = true
        isHovered = true
        isPressed = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard isTrackingPress else { return }
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        isHovered = inside
        isPressed = inside
    }

    override func mouseUp(with event: NSEvent) {
        guard isTrackingPress else { return }
        isTrackingPress = false
        isHovered = bounds.contains(convert(event.locationInWindow, from: nil))
        isPressed = false
        // Keep the status button's action and accessibility behavior.
        if isHovered { (superview as? NSButton)?.performClick(nil) }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        clearTransitions()
        motionPreferenceDidChange()
    }

    private func displayedPalette(at now: CFTimeInterval, dark: Bool) -> Palette {
        let target = Palette(fill: MenuStatusPalette.fill(displayedStatus, dark: dark) ?? .clear,
                             foreground: MenuStatusPalette.foreground(displayedStatus))
        guard let previousPalette, let paletteTransition else { return target }
        let progress = paletteTransition.progress(at: now)
        return Palette(fill: blend(previousPalette.fill, target.fill, progress: progress),
                       foreground: blend(previousPalette.foreground, target.foreground, progress: progress))
    }

    private func blend(_ from: NSColor, _ to: NSColor, progress: CGFloat) -> NSColor {
        var result = to
        effectiveAppearance.performAsCurrentDrawingAppearance {
            guard let start = from.usingColorSpace(.sRGB), let end = to.usingColorSpace(.sRGB) else { return }
            if start.alphaComponent == 0 {
                result = end.withAlphaComponent(end.alphaComponent * progress)
            } else if end.alphaComponent == 0 {
                result = start.withAlphaComponent(start.alphaComponent * (1 - progress))
            } else {
                result = start.blended(withFraction: progress, of: end) ?? end
            }
        }
        return result
    }

    override func draw(_ dirtyRect: NSRect) {
        let now = CACurrentMediaTime()
        let palette = displayedPalette(at: now, dark: isDark)
        let feedback = interaction(at: now)
        let scale = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 1 : 1 - 0.02 * feedback.press
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        let transform = NSAffineTransform()
        transform.translateX(by: bounds.midX, yBy: bounds.midY)
        transform.scale(by: scale)
        transform.translateX(by: -bounds.midX, yBy: -bounds.midY)
        transform.concat()
        let height = min(20.5, max(0, bounds.height - 2))
        let borderRect = NSRect(x: bounds.minX + 0.5, y: bounds.midY - height / 2,
                                width: max(0, bounds.width - 1), height: height)
        let border = NSBezierPath(roundedRect: borderRect, xRadius: 3.5, yRadius: 3.5)
        palette.fill.setFill()
        border.fill()
        if let start = completionPulseStart, now >= start, now < start + 0.22 {
            let phase = (now - start) / 0.22
            NSColor.white.withAlphaComponent(0.13 * sin(.pi * phase)).setFill()
            border.fill()
        }
        let hover = feedback.hover * (1 - feedback.selection) * (1 - feedback.press)
        let selection = feedback.selection * (1 - feedback.press)
        if displayedStatus == .running {
            NSColor.white.withAlphaComponent(0.05 * hover).setFill()
            border.fill()
            NSColor.black.withAlphaComponent(0.08 * selection + 0.18 * feedback.press).setFill()
            border.fill()
        } else {
            NSColor.labelColor.withAlphaComponent(0.055 * hover + 0.10 * selection + 0.15 * feedback.press).setFill()
            border.fill()
        }
        let foreground = palette.foreground
        foreground.withAlphaComponent(0.30 + 0.12 * hover + 0.25 * feedback.selection).setStroke()
        border.lineWidth = 0.5
        border.stroke()

        let dividerX = bounds.midX
        let divider = NSBezierPath()
        divider.move(to: NSPoint(x: dividerX, y: bounds.midY - 5))
        divider.line(to: NSPoint(x: dividerX, y: bounds.midY + 5))
        divider.lineWidth = 0.5
        divider.lineCapStyle = .round
        foreground.withAlphaComponent(displayedStatus == .running ? 0.35 : 0.20).setStroke()
        divider.stroke()

        for index in cells.indices {
            let centerX = dividerX + (index == 0 ? -0.5 : 0.5) * columnWidth
            let textWidth = columnWidth - (needsSync && index == 1 ? 16 : 8)
            for layer in layers(for: index, at: now) where layer.opacity > 0 {
                let color = (layer.cell.kind == .quota && cells[index].kind == .quota
                    ? metricColor(values[index], foreground: foreground) : foreground)
                    .withAlphaComponent(layer.opacity)
                if let dots = layer.dots {
                    for (dot, opacity) in dots.enumerated() {
                        color.withAlphaComponent(layer.opacity * opacity).setFill()
                        let x = centerX + CGFloat(dot - 1) * 5
                        NSBezierPath(ovalIn: NSRect(x: x - 1.2, y: bounds.midY + layer.offset - 1.2,
                                                   width: 2.4, height: 2.4)).fill()
                    }
                } else {
                    drawLabel(layer.cell.text, centerX: centerX, color: color, offset: layer.offset, maxWidth: textWidth)
                }
            }
        }
        if needsSync {
            drawLabel("!", centerX: bounds.maxX - 5, color: foreground)
        }
    }

    private func drawLabel(_ label: String, centerX: CGFloat, color: NSColor, offset: CGFloat = 0,
                           maxWidth: CGFloat = .greatestFiniteMagnitude) {
        let width = textSize(label).width
        let labelFont = width > maxWidth ? NSFont.systemFont(ofSize: font.pointSize * maxWidth / width) : font
        let attributes: [NSAttributedString.Key: Any] = [.font: labelFont, .foregroundColor: color]
        let size = (label as NSString).size(withAttributes: attributes)
        (label as NSString).draw(at: NSPoint(x: centerX - size.width / 2, y: bounds.midY - size.height / 2 + offset),
                                 withAttributes: attributes)
    }

    private func metricColor(_ value: Double?, foreground: NSColor) -> NSColor {
        guard let value, value <= 20 else { return foreground }
        let dark = isDark
        let rgb: UInt32
        if displayedStatus == .running {
            rgb = value < 10 ? 0xFFB4B4 : 0xFFE08A
        } else if displayedStatus != .idle {
            if value < 10 { rgb = dark ? 0xFF9293 : 0xB1202A }
            else { rgb = dark ? 0xFFD45C : 0x7D5A00 }
        } else if value < 10 { rgb = dark ? 0xFF6961 : 0xD23536 }
        else { rgb = dark ? 0xFFD45C : 0x987600 }
        return NSColor(srgbRed: CGFloat((rgb >> 16) & 255) / 255,
                       green: CGFloat((rgb >> 8) & 255) / 255,
                       blue: CGFloat(rgb & 255) / 255, alpha: 1)
    }
}

enum QuotaPanelLayout {
    static func frame(contentSize: NSSize, anchor: NSRect, visibleFrame: NSRect) -> NSRect {
        let margin: CGFloat = 8
        // Keep the whole panel below the menu bar, on the status item's screen.
        let top = min(anchor.minY - margin, visibleFrame.maxY - margin)
        let width = min(contentSize.width, max(1, visibleFrame.width - margin * 2))
        let height = min(contentSize.height, max(1, top - visibleFrame.minY - margin))
        let x = min(max(anchor.midX - width / 2, visibleFrame.minX + margin), visibleFrame.maxX - margin - width)
        return NSRect(x: x, y: top - height, width: width, height: height)
    }
}

private final class QuotaPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        // Closing panels remain visible briefly, but their controls are inactive.
        guard !ignoresMouseEvents else { return }
        super.sendEvent(event)
    }
}

@MainActor
final class RoundedPanelView: NSView {
    static let cornerRadius: CGFloat = 16
    let material = NSVisualEffectView()
    private let contentMask = CAShapeLayer()
    private var maskedSize = NSSize.zero

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.mask = contentMask
        material.frame = bounds
        material.autoresizingMask = [.width, .height]
        material.material = .popover
        material.blendingMode = .behindWindow
        material.state = .active
        addSubview(material)
        updateMasks()
    }

    required init?(coder: NSCoder) { nil }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateMasks()
    }

    override func layout() {
        super.layout()
        updateMasks()
    }

    private func updateMasks() {
        guard bounds.width > 0, bounds.height > 0, maskedSize != bounds.size else { return }
        maskedSize = bounds.size
        let rect = NSRect(origin: .zero, size: bounds.size)
        let radius = min(Self.cornerRadius, min(rect.width, rect.height) / 2)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        contentMask.frame = rect
        contentMask.path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        CATransaction.commit()
        // The behind-window blur is composited separately from the view's layer.
        // Give it the same mask so it cannot leave square corners behind content.
        material.maskImage = NSImage(size: rect.size, flipped: false) { drawingRect in
            NSColor.white.setFill()
            NSBezierPath(roundedRect: drawingRect, xRadius: radius, yRadius: radius).fill()
            return true
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var item: NSStatusItem!
    private let statusText = StatusTextView()
    private var panel: QuotaPanel!
    private var panelContent: NSHostingView<AnyView>!
    private let store = QuotaStore()
    private var wakeObserver: NSObjectProtocol?
    private var sleepObserver: NSObjectProtocol?
    private var accessibilityObserver: NSObjectProtocol?
    private var observers: [NSObjectProtocol] = []
    private var localMonitor: Any?
    private var globalMonitor: Any?
    private var menuIsTracking = false
    private var panelIsOpen = false
    private var panelAnimationID = 0
    private var panelTargetFrame: NSRect?
    private let panelEntranceKey = "quotaPanelEntrance"

    func applicationDidFinishLaunching(_ notification: Notification) {
        let duplicates = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "local.codex.quota-bar")
        if duplicates.contains(where: { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }) {
            NSApp.terminate(nil)
            return
        }
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.image = nil
            button.title = ""
            // Draw interaction feedback inside the same rounded badge.
            if let cell = button.cell as? NSButtonCell {
                cell.highlightsBy = []
                cell.showsStateBy = []
            }
            statusText.frame = button.bounds
            statusText.autoresizingMask = [.width, .height]
            statusText.setAccessibilityElement(false)
            button.addSubview(statusText)
            button.target = self
            button.action = #selector(togglePopover)
        }
        configurePanel()
        store.onChange = { [weak self] in
            guard let self else { return }
            self.updateStatus()
            if self.panelIsOpen { self.positionPanel(animated: true) }
        }
        store.onActivityChange = { [weak self] in self?.updateStatus() }
        updateStatus()
        store.start()
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.store.start() }
        }
        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.closePanel(animated: false); self?.store.stop() }
        }
        accessibilityObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.statusText.motionPreferenceDidChange()
                self?.updatePanelMotionPreference()
            }
        }
        observe(NSApplication.didResignActiveNotification) { [weak self] in self?.closePanel() }
        observe(NSApplication.didChangeScreenParametersNotification) { [weak self] in
            if self?.panelIsOpen == true { self?.positionPanel(animated: false) }
        }
        observe(NSMenu.didBeginTrackingNotification) { [weak self] in self?.menuIsTracking = true }
        observe(NSMenu.didEndTrackingNotification) { [weak self] in self?.menuIsTracking = false }
    }

    private func updateStatus() {
        let loadingQuota = store.snapshot == nil && store.isRefreshing
        statusText.update(fiveHour: store.snapshot?.fiveHour, weekly: store.snapshot?.weekly,
                          needsSync: store.needsSync, activity: store.activity, loadingQuota: loadingQuota)
        let width = statusText.intrinsicContentSize.width
        if item.length != width { item.length = width }
        let running = store.activity.activeCount > 0
            ? " · \(store.activity.activeCount) 个任务运行中 · \(store.activity.rateTooltip)" : ""
        let quota = loadingQuota ? "正在读取额度" : "剩余额度 · \(store.statusDescription)"
        item.button?.toolTip = "Codex · \(store.activity.displayStatus.title) · \(quota)\(running)\(store.needsSync ? " · 数据待同步" : "")"
        item.button?.setAccessibilityLabel(item.button?.toolTip)
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let accessibilityObserver { NSWorkspace.shared.notificationCenter.removeObserver(accessibilityObserver) }
        store.stop()
    }

    private func configurePanel() {
        panel = QuotaPanel(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .popUpMenu
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.animationBehavior = .none

        let surface = RoundedPanelView(frame: .zero)
        panel.contentView = surface

        panelContent = NSHostingView(rootView: AnyView(EmptyView()))
        panelContent.translatesAutoresizingMaskIntoConstraints = false
        panelContent.wantsLayer = true
        surface.addSubview(panelContent)
        NSLayoutConstraint.activate([
            panelContent.leadingAnchor.constraint(equalTo: surface.leadingAnchor),
            panelContent.trailingAnchor.constraint(equalTo: surface.trailingAnchor),
            panelContent.topAnchor.constraint(equalTo: surface.topAnchor),
            panelContent.bottomAnchor.constraint(equalTo: surface.bottomAnchor)
        ])
    }

    private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    private func positionPanel(animated: Bool) {
        guard let button = item.button, let statusWindow = button.window,
              let screen = statusWindow.screen else { return }
        let anchor = statusWindow.convertToScreen(button.convert(button.bounds, to: nil))
        let measurementView = NSHostingView(rootView: QuotaPopover(store: store))
        measurementView.layoutSubtreeIfNeeded()
        let size = measurementView.fittingSize
        let frame = QuotaPanelLayout.frame(contentSize: NSSize(width: 340, height: ceil(size.height)), anchor: anchor, visibleFrame: screen.visibleFrame)
        if animated && frame == panelTargetFrame { return }
        let canAnimate = animated && panel.isVisible && !reduceMotion
        let duration = frame.height > (panelTargetFrame?.height ?? frame.height) ? 0.18 : 0.14
        panelTargetFrame = frame
        NSAnimationContext.runAnimationGroup { context in
            context.duration = canAnimate ? duration : 0
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            panel.animator().setFrame(frame, display: true)
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated { self?.panel.invalidateShadow() }
        }
    }

    @objc private func togglePopover() {
        if panelIsOpen { closePanel(); return }
        let isNewOpening = !panel.isVisible
        panelAnimationID += 1
        panelIsOpen = true
        NSApp.activate(ignoringOtherApps: true)
        if isNewOpening {
            // Keep the mounted view while open so SwiftUI can animate updates in place.
            panelContent.rootView = AnyView(ScrollView(.vertical) { QuotaPopover(store: store) })
            panel.alphaValue = reduceMotion ? 1 : 0
        }
        positionPanel(animated: !isNewOpening)
        panel.ignoresMouseEvents = false
        panel.makeKeyAndOrderFront(nil)
        statusText.isPanelOpen = true
        installMonitors()
        if isNewOpening && !reduceMotion {
            let slide = CABasicAnimation(keyPath: "transform.translation.y")
            slide.fromValue = 4
            slide.toValue = 0
            slide.duration = 0.18
            slide.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panelContent.layer?.add(slide, forKey: panelEntranceKey)
        }
        animatePanelOpacity(to: 1, duration: reduceMotion ? 0 : 0.18)
        store.refresh()
        if store.selectedTab == .tokenUsage { store.refreshTokenUsage() }
    }

    private func animatePanelOpacity(to opacity: CGFloat, duration: TimeInterval, completion: (() -> Void)? = nil) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            context.timingFunction = CAMediaTimingFunction(name: opacity == 0 ? .easeIn : .easeOut)
            panel.animator().alphaValue = opacity
        } completionHandler: {
            MainActor.assumeIsolated { completion?() }
        }
    }

    private func updatePanelMotionPreference() {
        guard reduceMotion, panel.isVisible else { return }
        panelContent.layer?.removeAnimation(forKey: panelEntranceKey)
        if panelIsOpen {
            animatePanelOpacity(to: 1, duration: 0)
            positionPanel(animated: false)
        } else {
            closePanel(animated: false)
        }
    }

    private func closePanel(animated: Bool = true) {
        guard panelIsOpen || (!animated && panel.isVisible) else { return }
        panelAnimationID += 1
        let animationID = panelAnimationID
        panelIsOpen = false
        statusText.isPanelOpen = false
        panel.ignoresMouseEvents = true
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        localMonitor = nil
        globalMonitor = nil
        animatePanelOpacity(to: 0, duration: animated && !reduceMotion ? 0.12 : 0) { [weak self] in
            guard let self, self.panelAnimationID == animationID else { return }
            self.panel.orderOut(nil)
            self.panelContent.layer?.removeAnimation(forKey: self.panelEntranceKey)
            self.panelTargetFrame = nil
            // Hidden panels release their TimelineViews and store subscriptions.
            self.panelContent.rootView = AnyView(EmptyView())
        }
    }

    private func installMonitors() {
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
            guard let self else { return event }
            if event.type == .keyDown {
                if event.keyCode == 53 && event.window === self.panel && !self.menuIsTracking { self.closePanel(); return nil }
            } else if !self.menuIsTracking && event.window !== self.panel && event.window !== self.item.button?.window && event.window !== NSApp.modalWindow {
                self.closePanel()
            }
            return event
        }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor in self?.closePanel() }
        }
    }

    private func observe(_ name: Notification.Name, action: @escaping @MainActor () -> Void) {
        observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { action() }
        })
    }
}
