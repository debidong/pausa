import AppKit
import Combine
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import Pausa
@testable import PausaCore

private final class StepClock: @unchecked Sendable {
    var continuous: Double = 1_000
    var uptime: Double = 1_000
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
final class MenuBarAndControllerExtendedTests: XCTestCase {
    private var tempDir: URL!
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUpWithError() throws {
        try super.setUpWithError()
        Settings.dryRun = true
        UpdateModel.shared.phase = .idle
        UpdateModel.shared.canInstall = true
        AppLanguage.override = nil
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pausa-ext-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let isolated = PausaDefaults.makeIsolated()
        defaults = isolated.defaults
        suiteName = isolated.suiteName
    }

    override func tearDownWithError() throws {
        UpdateModel.shared.phase = .idle
        UpdateModel.shared.canInstall = true
        AppLanguage.override = nil
        Settings.dryRun = false
        if let suiteName { defaults?.removePersistentDomain(forName: suiteName) }
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
        try super.tearDownWithError()
    }

    private func makeApp(clock: StepClock, settings: Settings? = nil, log: BreakLog? = nil) -> AppController {
        let s = settings ?? Settings(defaults: defaults)
        let l = log ?? BreakLog(url: tempDir.appendingPathComponent("breaks.jsonl"), now: clock.wall, ignoreDryRun: true)
        return AppController(
            settings: s,
            detector: PauseDetector(defaults: defaults, clock: clock.pausaClock),
            log: l,
            clock: clock.pausaClock,
            defaults: defaults,
            inputIdle: { 1 },
            showUI: false
        )
    }

    // MARK: - MenuBarController Geometry, Formatting & PopoverState Projection

    func testMenuBarNotchGeometryIconsAndWelcomeDuration() {
        let left = NSRect(x: 0, y: 1080, width: 620, height: 37)
        let right = NSRect(x: 892, y: 1080, width: 620, height: 37)

        // Visible in right menu bar area -> not under notch.
        XCTAssertFalse(MenuBarController.underNotch(NSRect(x: 950, y: 1080, width: 28, height: 24), leftArea: left, rightArea: right))
        // Visible in left menu bar area -> not under notch.
        XCTAssertFalse(MenuBarController.underNotch(NSRect(x: 500, y: 1080, width: 28, height: 24), leftArea: left, rightArea: right))
        // Straddling right edge of notch or fully behind notch -> under notch.
        XCTAssertTrue(MenuBarController.underNotch(NSRect(x: 880, y: 1080, width: 28, height: 24), leftArea: left, rightArea: right))
        XCTAssertTrue(MenuBarController.underNotch(NSRect(x: 720, y: 1080, width: 28, height: 24), leftArea: left, rightArea: right))
        // Non-notch external display (nil auxiliary areas) -> never under notch.
        XCTAssertFalse(MenuBarController.underNotch(NSRect(x: 720, y: 1080, width: 28, height: 24), leftArea: nil, rightArea: nil))

        // Icon rendering: normal/paused icons are template images; warning icon is tinted (non-template).
        let normalIcon = MenuBarController.icon(fraction: 0.5, paused: false, warning: false)
        let pausedIcon = MenuBarController.icon(fraction: 0.5, paused: true, warning: false)
        let warningIcon = MenuBarController.icon(fraction: 0.8, paused: false, warning: true)
        XCTAssertTrue(normalIcon.isTemplate)
        XCTAssertTrue(pausedIcon.isTemplate)
        XCTAssertFalse(warningIcon.isTemplate)

        // Welcome duration uses localized DateComponentsFormatter for both sub-hour and multi-hour values.
        XCTAssertFalse(MenuBarController.welcomeDuration(20 * 60).isEmpty)
        XCTAssertFalse(MenuBarController.welcomeDuration(90 * 60).isEmpty)
    }

