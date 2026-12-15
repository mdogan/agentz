import AgentzCore
import AppKit
import Charts
import SwiftUI

enum StatsPeriod: String, CaseIterable, Identifiable {
    case today
    case week
    case month
    case all

    var id: String { rawValue }

    var title: String {
        switch self {
        case .today: "Today"
        case .week: "7 Days"
        case .month: "30 Days"
        case .all: "All Time"
        }
    }

    func dateRange(now: Date = Date(), calendar: Calendar = .current) -> (from: String?, to: String?) {
        let today = UsageDay.string(for: now, calendar: calendar)
        switch self {
        case .today: return (today, today)
        case .week: return (UsageDay.daysAgo(6, from: now, calendar: calendar), today)
        case .month: return (UsageDay.daysAgo(29, from: now, calendar: calendar), today)
        case .all: return (nil, nil)
        }
    }
}

enum StatsSectionTab: String, CaseIterable, Identifiable {
    case time
    case tokens
    case features

    var id: String { rawValue }

    var title: String {
        switch self {
        case .time: "Time & Agents"
        case .tokens: "Tokens"
        case .features: "Features"
        }
    }
}

enum StatsChartMetric: String, CaseIterable, Identifiable {
    case agentBusy
    case focused

    var id: String { rawValue }

    var title: String {
        switch self {
        case .agentBusy: "Agent Run Time"
        case .focused: "Focus Time"
        }
    }
}

enum TokenChartMetric: String, CaseIterable, Identifiable {
    case total
    case output
    case freshInput

    var id: String { rawValue }

    var title: String {
        switch self {
        case .total: "Total"
        case .output: "Output"
        case .freshInput: "Fresh Input"
        }
    }
}

/// One load's result: the summary, and whether a token sync ran before it
/// and how it failed.
private struct StatsLoad: Sendable {
    let summary: StatsSummary
    let syncTried: Bool
    let syncFailure: String?
}

@MainActor @Observable
final class StatsViewerStore {
    typealias SummaryLoader = @Sendable (String?, String?, String?, String?) throws -> StatsSummary
    typealias TokenSyncer = @Sendable (String?) throws -> Void

    var period: StatsPeriod = .week {
        didSet {
            guard oldValue != period else { return }
            queryVersion &+= 1
            reload(syncTokens: false)
        }
    }

    /// Nil means all projects.
    var selectedProject: String? = nil {
        didSet {
            guard oldValue != selectedProject else { return }
            queryVersion &+= 1
            reload(syncTokens: false)
        }
    }

    private(set) var summary = StatsSummary(
        dailyActivity: [],
        kindTotals: [],
        features: [],
        dailyTokens: [],
        agentTokenTotals: [],
        modelTokenTotals: [],
        projects: [],
        activeDays: 0,
        firstDay: nil,
        lastDay: nil
    )
    private(set) var error: String?
    /// Why the last token sync failed. The summary still loads, but its token
    /// counts may be out of date. Cleared by the next sync that works.
    private(set) var syncWarning: String?
    private(set) var loadedAt: Date?

    private static let refreshInterval: TimeInterval = 15

    @ObservationIgnored private let tracker: UsageTracker
    @ObservationIgnored private let loader: SummaryLoader
    @ObservationIgnored private let tokenSyncer: TokenSyncer
    @ObservationIgnored private let viewerQueue = DispatchQueue(label: "io.dogan.agentz.stats-viewer", qos: .utility)
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var inFlight = false
    @ObservationIgnored private var needsReload = false
    @ObservationIgnored private var pendingSyncTokens = false
    /// Incremented only when `period` or `selectedProject` changes so periodic
    /// timer ticks never invalidate an in-flight load for the same query.
    @ObservationIgnored private var queryVersion: UInt64 = 0

    init(
        tracker: UsageTracker? = nil,
        tokenSyncer: @escaping TokenSyncer = { _ = try statsSyncTokens($0) },
        loader: @escaping SummaryLoader = { try statsSummary($0, $1, $2, $3) }
    ) {
        self.tracker = tracker ?? .shared
        self.tokenSyncer = tokenSyncer
        self.loader = loader
    }

