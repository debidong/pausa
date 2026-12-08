import AppKit
import CoreGraphics

/// Per-tick cache of expensive cross-process queries (`CGWindowListCopyWindowInfo`,
/// `CGGetActiveDisplayList`, `NSWorkspace.shared.runningApplications` and `frontmostApplication`).
/// Instantiated once at the top of `PauseDetector.tick()` so monitors share a single snapshot
/// instead of querying WindowServer and LaunchServices 2–3 times per second.
final class DetectionSnapshot {
    private var cachedFrontmostMeta: RunningAppTracker.TrackedApp??
    private var cachedRunningApps: [NSRunningApplication]?
    private var cachedAppsByPID: [pid_t: NSRunningApplication]?
    private var cachedRawWindows: CFArray??
    private var cachedWindows: [[String: Any]]?
    private var cachedDisplays: [CGRect]?

    var frontmostMeta: RunningAppTracker.TrackedApp? {
        if let f = cachedFrontmostMeta { return f }
        let meta = RunningAppTracker.frontmostMeta()
        cachedFrontmostMeta = .some(meta)
        return meta
    }

    var frontmostApp: NSRunningApplication? {
        frontmostMeta?.app
    }

    var runningApps: [NSRunningApplication] {
        if let apps = cachedRunningApps { return apps }
        let apps = RunningAppTracker.runningApplications()
        cachedRunningApps = apps
        return apps
    }

    var appsByPID: [pid_t: NSRunningApplication] {
        if let map = cachedAppsByPID { return map }
        let map = Dictionary(runningApps.map { ($0.processIdentifier, $0) }, uniquingKeysWith: { a, _ in a })
        cachedAppsByPID = map
        return map
    }

    /// Raw CoreFoundation window array (zero ObjC/Swift dictionary bridging).
    var rawOnScreenWindows: CFArray? {
        if let cached = cachedRawWindows { return cached }
        let arr = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        cachedRawWindows = .some(arr)
        return arr
    }

    var onScreenWindows: [[String: Any]] {
        if let list = cachedWindows { return list }
        let list = (rawOnScreenWindows as? [[String: Any]]) ?? []
        cachedWindows = list
        return list
    }

    var displayBounds: [CGRect] {
        if let bounds = cachedDisplays { return bounds }
        let bounds = FullscreenMonitor.activeDisplayBounds()
        cachedDisplays = bounds
        return bounds
    }
}
