import AppKit
import CoreGraphics

/// §2 / §9 screen sharing & recording. Heuristic: macOS has no public "screen is being shared"
/// API. Uses only CGWindowList owner/bounds/layer (never titles) and the running-app list, so
/// no Screen Recording permission. All window signatures below are UNVERIFIED until captured on
/// fcBowena with the §9 commands; tune the constants then.
enum ScreenShareMonitor {
    enum Kind: Equatable { case sharing(app: NSRunningApplication), recording(app: NSRunningApplication) }
    enum Match<Owner: Equatable>: Equatable { case sharing(Owner), recording(Owner) }

    /// Instance-owned persistence state for the Chromium share bar so background detector ticks
    /// never race on unprotected global variables.
    struct Tracker: Sendable, Equatable {
        var browserBarSince: TimeInterval?

        mutating func acceptBrowserBar(seen: Bool, inMeeting: Bool, now: TimeInterval,
                                       persistence: TimeInterval = ScreenShareMonitor.barPersistence) -> Bool {
            guard seen, inMeeting else {
                browserBarSince = nil
                return false
            }
            if browserBarSince == nil { browserBarSince = now }
            return now - (browserBarSince ?? now) >= persistence
        }
    }

    static let recorderBundleIDs: Set<String> = [
        "com.obsproject.obs-studio", "pl.maketheweb.cleanshotx", "com.loom.desktop",
        "net.telestream.screenflow10", "net.telestream.screenflow11", "com.wulkano.kap",
        "com.apple.QuickTimePlayerX",
    ]
    static let meetingBundleIDs: Set<String> = [
        "us.zoom.xos", "com.tencent.meeting", "com.tencent.tencentmeeting", "com.electron.lark",
        "com.bytedance.lark", "com.microsoft.teams2", "com.microsoft.teams",
    ]
    static let chromiumBrowsers: Set<String> = [
        "com.google.Chrome", "company.thebrowser.Browser", "com.microsoft.edgemac", "com.brave.Browser",
    ]

    /// §9: the browser share bar must persist this long before it counts.
    static let barPersistence: TimeInterval = 3

    private final class DefaultTrackerBox: @unchecked Sendable {
        let lock = NSLock()
        var tracker = Tracker()
    }
    private static let defaultTracker = DefaultTrackerBox()

