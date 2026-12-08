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

    private static let cfTypeKey: CFString = kIOPMAssertionTypeKey as CFString
    private static let cfNameKey: CFString = kIOPMAssertionNameKey as CFString
    private static let cfDisplaySleepTypes: [CFString] = VideoSignal.types.map { $0 as CFString }
    private static let cfPlaybackNames: [CFString] = VideoSignal.playbackNames.map { $0 as CFString }

    /// Lightweight system-wide pre-check via `IOPMCopyAssertionsStatus`: returns false immediately
    /// when no process on the Mac holds a display-sleep assertion, skipping `IOPMCopyAssertionsByProcess`.
    static func hasAnyDisplaySleepAssertion() -> Bool {
        var statusRef: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsStatus(&statusRef) == kIOReturnSuccess,
              let status = statusRef?.takeRetainedValue() else { return true }
        for key in cfDisplaySleepTypes {
            guard let raw = CFDictionaryGetValue(status, Unmanaged.passUnretained(key).toOpaque()) else { continue }
            let obj = Unmanaged<CFTypeRef>.fromOpaque(raw).takeUnretainedValue()
            guard CFGetTypeID(obj) == CFNumberGetTypeID() else { continue }
            let num = unsafeBitCast(obj, to: CFNumber.self)
            var level: Int32 = 0
            if CFNumberGetValue(num, .sInt32Type, &level), level != 0 {
                return true
            }
        }
        return false
    }

    @inline(__always)
    private static func matchesAny(_ value: CFTypeRef, in candidates: [CFString]) -> Bool {
        for candidate in candidates {
            if CFEqual(value, candidate) { return true }
        }
        return false
    }

    /// Zero-bridge CoreFoundation fast path: avoids bridging macOS's entire assertion dictionary
    /// into Swift `[AnyHashable: Any]` / `[[String: Any]]` and skips `IOPMCopyAssertionsByProcess`
    /// completely when no display-sleep assertion is active system-wide.
    static func activePlaybackPIDs() -> [pid_t] {
        guard hasAnyDisplaySleepAssertion() else { return [] }
        var dictRef: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&dictRef) == kIOReturnSuccess,
              let dict = dictRef?.takeRetainedValue() else { return [] }

        let count = CFDictionaryGetCount(dict)
        guard count > 0 else { return [] }

        let typeKeyPtr = Unmanaged.passUnretained(cfTypeKey).toOpaque()
        let nameKeyPtr = Unmanaged.passUnretained(cfNameKey).toOpaque()
        var out: [pid_t] = []

        withUnsafeTemporaryAllocation(of: UnsafeRawPointer?.self, capacity: count) { keys in
            withUnsafeTemporaryAllocation(of: UnsafeRawPointer?.self, capacity: count) { values in
                CFDictionaryGetKeysAndValues(dict, keys.baseAddress, values.baseAddress)
                for idx in 0..<count {
                    guard let kPtr = keys[idx], let vPtr = values[idx] else { continue }
                    let valObj = Unmanaged<CFTypeRef>.fromOpaque(vPtr).takeUnretainedValue()
                    guard CFGetTypeID(valObj) == CFArrayGetTypeID() else { continue }
                    let arr = unsafeBitCast(valObj, to: CFArray.self)
                    let arrCount = CFArrayGetCount(arr)
                    var matched = false
                    for j in 0..<arrCount {
                        guard let itemPtr = CFArrayGetValueAtIndex(arr, j) else { continue }
                        let itemObj = Unmanaged<CFTypeRef>.fromOpaque(itemPtr).takeUnretainedValue()
                        guard CFGetTypeID(itemObj) == CFDictionaryGetTypeID() else { continue }
                        let entry = unsafeBitCast(itemObj, to: CFDictionary.self)
                        guard let tPtr = CFDictionaryGetValue(entry, typeKeyPtr),
                              let nPtr = CFDictionaryGetValue(entry, nameKeyPtr) else { continue }
                        let tVal = Unmanaged<CFTypeRef>.fromOpaque(tPtr).takeUnretainedValue()
                        guard matchesAny(tVal, in: cfDisplaySleepTypes) else { continue }
                        let nVal = Unmanaged<CFTypeRef>.fromOpaque(nPtr).takeUnretainedValue()
                        if matchesAny(nVal, in: cfPlaybackNames) {
                            matched = true
                            break
                        }
                    }
                    guard matched else { continue }
                    let keyObj = Unmanaged<CFTypeRef>.fromOpaque(kPtr).takeUnretainedValue()
                    if CFGetTypeID(keyObj) == CFNumberGetTypeID() {
                        var pid: Int32 = 0
                        if CFNumberGetValue(unsafeBitCast(keyObj, to: CFNumber.self), .sInt32Type, &pid), pid > 0 {
                            out.append(pid)
                        }
                    }
                }
            }
        }
        return out
    }

    /// True if `pid` (a helper or the app itself) belongs to `app`.
    static func pid(_ pid: pid_t, belongsTo app: NSRunningApplication) -> Bool {
        let appPID = app.processIdentifier
        if pid == appPID { return true }
        if ProcessLineage.lineage(of: pid).contains(appPID) { return true }
        guard let pidInfo = ProcessInfoCache.lookup(pid, resolveApp: false),
              let path = pidInfo.path else { return false }
        let appMeta = RunningAppTracker.trackedApp(forPID: appPID)
        let appBundlePath = appMeta?.bundlePath ?? ProcessInfoCache.lookup(appPID, resolveApp: true)?.bundlePath ?? app.bundleURL?.path
        if let outer = pidInfo.outerBundlePath, appBundlePath == outer { return true }
        let appBundleID = appMeta?.bundleID ?? ProcessInfoCache.lookup(appPID, resolveApp: true)?.bundleID ?? app.bundleIdentifier
        // Safari's WebKit XPC services are launchd children, shared by every WebKit app.
        return path.contains("com.apple.WebKit") && appBundleID?.hasPrefix("com.apple.Safari") == true
    }

    /// The frontmost app, if it is playing video: it (or a helper of it) holds a "Video Wake Lock".
    /// No browser list: any app that asks for that assertion by that name is playing a <video>
    /// (Chrome, Aside, other Chromium builds), and only the frontmost one counts.
    static func check(snapshot: DetectionSnapshot? = nil) -> NSRunningApplication? {
        guard let front = (snapshot ?? DetectionSnapshot()).frontmostMeta,
              front.pid != ProcessInfo.processInfo.processIdentifier else { return nil }
        let pids = activePlaybackPIDs()
        guard !pids.isEmpty else { return nil }
        return pids.contains { pid($0, belongsTo: front.app) } ? front.app : nil
    }
}