    func testMenuBarPopoverStateAcrossWorkingPausedBreakHardLineAndUpdate() {
        let clock = StepClock()
        let app = makeApp(clock: clock)
        app.tick()

        // 1. Initial working state (short break next: shortDeferBudget is 10m, so +5m is shown/enabled and +15m is hidden).
        UpdateModel.shared.phase = .readyToInstall(version: "0.7.0")
        let working = MenuBarController.state(of: app)
        XCTAssertEqual(working.kind, .short)
        XCTAssertEqual(working.longRemaining ?? -1, 60 * 60, accuracy: 2)
        XCTAssertFalse(working.held)
        XCTAssertTrue(working.canBreak)
        XCTAssertTrue(working.can5)
        XCTAssertFalse(working.can15)
        XCTAssertFalse(working.show15)
        XCTAssertFalse(working.hardLine)
        XCTAssertFalse(working.manualPaused)
        XCTAssertFalse(working.autoPaused)
        XCTAssertEqual(working.update, "0.7.0")
        XCTAssertTrue(working.canInstall)
        XCTAssertTrue(UpdateModel.shared.canInstall)

        // Advance two short breaks so the upcoming break is `.long` (longDeferBudget is 30m -> both +5m and +15m enabled).
        for _ in 0..<2 {
            app.breakNow(.short)
            app.pause()
            app.resume()
        }
        let workingLong = MenuBarController.state(of: app)
        XCTAssertEqual(workingLong.kind, .long)
        XCTAssertNil(workingLong.longRemaining)
        XCTAssertTrue(workingLong.can5)
        XCTAssertTrue(workingLong.can15)
        XCTAssertTrue(workingLong.show15)

        // 2. Active break blocks relaunch / install and disables `canBreak` + postpone buttons.
        app.breakNow(.short)
        let onBreak = MenuBarController.state(of: app)
        XCTAssertTrue(onBreak.held)
        XCTAssertNil(onBreak.longRemaining)
        XCTAssertFalse(onBreak.canBreak)
        XCTAssertFalse(onBreak.can5)
        XCTAssertFalse(onBreak.canInstall)
        XCTAssertFalse(UpdateModel.shared.canInstall)

        // End break via manual pause -> manualPaused is true, autoPaused is false, relaunch unblocked.
        app.pause()
        let manual = MenuBarController.state(of: app)
        XCTAssertTrue(manual.held)
        XCTAssertNil(manual.longRemaining)
        XCTAssertTrue(manual.manualPaused)
        XCTAssertFalse(manual.autoPaused)
        XCTAssertTrue(manual.canInstall)
        app.resume()

        // 3. Auto-paused by meeting -> autoPaused is true, held is true.
        app.simulateReasons([.meeting])
        let autoPaused = MenuBarController.state(of: app)
        XCTAssertTrue(autoPaused.held)
        XCTAssertNil(autoPaused.longRemaining)
        XCTAssertTrue(autoPaused.autoPaused)
        XCTAssertFalse(autoPaused.manualPaused)
        app.simulateReasons([])

        // 4. Advance to 82m05s (4,925s; each due break waits 30s of typing grace since inputIdle == 1s,
        // so long breaks fire & get skipped at 20m30s, 41m00s, 61m30s, and 82m00s): horizon clamping locks
        // the upcoming long break onto the 90-minute hard line (`atHardLine == true`, `can5 == false`).
        for _ in 0..<4_925 {
            clock.advance(1)
            app.tick()
            if app.isOnBreak {
                // Settle any short/long break by skipping via scheduler command path.
                app.pause()
                app.resume()
            }
        }
        let hard = MenuBarController.state(of: app)
        XCTAssertTrue(app.scheduler.atHardLine)
        XCTAssertFalse(hard.can5)
        XCTAssertTrue(hard.hardLine)

        // Crossing 90m (480s later -> 5,405s) starts the non-deferrable long break right on the hard line.
        for _ in 0..<480 {
            clock.advance(1)
            app.tick()
        }
        XCTAssertTrue(app.isOnBreak)
        XCTAssertTrue(app.scheduler.longMustNotDefer)
    }

    // MARK: - AppController Snooze, Schedule Window, AutoPauseStatus & ClearStats

    func testLongBreakSnoozeFiveAndFifteenMinutes() {
        let clock = StepClock()
        let app = makeApp(clock: clock)
        app.tick()

        // Complete/skip 2 short breaks so the 3rd break in the cycle is `.long`.
        for _ in 0..<2 {
            app.breakNow(.short)
            app.pause()
            app.resume()
        }
        XCTAssertEqual(app.scheduler.next.kind, .long)

        // Start the long break and snooze 5 minutes -> next remaining is snoozeLength (300s), postpone budget untouched.
        app.breakNow(.long)
        XCTAssertTrue(app.isOnBreak)
        let longBudget = app.settings.config.longDeferBudget
        app.snooze(minutes: 5)
        XCTAssertFalse(app.isOnBreak)
        XCTAssertEqual(app.scheduler.next.kind, .long)
        XCTAssertEqual(app.scheduler.next.remaining, 300, accuracy: 1)
        XCTAssertEqual(app.scheduler.deferralLeft, longBudget, accuracy: 0.5)

        // Trigger the snoozed long break again and snooze 15 minutes -> 5m snooze + 10m (600s) from postpone budget.
        app.breakNow(.long)
        XCTAssertEqual(app.overlay.longOptionsForTest?.can5, true)
        XCTAssertEqual(app.overlay.longOptionsForTest?.can15, true)
        app.snooze(minutes: 15)
        XCTAssertFalse(app.isOnBreak)
        XCTAssertEqual(app.scheduler.next.kind, .long)
        XCTAssertEqual(app.scheduler.next.remaining, 900, accuracy: 1)
        XCTAssertEqual(app.scheduler.deferralLeft, longBudget - 600, accuracy: 0.5)

        // After maxSnoozes (2) are exhausted, BOTH 5m and 15m must be disabled even though 20m deferral budget remains,
        // and calling snooze(minutes: 15) must be ignored instead of silently turning into a skip.
        app.breakNow(.long)
        XCTAssertEqual(app.overlay.longOptionsForTest?.can5, false)
        XCTAssertEqual(app.overlay.longOptionsForTest?.can15, false)
        app.snooze(minutes: 15)
        XCTAssertTrue(app.isOnBreak)
        app.finish(.completed)
    }

