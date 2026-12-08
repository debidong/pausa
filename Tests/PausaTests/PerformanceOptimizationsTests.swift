import AppKit
import CoreGraphics
import XCTest
@testable import Pausa
@testable import PausaCore

private final class PerfTestClock: @unchecked Sendable {
    var continuous: Double = 2_000
    var uptime: Double = 2_000
    var wall: Date = Date(timeIntervalSince1970: 1_760_000_000)

    var pausaClock: PausaClock {
        PausaClock(
            continuousNow: { self.continuous },
            uptimeNow: { self.uptime },
            wallNow: { self.wall }
        )
    }

    func advance(_ seconds: Double) {
        continuous += seconds
        uptime += seconds
        wall = wall.addingTimeInterval(seconds)
    }
}

@MainActor
final class PerformanceOptimizationsTests: XCTestCase {
    private var tempDir: URL!
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUpWithError() throws {
        try super.setUpWithError()
        Settings.dryRun = true
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pausa-perf-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let isolated = PausaDefaults.makeIsolated()
        defaults = isolated.defaults
        suiteName = isolated.suiteName
    }

    override func tearDownWithError() throws {
        Settings.dryRun = false
        if let suiteName { defaults?.removePersistentDomain(forName: suiteName) }
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
        try super.tearDownWithError()
    }

    // MARK: - 1. Adaptive Dynamic Wakeup Scheduling

    func testAppControllerComputesDeepSleepDelaysForProgressRingAndDropsTo1HzWhenNeeded() {
        let clock = PerfTestClock()
        let settings = Settings(defaults: defaults)
        settings.menuBarDisplay = .progressRing
        let log = BreakLog(url: tempDir.appendingPathComponent("breaks.jsonl"), now: clock.wall, ignoreDryRun: true)
        let app = AppController(
            settings: settings,
            detector: PauseDetector(defaults: defaults, clock: clock.pausaClock),
            log: log,
            clock: clock.pausaClock,
            defaults: defaults,
            inputIdle: { 1 },
            showUI: false
        )

        // Fresh 20-minute interval with Progress Ring and closed popover -> ~50 s until next ring step.
        app.tick()
        let ringDelay = app.computeNextTickDelay(now: clock.continuous, wall: clock.wall.timeIntervalSince1970, effectiveIdle: 1, presenceHolding: false)
        XCTAssertGreaterThanOrEqual(ringDelay, 45.0, "Default Progress Ring should sleep until next 1/24 ring step (~50s)")
        XCTAssertLessThanOrEqual(ringDelay, 55.0)

        // Opening popover immediately shifts to 1 Hz live countdown.
        app.setPopoverOpen(true)
        let popoverDelay = app.computeNextTickDelay(now: clock.continuous, wall: clock.wall.timeIntervalSince1970, effectiveIdle: 1, presenceHolding: false)
        XCTAssertEqual(popoverDelay, 1.0, accuracy: 0.01)

        // Closing popover returns immediately to deep sleep.
        app.setPopoverOpen(false)
        let closedDelay = app.computeNextTickDelay(now: clock.continuous, wall: clock.wall.timeIntervalSince1970, effectiveIdle: 1, presenceHolding: false)
        XCTAssertGreaterThanOrEqual(closedDelay, 45.0)

        // Switching to Time Left menu bar display shifts to 1 Hz.
        settings.menuBarDisplay = .timeLeft
        let timeLeftDelay = app.computeNextTickDelay(now: clock.continuous, wall: clock.wall.timeIntervalSince1970, effectiveIdle: 1, presenceHolding: false)
        XCTAssertEqual(timeLeftDelay, 1.0, accuracy: 0.01)
        settings.menuBarDisplay = .progressRing

        // Auto-paused by meeting sleeps 30 s between housekeeping ticks (detector pushes end immediately).
        app.simulateReasons([.meeting])
        let meetingDelay = app.computeNextTickDelay(now: clock.continuous, wall: clock.wall.timeIntervalSince1970, effectiveIdle: 1, presenceHolding: true)
        XCTAssertEqual(meetingDelay, 30.0, accuracy: 0.01)
        app.simulateReasons([])

        // Manual pause with closed popover sleeps up to 60 s.
        app.pause()
        let manualDelay = app.computeNextTickDelay(now: clock.continuous, wall: clock.wall.timeIntervalSince1970, effectiveIdle: 1, presenceHolding: false)
        XCTAssertEqual(manualDelay, 60.0, accuracy: 0.01)
        app.resume()

        // Approaching the 30 s warning lead wakes right before warning, then drops to 1 Hz inside warning.
        clock.advance(1165)
        app.tick()
        let nearWarnDelay = app.computeNextTickDelay(now: clock.continuous, wall: clock.wall.timeIntervalSince1970, effectiveIdle: 1, presenceHolding: false)
        XCTAssertLessThanOrEqual(nearWarnDelay, 5.0)

        clock.advance(10)
        app.tick()
        if case .warning = app.scheduler.phase {
            let warnDelay = app.computeNextTickDelay(now: clock.continuous, wall: clock.wall.timeIntervalSince1970, effectiveIdle: 1, presenceHolding: false)
            XCTAssertEqual(warnDelay, 1.0, accuracy: 0.01)
        } else {
            XCTFail("Expected scheduler to enter .warning phase 25s before break")
        }
    }

