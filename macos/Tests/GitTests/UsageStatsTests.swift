import AgentzCore
import AppKit
import Foundation
import Testing
@testable import agentz

private final class TabToken {}

@MainActor
struct UsageStatsTests {
    private static func utcCalendar() -> Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal
    }

    private static func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int, _ second: Int) -> Date {
        utcCalendar().date(from: DateComponents(
            year: year, month: month, day: day, hour: hour, minute: minute, second: second
        ))!
    }

    @Test
    func splitsIntervalsAcrossLocalMidnight() {
        let cal = Self.utcCalendar()
        let end = Self.date(2026, 12, 16, 0, 0, 1) // 00:00:01 on Dec 16
        let slices = UsageDay.split(end: end, duration: 2.5, calendar: cal)
        #expect(slices.count == 2)
        #expect(slices[0].day == "2026-12-15")
        #expect(abs(slices[0].seconds - 1.5) < 1e-6)
        #expect(slices[1].day == "2026-12-16")
        #expect(abs(slices[1].seconds - 1.0) < 1e-6)

        let sameDay = UsageDay.split(end: Self.date(2026, 12, 16, 12, 0, 0), duration: 0.25, calendar: cal)
        #expect(sameDay.count == 1)
        #expect(sameDay[0].day == "2026-12-16")
        #expect(abs(sameDay[0].seconds - 0.25) < 1e-6)

        #expect(UsageDay.split(end: end, duration: 0, calendar: cal).isEmpty)
        #expect(UsageDay.split(end: end, duration: -1, calendar: cal).isEmpty)
    }

    @Test
    func countsFocusOnceInSplitsAndSumsParallelBusyAgents() {
        let cal = Self.utcCalendar()
        var mono: TimeInterval = 100
        var now = Self.date(2026, 12, 15, 10, 0, 0)

        let tracker = UsageTracker(
            enabled: true,
            monotonicClock: { mono },
            wallClock: { now },
            calendar: cal,
            flushInterval: 999,
            maxTickDelta: 2.0,
            writer: { _, _ in }
        )

        let claudeToken = TabToken()
        let codexToken = TabToken()
        let claudeID = ObjectIdentifier(claudeToken)
        let codexID = ObjectIdentifier(codexToken)

        let tabs = [
            TabActivitySample(id: claudeID, kind: .claude, project: "/repo/a", isBusy: true, isRunning: true),
            TabActivitySample(id: codexID, kind: .codex, project: "/repo/a", isBusy: true, isRunning: true),
        ]

        // First tick establishes baseline monotonic clock and counts initial busy spans.
        tracker.sample(tabs: tabs, activeTabId: claudeID, present: true)

        // Advance 1.0s with both agents busy and only Claude focused in the split.
        mono += 1.0
        now = now.addingTimeInterval(1.0)
        tracker.sample(tabs: tabs, activeTabId: claudeID, present: true)

        // Advance another 1.0s while user is away (present == false): busy continues, focus pauses.
        mono += 1.0
        now = now.addingTimeInterval(1.0)
        tracker.sample(tabs: tabs, activeTabId: claudeID, present: false)

        let batch = tracker.drainBatch()
        let claude = batch.activity.first { $0.kind == .claude }
        let codex = batch.activity.first { $0.kind == .codex }

        #expect(claude != nil)
        #expect(codex != nil)
        #expect(abs((claude?.busySecs ?? 0) - 2.0) < 1e-6)
        #expect(abs((codex?.busySecs ?? 0) - 2.0) < 1e-6)
        // Focus was counted only for Claude, and only while present == true.
        #expect(abs((claude?.focusedSecs ?? 0) - 1.0) < 1e-6)
        #expect(abs((codex?.focusedSecs ?? 0) - 0.0) < 1e-6)
        // Busy spans incremented once per idle -> busy transition, not on every tick.
        #expect(claude?.busySpans == 1)
        #expect(codex?.busySpans == 1)
    }

    @Test
    func capsElapsedDeltaAfterSleepAndSplitsAcrossMidnight() {
        let cal = Self.utcCalendar()
        var mono: TimeInterval = 50
        var now = Self.date(2026, 12, 15, 23, 59, 59)

        final class Collector: @unchecked Sendable {
            let lock = NSLock()
            var batches: [StatsBatch] = []
            func append(_ batch: StatsBatch) {
                lock.lock()
                batches.append(batch)
                lock.unlock()
            }
        }
        let collector = Collector()

        let tracker = UsageTracker(
            enabled: true,
            monotonicClock: { mono },
            wallClock: { now },
            calendar: cal,
            flushInterval: 30,
            maxTickDelta: 2.0,
            writer: { _, batch in collector.append(batch) }
        )

        let token = TabToken()
        let tabID = ObjectIdentifier(token)
        let tabs = [TabActivitySample(id: tabID, kind: .antigravity, project: "/repo/b", isBusy: true, isRunning: true)]

        tracker.sample(tabs: tabs, activeTabId: tabID, present: true)

        // Simulate 4-hour wake from sleep ending 0.5s after midnight on Dec 16.
        // This also exceeds flushInterval, exercising the automatic flush path.
        mono += 14_400
        now = Self.date(2026, 12, 16, 0, 0, 0).addingTimeInterval(0.5)
        tracker.sample(tabs: tabs, activeTabId: tabID, present: true)
        tracker.flushSync()

        let allActivity = collector.batches.flatMap(\.activity)
        let dec15 = allActivity.first { $0.day == "2026-12-15" }
        let dec16 = allActivity.first { $0.day == "2026-12-16" }

        // Capped at 2.0s total: 1.5s on Dec 15 + 0.5s on Dec 16.
        #expect(abs((dec15?.busySecs ?? 0) - 1.5) < 1e-6)
        #expect(abs((dec16?.busySecs ?? 0) - 0.5) < 1e-6)
        #expect(abs((dec15?.focusedSecs ?? 0) - 1.5) < 1e-6)
        #expect(abs((dec16?.focusedSecs ?? 0) - 0.5) < 1e-6)
    }

    @Test
    func flushesAndReadsBackThroughCoreSQLite() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentz-swift-stats-\(UUID().uuidString)", isDirectory: true)
        let dbPath = dir.appendingPathComponent("stats.db").path
        defer { try? FileManager.default.removeItem(at: dir) }

        let cal = Self.utcCalendar()
        var mono: TimeInterval = 10
        let now = Self.date(2026, 12, 15, 14, 0, 0)

        let tracker = UsageTracker(
            enabled: true,
            dbPath: dbPath,
            monotonicClock: { mono },
            wallClock: { now },
            calendar: cal,
            flushInterval: 999
        )
        tracker.currentProject = { "/work/demo" }

        let token = TabToken()
        let id = ObjectIdentifier(token)
        let tabs = [TabActivitySample(id: id, kind: .claude, project: "/work/demo", isBusy: true, isRunning: true)]
        tracker.sample(tabs: tabs, activeTabId: id, present: true)
        mono += 1.5
        tracker.sample(tabs: tabs, activeTabId: id, present: true)
        tracker.recordFeature(category: "menu", source: "shortcut", name: "split_right")
        tracker.recordFeature(category: "menu", source: "palette", name: "split_right")
        tracker.flushSync()

        let loaded = try statsSummary(dbPath, "2026-12-15", "2026-12-15", nil)
        #expect(loaded.activeDays == 1)
        #expect(loaded.kindTotals.count == 1)
        #expect(loaded.kindTotals[0].kind == .claude)
        #expect(abs(loaded.kindTotals[0].busySecs - 1.5) < 1e-6)
        #expect(loaded.features.count == 1)
        #expect(loaded.features[0].name == "split_right")
        #expect(loaded.features[0].count == 2)
        #expect(loaded.features[0].sources.count == 2)
    }

    @Test
    func menuActionIdsUseStableNamesWithoutUserData() {
        let themeItem = NSMenuItem(title: "My Secret Custom Theme", action: #selector(AppDelegate.selectTheme(_:)), keyEquivalent: "")
        let resolvedTheme = MenuActionID.resolve(action: #selector(AppDelegate.selectTheme(_:)), sender: themeItem)
        #expect(resolvedTheme?.category == "menu")
        #expect(resolvedTheme?.name == "select_theme")

        let rangeItem = NSMenuItem(title: "Last 7 Days' Sessions", action: #selector(AppDelegate.selectRange(_:)), keyEquivalent: "")
        rangeItem.tag = SessionRange.allCases.firstIndex(of: .week)!
        let resolvedRange = MenuActionID.resolve(action: #selector(AppDelegate.selectRange(_:)), sender: rangeItem)
        #expect(resolvedRange?.name == "range_week")

        let paneItem = NSMenuItem(title: "Go to Pane on the Left", action: #selector(AppDelegate.focusPaneSide(_:)), keyEquivalent: "")
        paneItem.tag = PaneSide.allCases.firstIndex(of: .left)!
        let resolvedPane = MenuActionID.resolve(action: #selector(AppDelegate.focusPaneSide(_:)), sender: paneItem)
        #expect(resolvedPane?.name == "focus_pane_left")

        // Fetch, Pull, and Push are recorded once in RepositoryStore with the dispatch source.
        #expect(MenuActionID.resolve(action: #selector(AppDelegate.gitFetch(_:)), sender: nil) == nil)
        #expect(MenuActionID.resolve(action: #selector(AppDelegate.gitPull(_:)), sender: nil) == nil)
        #expect(MenuActionID.resolve(action: #selector(AppDelegate.gitPush(_:)), sender: nil) == nil)
    }

    @Test
    func retainsFailedBatchForRetryOnNextFlush() async {
        let cal = Self.utcCalendar()
        var mono: TimeInterval = 10
        let now = Self.date(2026, 12, 15, 14, 0, 0)

        struct SimulatedBusyError: Error {}
        final class FlakyWriter: @unchecked Sendable {
            let lock = NSLock()
            var attempts = 0
            var failFirst = true
            var saved: [StatsBatch] = []

            func write(_ batch: StatsBatch) throws {
                lock.lock()
                defer { lock.unlock() }
                attempts += 1
                if failFirst {
                    failFirst = false
                    throw SimulatedBusyError()
                }
                saved.append(batch)
            }
        }

        let flaky = FlakyWriter()
        let tracker = UsageTracker(
            enabled: true,
            monotonicClock: { mono },
            wallClock: { now },
            calendar: cal,
            flushInterval: 999,
            writer: { _, batch in try flaky.write(batch) }
        )

        let token = TabToken()
        let id = ObjectIdentifier(token)
        let tabs = [TabActivitySample(id: id, kind: .claude, project: "/repo/a", isBusy: true, isRunning: true)]
        tracker.sample(tabs: tabs, activeTabId: id, present: true)
        mono += 1.0
        tracker.sample(tabs: tabs, activeTabId: id, present: true)
        tracker.recordFeature(category: "git", source: "menu", name: "fetch", project: "/repo/a")

        // First flush fails -> batch must be merged back, not dropped.
        tracker.flushSync()
        #expect(flaky.saved.isEmpty)

        // Add another feature before retry; second flush should persist both.
        tracker.recordFeature(category: "git", source: "menu", name: "fetch", project: "/repo/a")
        tracker.flushSync()

        #expect(flaky.attempts == 2)
        #expect(flaky.saved.count == 1)
        let savedActivity = flaky.saved[0].activity.first { $0.kind == .claude }
        let savedFeature = flaky.saved[0].features.first { $0.name == "fetch" }
        #expect(abs((savedActivity?.busySecs ?? 0) - 1.0) < 1e-6)
        #expect(savedFeature?.count == 2)
    }

    @Test
    func viewerCoalescesRapidFilterChangesAndDiscardsStaleResults() async {
        final class LoaderGate: @unchecked Sendable {
            let releaseFirst = DispatchSemaphore(value: 0)
            let lock = NSLock()
            var requestedProjects: [String?] = []

            var firstStarted: Bool {
                lock.lock()
                defer { lock.unlock() }
                return !requestedProjects.isEmpty
            }

            func load(project: String?) -> StatsSummary {
                lock.lock()
                let isFirst = requestedProjects.isEmpty
                requestedProjects.append(project)
                lock.unlock()

                if isFirst {
                    _ = releaseFirst.wait(timeout: .now() + 5)
                }

                let name = project == "/repo/a" ? "from_a" : "from_c"
                return StatsSummary(
                    dailyActivity: [],
                    kindTotals: [],
                    features: [
                        FeatureStat(
                            category: "git",
                            name: name,
                            count: 1,
                            sources: [FeatureSourceCount(source: "ui", count: 1)]
                        ),
                    ],
                    dailyTokens: [],
                    agentTokenTotals: [],
                    modelTokenTotals: [],
                    projects: ["/repo/a", "/repo/b", "/repo/c"],
                    activeDays: 1,
                    firstDay: "2026-12-15",
                    lastDay: "2026-12-15"
                )
            }
        }

        let gate = LoaderGate()
        let tracker = UsageTracker(enabled: true, flushInterval: 999, writer: { _, _ in })
        let store = StatsViewerStore(tracker: tracker, tokenSyncer: { _ in }) { _, _, _, project in
            gate.load(project: project)
        }

        // Start loading project A.
        store.selectedProject = "/repo/a"
        for _ in 0 ..< 100 where !gate.firstStarted {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(gate.firstStarted)

        // While A is blocked in-flight, rapidly switch to B then C.
        store.selectedProject = "/repo/b"
        store.selectedProject = "/repo/c"

        // Let A finish; its stale result must be discarded and C must load next.
        gate.releaseFirst.signal()

        for _ in 0 ..< 100 {
            if store.summary.features.first?.name == "from_c" { break }
            try? await Task.sleep(for: .milliseconds(20))
        }

        #expect(store.selectedProject == "/repo/c")
        #expect(store.summary.features.first?.name == "from_c")
        #expect(gate.requestedProjects == ["/repo/a", "/repo/c"])
    }

    @Test
    func asyncFailureFollowedImmediatelyByFlushSyncRetriesOnQuit() {
        let cal = Self.utcCalendar()
        let now = Self.date(2026, 12, 15, 14, 0, 0)

        struct SimulatedBusyError: Error {}
        final class FlakyWriter: @unchecked Sendable {
            let lock = NSLock()
            var attempts = 0
            var saved: [StatsBatch] = []

            func write(_ batch: StatsBatch) throws {
                lock.lock()
                defer { lock.unlock() }
                attempts += 1
                if attempts == 1 { throw SimulatedBusyError() }
                saved.append(batch)
            }
        }

        let flaky = FlakyWriter()
        let tracker = UsageTracker(
            enabled: true,
            wallClock: { now },
            calendar: cal,
            flushInterval: 999,
            writer: { _, batch in try flaky.write(batch) }
        )

        tracker.recordFeature(category: "git", source: "menu", name: "fetch", project: "/repo/a")
        // Async flush fails on the writer queue; immediate flushSync (simulating quit)
        // must retry the failed batch even though the main-actor buffer is now empty.
        tracker.flushAsync()
        tracker.flushSync()

        #expect(flaky.attempts == 2)
        #expect(flaky.saved.count == 1)
        #expect(flaky.saved[0].features.first?.name == "fetch")
        #expect(flaky.saved[0].features.first?.count == 1)
    }

    @Test
    func timerTickDuringSlowLoadDoesNotInvalidateInFlightResult() async {
        final class SlowLoader: @unchecked Sendable {
            let release = DispatchSemaphore(value: 0)
            let lock = NSLock()
            var callCount = 0

            var started: Bool {
                lock.lock()
                defer { lock.unlock() }
                return callCount > 0
            }

            func load() -> StatsSummary {
                lock.lock()
                callCount += 1
                lock.unlock()
                _ = release.wait(timeout: .now() + 5)
                return StatsSummary(
                    dailyActivity: [],
                    kindTotals: [],
                    features: [
                        FeatureStat(
                            category: "menu",
                            name: "slow_ok",
                            count: 1,
                            sources: [FeatureSourceCount(source: "menu", count: 1)]
                        ),
                    ],
                    dailyTokens: [],
                    agentTokenTotals: [],
                    modelTokenTotals: [],
                    projects: [],
                    activeDays: 1,
                    firstDay: "2026-12-15",
                    lastDay: "2026-12-15"
                )
            }
        }

        let loader = SlowLoader()
        let tracker = UsageTracker(enabled: true, flushInterval: 999, writer: { _, _ in })
        let store = StatsViewerStore(tracker: tracker, tokenSyncer: { _ in }) { _, _, _, _ in
            loader.load()
        }

        store.reload(syncTokens: true)
        for _ in 0 ..< 100 where !loader.started {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(loader.started)

        // Simulate multiple 15s timer ticks firing while the slow load is in flight.
        store.timerTick()
        store.timerTick()

        loader.release.signal()

        for _ in 0 ..< 100 {
            if store.summary.features.first?.name == "slow_ok" { break }
            try? await Task.sleep(for: .milliseconds(20))
        }

        #expect(store.summary.features.first?.name == "slow_ok")
        #expect(loader.callCount == 1)
    }

    @Test
    func flushSyncReturnsImmediatelyWhileSlowTokenSyncIsBlocked() async {
        final class SyncGate: @unchecked Sendable {
            let release = DispatchSemaphore(value: 0)
            let lock = NSLock()
            var syncStarted = false
            var writtenBatches: [StatsBatch] = []

            var isStarted: Bool {
                lock.lock()
                defer { lock.unlock() }
                return syncStarted
            }

            func blockSync() {
                lock.lock()
                syncStarted = true
                lock.unlock()
                _ = release.wait(timeout: .now() + 5)
            }

            func recordWrite(_ batch: StatsBatch) {
                lock.lock()
                writtenBatches.append(batch)
                lock.unlock()
            }
        }

        let gate = SyncGate()
        let tracker = UsageTracker(
            enabled: true,
            flushInterval: 999,
            writer: { _, batch in gate.recordWrite(batch) }
        )
        let store = StatsViewerStore(
            tracker: tracker,
            tokenSyncer: { _ in gate.blockSync() },
            loader: { _, _, _, _ in
                StatsSummary(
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
            }
        )

        store.reload(syncTokens: true)
        for _ in 0 ..< 100 where !gate.isStarted {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(gate.isStarted)

        // While tokenSyncer is blocked on viewerQueue, flushSync (simulating quit)
        // must NOT block waiting for tokenSyncer and must persist the new feature.
        tracker.recordFeature(category: "menu", source: "shortcut", name: "split_right", project: "/repo/a")
        tracker.flushSync()

        #expect(gate.writtenBatches.flatMap(\.features).contains { $0.name == "split_right" })
        gate.release.signal()
    }

    @Test
    func periodDateRangesAreInclusiveLocalDays() {
        let cal = Self.utcCalendar()
        let now = Self.date(2026, 12, 15, 16, 0, 0)
        #expect(StatsPeriod.today.dateRange(now: now, calendar: cal) == ("2026-12-15", "2026-12-15"))
        #expect(StatsPeriod.week.dateRange(now: now, calendar: cal) == ("2026-12-09", "2026-12-15"))
        #expect(StatsPeriod.month.dateRange(now: now, calendar: cal) == ("2026-11-16", "2026-12-15"))
        #expect(StatsPeriod.all.dateRange(now: now, calendar: cal) == (nil, nil))
    }

    @Test
    func failedTokenSyncKeepsSummaryAndShowsWarningUntilASyncWorks() async {
        struct SyncError: Error {}
        final class FlakySync: @unchecked Sendable {
            private let lock = NSLock()
            private var failing = true

            func sync() throws {
                lock.lock()
                defer { lock.unlock() }
                if failing { throw SyncError() }
            }

            func setFailing(_ value: Bool) {
                lock.lock()
                failing = value
                lock.unlock()
            }
        }

        let flaky = FlakySync()
        let tracker = UsageTracker(enabled: true, flushInterval: 999, writer: { _, _ in })
        let store = StatsViewerStore(tracker: tracker, tokenSyncer: { _ in try flaky.sync() }) { _, _, _, _ in
            StatsSummary(
                dailyActivity: [],
                kindTotals: [],
                features: [],
                dailyTokens: [],
                agentTokenTotals: [],
                modelTokenTotals: [],
                projects: [],
                activeDays: 3,
                firstDay: nil,
                lastDay: nil
            )
        }
        func waitForLoad(after previous: Date?) async {
            for _ in 0 ..< 200 where store.loadedAt == previous {
                try? await Task.sleep(for: .milliseconds(10))
            }
        }

        // The sync fails, but the summary still loads, with a warning.
        store.reload(syncTokens: true)
        await waitForLoad(after: nil)
        #expect(store.summary.activeDays == 3)
        #expect(store.error == nil)
        #expect(store.syncWarning != nil)

        // A reload without a sync keeps the warning.
        let firstLoad = store.loadedAt
        store.reload(syncTokens: false)
        await waitForLoad(after: firstLoad)
        #expect(store.loadedAt != firstLoad)
        #expect(store.syncWarning != nil)

        // A sync that works clears it.
        flaky.setFailing(false)
        let secondLoad = store.loadedAt
        store.reload(syncTokens: true)
        await waitForLoad(after: secondLoad)
        #expect(store.loadedAt != secondLoad)
        #expect(store.syncWarning == nil)
    }
}