    func testUrgentPauseStatusLineShowsRemainingMinutesWhileMenuPauseShowsElapsed() {
        let clock = StepClock()
        let cal = Calendar.autoupdatingCurrent
        clock.wall = cal.date(from: DateComponents(year: 2026, month: 12, day: 8, hour: 14, minute: 0))!
        let settings = Settings(defaults: defaults)
        settings.hardLineMinutes = 60
        let app = makeApp(clock: clock, settings: settings)

        AppLanguage.override = .en
        defer { AppLanguage.override = nil }

        // Enter urgent pause (30-min bounded recovery) -> status line explicitly states remaining minutes.
        app.urgentPause()
        XCTAssertTrue(app.manualPaused)
        XCTAssertTrue(app.statusLine.contains("resumes in"), "Expected urgent pause countdown, got: \(app.statusLine)")
        XCTAssertTrue(app.statusLine.contains("30"), "Expected 30 min remaining, got: \(app.statusLine)")

        clock.advance(6 * 60 + 10)
        XCTAssertTrue(app.statusLine.contains("24"), "Expected 24 min remaining after 6m10s, got: \(app.statusLine)")

        AppLanguage.override = .zhHans
        XCTAssertTrue(app.statusLine.contains("后恢复"), "Expected Chinese countdown suffix, got: \(app.statusLine)")

        // Regular menu pause (until midnight) continues showing elapsed pause time, not 30-min countdown.
        AppLanguage.override = .en
        app.resume()
        app.pause()
        XCTAssertFalse(app.statusLine.contains("resumes in"), "Menu pause until midnight should not show urgent countdown: \(app.statusLine)")
        clock.advance(5 * 60)
        XCTAssertTrue(app.statusLine.contains("5"), "Expected elapsed 5 min for regular pause, got: \(app.statusLine)")
    }

    func testActiveHoursTransitionStartsFreshAndFormatsWhenText() throws {
        var cal = Calendar.autoupdatingCurrent
        cal.locale = Locale(identifier: "zh-Hans")
        let clock = StepClock()
        // Set wall clock to 08:30 local time today.
        let morning830 = try XCTUnwrap(cal.date(bySettingHour: 8, minute: 30, second: 0, of: Date()))
        clock.wall = morning830

        let settings = Settings(defaults: defaults)
        settings.schedule = PausaSchedule(
            enabled: true,
            rules: [PausaWindow(start: ClockTime(9, 0), end: ClockTime(18, 0), weekdays: Set(1...7))]
        )
        let app = makeApp(clock: clock, settings: settings)

        // At 08:30: outside active hours, nextWindowStart is 09:00 today, scheduler pauses with .outsideHours.
        XCTAssertTrue(app.outsideHours)
        let nextStart = try XCTUnwrap(app.nextWindowStart)
        XCTAssertEqual(cal.component(.hour, from: nextStart), 9)
        XCTAssertEqual(cal.component(.minute, from: nextStart), 0)
        app.tick()
        XCTAssertEqual(app.scheduler.phase, .paused(.outsideHours))
        XCTAssertFalse(app.statusLine.isEmpty)

        // Advance 31 minutes to 09:01 -> HoursGate detects window opening, calls startFresh, enters .working.
        clock.advance(31 * 60)
        XCTAssertFalse(app.outsideHours)
        XCTAssertNil(app.nextWindowStart)
        app.tick()
        XCTAssertEqual(app.scheduler.phase, .working)
        XCTAssertEqual(app.scheduler.next.remaining, settings.config.breakEvery, accuracy: 2)

        // Verify whenText formatting for today, tomorrow, and 3 days later.
        AppLanguage.override = .zhHans
        let todayText = AppController.whenText(nextStart, cal: cal)
        let tomorrowDate = try XCTUnwrap(cal.date(byAdding: .day, value: 1, to: nextStart))
        let tomorrowText = AppController.whenText(tomorrowDate, cal: cal)
        let laterDate = try XCTUnwrap(cal.date(byAdding: .day, value: 3, to: nextStart))
        let laterText = AppController.whenText(laterDate, cal: cal)

        XCTAssertTrue(todayText.contains("9:00"))
        XCTAssertTrue(tomorrowText.contains("9:00"))
        XCTAssertNotEqual(todayText, tomorrowText)
        XCTAssertTrue(laterText.contains("9:00"))
        XCTAssertNotEqual(tomorrowText, laterText)
    }