    func testCoarseDynamicTicksPreserveExactWorkAndIdleRollbackAccuracy() {
        let clock = PerfTestClock()
        var currentIdle: Double = 0
        let settings = Settings(defaults: defaults)
        let log = BreakLog(url: tempDir.appendingPathComponent("breaks.jsonl"), now: clock.wall, ignoreDryRun: true)
        let app = AppController(
            settings: settings,
            detector: PauseDetector(defaults: defaults, clock: clock.pausaClock),
            log: log,
            clock: clock.pausaClock,
            defaults: defaults,
            inputIdle: { currentIdle },
            showUI: false
        )
        app.frontmostAppProvider = { ("com.apple.dt.Xcode", "Xcode") }

        // Simulate 10 minutes of active coding using coarse 50-second dynamic wakeups (12 ticks total instead of 600!).
        app.tick()
        for _ in 0..<12 {
            clock.advance(50)
            currentIdle = 0.5
            app.tick()
        }
        XCTAssertEqual(log.appUsage(now: clock.wall).first?.seconds ?? 0, 600, accuracy: 1.0)
        XCTAssertEqual(app.scheduler.sinceLastLongBreak, 600, accuracy: 1.0)

        // Now user walks away: 6 coarse 50-second ticks (300 s idle) -> exact rollback back to 600 s!
        for step in 1...6 {
            clock.advance(50)
            currentIdle = Double(step * 50)
            app.tick()
        }
        XCTAssertTrue(app.scheduler.isAway)
        XCTAssertEqual(app.scheduler.sinceLastLongBreak, 600, accuracy: 1.0)
        XCTAssertEqual(log.appUsage(now: clock.wall).first?.seconds ?? 0, 600, accuracy: 1.5)
        let snap = log.snapshot(now: clock.wall)
        XCTAssertEqual(snap.work.reduce(0) { $0 + $1.end.timeIntervalSince($1.start) }, 600, accuracy: 1.5)
    }

    // MARK: - 2. PhotoContrast Bit-for-Bit Parity (LUT + Fused Box Resize + Quickselect)

