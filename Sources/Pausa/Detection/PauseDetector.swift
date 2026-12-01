import AppKit
import Combine
import PausaCore
import os

typealias PausaCoreReason = PausaCore.PauseReason

/// Auto-pause signals for the state machine.
///
/// - `reasons`: current pause reasons (published on the main thread).
/// - `onAway`: called on main with `.start(kind)` when the user leaves
///   (screen locked, display asleep, system sleep) and `.end(kind)` when they
///   are back. Only the first start / last end is reported, so nested
///   lock+sleep yields exactly one start and one end.
///
/// Polls every 1 s on a utility queue while the user is present (paused while
/// `isAway` is true); each tick shares one `DetectionSnapshot` across monitors so
/// `CGWindowListCopyWindowInfo` and `runningApplications` are queried at most once.
public final class PauseDetector: ObservableObject {
    public enum AwayKind: String { case screenLocked, displayAsleep, systemAsleep }
    public enum AwayEvent { case start(AwayKind), end(AwayKind) }

    @Published public private(set) var reasons: Set<PauseReason> = []
    /// Source per scheduler reason, for the menu status line (icon + 「暂停中：正在开会（Zoom）」).
    @Published public private(set) var sources: [PausaCore.PauseReason: PauseSource] = [:]
    /// Soft deferrals (§0 R1) for the scheduler; it owns all timing and the shared budget.
    @Published public private(set) var deferrals: [Deferral] = []
    /// True while locked / asleep. Mirrors onAway.
    @Published public private(set) var isAway = false
    /// Raw physical screen engagement (call, mic/camera, video playback, fullscreen, screen share/recording),
    /// independent of user auto-pause switches so hands-off viewing is never mistaken for leaving the desk.
    @Published public private(set) var isScreenEngaged = false
    /// Test hook for deterministic engagement simulation without live hardware assertions.
    var screenEngagedOverride: Bool?

    public var onAway: ((AwayEvent) -> Void)?

    /// Keep browser video / screen sharing this long after the signal stops (PRD: 2 minutes).
    /// Mic / camera rules and their grace: PausaCore.CallHold.
    public var meetingGrace: TimeInterval = CallHold.grace
    public var pollInterval: TimeInterval = 1

    private let queue = DispatchQueue(label: "pausa.detector", qos: .utility)
    private let injectedDefaults: UserDefaults?
    private let clock: PausaClock
    private var timer: DispatchSourceTimer?
    private var timerSuspended = false
    private var call = CallHold()                  // mic / camera, monotonic (uptimeNow)
    private var shareTracker = ScreenShareMonitor.Tracker()
    private var engagedShareTracker = ScreenShareMonitor.Tracker()
    private var awayKinds: Set<AwayKind> = []
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []

    init(defaults: UserDefaults? = nil, clock: PausaClock = .system) {
        self.injectedDefaults = defaults
        self.clock = clock
    }

    public convenience init() {
        self.init(defaults: nil, clock: .system)
    }

    deinit {
        if let t = timer {
            if timerSuspended { t.resume() }
            t.cancel()
        }
        for (c, o) in observers { c.removeObserver(o) }
    }