    func testAutoPauseStatusVariantsAndClearStatsResetsOpenWorkSpan() {
        let clock = StepClock()
        let log = BreakLog(url: tempDir.appendingPathComponent("breaks.jsonl"), now: clock.wall, ignoreDryRun: true)
        let app = makeApp(clock: clock, log: log)

        // 1. Hold pause statuses (browserVideo, screenSharing, recording) and their localized title/detail.
        app.simulateReasons([.browserVideo(appName: "Safari")])
        if case .browserVideo(let name)? = app.autoPauseStatus {
            XCTAssertEqual(name, "Safari")
            XCTAssertFalse(app.autoPauseStatus!.title.isEmpty)
            XCTAssertNotNil(app.autoPauseStatus!.detail)
        } else {
            XCTFail("Expected .browserVideo status, got \(String(describing: app.autoPauseStatus))")
        }

        app.simulateReasons([.screenSharing(appName: "Zoom")])
        if case .screenSharing(let name)? = app.autoPauseStatus {
            XCTAssertEqual(name, "Zoom")
            XCTAssertNotNil(app.autoPauseStatus!.detail)
        } else {
            XCTFail("Expected .screenSharing status")
        }

        app.simulateReasons([.recording(appName: "OBS")])
        if case .screenRecording(let name)? = app.autoPauseStatus {
            XCTAssertEqual(name, "OBS")
            XCTAssertNotNil(app.autoPauseStatus!.detail)
        } else {
            XCTFail("Expected .screenRecording status")
        }
        app.simulateReasons([])

        // 2. Soft deferral statuses when a short break comes due.
        app.detector.extraDeferrals = [.typing]
        for _ in 0..<Int(app.settings.config.breakEvery) + 2 {
            clock.advance(1)
            app.tick()
        }
        if case .typing(let left)? = app.autoPauseStatus {
            XCTAssertGreaterThan(left, 0)
            XCTAssertNotNil(app.autoPauseStatus!.detail)
        } else {
            XCTFail("Expected .typing deferral status, got \(String(describing: app.autoPauseStatus))")
        }

        app.detector.extraDeferrals = [.focusMode(shortOnly: true)]
        clock.advance(1)
        app.tick()
        if case .focus(_, let scope)? = app.autoPauseStatus {
            XCTAssertEqual(scope, app.settings.focusModeScope)
            XCTAssertNil(app.autoPauseStatus!.detail)
        } else {
            XCTFail("Expected .focus deferral status, got \(String(describing: app.autoPauseStatus))")
        }
        app.detector.extraDeferrals = []

        // 3. `clearStats()` closes any open work span and wipes logged history cleanly.
        var statsChangedCount = 0
        app.onStatsChanged = { statsChangedCount += 1 }
        app.breakNow(.short)
        app.pause()
        app.resume()
        clock.advance(10)
        app.tick()
        XCTAssertNotNil(app.openWorkSpan)

        app.clearStats()
        XCTAssertNil(app.openWorkSpan)
        XCTAssertGreaterThanOrEqual(statsChangedCount, 2)
        let snap = log.snapshot(now: clock.wall)
        XCTAssertTrue(snap.breaks.isEmpty)
        XCTAssertTrue(snap.work.isEmpty)
    }

    // MARK: - Updater Delegate Relaunch Postponement

    func testUpdaterShouldPostponeRelaunchHoldsWhileBlockedAndProceedsOnClearance() {
        let updater = Updater()
        var blocked = true
        var handlerInvoked = 0
        updater.canInstallNow = { !blocked }

        // While overlay is blocking, delegate postpones relaunch and moves into `.readyToInstall`.
        let postponed = updater.shouldPostponeRelaunch(version: "0.6.4") {
            handlerInvoked += 1
        }
        XCTAssertTrue(postponed)
        XCTAssertEqual(updater.phase, .readyToInstall(version: "0.6.4"))
        XCTAssertEqual(handlerInvoked, 0)

        // Calling retryHeldInstall while still blocked is a no-op.
        updater.retryHeldInstall()
        XCTAssertEqual(handlerInvoked, 0)

        // Once overlay clears, retryHeldInstall transitions to `.installing` and invokes Sparkle's block once.
        blocked = false
        updater.retryHeldInstall()
        XCTAssertEqual(updater.phase, .installing(version: "0.6.4"))
        XCTAssertEqual(handlerInvoked, 1)

        // Direct unblocked delegate call proceeds immediately without postponing.
        let updater2 = Updater()
        updater2.canInstallNow = { true }
        XCTAssertFalse(updater2.shouldPostponeRelaunch(version: "0.6.5") {})
        XCTAssertEqual(updater2.phase, .installing(version: ""))
    }