    func start() {
        guard timer == nil else { return }
        reload(syncTokens: true)
        let timer = Timer(timeInterval: Self.refreshInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.timerTick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    /// Periodic refresh: skips if a load is already running so slow syncs
    /// still deliver their result instead of being invalidated every 15s.
    func timerTick() {
        guard !inFlight else { return }
        reload(syncTokens: true)
    }

    func reload(syncTokens: Bool = true) {
        guard tracker.enabled else { return }
        if inFlight {
            needsReload = true
            pendingSyncTokens = pendingSyncTokens || syncTokens
            return
        }
        startLoad(version: queryVersion, syncTokens: syncTokens)
    }

    private func startLoad(version: UInt64, syncTokens: Bool) {
        inFlight = true
        needsReload = false
        pendingSyncTokens = false
        let range = period.dateRange()
        let project = selectedProject
        let load = loader
        let sync = tokenSyncer
        tracker.flushThen(on: viewerQueue, { path in
            var syncFailure: String?
            if syncTokens {
                do {
                    try sync(path)
                } catch {
                    syncFailure = errorMessage(error)
                }
            }
            return StatsLoad(
                summary: try load(path, range.from, range.to, project),
                syncTried: syncTokens,
                syncFailure: syncFailure
            )
        }) { [weak self] result in
            guard let self else { return }
            inFlight = false
            // Sync status does not depend on the period or project.
            if case let .success(loaded) = result, loaded.syncTried {
                syncWarning = loaded.syncFailure
            }
            // Discard stale completions only when period/project changed.
            if version == queryVersion {
                loadedAt = Date()
                switch result {
                case let .success(loaded):
                    summary = loaded.summary
                    if let current = selectedProject, !loaded.summary.projects.contains(current) {
                        selectedProject = nil
                    }
                    error = nil
                case let .failure(failure):
                    error = errorMessage(failure)
                }
            }
            if needsReload {
                startLoad(version: queryVersion, syncTokens: pendingSyncTokens)
            }
        }
    }
}

struct StatsView: View {
    @Bindable var store: StatsViewerStore
    private let look = Look.shared

    @State private var section: StatsSectionTab = .time
    @State private var chartMetric: StatsChartMetric = .agentBusy
    @State private var tokenMetric: TokenChartMetric = .total
    @State private var selectedCategory: String? = nil

    private static let allKinds: [Agent] = [.claude, .codex, .antigravity, .shell, .git]

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if let error = store.error {
                errorBanner(error)
                Divider()
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    switch section {
                    case .time:
                        timeSection
                    case .tokens:
                        tokensSection
                    case .features:
                        featuresSection
                    }
                }
                .padding(20)
            }
        }
        .frame(minWidth: 760, minHeight: 500)
        .background(look.background)
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 12) {
            Picker("", selection: $section) {
                ForEach(StatsSectionTab.allCases) { tab in
                    Text(tab.title).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 300)

            Spacer()

            Picker("Project", selection: $store.selectedProject) {
                Text("All Projects").tag(String?.none)
                if !store.summary.projects.isEmpty {
                    Divider()
                    ForEach(store.summary.projects, id: \.self) { project in
                        Text(baseName(project)).tag(Optional(project))
                    }
                }
            }
            .labelsHidden()
            .frame(maxWidth: 180)
            .help(store.selectedProject.map(tilde) ?? "Filter stats by project")

            Picker("Period", selection: $store.period) {
                ForEach(StatsPeriod.allCases) { period in
                    Text(period.title).tag(period)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 250)

            Button {
                store.reload()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .help("Refresh usage stats")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(look.sidebar)
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(look.red)
            Text(message)
                .font(.system(size: 12))
                .foregroundStyle(look.text)
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(look.red.opacity(0.12))
    }

    // MARK: - Time & Agents Section

    private var timeSection: some View {
        VStack(alignment: .leading, spacing: 18) {
            summaryCards
            dailyChartCard
            kindBreakdownCard
        }
    }

    private var agentBusyTotal: Double {
        store.summary.kindTotals
            .filter { $0.kind.isAgent }
            .reduce(0) { $0 + $1.busySecs }
    }

    private var totalFocusedSecs: Double {
        store.summary.kindTotals.reduce(0) { $0 + $1.focusedSecs }
    }

    private var agentBusySpans: UInt64 {
        store.summary.kindTotals
            .filter { $0.kind.isAgent }
            .reduce(0) { $0 + $1.busySpans }
    }

    private var summaryCards: some View {
        HStack(spacing: 12) {
            statCard(
                title: "Agent Run Time",
                value: formatDuration(agentBusyTotal),
                subtitle: "agent-time (parallel agents sum)"
            )
            statCard(
                title: "Focus Time",
                value: formatDuration(totalFocusedSecs),
                subtitle: "single active pane"
            )
            statCard(
                title: "Working Spans",
                value: "\(agentBusySpans)",
                subtitle: "agent idle → busy periods"
            )
            statCard(
                title: "Active Days",
                value: "\(store.summary.activeDays)",
                subtitle: activeDaysSubtitle
            )
        }
    }

    private var activeDaysSubtitle: String {
        if let first = store.summary.firstDay, let last = store.summary.lastDay {
            let withYear = first.prefix(4) != last.prefix(4)
            return first == last
                ? shortDay(first)
                : "\(shortDay(first, withYear: withYear)) – \(shortDay(last, withYear: withYear))"
        }
        return "in selected period"
    }

    private func statCard(title: String, value: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(look.secondary)
            Text(value)
                .font(.system(size: 22, weight: .semibold, design: .rounded))
                .foregroundStyle(look.text)
                .monospacedDigit()
            Text(subtitle)
                .font(.system(size: 10.5))
                .foregroundStyle(look.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(look.sidebar, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(look.divider))
    }

    private struct ChartPoint: Identifiable {
        let day: String
        let kind: Agent
        let minutes: Double
        var id: String { "\(day)-\(kind.name)" }
    }

    private var chartPoints: [ChartPoint] {
        store.summary.dailyActivity.compactMap { row -> ChartPoint? in
            let secs: Double = switch chartMetric {
            case .agentBusy:
                row.kind.isAgent ? row.busySecs : 0
            case .focused:
                row.focusedSecs
            }
            guard secs > 0 else { return nil }
            return ChartPoint(day: row.day, kind: row.kind, minutes: secs / 60.0)
        }
    }

    private var dailyChartCard: some View {
        let points = chartPoints
        let legendKinds: [Agent] = chartMetric == .agentBusy ? Agent.agents : Self.allKinds
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Daily Activity")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(look.text)
                Spacer()
                Picker("", selection: $chartMetric) {
                    ForEach(StatsChartMetric.allCases) { metric in
                        Text(metric.title).tag(metric)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 240)
            }

            if points.isEmpty {
                emptyBox("No activity recorded in this range yet.")
                    .frame(height: 180)
            } else {
                Chart(points) { point in
                    BarMark(
                        x: .value("Day", point.day),
                        y: .value("Minutes", point.minutes)
                    )
                    .foregroundStyle(by: .value("Kind", point.kind.displayName))
                }
                .chartXAxis { dayAxis(points.map(\.day)) }
                .chartForegroundStyleScale(
                    domain: legendKinds.map(\.displayName),
                    range: legendKinds.map { look.color(for: $0) }
                )
                .chartYAxisLabel("Minutes")
                .chartLegend(position: .bottom, spacing: 12)
                .frame(height: 210)
            }
        }
        .padding(14)
        .background(look.sidebar, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(look.divider))
    }

    private var kindBreakdownCard: some View {
        let byKind = Dictionary(uniqueKeysWithValues: store.summary.kindTotals.map { ($0.kind, $0) })
        return VStack(alignment: .leading, spacing: 10) {
            Text("Breakdown by Agent & Tool")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(look.text)

            VStack(spacing: 0) {
                HStack {
                    Text("Feature")
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text("Run / Command Time")
                        .frame(width: 140, alignment: .trailing)
                    Text("Focus Time")
                        .frame(width: 120, alignment: .trailing)
                    Text("Busy Spans")
                        .frame(width: 90, alignment: .trailing)
                }
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(look.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)

                Divider()

                ForEach(Self.allKinds, id: \.self) { kind in
                    let row = byKind[kind]
                    let busySecs = row?.busySecs ?? 0
                    let focusedSecs = row?.focusedSecs ?? 0
                    let spans = row?.busySpans ?? 0
                    HStack {
                        HStack(spacing: 8) {
                            Circle()
                                .fill(look.color(for: kind))
                                .frame(width: 8, height: 8)
                            Text(kind.displayName)
                                .foregroundStyle(look.text)
                            if kind == .shell {
                                Text("(foreground jobs)")
                                    .font(.system(size: 11))
                                    .foregroundStyle(look.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)

                        Text(kind == .git ? "—" : formatDurationOrDash(busySecs))
                            .monospacedDigit()
                            .foregroundStyle(busySecs > 0 ? look.text : look.secondary)
                            .frame(width: 140, alignment: .trailing)

                        Text(formatDurationOrDash(focusedSecs))
                            .monospacedDigit()
                            .foregroundStyle(focusedSecs > 0 ? look.text : look.secondary)
                            .frame(width: 120, alignment: .trailing)

                        Text(kind == .git || spans == 0 ? "—" : "\(spans)")
                            .monospacedDigit()
                            .foregroundStyle(spans > 0 ? look.text : look.secondary)
                            .frame(width: 90, alignment: .trailing)
                    }
                    .font(.system(size: 12.5))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)

                    if kind != Self.allKinds.last {
                        Divider().opacity(0.6)
                    }
                }
            }
            .background(look.background.opacity(0.45), in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(look.divider))
        }
        .padding(14)
        .background(look.sidebar, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(look.divider))
    }

    // MARK: - Tokens Section

    private var totalFreshInput: UInt64 {
        store.summary.agentTokenTotals.reduce(0) { $0 &+ $1.inputTokens }
    }

    private var totalCachedInput: UInt64 {
        store.summary.agentTokenTotals.reduce(0) { $0 &+ $1.cachedInputTokens }
    }

    private var totalCacheWrite: UInt64 {
        store.summary.agentTokenTotals.reduce(0) { $0 &+ $1.cacheWriteTokens }
    }

    private var totalOutputTokens: UInt64 {
        store.summary.agentTokenTotals.reduce(0) { $0 &+ $1.outputTokens }
    }

    private var totalAllTokens: UInt64 {
        totalFreshInput &+ totalCachedInput &+ totalCacheWrite &+ totalOutputTokens
    }

    /// Model calls from Claude and Codex. Antigravity reports only running
    /// totals, stored per conversation, day, and model, so its rows are not
    /// calls and are left out.
    private var totalModelCalls: UInt64 {
        store.summary.agentTokenTotals
            .filter { $0.agent != .antigravity }
            .reduce(0) { $0 &+ $1.eventCount }
    }

    private var antigravityHasTokens: Bool {
        store.summary.agentTokenTotals.contains { $0.agent == .antigravity && $0.eventCount > 0 }
    }

    private var tokensSection: some View {
        VStack(alignment: .leading, spacing: 18) {
            if let warning = store.syncWarning {
                syncWarningBanner(warning)
            }
            tokenScopeBanner
            tokenSummaryCards
            dailyTokensChartCard
            agentTokenBreakdownCard
            modelTokenBreakdownCard
        }
    }

    private func syncWarningBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(look.yellow)
            Text("Token counts could not be updated, so they may be out of date: \(message)")
                .font(.system(size: 11.5))
                .foregroundStyle(look.text)
                .textSelection(.enabled)
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(look.sidebar, in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(look.yellow.opacity(0.6)))
    }

    private var tokenScopeBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "info.circle")
                .foregroundStyle(look.secondary)
            Text(
                antigravityHasTokens
                    ? "Scope: all local transcripts on this Mac."
                    : "Scope: all local Claude Code & Codex transcripts on this Mac. Antigravity (agy) does not report token totals yet."
            )
            .font(.system(size: 11.5))
            .foregroundStyle(look.secondary)
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(look.sidebar, in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(look.divider))
    }

    private var tokenSummaryCards: some View {
        let allInput = totalFreshInput &+ totalCachedInput &+ totalCacheWrite
        let cachePct = allInput > 0 ? Int((Double(totalCachedInput) / Double(allInput) * 100.0).rounded()) : 0
        let freshSubtitle = totalCacheWrite > 0
            ? "+ \(formatTokens(totalCacheWrite)) cache write"
            : "uncached prompt tokens"
        let cachedSubtitle = allInput > 0 ? "\(cachePct)% of all input" : "cache reads"
        let totalDays = Set(store.summary.dailyTokens.map(\.day)).count
        let totalSubtitle = totalDays > 0
            ? "across \(totalDays) \(totalDays == 1 ? "day" : "days")"
            : "in selected period"

        return HStack(spacing: 12) {
            statCard(
                title: "Total Tokens",
                value: formatTokens(totalAllTokens),
                subtitle: totalSubtitle
            )
            statCard(
                title: "Fresh Input",
                value: formatTokens(totalFreshInput),
                subtitle: freshSubtitle
            )
            statCard(
                title: "Cached Input",
                value: formatTokens(totalCachedInput),
                subtitle: cachedSubtitle
            )
            statCard(
                title: "Output",
                value: formatTokens(totalOutputTokens),
                subtitle: antigravityHasTokens
                    ? "\(totalModelCalls) Claude & Codex \(totalModelCalls == 1 ? "call" : "calls")"
                    : "\(totalModelCalls) model \(totalModelCalls == 1 ? "call" : "calls")"
            )
        }
    }

    private struct TokenChartPoint: Identifiable {
        let day: String
        let agent: Agent
        let value: Double
        var id: String { "\(day)-\(agent.name)" }
    }

    private func tokenMetricValue(_ row: DailyTokens) -> UInt64 {
        switch tokenMetric {
        case .total:
            row.inputTokens &+ row.cachedInputTokens &+ row.cacheWriteTokens &+ row.outputTokens
        case .output:
            row.outputTokens
        case .freshInput:
            row.inputTokens
        }
    }

    private var dailyTokensChartCard: some View {
        let totalsByDay = Dictionary(grouping: store.summary.dailyTokens, by: \.day)
            .mapValues { rows in rows.reduce(UInt64(0)) { $0 &+ tokenMetricValue($1) } }
        let maxDayTokens = totalsByDay.values.max() ?? 0
        let (divisor, unitLabel): (Double, String) = if maxDayTokens >= 1_000_000 {
            (1_000_000.0, "Million Tokens")
        } else if maxDayTokens >= 1_000 {
            (1_000.0, "Thousand Tokens")
        } else {
            (1.0, "Tokens")
        }

        let points: [TokenChartPoint] = store.summary.dailyTokens.compactMap { row in
            let raw = tokenMetricValue(row)
            guard raw > 0 else { return nil }
            return TokenChartPoint(day: row.day, agent: row.agent, value: Double(raw) / divisor)
        }

        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Daily Tokens")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(look.text)
                Spacer()
                Picker("", selection: $tokenMetric) {
                    ForEach(TokenChartMetric.allCases) { metric in
                        Text(metric.title).tag(metric)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 240)
            }

            if points.isEmpty {
                emptyBox("No token usage found in this range yet.")
                    .frame(height: 180)
            } else {
                Chart(points) { point in
                    BarMark(
                        x: .value("Day", point.day),
                        y: .value(unitLabel, point.value)
                    )
                    .foregroundStyle(by: .value("Agent", point.agent.displayName))
                }
                .chartXAxis { dayAxis(points.map(\.day)) }
                .chartForegroundStyleScale(
                    domain: Agent.agents.map(\.displayName),
                    range: Agent.agents.map { look.color(for: $0) }
                )
                .chartYAxisLabel(unitLabel)
                .chartLegend(position: .bottom, spacing: 12)
                .frame(height: 210)
            }
        }
        .padding(14)
        .background(look.sidebar, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(look.divider))
    }

    private var agentTokenBreakdownCard: some View {
        let byAgent = Dictionary(uniqueKeysWithValues: store.summary.agentTokenTotals.map { ($0.agent, $0) })
        return VStack(alignment: .leading, spacing: 10) {
            Text("Tokens by Agent")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(look.text)

            VStack(spacing: 0) {
                HStack {
                    Text("Agent")
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text("Fresh Input")
                        .frame(width: 96, alignment: .trailing)
                    Text("Cache Read")
                        .frame(width: 96, alignment: .trailing)
                    Text("Cache Write")
                        .frame(width: 96, alignment: .trailing)
                    Text("Output")
                        .frame(width: 96, alignment: .trailing)
                    Text("Total")
                        .frame(width: 96, alignment: .trailing)
                }
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(look.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)

                Divider()

                ForEach(Agent.agents, id: \.self) { agent in
                    let row = byAgent[agent]
                    let isUnavailable = agent == .antigravity && (row?.eventCount ?? 0) == 0
                    let total = row.map { $0.inputTokens &+ $0.cachedInputTokens &+ $0.cacheWriteTokens &+ $0.outputTokens } ?? 0

                    HStack {
                        HStack(spacing: 8) {
                            Circle()
                                .fill(look.color(for: agent))
                                .frame(width: 8, height: 8)
                            Text(agent.displayName)
                                .foregroundStyle(look.text)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)

                        if isUnavailable {
                            Text("Unknown (not reported)")
                                .font(.system(size: 11.5))
                                .foregroundStyle(look.secondary)
                                .frame(width: 480, alignment: .trailing)
                        } else {
                            Text(formatTokensOrDash(row?.inputTokens ?? 0))
                                .monospacedDigit()
                                .foregroundStyle((row?.inputTokens ?? 0) > 0 ? look.text : look.secondary)
                                .frame(width: 96, alignment: .trailing)

                            Text(formatTokensOrDash(row?.cachedInputTokens ?? 0))
                                .monospacedDigit()
                                .foregroundStyle((row?.cachedInputTokens ?? 0) > 0 ? look.text : look.secondary)
                                .frame(width: 96, alignment: .trailing)

                            Text(agent == .codex ? "—" : formatTokensOrDash(row?.cacheWriteTokens ?? 0))
                                .monospacedDigit()
                                .foregroundStyle((row?.cacheWriteTokens ?? 0) > 0 ? look.text : look.secondary)
                                .frame(width: 96, alignment: .trailing)

                            Text(formatTokensOrDash(row?.outputTokens ?? 0))
                                .monospacedDigit()
                                .foregroundStyle((row?.outputTokens ?? 0) > 0 ? look.text : look.secondary)
                                .frame(width: 96, alignment: .trailing)

                            Text(formatTokensOrDash(total))
                                .font(.system(size: 12.5, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(total > 0 ? look.text : look.secondary)
                                .frame(width: 96, alignment: .trailing)
                        }
                    }
                    .font(.system(size: 12.5))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)

                    if agent != Agent.agents.last {
                        Divider().opacity(0.6)
                    }
                }
            }
            .background(look.background.opacity(0.45), in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(look.divider))
        }
        .padding(14)
        .background(look.sidebar, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(look.divider))
    }

    private var modelTokenBreakdownCard: some View {
        let models = store.summary.modelTokenTotals
        return VStack(alignment: .leading, spacing: 10) {
            Text("Tokens by Model")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(look.text)

            if models.isEmpty {
                emptyBox("No model token data in this range.")
                    .frame(height: 80)
            } else {
                VStack(spacing: 0) {
                    HStack {
                        Text("Model")
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text("Fresh Input")
                            .frame(width: 92, alignment: .trailing)
                        Text("Cache Read")
                            .frame(width: 92, alignment: .trailing)
                        Text("Cache Write")
                            .frame(width: 92, alignment: .trailing)
                        Text("Output")
                            .frame(width: 92, alignment: .trailing)
                        Text("Total")
                            .frame(width: 92, alignment: .trailing)
                    }
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(look.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)

                    Divider()

                    ForEach(Array(models.enumerated()), id: \.offset) { index, row in
                        let total = row.inputTokens &+ row.cachedInputTokens &+ row.cacheWriteTokens &+ row.outputTokens
                        HStack {
                            HStack(spacing: 8) {
                                Circle()
                                    .fill(look.color(for: row.agent))
                                    .frame(width: 7, height: 7)
                                Text(row.model)
                                    .foregroundStyle(look.text)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)

                            Text(formatTokensOrDash(row.inputTokens))
                                .monospacedDigit()
                                .foregroundStyle(row.inputTokens > 0 ? look.text : look.secondary)
                                .frame(width: 92, alignment: .trailing)

                            Text(formatTokensOrDash(row.cachedInputTokens))
                                .monospacedDigit()
                                .foregroundStyle(row.cachedInputTokens > 0 ? look.text : look.secondary)
                                .frame(width: 92, alignment: .trailing)

                            Text(row.agent == .codex ? "—" : formatTokensOrDash(row.cacheWriteTokens))
                                .monospacedDigit()
                                .foregroundStyle(row.cacheWriteTokens > 0 ? look.text : look.secondary)
                                .frame(width: 92, alignment: .trailing)

                            Text(formatTokensOrDash(row.outputTokens))
                                .monospacedDigit()
                                .foregroundStyle(row.outputTokens > 0 ? look.text : look.secondary)
                                .frame(width: 92, alignment: .trailing)

                            Text(formatTokensOrDash(total))
                                .font(.system(size: 12.5, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(look.text)
                                .frame(width: 92, alignment: .trailing)
                        }
                        .font(.system(size: 12))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)

                        if index + 1 < models.count {
                            Divider().opacity(0.6)
                        }
                    }
                }
                .background(look.background.opacity(0.45), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(look.divider))
            }
        }
        .padding(14)
        .background(look.sidebar, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(look.divider))
    }

    // MARK: - Features Section

    private var availableCategories: [String] {
        let order = ["menu", "session", "git", "popup", "mailbox", "quick_terminal"]
        let present = Set(store.summary.features.map(\.category))
        let known = order.filter { present.contains($0) }
        let rest = present.subtracting(order).sorted()
        return known + rest
    }

    private var visibleFeatures: [FeatureStat] {
        guard let selectedCategory, availableCategories.contains(selectedCategory) else {
            return store.summary.features
        }
        return store.summary.features.filter { $0.category == selectedCategory }
    }

    private var featuresSection: some View {
        let items = visibleFeatures
        let maxCount = max(items.first?.count ?? 1, 1)
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                categoryChip(title: "All", value: nil)
                ForEach(availableCategories, id: \.self) { category in
                    categoryChip(title: UsageLabels.categoryTitle(category), value: category)
                }
                Spacer()
                let total = items.reduce(UInt64(0)) { $0 + $1.count }
                Text("\(total) \(total == 1 ? "event" : "events")")
                    .font(.system(size: 11.5))
                    .foregroundStyle(look.secondary)
            }
            .onChange(of: availableCategories) { _, categories in
                if let current = selectedCategory, !categories.contains(current) {
                    selectedCategory = nil
                }
            }

            if items.isEmpty {
                emptyBox("No feature usage recorded in this range yet.")
                    .frame(height: 220)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(items.enumerated()), id: \.offset) { index, stat in
                        featureRow(stat, maxCount: maxCount)
                        if index + 1 < items.count {
                            Divider().opacity(0.6)
                        }
                    }
                }
                .padding(.vertical, 4)
                .background(look.sidebar, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(look.divider))
            }
        }
    }

    private func categoryChip(title: String, value: String?) -> some View {
        let active = selectedCategory == value
        return Button {
            selectedCategory = value
        } label: {
            Text(title)
                .font(.system(size: 11.5, weight: active ? .semibold : .regular))
                .foregroundStyle(active ? look.text : look.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(
                    active ? look.selection : look.sidebar,
                    in: RoundedRectangle(cornerRadius: 6)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(active ? look.accent.opacity(0.6) : look.divider)
                )
        }
        .buttonStyle(.plain)
    }

    private func featureRow(_ stat: FeatureStat, maxCount: UInt64) -> some View {
        let ratio = CGFloat(stat.count) / CGFloat(maxCount)
        let sourceSummary = stat.sources
            .map { "\(UsageLabels.sourceTitle($0.source)) \($0.count)" }
            .joined(separator: " · ")
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(UsageLabels.featureTitle(stat.name))
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(look.text)
                    Text(UsageLabels.categoryTitle(stat.category))
                        .font(.system(size: 10))
                        .foregroundStyle(look.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(look.fieldBackground, in: RoundedRectangle(cornerRadius: 4))
                }
                if !sourceSummary.isEmpty {
                    Text(sourceSummary)
                        .font(.system(size: 10.5))
                        .foregroundStyle(look.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(look.fieldBackground)
                    RoundedRectangle(cornerRadius: 3)
                        .fill(look.accent.opacity(0.75))
                        .frame(width: max(4, geo.size.width * ratio))
                }
            }
            .frame(width: 140, height: 8)

            Text("\(stat.count)")
                .font(.system(size: 12.5, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(look.text)
                .frame(width: 48, alignment: .trailing)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    // MARK: - Formatting helpers

    private func emptyBox(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12.5))
            .foregroundStyle(look.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(look.background.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
    }

    private func formatDuration(_ secs: Double) -> String {
        secs < 1 ? "0s" : elapsed(secs)
    }

    private func formatDurationOrDash(_ secs: Double) -> String {
        secs < 1 ? "—" : elapsed(secs)
    }

    private func formatTokens(_ n: UInt64) -> String {
        if n >= 1_000_000_000 {
            let value = Double(n) / 1_000_000_000.0
            return String(format: "%.1fB", value)
        }
        return tokenCount(n)
    }

    private func formatTokensOrDash(_ n: UInt64) -> String {
        n == 0 ? "—" : formatTokens(n)
    }

    private static let isoDayParser: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    private static let shortDayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MMM d"
        return f
    }()

    private static let shortDayYearFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MMM d, yyyy"
        return f
    }()

    private func shortDay(_ iso: String, withYear: Bool = false) -> String {
        guard let date = Self.isoDayParser.date(from: iso) else { return iso }
        return (withYear ? Self.shortDayYearFormatter : Self.shortDayFormatter).string(from: date)
    }

    /// X axis for the daily charts. Bars are keyed by the full `YYYY-MM-DD`
    /// day, so the same month and day in two years stay separate bars; only
    /// the labels are shortened, with the year added when the days span years.
    private func dayAxis(_ days: [String]) -> some AxisContent {
        let withYear = Set(days.map { $0.prefix(4) }).count > 1
        return AxisMarks { value in
            AxisValueLabel {
                if let day = value.as(String.self) {
                    Text(shortDay(day, withYear: withYear))
                }
            }
        }
    }
}

@MainActor
final class StatsWindowController: NSWindowController, NSWindowDelegate {
    private let store = StatsViewerStore()

    init() {
        let content = NSHostingController(rootView: StatsView(store: store).lookWindowStyle())
        content.sizingOptions = []
        let window = NSWindow(contentViewController: content)
        window.title = "Usage Stats"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.setContentSize(NSSize(width: 880, height: 640))
        window.setFrameAutosaveName("agentz.stats")
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        super.init(window: window)
        window.delegate = self
        window.center()
    }

    func show() {
        store.start()
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_: Notification) {
        store.stop()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError() }
}