    public func start() {
        guard timer == nil else { return }
        observeAway()
        observeFocusFilter()
        MicUserMonitor.watchInputMethods()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: pollInterval, leeway: .milliseconds(250))
        t.setEventHandler { [weak self] in self?.tick() }
        timerSuspended = false
        t.resume()
        timer = t
    }

    public func stop() {
        if let t = timer {
            if timerSuspended { t.resume() }
            t.cancel()
        }
        timer = nil
        timerSuspended = false
        for (c, o) in observers { c.removeObserver(o) }
        observers.removeAll()
    }

    /// Re-evaluates signals immediately (e.g. when an auto-pause setting or Focus Filter toggles).
    public func refreshNow() {
        guard timer != nil, !isAway else { return }
        queue.async { [weak self] in self?.tick() }
    }

    // MARK: polling

    private var store: UserDefaults { injectedDefaults ?? PausaDefaults.store }

    private func flag(_ key: String, default def: Bool) -> Bool {
        let ud = store
        return ud.object(forKey: key) == nil ? def : ud.bool(forKey: key)
    }

    private var videoHold = VideoSignal.Hold<NSRunningApplication>()
    private var engagedVideoHold = VideoSignal.Hold<NSRunningApplication>()
    #if PAUSA_DEV
    private var devVideoPlaying = false
    #endif
    private var lastShare: (reason: PauseReason, app: NSRunningApplication, at: TimeInterval)?
    private var lastEngagedShare: (reason: PauseReason, app: NSRunningApplication, at: TimeInterval)?
    private var meetingApp: NSRunningApplication?

    private func tick() {
        let now = clock.uptimeNow()
        let snap = DetectionSnapshot()
        let ud = store

        let physicalMic = AudioInputMonitor.anyPhysicalInputRunning()
        let micSummary = physicalMic ? MicUserMonitor.inspectActiveInputs(snapshot: snap) : .init(nonInputMethodActive: false, apps: [])
        // Input-method voice typing isn't a meeting; nil (< macOS 14) falls back to device state.
        let micOn = physicalMic && (micSummary.nonInputMethodActive ?? true)
        let cam = CameraMonitor.anyRunning()
        let users = micOn ? micSummary.apps : []
        let meetingAppMic = users.contains { ScreenShareMonitor.meetingBundleIDs.contains($0.bundleIdentifier ?? "") }
        let callState = call.update(micOn: micOn, meetingAppMic: meetingAppMic, camera: cam, now: now)
        let inMeeting = callState.reason != nil
        let micOrCam = cam || (micOn && !callState.micPending)
        // The app line names whoever holds the mic right now, every tick. nil (no line) when that is a
        // system process with no app (replayd …) or only the camera is on. In the grace after the
        // signal stops nobody holds it: keep the last app seen.
        if micOn || cam { meetingApp = MicUserMonitor.meetingApp(users) }

        if !inMeeting { meetingApp = nil }
        var next: Set<PauseReason> = []
        var src: [PausaCoreReason: PauseSource] = [:]
        if let r = callState.reason {
            next.insert(r == .meeting ? .meeting : .micInUse); src[r] = PauseSource(kind: .meeting, app: meetingApp)
        }
        let fs = FullscreenMonitor.check(snapshot: snap)
        if let fs {
            next.insert(.fullscreen(appName: fs.appName))
            src[.fullscreen] = PauseSource(kind: .fullscreen, appName: fs.appName, bundleID: fs.bundleID)
        }

        // Raw video & screen-share tracking for idle-presence gating (independent of user auto-pause switches).
        let videoFront = BrowserVideoMonitor.check(snapshot: snap)
        let rawHeldVideo = engagedVideoHold.update(frontPlaying: videoFront, now: now, grace: meetingGrace) {
            $0.processIdentifier == $1.processIdentifier
        }
        let shareCandidates = ScreenShareMonitor.candidateWindows(from: snap)
        let shareScreens = shareCandidates.isEmpty ? [] : snap.displayBounds
        let shareInMeeting = micOrCam || inMeeting
        switch ScreenShareMonitor.check(inMeeting: shareInMeeting, tracker: &engagedShareTracker, candidates: shareCandidates, screens: shareScreens, now: now) {
        case .sharing(let a)?: lastEngagedShare = (.screenSharing(appName: a.localizedName ?? ""), a, now)
        case .recording(let a)?: lastEngagedShare = (.recording(appName: a.localizedName ?? ""), a, now)
        case nil: break
        }
        let rawShareActive = lastEngagedShare.map { now - $0.at < meetingGrace } ?? false
        let engaged = inMeeting || micOrCam || fs != nil || rawHeldVideo != nil || rawShareActive

        // §1 browser video, sustained for VideoSignal.Hold.minRun, then 2-min grace after it drops (R5, reuses meetingGrace).
        if flag(DefaultsKey.pauseForBrowserVideo, default: true) {
            let heldVideo = videoHold.update(frontPlaying: videoFront, now: now, grace: meetingGrace) {
                $0.processIdentifier == $1.processIdentifier
            }
            #if PAUSA_DEV   // DEV only: log the video verdict whenever it changes, with what the front app holds
            let vFront = snap.frontmostApp
            let vNow = vFront.map { "\($0.bundleIdentifier ?? "?")" } ?? "-"
            let vPlaying = heldVideo != nil
            if vPlaying != devVideoPlaying {
                devVideoPlaying = vPlaying
                let held = BrowserVideoMonitor.holders().filter { $0.name != nil }.map { "\($0.pid):\($0.name ?? "")" }.joined(separator: ", ")
                Logger(subsystem: "app.pausa", category: "dev").info("video \(vPlaying ? "ON" : "OFF", privacy: .public) front \(vNow, privacy: .public) assertions [\(held, privacy: .public)]")
            }
            #endif
            if let app = heldVideo {
                next.insert(.browserVideo(appName: app.localizedName ?? "Browser"))
                src[.video] = PauseSource(kind: .video, app: app)
            }
        } else { videoHold.reset() }

        // §2 screen sharing / recording, same grace.
        if flag(DefaultsKey.pauseForScreenSharing, default: true) {
            switch ScreenShareMonitor.check(inMeeting: shareInMeeting, tracker: &shareTracker, candidates: shareCandidates, screens: shareScreens, now: now) {
            case .sharing(let a)?: lastShare = (.screenSharing(appName: a.localizedName ?? ""), a, now)
            case .recording(let a)?: lastShare = (.recording(appName: a.localizedName ?? ""), a, now)
            case nil: break
            }
            if let s = lastShare, now - s.at < meetingGrace {
                next.insert(s.reason)
                src[.screenSharing] = PauseSource(kind: .screenSharing, app: s.app)
            }
        } else {
            lastShare = nil
            shareTracker.browserBarSince = nil
        }

        // §4 typing / dragging: report only kind + cap; the scheduler decides when it matters.
        var defs: [Deferral] = []
        if flag(DefaultsKey.pauseWhileTyping, default: true), InputActivityMonitor.isBusy() { defs.append(.typing) }
        // Mic on, not yet a meeting (dictation, or a call's first minute): a due break waits for it.
        if callState.micPending, flag(DefaultsKey.pauseForMeetings, default: true) { defs.append(.microphone) }
        // §3 custom apps (15 min cap, shared budget).
        let custom = CustomPauseAppMonitor.check(snapshot: snap, defaults: ud)
        if custom != nil { defs.append(.focusApp()) }
        // §5 macOS Focus Filter (`Metadata.appintents` bundled by App/build-app.sh).
        if flag(DefaultsKey.pauseForFocusMode, default: true), ud.bool(forKey: DefaultsKey.focusFilterActive) {
            defs.append(.focusMode(shortOnly: ud.string(forKey: DefaultsKey.focusModeScope) != FocusModeScope.all.rawValue))
        }

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.customAppName = custom
            if self.isScreenEngaged != engaged { self.isScreenEngaged = engaged }
            if self.deferrals != defs { self.deferrals = defs }
            if self.sources != src { self.sources = src }
            if self.reasons != next { self.reasons = next }
        }
    }

    /// Adds a soft deferral from another source. Kept here so all sources flow through the same list. Call on main.
    public var extraDeferrals: [Deferral] = []
    /// Name of the custom pause app currently matching (for 「已推迟：Xcode 在前台」).
    public private(set) var customAppName: String?
    public var allDeferrals: [Deferral] { deferrals + extraDeferrals }

    // MARK: lock / sleep & Focus Filter notifications

    private func observeFocusFilter() {
        let nc = NotificationCenter.default
        let o = nc.addObserver(forName: .pausaFocusFilterChanged, object: nil, queue: .main) { [weak self] _ in
            self?.refreshNow()
        }
        observers.append((nc, o))
    }

    private func observeAway() {
        let ws = NSWorkspace.shared.notificationCenter
        let dn = DistributedNotificationCenter.default()
        func add(_ c: NotificationCenter, _ name: Notification.Name, _ kind: AwayKind, _ begins: Bool) {
            let o = c.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.setAway(kind, begins)
            }
            observers.append((c, o))
        }
        add(ws, NSWorkspace.willSleepNotification, .systemAsleep, true)
        add(ws, NSWorkspace.didWakeNotification, .systemAsleep, false)
        add(ws, NSWorkspace.screensDidSleepNotification, .displayAsleep, true)
        add(ws, NSWorkspace.screensDidWakeNotification, .displayAsleep, false)
        add(dn, Notification.Name("com.apple.screenIsLocked"), .screenLocked, true)
        add(dn, Notification.Name("com.apple.screenIsUnlocked"), .screenLocked, false)
    }

    func setAway(_ kind: AwayKind, _ begins: Bool) {
        let wasAway = !awayKinds.isEmpty
        if begins { awayKinds.insert(kind) } else { awayKinds.remove(kind) }
        let nowAway = !awayKinds.isEmpty
        guard wasAway != nowAway else { return }
        isAway = nowAway
        setPollingSuspended(nowAway)
        onAway?(nowAway ? .start(kind) : .end(kind))
        if !nowAway { refreshNow() }
    }

    private func setPollingSuspended(_ suspend: Bool) {
        guard let t = timer, suspend != timerSuspended else { return }
        timerSuspended = suspend
        if suspend { t.suspend() } else { t.resume() }
    }
}