    func testCleanBackdropViewConfiguresLightBlurAndHidesCoreUIMudLayers() {
        _ = NSApplication.shared
        let window = NSPanel(
            contentRect: NSRect(x: -5000, y: -5000, width: 200, height: 120),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        window.alphaValue = 0
        let container = BreakOverlayController.makeBlurView(
            frame: NSRect(x: 0, y: 0, width: 200, height: 120),
            tint: BreakOverlayController.shortDim,
            blurRadius: BreakOverlayController.shortBlurRadius
        )
        window.contentView = container
        window.orderFrontRegardless()
        container.layoutSubtreeIfNeeded()
        container.displayIfNeeded()
        CATransaction.flush()
        defer { window.orderOut(nil) }

        guard let backdropView = container.subviews.compactMap({ $0 as? CleanBackdropView }).first else {
            return XCTFail("Expected CleanBackdropView inside makeBlurView container")
        }
        XCTAssertEqual(container.subviews.count, 2)
        XCTAssertEqual(backdropView.blurRadius, BreakOverlayController.shortBlurRadius)

        backdropView.reconfigureBackdrop(reduceTransparency: false)
        if let root = backdropView.layer?.sublayers?.first(where: {
            ($0.sublayers ?? []).contains(where: { String(describing: type(of: $0)) == "CABackdropLayer" })
        }), let bd = root.sublayers?.first(where: { String(describing: type(of: $0)) == "CABackdropLayer" }) {
            let scale = (bd.value(forKey: "scale") as? NSNumber)?.doubleValue
            XCTAssertEqual(scale ?? 0, 0.5, accuracy: 0.01)
            let radius = (bd.value(forKeyPath: "filters.gaussianBlur.inputRadius") as? NSNumber)?.doubleValue
            if let radius {
                XCTAssertEqual(radius, BreakOverlayController.shortBlurRadius, accuracy: 0.01)
            }
            for sibling in root.sublayers ?? [] where sibling !== bd {
                XCTAssertTrue(sibling.isHidden, "Expected CoreUI fill/tone/chameleon layer \(sibling.name ?? "") to be hidden")
            }

            // Under Reduce Transparency, fallback fill layers must remain visible.
            backdropView.reconfigureBackdrop(reduceTransparency: true)
            for sibling in root.sublayers ?? [] where sibling !== bd {
                XCTAssertFalse(sibling.isHidden)
            }
        }
    }

    func testBreakOverlayWindowsKeepActiveAppearanceForGlassWhenNotKey() {
        _ = NSApplication.shared
        let sel = NSSelectorFromString("_hasActiveAppearanceIgnoringKeyFocus")
        let longWindow = LongBreakWindow(
            contentRect: NSRect(x: -5000, y: -5000, width: 200, height: 120),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        longWindow.isReleasedWhenClosed = false
        let shortPanel = ShortBreakPanel(
            contentRect: NSRect(x: -5000, y: -5000, width: 200, height: 120),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        shortPanel.isReleasedWhenClosed = false

        for window in [longWindow, shortPanel] as [NSWindow] {
            XCTAssertFalse(window.isKeyWindow)
            XCTAssertTrue(window.responds(to: sel))
            XCTAssertEqual(window.value(forKey: "_hasActiveAppearanceIgnoringKeyFocus") as? Bool, true)
        }
    }

    func testBundledChimeFilesLoadAsStereoAcousticSounds() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let soundsDir = repoRoot.appendingPathComponent("App/sounds", isDirectory: true)
        for chime in Chime.allCases {
            let url = soundsDir.appendingPathComponent("\(chime.name).caf")
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "Missing \(url.path)")
            let sound = try XCTUnwrap(NSSound(contentsOf: url, byReference: false), "Failed to load \(chime.name).caf")
            XCTAssertGreaterThan(sound.duration, 2.0, "\(chime.name).caf duration too short")
            XCTAssertLessThan(sound.duration, 5.0, "\(chime.name).caf duration unexpectedly long")
        }
    }

    func testUpdaterWillInstallOnQuitAutoRestartsImmediatelyOrDefersUntilOverlayClears() {
        // Unblocked: auto-restarts right away without waiting for manual click.
        let immediate = Updater()
        var immediateRuns = 0
        immediate.canInstallNow = { true }
        let handled = immediate.handleWillInstallOnQuit(version: "0.6.7") {
            immediateRuns += 1
        }
        XCTAssertTrue(handled)
        XCTAssertEqual(immediateRuns, 1)
        XCTAssertEqual(immediate.phase, .installing(version: "0.6.7"))

        // Blocked by break/preview: holds until overlay clears, then auto-restarts once.
        let deferred = Updater()
        var blocked = true
        var deferredRuns = 0
        deferred.canInstallNow = { !blocked }
        let held = deferred.handleWillInstallOnQuit(version: "0.6.7") {
            deferredRuns += 1
        }
        XCTAssertTrue(held)
        XCTAssertEqual(deferredRuns, 0)
        XCTAssertEqual(deferred.phase, .readyToInstall(version: "0.6.7"))

        blocked = false
        deferred.retryHeldInstall()
        XCTAssertEqual(deferredRuns, 1)
        XCTAssertEqual(deferred.phase, .installing(version: "0.6.7"))
    }

    func testUpdaterShouldRefreshOnWakePolicy() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertTrue(Updater.shouldRefreshOnWake(lastCheck: nil, interval: 3600, phase: .idle, now: now))
        XCTAssertFalse(Updater.shouldRefreshOnWake(lastCheck: now.addingTimeInterval(-1200), interval: 3600, phase: .upToDate, now: now))
        XCTAssertTrue(Updater.shouldRefreshOnWake(lastCheck: now.addingTimeInterval(-3601), interval: 3600, phase: .upToDate, now: now))
        XCTAssertTrue(Updater.shouldRefreshOnWake(lastCheck: now.addingTimeInterval(-60), interval: 3600, phase: .failed(message: "offline"), now: now))
    }

