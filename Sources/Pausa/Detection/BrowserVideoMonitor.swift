import AppKit
import IOKit.pwr_mgt
import PausaCore

/// §1 browser video. A playing <video> makes the browser (really one of its helper processes)
/// hold a "Video Wake Lock" power assertion. We read assertions with the public
/// IOPMCopyAssertionsByProcess (same data as `pmset -g assertions`, no permission), map each
/// holder back to its app, and require that app to be frontmost.
/// Unverified on macOS 27: which helper holds it per browser; whether every <video> asserts.
enum BrowserVideoMonitor {
    /// Only used to prefer a browser when naming a meeting app (PauseSource.meetingApp); not a video gate.
    static let browserBundleIDs: Set<String> = [
        "com.apple.Safari", "com.apple.SafariTechnologyPreview",
        "com.google.Chrome", "com.google.Chrome.beta", "com.google.Chrome.canary",
        "company.thebrowser.Browser",            // Arc
        "com.microsoft.edgemac", "com.microsoft.edgemac.Beta",
        "org.mozilla.firefox", "org.mozilla.firefoxdeveloperedition",
        "com.brave.Browser", "com.vivaldi.Vivaldi", "com.operasoftware.Opera",
        "at.studio.AsideBrowser",                 // Aside; "Video Wake Lock" from the main pid seen in pmset log 2026-10-25
    ]

    /// Every power assertion held right now (same data as `pmset -g assertions`).
    static func holders() -> [VideoSignal.Holder] {
        var dictRef: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&dictRef) == kIOReturnSuccess,
              let dict = dictRef?.takeRetainedValue() as? [AnyHashable: Any] else { return [] }
        var out: [VideoSignal.Holder] = []
        for (k, v) in dict {
            let pid: pid_t? = (k as? NSNumber).map { pid_t($0.int32Value) } ?? (k as? Int).map { pid_t($0) }
            guard let pid, let list = v as? [[String: Any]] else { continue }
            for a in list {
                out.append(.init(pid: pid, type: a[kIOPMAssertionTypeKey as String] as? String,
                                 name: a[kIOPMAssertionNameKey as String] as? String))
            }
        }
        return out
    }

    /// Fast path for 1 Hz polling: extracts only PIDs holding a recognized playback assertion
    /// without allocating `VideoSignal.Holder` entries for unrelated system assertions.
    private static func activePlaybackPIDs() -> [pid_t] {
        var dictRef: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&dictRef) == kIOReturnSuccess,
              let dict = dictRef?.takeRetainedValue() as? [AnyHashable: Any] else { return [] }
        var out: [pid_t] = []
        for (k, v) in dict {
            guard let list = v as? [[String: Any]] else { continue }
            var matched = false
            for a in list {
                let type = a[kIOPMAssertionTypeKey as String] as? String
                let name = a[kIOPMAssertionNameKey as String] as? String
                if VideoSignal.isPlayback(type: type, name: name) {
                    matched = true
                    break
                }
            }
            guard matched else { continue }
            let pid: pid_t? = (k as? NSNumber).map { pid_t($0.int32Value) } ?? (k as? Int).map { pid_t($0) }
            if let pid { out.append(pid) }
        }
        return out
    }

    /// True if `pid` (a helper or the app itself) belongs to `app`.
    static func pid(_ pid: pid_t, belongsTo app: NSRunningApplication) -> Bool {
        let appPID = app.processIdentifier
        if ProcessLineage.lineage(of: pid).contains(appPID) { return true }
        guard let pidInfo = ProcessInfoCache.lookup(pid, resolveApp: false),
              let path = pidInfo.path else { return false }
        let appInfo = ProcessInfoCache.lookup(appPID, resolveApp: true)
        let appBundlePath = appInfo?.bundlePath ?? app.bundleURL?.path
        if let outer = pidInfo.outerBundlePath, appBundlePath == outer { return true }
        let appBundleID = appInfo?.bundleID ?? app.bundleIdentifier
        // Safari's WebKit XPC services are launchd children, shared by every WebKit app.
        return path.contains("com.apple.WebKit") && appBundleID?.hasPrefix("com.apple.Safari") == true
    }

    /// The frontmost app, if it is playing video: it (or a helper of it) holds a "Video Wake Lock".
    /// No browser list: any app that asks for that assertion by that name is playing a <video>
    /// (Chrome, Aside, other Chromium builds), and only the frontmost one counts.
    static func check(snapshot: DetectionSnapshot? = nil) -> NSRunningApplication? {
        guard let front = (snapshot ?? DetectionSnapshot()).frontmostApp,
              front.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return nil }
        let pids = activePlaybackPIDs()
        guard !pids.isEmpty else { return nil }
        return pids.contains { pid($0, belongsTo: front) } ? front : nil
    }
}
