import AppKit
import CoreGraphics

/// Decides whether the frontmost app is fullscreen *and* is the kind of app we
/// should not interrupt (video player, game, presentation).
///
/// Rule (v0.1, deliberately simple, see PRD §6 / TECH §1.4):
///   1. Take the frontmost app.
///   2. It must be allowlisted: bundle ID in `pausingBundleIDs`, or its Info.plist
///      LSApplicationCategoryType is a games category.
///      Editors, IDEs, terminals and browsers in fullscreen do NOT pause
///      (browser video in fullscreen is a known gap for v0.1; a later version can
///      combine a PreventUserIdleDisplaySleep power assertion with this check).
///   3. One of its on-screen windows covers an entire display.
/// Reads window bounds/owner only: no Screen Recording permission needed.
enum FullscreenMonitor {
    static let pausingBundleIDs: Set<String> = [
        // video players
        "com.apple.QuickTimePlayerX", "com.colliderli.iina", "org.videolan.vlc",
        "com.firecore.infuse", "com.apple.TV", "io.mpv", "com.movist.MovistPro",
        "tv.plex.desktop", "com.netease.163music",
        // presentations
        "com.apple.iWork.Keynote", "com.microsoft.Powerpoint",
        // game launchers that run fullscreen
        "com.valvesoftware.steam",
    ]

    struct Result { let appName: String; let bundleID: String }

    /// Returns the pausing fullscreen app, or nil.
    static func check(snapshot: DetectionSnapshot? = nil) -> Result? {
        let snap = snapshot ?? DetectionSnapshot()
        guard let meta = snap.frontmostMeta else { return nil }
        let bid = meta.bundleID ?? ""
        guard isAllowlisted(bundleID: bid, bundlePath: meta.bundlePath) else { return nil }
        guard frontmostCoversDisplay(pid: meta.pid, snapshot: snap) else { return nil }
        return Result(appName: meta.localizedName ?? bid, bundleID: bid)
    }

    /// Debug helper: does the frontmost app cover a display, regardless of allowlist?
    static func frontmostCoversDisplay() -> (app: String, covers: Bool, allowlisted: Bool)? {
        let snap = DetectionSnapshot()
        guard let meta = snap.frontmostMeta else { return nil }
        return (meta.localizedName ?? "?", frontmostCoversDisplay(pid: meta.pid, snapshot: snap), isAllowlisted(bundleID: meta.bundleID, bundlePath: meta.bundlePath))
    }

    static func isAllowlisted(_ app: NSRunningApplication) -> Bool {
        isAllowlisted(bundleID: app.bundleIdentifier, bundlePath: app.bundleURL?.path)
    }

    static func isAllowlisted(bundleID: String?, bundlePath: String?) -> Bool {
        if let bid = bundleID, pausingBundleIDs.contains(bid) { return true }
        guard let bundlePath else { return false }
        return isGame(bundlePath: bundlePath)
    }

    private final class CategoryCache: @unchecked Sendable {
        let lock = NSLock()
        var map: [String: Bool] = [:]
    }
    private static let categoryCache = CategoryCache()

    static func isGameCategory(_ category: String?) -> Bool {
        guard let cat = category else { return false }
        return cat.hasPrefix("public.app-category.") && cat.contains("games")
    }

    static func isGame(_ app: NSRunningApplication) -> Bool {
        guard let url = app.bundleURL else { return false }
        return isGame(bundlePath: url.path)
    }

    static func isGame(bundlePath: String) -> Bool {
        categoryCache.lock.lock()
        if let v = categoryCache.map[bundlePath] {
            categoryCache.lock.unlock()
            return v
        }
        categoryCache.lock.unlock()
        let cat = Bundle(path: bundlePath)?.object(forInfoDictionaryKey: "LSApplicationCategoryType") as? String
        let v = isGameCategory(cat)
        categoryCache.lock.lock()
        categoryCache.map[bundlePath] = v
        categoryCache.lock.unlock()
        return v
    }

    static func frontmostCoversDisplay(pid: pid_t, snapshot: DetectionSnapshot? = nil) -> Bool {
        let snap = snapshot ?? DetectionSnapshot()
        guard let raw = snap.rawOnScreenWindows else { return false }
        return windowCoversAnyDisplay(pid: pid, rawWindows: raw, displays: snap.displayBounds)
    }

    private static let cfOwnerPIDKey = Unmanaged.passUnretained(kCGWindowOwnerPID).toOpaque()
    private static let cfLayerKey = Unmanaged.passUnretained(kCGWindowLayer).toOpaque()
    private static let cfBoundsKey = Unmanaged.passUnretained(kCGWindowBounds).toOpaque()
    private static let cfAlphaKey = Unmanaged.passUnretained(kCGWindowAlpha).toOpaque()