    func testRollingDigitsPerSlotDiffAndPostponeDirection() {
        // 1. Ordinary 1-second tick ("19:58" -> "19:57"): only rightmost units digit rolls downward (+1).
        let initSlots = RollingDigits.initialSlots(for: "19:58")
        XCTAssertEqual(initSlots.map(\.id), [4, 3, 2, 1, 0])
        let tick1 = RollingDigits.computeTransition(from: initSlots, lastNumeric: 1198, to: "19:57", newNumeric: 1197)
        XCTAssertEqual(tick1.changedRightIDs, [0])
        XCTAssertEqual(tick1.updated.last?.previous, "8")
        XCTAssertEqual(tick1.updated.last?.current, "7")
        XCTAssertEqual(tick1.updated.last?.direction, 1)
        for unchanged in tick1.updated.dropLast() {
            XCTAssertNil(unchanged.previous)
        }

        // 2. Minute rollover ("10:00" -> "9:59"): units, tens, and minutes roll right-to-left; ':' stays untouched.
        let tenMin = RollingDigits.initialSlots(for: "10:00")
        let rollover = RollingDigits.computeTransition(from: tenMin, lastNumeric: 600, to: "9:59", newNumeric: 599)
        XCTAssertEqual(rollover.changedRightIDs, [0, 1, 3])
        let colonSlot = rollover.updated.first { $0.id == 2 }
        XCTAssertEqual(colonSlot?.current, ":")
        XCTAssertNil(colonSlot?.previous)

        // 3. Postpone (+5m: "9:58" -> "14:58"): newly inserted tens-of-minutes & minutes roll upward (-1), ':58' untouched.
        let nineMin = RollingDigits.initialSlots(for: "9:58")
        let postpone = RollingDigits.computeTransition(from: nineMin, lastNumeric: 598, to: "14:58", newNumeric: 898)
        XCTAssertEqual(postpone.changedRightIDs, [3, 4])
        for id in [3, 4] {
            let slot = postpone.updated.first { $0.id == id }
            XCTAssertEqual(slot?.direction, -1)
        }
        for id in [0, 1, 2] {
            let slot = postpone.updated.first { $0.id == id }
            XCTAssertNil(slot?.previous)
        }
    }

    func testDynamicIslandPanelPathFilletEarsAndCountdownCopyAcrossAllLocales() {
        func elementCount(_ path: CGPath) -> Int {
            var n = 0
            path.applyWithBlock { _ in n += 1 }
            return n
        }

        let start = PanelPath.make(CGRect(x: 12, y: 138, width: 185, height: 32), radius: 10, ear: PanelMetrics.startEarRadius, yUp: true)
        let open = PanelPath.make(CGRect(x: 12, y: 0, width: 360, height: 170), radius: 24, ear: PanelMetrics.earRadius, yUp: true)
        let flat = PanelPath.make(CGRect(x: 12, y: 0, width: 360, height: 170), radius: 24, ear: 0, yUp: false)
        XCTAssertEqual(elementCount(start), 10)
        XCTAssertEqual(elementCount(open), 10)
        XCTAssertEqual(elementCount(flat), 10)
        XCTAssertEqual(open.boundingBoxOfPath.minX, 0, accuracy: 0.001)
        XCTAssertEqual(open.boundingBoxOfPath.maxX, 384, accuracy: 0.001)
        XCTAssertEqual(open.boundingBoxOfPath.minY, 0, accuracy: 0.001)
        XCTAssertEqual(open.boundingBoxOfPath.maxY, 170, accuracy: 0.001)

        for lang in AppLanguage.allCases {
            AppLanguage.override = lang
            for kind in [BreakKind.short, .long] {
                let pill = PreBreakCopy.pillParts(kind, 9)
                XCTAssertEqual(pill.number, "9", "pill number mismatch in \(lang.rawValue)")
                let pop = PopoverCountdownCopy.parts(kind: kind, remaining: 1198, length: kind == .short ? 20 : 300)
                XCTAssertEqual(pop.clock, "19:58", "popover clock mismatch in \(lang.rawValue)")
                XCTAssertFalse(pop.spoken.contains("\u{E000}"), "sentinel leaked in \(lang.rawValue)")
                XCTAssertTrue(pop.spoken.contains("19:58"), "spoken missing clock in \(lang.rawValue)")
            }
            let sub32 = PopoverCountdownCopy.longSubtitle(remaining: 32 * 60 + 10)
            XCTAssertFalse(sub32.isEmpty, "empty long subtitle in \(lang.rawValue)")
            XCTAssertTrue(sub32.contains("32"), "long subtitle missing minute value in \(lang.rawValue): \(sub32)")
            let sub75 = PopoverCountdownCopy.longSubtitle(remaining: 75 * 60)
            XCTAssertTrue(sub75.contains("1") && sub75.contains("15"), "long subtitle missing hour+min in \(lang.rawValue): \(sub75)")
        }
        // Minute rounding: nearest whole minute, clamped to at least 1 min (60 s).
        XCTAssertEqual(PopoverCountdownCopy.roundedLongSeconds(20), 60)
        XCTAssertEqual(PopoverCountdownCopy.roundedLongSeconds(32 * 60 + 29), 32 * 60)
        XCTAssertEqual(PopoverCountdownCopy.roundedLongSeconds(32 * 60 + 30), 33 * 60)
        XCTAssertEqual(PopoverCountdownCopy.roundedLongSeconds(59 * 60 + 59), 60 * 60)
    }