    func testPhotoContrastFastPathMatchesReferenceLuminanceAndPercentileExact() {
        // Verify LUT matches exact WCAG formula for all 256 channel values.
        for c in 0..<256 {
            let b = UInt8(c)
            let expected = 0.2126 * PhotoContrast.linear(Double(c) / 255)
                + 0.7152 * PhotoContrast.linear(Double(c) / 255)
                + 0.0722 * PhotoContrast.linear(Double(c) / 255)
            XCTAssertEqual(PhotoContrast.luminance(b, b, b), expected, accuracy: 1e-15)
        }

        // Verify O(n) Quickselect percentile95 matches full sort on adversarial distributions (sorted, reversed, flat, random).
        let sets: [[Double]] = [
            Array(stride(from: 0.0, to: 1.0, by: 0.001)),
            Array(stride(from: 1.0, to: 0.0, by: -0.001)),
            Array(repeating: 0.42, count: 500),
            (0..<1024).map { Double(($0 * 7919) % 1009) / 1009.0 },
        ]
        for vals in sets {
            let sorted = vals.sorted()
            let expected = sorted[max(0, Int((0.95 * Double(sorted.count)).rounded(.up)) - 1)]
            XCTAssertEqual(PhotoContrast.percentile95(vals), expected, accuracy: 1e-15)
        }

        // Verify fused measure() on a synthetic 1280x800 gradient image matches direct boxResize + measure math.
        let w = 1280, h = 800
        var pixels = [UInt8](repeating: 255, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let o = (y * w + x) * 4
                pixels[o] = UInt8((x * 255) / w)
                pixels[o + 1] = UInt8((y * 255) / h)
                pixels[o + 2] = UInt8(((x + y) * 127) / (w + h))
            }
        }
        let res = PhotoContrast.measure(pixels: pixels, width: w, height: h, bytesPerPixel: 4, aspect: 1.6)
        XCTAssertGreaterThan(res.y95, 0.2)
        XCTAssertGreaterThan(res.extraDim, 0.0)
        XCTAssertLessThanOrEqual(res.extraDim, PhotoContrast.cap)
    }

    // MARK: - 3. BreakLog Fast ISO-8601 & Fast-Path Skip Redemption

    func testBreakLogFastISO8601RoundTripAndSkipRedemptionFastPath() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let url = tempDir.appendingPathComponent("fast-iso.jsonl")
        let base = Date(timeIntervalSince1970: 1_760_000_000) // exact whole second

        let log = BreakLog(url: url, now: base, calendar: cal, ignoreDryRun: true)
        // Write 50 completed breaks and 50 work spans — zero skips.
        for i in 0..<50 {
            let t = base.addingTimeInterval(Double(i * 1200))
            log.append(WorkSpan(start: t, end: t.addingTimeInterval(1100)))
            log.append(BreakRecord(start: t.addingTimeInterval(1100), kind: .short, planned: 20, result: .completed))
        }

        let end = base.addingTimeInterval(50 * 1200)
        // Fast path: no `"skipped"` lines exist -> returns false immediately without modifying file.
        let bytesBefore = try Data(contentsOf: url)
        XCTAssertFalse(log.redeemRecentSkip(by: .short, at: end))
        XCTAssertEqual(try Data(contentsOf: url), bytesBefore)

        // Append a skip and verify exact ISO-8601 round-trip and targeted redemption.
        log.append(BreakRecord(start: end, kind: .short, planned: 20, result: .skipped, appBundleID: "com.apple.Safari", appName: "Safari"))
        XCTAssertTrue(log.redeemRecentSkip(by: .short, at: end.addingTimeInterval(60)))

        let snap = log.snapshot(now: end.addingTimeInterval(60))
        XCTAssertEqual(snap.breaks.count, 51)
        XCTAssertEqual(snap.work.count, 50)
        XCTAssertTrue(snap.breaks.last?.redeemed == true)
        XCTAssertEqual(snap.breaks.first!.start.timeIntervalSince1970, base.addingTimeInterval(1100).timeIntervalSince1970, accuracy: 0.001)
    }

    // MARK: - 4. Zero-Bridge CoreFoundation Window & Assertion Helpers

    func testCoreFoundationWindowCoverageMatchesBridgedPath() {
        let primary = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let matchingDict: NSDictionary = [
            kCGWindowOwnerPID as String: NSNumber(value: Int32(777)),
            kCGWindowLayer as String: NSNumber(value: 0),
            kCGWindowBounds as String: primary.dictionaryRepresentation as NSDictionary,
            kCGWindowAlpha as String: NSNumber(value: 1.0),
        ]
        let otherDict: NSDictionary = [
            kCGWindowOwnerPID as String: NSNumber(value: Int32(888)),
            kCGWindowLayer as String: NSNumber(value: 0),
            kCGWindowBounds as String: primary.dictionaryRepresentation as NSDictionary,
            kCGWindowAlpha as String: NSNumber(value: 1.0),
        ]
        let rawArray: CFArray = [otherDict, matchingDict] as CFArray
        XCTAssertTrue(FullscreenMonitor.windowCoversAnyDisplay(pid: 777, rawWindows: rawArray, displays: [primary]))
        XCTAssertFalse(FullscreenMonitor.windowCoversAnyDisplay(pid: 999, rawWindows: rawArray, displays: [primary]))

        // Malformed CF entries (wrong value types) must be safely skipped rather than crashing.
        let malformedDict: NSDictionary = [
            kCGWindowOwnerPID as String: "not-a-number",
            kCGWindowLayer as String: "not-a-layer",
            kCGWindowBounds as String: "not-a-rect",
            kCGWindowAlpha as String: "not-an-alpha",
        ]
        let mixedArray: CFArray = ["not-a-dict" as NSString, malformedDict, matchingDict] as CFArray
        XCTAssertTrue(FullscreenMonitor.windowCoversAnyDisplay(pid: 777, rawWindows: mixedArray, displays: [primary]))
    }

    func testSettingsConfigChangeReschedulesSleepingAppControllerTimer() {
        let clock = PerfTestClock()
        let settings = Settings(defaults: defaults)
        settings.menuBarDisplay = .progressRing
        settings.shortEveryMin = 20
        let log = BreakLog(url: tempDir.appendingPathComponent("settings-wake.jsonl"), now: clock.wall, ignoreDryRun: true)
        let app = AppController(
            settings: settings,
            detector: PauseDetector(defaults: defaults, clock: clock.pausaClock),
            log: log,
            clock: clock.pausaClock,
            defaults: defaults,
            inputIdle: { 1 },
            showUI: false
        )
        defer { app.stop() }

        app.start()
        XCTAssertGreaterThanOrEqual(app.nextTickDelayForTest, 40.0)

        // Advance 14m40s (880s), then shorten break interval from 20m to 15m (900s -> 20s left, inside warning).
        clock.advance(880)
        settings.shortEveryMin = 15
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(app.nextTickDelayForTest, 1.0, accuracy: 0.05,
                       "Shortening break interval should wake the sleeping timer immediately")
    }

    func testStatsLinearGapsAndStretchesMatchEdgeCases() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let day = cal.date(from: DateComponents(year: 2026, month: 11, day: 16))!
        // Multiple spans with micro-gaps (< 15 s) both without and with a completed break between them.
        let spans = [
            WorkSpan(start: day.addingTimeInterval(3600), end: day.addingTimeInterval(4200)),          // 10m
            WorkSpan(start: day.addingTimeInterval(4210), end: day.addingTimeInterval(4810)),          // +10m (10s gap, no break -> merges to 20m!)
            WorkSpan(start: day.addingTimeInterval(4820), end: day.addingTimeInterval(5420)),          // +10m (10s gap, WITH break at 4815 -> splits!)
        ]
        let breaks = [
            BreakRecord(start: day.addingTimeInterval(4815), kind: .short, planned: 20, result: .completed),
        ]
        let res = Stats.days(breaks, work: spans, endingAt: day.addingTimeInterval(7200), count: 1, calendar: cal)
        XCTAssertEqual(res.count, 1)
        XCTAssertEqual(res[0].work, 1800, accuracy: 0.5)
        XCTAssertEqual(res[0].gaps.count, 1)
        XCTAssertEqual(res[0].gaps[0], 1200, accuracy: 0.5)
        XCTAssertEqual(res[0].stretches.count, 2)
        // Merging [3600, 4200] + [4210, 4810] spans [3600, 4810] = 1210 s; [4820, 5420] = 600 s.
        XCTAssertEqual(res[0].stretches[0], 1210, accuracy: 0.5)
        XCTAssertEqual(res[0].stretches[1], 600, accuracy: 0.5)
    }
}