    /// Zero-bridge CoreFoundation fast path: skips non-matching PIDs and layers with `CFNumberGetValue`
    /// without bridging the full WindowServer array into Swift `[[String: Any]]`.
    static func windowCoversAnyDisplay(pid: pid_t, rawWindows: CFArray, displays: [CGRect]) -> Bool {
        let count = CFArrayGetCount(rawWindows)
        guard count > 0, !displays.isEmpty else { return false }
        let maxLayer = Int(CGWindowLevelForKey(.mainMenuWindow))
        for idx in 0..<count {
            guard let ptr = CFArrayGetValueAtIndex(rawWindows, idx) else { continue }
            let dictObj = Unmanaged<CFTypeRef>.fromOpaque(ptr).takeUnretainedValue()
            guard CFGetTypeID(dictObj) == CFDictionaryGetTypeID() else { continue }
            let dict = unsafeBitCast(dictObj, to: CFDictionary.self)
            guard let pidPtr = CFDictionaryGetValue(dict, cfOwnerPIDKey) else { continue }
            let pidObj = Unmanaged<CFTypeRef>.fromOpaque(pidPtr).takeUnretainedValue()
            guard CFGetTypeID(pidObj) == CFNumberGetTypeID() else { continue }
            var owner: Int32 = 0
            guard CFNumberGetValue(unsafeBitCast(pidObj, to: CFNumber.self), .sInt32Type, &owner),
                  owner == pid else { continue }
            guard let layerPtr = CFDictionaryGetValue(dict, cfLayerKey) else { continue }
            let layerObj = Unmanaged<CFTypeRef>.fromOpaque(layerPtr).takeUnretainedValue()
            guard CFGetTypeID(layerObj) == CFNumberGetTypeID() else { continue }
            var layer: Int = 0
            guard CFNumberGetValue(unsafeBitCast(layerObj, to: CFNumber.self), .intType, &layer),
                  layer >= 0, layer < maxLayer else { continue }
            if let alphaPtr = CFDictionaryGetValue(dict, cfAlphaKey) {
                let alphaObj = Unmanaged<CFTypeRef>.fromOpaque(alphaPtr).takeUnretainedValue()
                if CFGetTypeID(alphaObj) == CFNumberGetTypeID() {
                    var alpha: Double = 1.0
                    if CFNumberGetValue(unsafeBitCast(alphaObj, to: CFNumber.self), .doubleType, &alpha), alpha < 0.1 {
                        continue
                    }
                }
            }
            guard let boundsPtr = CFDictionaryGetValue(dict, cfBoundsKey) else { continue }
            let boundsObj = Unmanaged<CFTypeRef>.fromOpaque(boundsPtr).takeUnretainedValue()
            guard CFGetTypeID(boundsObj) == CFDictionaryGetTypeID() else { continue }
            var rect = CGRect.zero
            guard CGRectMakeWithDictionaryRepresentation(unsafeBitCast(boundsObj, to: CFDictionary.self), &rect) else { continue }
            for d in displays where rect.insetBy(dx: -1, dy: -1).contains(d) { return true }
        }
        return false
    }

    static func windowCoversAnyDisplay(pid: pid_t, windows: [[String: Any]], displays: [CGRect]) -> Bool {
        let maxLayer = Int(CGWindowLevelForKey(.mainMenuWindow))
        for w in windows {
            let owner = (w[kCGWindowOwnerPID as String] as? NSNumber).map { pid_t($0.int32Value) }
                ?? (w[kCGWindowOwnerPID as String] as? pid_t)
            let layer = (w[kCGWindowLayer as String] as? NSNumber)?.intValue
                ?? (w[kCGWindowLayer as String] as? Int)
            guard owner == pid,
                  let layer, layer >= 0, layer < maxLayer,
                  let bd = w[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bd) else { continue }
            let alpha = (w[kCGWindowAlpha as String] as? NSNumber)?.doubleValue
                ?? (w[kCGWindowAlpha as String] as? Double)
            if let alpha, alpha < 0.1 { continue }
            for d in displays where rect.insetBy(dx: -1, dy: -1).contains(d) { return true }
        }
        return false
    }

    private final class DisplayCache: @unchecked Sendable {
        let lock = NSLock()
        var bounds: [CGRect]?
        var observing = false
    }
    private static let displayCache = DisplayCache()

    /// Display bounds in the CG global (top-left origin) space, cached until screen parameters change.
    static func activeDisplayBounds() -> [CGRect] {
        displayCache.lock.lock()
        let needObserver = !displayCache.observing
        displayCache.observing = true
        if let hit = displayCache.bounds {
            displayCache.lock.unlock()
            return hit
        }
        displayCache.lock.unlock()

        if needObserver {
            let install: @Sendable () -> Void = {
                NotificationCenter.default.addObserver(
                    forName: NSApplication.didChangeScreenParametersNotification,
                    object: nil,
                    queue: nil
                ) { _ in
                    displayCache.lock.lock()
                    displayCache.bounds = nil
                    displayCache.lock.unlock()
                }
            }
            if Thread.isMainThread { install() } else { DispatchQueue.main.async(execute: install) }
        }

        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &ids, &count)
        let fresh = ids.map { CGDisplayBounds($0) }
        displayCache.lock.lock()
        displayCache.bounds = fresh
        displayCache.lock.unlock()
        return fresh
    }
}