    /// Convenience entry for one-shot debug CLI checks (`--debug-detect`).
    static func check(inMeeting: Bool, snapshot: DetectionSnapshot? = nil,
                      now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Kind? {
        defaultTracker.lock.lock()
        defer { defaultTracker.lock.unlock() }
        return check(inMeeting: inMeeting, tracker: &defaultTracker.tracker, snapshot: snapshot, now: now)
    }

    static let allWatchedBundleIDs: Set<String> = recorderBundleIDs.union(meetingBundleIDs).union(chromiumBrowsers)

    typealias CandidateWindow = (owner: NSRunningApplication, bundleID: String, layer: Int, bounds: CGRect)

    private static let cfLayerKey = Unmanaged.passUnretained(kCGWindowLayer).toOpaque()
    private static let cfOwnerPIDKey = Unmanaged.passUnretained(kCGWindowOwnerPID).toOpaque()
    private static let cfBoundsKey = Unmanaged.passUnretained(kCGWindowBounds).toOpaque()

    /// Pre-filters on-screen windows by active watched PIDs first using raw CoreFoundation APIs
    /// so steady-state ticks skip `CGWindowListCopyWindowInfo` completely when no recorder (or
    /// meeting app during a call) is running, and never bridge the full macOS window list to Swift.
    static func candidateWindows(from snap: DetectionSnapshot, inMeeting: Bool = true) -> [CandidateWindow] {
        let targetBundleIDs = inMeeting ? allWatchedBundleIDs : recorderBundleIDs
        guard RunningAppTracker.containsAnyRunning(bundleIDs: targetBundleIDs) else { return [] }
        let watchedByPID = RunningAppTracker.matchingPIDs(bundleIDs: targetBundleIDs)
        guard !watchedByPID.isEmpty else { return [] }
        guard let rawList = snap.rawOnScreenWindows else { return [] }
        let count = CFArrayGetCount(rawList)
        guard count > 0 else { return [] }
        var displays: [CGRect]?
        var out: [CandidateWindow] = []
        for idx in 0..<count {
            guard let ptr = CFArrayGetValueAtIndex(rawList, idx) else { continue }
            let dictObj = Unmanaged<CFTypeRef>.fromOpaque(ptr).takeUnretainedValue()
            guard CFGetTypeID(dictObj) == CFDictionaryGetTypeID() else { continue }
            let dict = unsafeBitCast(dictObj, to: CFDictionary.self)
            guard let layerPtr = CFDictionaryGetValue(dict, cfLayerKey) else { continue }
            let layerObj = Unmanaged<CFTypeRef>.fromOpaque(layerPtr).takeUnretainedValue()
            guard CFGetTypeID(layerObj) == CFNumberGetTypeID() else { continue }
            var layer: Int = 0
            guard CFNumberGetValue(unsafeBitCast(layerObj, to: CFNumber.self), .intType, &layer),
                  layer > 0 else { continue }
            guard let pidPtr = CFDictionaryGetValue(dict, cfOwnerPIDKey) else { continue }
            let pidObj = Unmanaged<CFTypeRef>.fromOpaque(pidPtr).takeUnretainedValue()
            guard CFGetTypeID(pidObj) == CFNumberGetTypeID() else { continue }
            var pid: Int32 = 0
            guard CFNumberGetValue(unsafeBitCast(pidObj, to: CFNumber.self), .sInt32Type, &pid),
                  let matched = watchedByPID[pid] else { continue }
            guard let boundsPtr = CFDictionaryGetValue(dict, cfBoundsKey) else { continue }
            let boundsObj = Unmanaged<CFTypeRef>.fromOpaque(boundsPtr).takeUnretainedValue()
            guard CFGetTypeID(boundsObj) == CFDictionaryGetTypeID() else { continue }
            var r = CGRect.zero
            guard CGRectMakeWithDictionaryRepresentation(unsafeBitCast(boundsObj, to: CFDictionary.self), &r) else { continue }
            let maybeSmallOrBar = r.width > 40 && r.width < 700 && r.height < 120
            let maybeBorder: Bool
            if maybeSmallOrBar {
                maybeBorder = false
            } else if inMeeting && meetingBundleIDs.contains(matched.bundleID) {
                let screens = displays ?? {
                    let d = snap.displayBounds
                    displays = d
                    return d
                }()
                maybeBorder = screens.contains { abs($0.width - r.width) < 8 && abs($0.height - r.height) < 8 }
            } else {
                maybeBorder = false
            }
            guard maybeSmallOrBar || maybeBorder else { continue }
            out.append((owner: matched.app, bundleID: matched.bundleID, layer: layer, bounds: r))
        }
        return out
    }

    /// `inMeeting`: existing mic/camera signal (§9 ⑤), required to accept the browser-bar signal.
    static func check(inMeeting: Bool, tracker: inout Tracker, candidates: [CandidateWindow], screens: [CGRect],
                      now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Kind? {
        if candidates.isEmpty {
            _ = tracker.acceptBrowserBar(seen: false, inMeeting: inMeeting, now: now)
            return nil
        }
        switch evaluate(windows: candidates, screens: screens, inMeeting: inMeeting, tracker: &tracker, now: now) {
        case .sharing(let app)?: return .sharing(app: app)
        case .recording(let app)?: return .recording(app: app)
        case nil: return nil
        }
    }

    /// `inMeeting`: existing mic/camera signal (§9 ⑤), required to accept the browser-bar signal.
    static func check(inMeeting: Bool, tracker: inout Tracker, snapshot: DetectionSnapshot? = nil,
                      now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Kind? {
        let snap = snapshot ?? DetectionSnapshot()
        let candidates = candidateWindows(from: snap, inMeeting: inMeeting)
        let screens = candidates.isEmpty ? [] : snap.displayBounds
        return check(inMeeting: inMeeting, tracker: &tracker, candidates: candidates, screens: screens, now: now)
    }

    static func evaluate<Owner: Equatable>(
        windows: [(owner: Owner, bundleID: String, layer: Int, bounds: CGRect)],
        screens: [CGRect],
        inMeeting: Bool,
        tracker: inout Tracker,
        now: TimeInterval
    ) -> Match<Owner>? {
        var barSeen: Owner?
        var result: Match<Owner>?

        for w in windows {
            let bid = w.bundleID
            let layer = w.layer
            let r = w.bounds
            let small = r.width < 700 && r.height < 120 && r.width > 40

            // Recorders: running alone is not enough; need a floating control/selection window.
            if recorderBundleIDs.contains(bid), layer > 0, small, result == nil {
                result = .recording(w.owner)
            }
            // Meeting apps put a floating share toolbar / border above normal windows while sharing.
            if meetingBundleIDs.contains(bid), layer > 0, inMeeting {
                let border = screens.contains { abs($0.width - r.width) < 8 && abs($0.height - r.height) < 8 }
                if small || border { result = .sharing(w.owner) }
            }
            // Chromium "正在共享 · 停止共享 · 隐藏" bar: small, bottom-centred, floating (§9 ①).
            if chromiumBrowsers.contains(bid), layer > 0, r.height >= 30, r.height <= 80, r.width < 700,
               let s = screens.first(where: { $0.intersects(r) }),
               abs(r.midX - s.midX) < 80, s.maxY - r.maxY < 140 {
                barSeen = w.owner
            }
        }

        if tracker.acceptBrowserBar(seen: barSeen != nil, inMeeting: inMeeting, now: now),
           let b = barSeen, result == nil {
            result = .sharing(b)
        }
        return result
    }
    // replayd is NOT a signal: it stays resident after any recording/share (false
    // "meeting" on fcBowena, 2026-10-15). The browser bar now needs mic/camera.
}