    // MARK: - Performance & Lifecycle Guards

    func testClosedPopoverSkipsViewMountAndTickStateChurn() {
        _ = NSApplication.shared
        let clock = StepClock()
        let app = makeApp(clock: clock)
        let menuBar = MenuBarController(app: app)
        defer { MenuBarController.shared = nil }

        // Popover content is lazily mounted and must stay unmounted while closed.
        XCTAssertFalse(menuBar.hasMountedPopoverContent)
        let initialModelState = menuBar.popoverModelStateForTest

        var canInstallEmissions = 0
        let sub = UpdateModel.shared.$canInstall.dropFirst().sink { _ in canInstallEmissions += 1 }
        defer { sub.cancel() }

        for _ in 0..<10 {
            clock.advance(1)
            app.tick()
        }
        XCTAssertFalse(menuBar.hasMountedPopoverContent)
        XCTAssertEqual(menuBar.popoverModelStateForTest, initialModelState)
        XCTAssertEqual(canInstallEmissions, 0, "Unchanged UpdateModel.canInstall must not republish every second")

        // Dynamic tooltip owner computes live status on demand.
        XCTAssertEqual(menuBar.view(NSView(), stringForToolTip: 0, point: .zero, userData: nil), app.statusLine)

        // Starting/ending a break still keeps UpdateModel.shared.canInstall accurate while popover stays closed.
        app.breakNow(.short)
        XCTAssertFalse(UpdateModel.shared.canInstall)
        XCTAssertEqual(canInstallEmissions, 1)

        app.finish(.completed)
        XCTAssertTrue(UpdateModel.shared.canInstall)
        XCTAssertEqual(canInstallEmissions, 2)
    }

    func testCountdownPublishesWholeSecondsAndCompletesExact() {
        let clock = StepClock()
        var doneCount = 0
        let cd = Countdown(total: 3.0, clock: clock.pausaClock) { doneCount += 1 }
        var publishCount = 0
        let sub = cd.$remaining.dropFirst().sink { _ in publishCount += 1 }
        defer { sub.cancel() }

        cd.startForTest()
        // Advance 30 steps of 0.1s (3.0s total): remaining only publishes when integer seconds change (2, 1, 0).
        for _ in 0..<30 {
            clock.advance(0.1)
            cd.stepForTest()
        }
        XCTAssertEqual(doneCount, 1)
        XCTAssertEqual(cd.remaining, 0)
        XCTAssertEqual(publishCount, 3, "Countdown should publish once per integer second instead of 10x/sec")
    }

    func testBreakOverlayCountdownPublishesSecondsForLongAndPreviewOnly() {
        let overlay = BreakOverlayController(rendersWindows: false)

        overlay.showLong(duration: 300, onSnooze: { _ in }, onSkip: {})
        XCTAssertEqual(overlay.countdownForTest?.publishesSeconds, true,
                       "Long break must publish whole seconds so the on-screen clock ticks down")
        XCTAssertEqual(overlay.countdownForTest?.nextTickDelay(for: 300.0) ?? 0, 1.005, accuracy: 0.0001)
        XCTAssertEqual(overlay.countdownForTest?.nextTickDelay(for: 299.4) ?? 0, 0.405, accuracy: 0.0001)

        overlay.showPreview(duration: 5)
        XCTAssertEqual(overlay.countdownForTest?.publishesSeconds, true,
                       "Settings 5s long-break preview must publish whole seconds")

        overlay.showShort(duration: 20)
        XCTAssertEqual(overlay.countdownForTest?.publishesSeconds, false,
                       "Short break uses a GPU wipe and should keep a single completion shot")
        XCTAssertEqual(overlay.countdownForTest?.nextTickDelay(for: 20.0) ?? 0, 20.0, accuracy: 0.0001)

        overlay.dismiss(animated: false)
        XCTAssertNil(overlay.countdownForTest)
    }

    func testLongBreakCountdownLiveTimerTicksDownSecondsBeforeCompletion() {
        let doneExp = expectation(description: "countdown finishes")
        var publishedCeils: [Int] = []
        let cd = Countdown(total: 1.25, publishesSeconds: true) {
            doneExp.fulfill()
        }
        let sub = cd.$remaining.dropFirst().sink { val in
            publishedCeils.append(Int(val.rounded(.up)))
        }
        defer {
            sub.cancel()
            cd.stop()
        }

        cd.start()
        wait(for: [doneExp], timeout: 3.0)
        XCTAssertEqual(publishedCeils, [1, 0],
                       "Live 1.25s countdown should tick from 2s -> 1s -> 0s on RunLoop.main")
    }

    func testDismissPurgesTransientBackdropCachesWhenIdle() throws {
        let photoURL = tempDir.appendingPathComponent("cache-purge.png")
        let cs = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 64 * 4, space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ))
        ctx.setFillColor(CGColor(srgbRed: 0.2, green: 0.4, blue: 0.6, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        let img = try XCTUnwrap(ctx.makeImage())
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(photoURL as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, img, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))

        PhotoBackground.override = (url: photoURL, extraDim: 0.1)
        defer {
            PhotoBackground.override = nil
            PhotoBackground.releaseTransientMemory()
        }

        XCTAssertNotNil(PhotoBackground.image(px: 64))
        XCTAssertTrue(PhotoBackground.hasCachedImageForTest)
        _ = RestQuotes.all
        XCTAssertTrue(RestQuotes.hasLoadedCacheForTest)

        let overlay = BreakOverlayController(rendersWindows: false)
        overlay.showLong(duration: 60, onSnooze: { _ in }, onSkip: {})
        XCTAssertTrue(overlay.presentation.isPresenting)

        overlay.dismiss(animated: false)
        XCTAssertFalse(overlay.presentation.isPresenting)
        XCTAssertFalse(PhotoBackground.hasCachedImageForTest)
        XCTAssertEqual(SceneryArt.cachedCountForTest, 0)
        XCTAssertFalse(RestQuotes.hasLoadedCacheForTest)

        // Lazy reload still works transparently on the next access.
        _ = RestQuotes.all
        XCTAssertTrue(RestQuotes.hasLoadedCacheForTest)
        RestQuotes.releaseTransientMemory()
    }

    func testBreakLogCachedSnapshotReusesAndInvalidatesOnMutations() {
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        let logURL = tempDir.appendingPathComponent("cached-snapshot.jsonl")
        let log = BreakLog(url: logURL, now: now, ignoreDryRun: true)
        XCTAssertFalse(log.hasCachedSnapshotForTest)

        log.append(BreakRecord(start: now.addingTimeInterval(-60), kind: .short, planned: 20, result: .skipped))
        XCTAssertFalse(log.hasCachedSnapshotForTest)

        let first = log.cachedSnapshot(now: now)
        XCTAssertTrue(log.hasCachedSnapshotForTest)
        XCTAssertEqual(first.breaks.count, 1)
        XCTAssertFalse(first.breaks[0].redeemed)

        // Repeated reads on the same day with no mutations hit the in-memory snapshot.
        let second = log.cachedSnapshot(now: now.addingTimeInterval(30))
        XCTAssertEqual(second.breaks, first.breaks)

        // Redeeming a skip invalidates the cached snapshot and reflects redeemed == true on reload.
        XCTAssertTrue(log.redeemRecentSkip(by: .short, at: now))
        XCTAssertFalse(log.hasCachedSnapshotForTest)
        let afterRedeem = log.cachedSnapshot(now: now)
        XCTAssertTrue(afterRedeem.breaks[0].redeemed)

        // Explicit release drops the in-memory arrays when Stats closes.
        log.releaseCachedSnapshot()
        XCTAssertFalse(log.hasCachedSnapshotForTest)

        // Repopulate and verify clear() also invalidates.
        _ = log.cachedSnapshot(now: now)
        XCTAssertTrue(log.hasCachedSnapshotForTest)
        log.clear()
        XCTAssertFalse(log.hasCachedSnapshotForTest)
        XCTAssertTrue(log.cachedSnapshot(now: now).breaks.isEmpty)
    }
}
