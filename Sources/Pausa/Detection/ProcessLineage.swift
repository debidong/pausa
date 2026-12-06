import Darwin
import AppKit

/// Maps helper processes (Chrome "Helper (GPU)", Safari com.apple.WebKit.GPU/WebContent, Arc,
/// Edge, Firefox "plugin-container"/media) back to the app the user sees. Zero permission.
enum ProcessLineage {
    struct ProcessIdentity: Equatable, Hashable, Sendable {
        let pid: pid_t
        let ppid: pid_t
        let startSec: Int
        let startUsec: Int32
    }

    private typealias RespFn = @convention(c) (pid_t) -> pid_t
    /// responsibility_get_pid_responsible_for_pid is libSystem SPI; resolved at runtime so a
    /// missing symbol just falls back to the parent chain.
    private static let responsible: RespFn? = {
        guard let h = dlopen(nil, RTLD_NOW),
              let sym = dlsym(h, "responsibility_get_pid_responsible_for_pid") else { return nil }
        return unsafeBitCast(sym, to: RespFn.self)
    }()

    static func identity(of pid: pid_t) -> ProcessIdentity? {
        guard pid > 0 else { return nil }
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        return ProcessIdentity(
            pid: pid,
            ppid: info.kp_eproc.e_ppid,
            startSec: info.kp_proc.p_starttime.tv_sec,
            startUsec: info.kp_proc.p_starttime.tv_usec
        )
    }

    static func responsiblePID(of pid: pid_t) -> pid_t? {
        guard let r = responsible?(pid), r > 0, r != pid else { return nil }
        return r
    }

    static func parent(of pid: pid_t) -> pid_t? {
        guard let id = identity(of: pid), id.ppid > 1 else { return nil }
        return id.ppid
    }

    static func uncachedPath(of pid: pid_t) -> String? {
        guard pid > 0 else { return nil }
        return withUnsafeTemporaryAllocation(of: CChar.self, capacity: 4 * Int(MAXPATHLEN)) { buf in
            guard let base = buf.baseAddress else { return nil }
            let len = proc_pidpath(pid, base, UInt32(buf.count))
            guard len > 0 else { return nil }
            return String(cString: base)
        }
    }

    static func path(of pid: pid_t) -> String? {
        ProcessInfoCache.lookup(pid, resolveApp: false)?.path
    }

    /// Candidate owner pids: self, the "responsible" pid, then up the parent chain.
    static func lineage(of pid: pid_t) -> [pid_t] {
        var out = [pid]
        guard let info = ProcessInfoCache.lookup(pid, resolveApp: false) else { return out }
        if let r = info.responsiblePID, r > 0, r != pid { out.append(r) }
        var p = info.identity.ppid
        for _ in 0..<8 {
            guard p > 1 else { break }
            out.append(p)
            guard let next = ProcessInfoCache.lookup(p, resolveApp: false)?.identity.ppid else { break }
            p = next
        }
        return out
    }

    /// The .app bundle path containing `path` (outermost "X.app" wins, so
    /// ".../Google Chrome.app/.../Google Chrome Helper (GPU).app/..." maps to Chrome).
    static func outerAppBundle(_ path: String) -> String? {
        if let r = path.range(of: ".app/") {
            return String(path[..<r.lowerBound]) + ".app"
        }
        return path.hasSuffix(".app") ? path : nil
    }
}

/// Thread-safe cache of process path, responsible PID, and `NSRunningApplication` metadata
/// validated against kernel `(pid, p_starttime)` so steady-state detector ticks avoid repeated
/// LaunchServices XPC round-trips (`_LSCopyApplicationInformation`) and remain immune to PID reuse.
struct CachedProcessInfo {
    let identity: ProcessLineage.ProcessIdentity
    let path: String?
    let outerBundlePath: String?
    let responsiblePID: pid_t?
    let didResolveApp: Bool
    let app: NSRunningApplication?
    let bundleID: String?
    let localizedName: String?
    let bundlePath: String?
    let isRegular: Bool
    var verifiedAt: Double
}

enum ProcessInfoCache {
    private final class Storage: @unchecked Sendable {
        let lock = NSLock()
        var entries: [pid_t: CachedProcessInfo] = [:]
    }

    private static let storage = Storage()
    private static let maxEntries = 128
    /// Avoids duplicate `sysctl(KERN_PROC_PID)` syscalls when multiple monitors inspect the same PID
    /// within one tick or adjacent ticks while still re-verifying kernel `(pid, p_starttime)` regularly.
    private static let reverifyInterval: Double = 2.0

    static func lookup(_ pid: pid_t, resolveApp: Bool = true) -> CachedProcessInfo? {
        guard pid > 0 else { return nil }
        let now = ProcessInfo.processInfo.systemUptime

        storage.lock.lock()
        let existing = storage.entries[pid]
        storage.lock.unlock()

        if let existing,
           now - existing.verifiedAt < reverifyInterval,
           (!resolveApp || (existing.didResolveApp && existing.app?.isTerminated != true)) {
            return existing
        }

        guard let id = ProcessLineage.identity(of: pid) else {
            remove(pid)
            return nil
        }

        if var existing,
           existing.identity.startSec == id.startSec,
           existing.identity.startUsec == id.startUsec {
            if !resolveApp || (existing.didResolveApp && existing.app?.isTerminated != true) {
                existing.verifiedAt = now
                store(existing, for: pid, now: now)
                return existing
            }
            let app = NSRunningApplication(processIdentifier: pid)
            let upgraded = CachedProcessInfo(
                identity: id,
                path: existing.path,
                outerBundlePath: existing.outerBundlePath,
                responsiblePID: existing.responsiblePID,
                didResolveApp: true,
                app: app,
                bundleID: app?.bundleIdentifier,
                localizedName: app?.localizedName,
                bundlePath: app?.bundleURL?.path,
                isRegular: app?.activationPolicy == .regular,
                verifiedAt: now
            )
            store(upgraded, for: pid, now: now)
            return upgraded
        }

        let path = ProcessLineage.uncachedPath(of: pid)
        let outerBundlePath = path.flatMap(ProcessLineage.outerAppBundle)
        let responsiblePID = ProcessLineage.responsiblePID(of: pid)
        let app = resolveApp ? NSRunningApplication(processIdentifier: pid) : nil
        let entry = CachedProcessInfo(
            identity: id,
            path: path,
            outerBundlePath: outerBundlePath,
            responsiblePID: responsiblePID,
            didResolveApp: resolveApp,
            app: app,
            bundleID: app?.bundleIdentifier,
            localizedName: app?.localizedName,
            bundlePath: app?.bundleURL?.path,
            isRegular: app?.activationPolicy == .regular,
            verifiedAt: now
        )
        store(entry, for: pid, now: now)
        return entry
    }

    static func remove(_ pid: pid_t) {
        storage.lock.lock()
        storage.entries.removeValue(forKey: pid)
        storage.lock.unlock()
    }

    private static func store(_ entry: CachedProcessInfo, for pid: pid_t, now: Double) {
        storage.lock.lock()
        if storage.entries.count >= maxEntries && storage.entries[pid] == nil {
            storage.entries = storage.entries.filter { _, v in
                (v.app?.isTerminated != true) && (now - v.verifiedAt < 120)
            }
            if storage.entries.count >= maxEntries {
                storage.entries.removeAll()
            }
        }
        storage.entries[pid] = entry
        storage.lock.unlock()
    }

    static func clearForTest() {
        storage.lock.lock()
        storage.entries.removeAll()
        storage.lock.unlock()
    }
}

/// Event-driven index of running GUI/accessory applications and the frontmost application.
/// Kept current via `NSWorkspace` notifications (with a 60 s background resync backstop) so
/// 1 Hz ticks never need to query LaunchServices (`runningApplications` / `frontmostApplication`)
/// unless an application actually launched, terminated, or switched focus.
enum RunningAppTracker {
    private final class State: @unchecked Sendable {
        let lock = NSLock()
        var seeded = false
        var observersInstalled = false
        var frontmostDirty = true
        var lastFullSyncAt: Double = 0
        var frontmost: NSRunningApplication?
        var appsByPID: [pid_t: NSRunningApplication] = [:]
        var pidsByBundleID: [String: Set<pid_t>] = [:]
    }

    private static let state = State()
    private static let fullSyncInterval: Double = 60

    private static func installObserversIfNeeded() {
        state.lock.lock()
        let needed = !state.observersInstalled
        state.observersInstalled = true
        state.lock.unlock()
        guard needed else { return }

        let register: @Sendable () -> Void = {
            let nc = NSWorkspace.shared.notificationCenter
            nc.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { n in
                guard let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
                    invalidate()
                    return
                }
                recordLaunch(app)
            }
            nc.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { n in
                guard let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
                    invalidate()
                    return
                }
                recordTermination(app)
            }
            nc.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { n in
                if let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
                    state.lock.lock()
                    state.frontmost = app
                    state.frontmostDirty = false
                    state.lock.unlock()
                    recordLaunch(app)
                } else {
                    markFrontmostDirty()
                }
            }
            nc.addObserver(forName: NSWorkspace.didDeactivateApplicationNotification, object: nil, queue: .main) { _ in
                markFrontmostDirty()
            }
        }

        if Thread.isMainThread {
            register()
        } else {
            DispatchQueue.main.async(execute: register)
        }
    }

    private static func invalidate() {
        state.lock.lock()
        state.seeded = false
        state.frontmostDirty = true
        state.lock.unlock()
    }

    private static func markFrontmostDirty() {
        state.lock.lock()
        state.frontmostDirty = true
        state.lock.unlock()
    }

    private static func recordLaunch(_ app: NSRunningApplication) {
        let pid = app.processIdentifier
        guard pid > 0 else { return }
        let bid = app.bundleIdentifier
        state.lock.lock()
        state.appsByPID[pid] = app
        if let bid, !bid.isEmpty {
            state.pidsByBundleID[bid, default: []].insert(pid)
        }
        state.lock.unlock()
    }

    private static func recordTermination(_ app: NSRunningApplication) {
        let pid = app.processIdentifier
        let bid = app.bundleIdentifier
        state.lock.lock()
        state.appsByPID.removeValue(forKey: pid)
        if let bid, var set = state.pidsByBundleID[bid] {
            set.remove(pid)
            if set.isEmpty { state.pidsByBundleID.removeValue(forKey: bid) }
            else { state.pidsByBundleID[bid] = set }
        }
        if state.frontmost?.processIdentifier == pid {
            state.frontmost = nil
            state.frontmostDirty = true
        }
        state.lock.unlock()
        ProcessInfoCache.remove(pid)
    }

    private static func ensureSynced() {
        installObserversIfNeeded()
        let now = ProcessInfo.processInfo.systemUptime
        state.lock.lock()
        let needsSync = !state.seeded || (now - state.lastFullSyncAt >= fullSyncInterval)
        state.lock.unlock()
        guard needsSync else { return }

        let apps = NSWorkspace.shared.runningApplications
        let front = NSWorkspace.shared.frontmostApplication
        var byPID: [pid_t: NSRunningApplication] = [:]
        byPID.reserveCapacity(apps.count)
        var byBundle: [String: Set<pid_t>] = [:]
        for a in apps where a.processIdentifier > 0 && !a.isTerminated {
            let pid = a.processIdentifier
            byPID[pid] = a
            if let bid = a.bundleIdentifier, !bid.isEmpty {
                byBundle[bid, default: []].insert(pid)
            }
        }
        state.lock.lock()
        state.appsByPID = byPID
        state.pidsByBundleID = byBundle
        state.frontmost = front
        state.frontmostDirty = false
        state.seeded = true
        state.lastFullSyncAt = now
        state.lock.unlock()
    }

    static func frontmostApplication() -> NSRunningApplication? {
        ensureSynced()
        state.lock.lock()
        if !state.frontmostDirty {
            let current = state.frontmost
            if current?.isTerminated != true {
                state.lock.unlock()
                return current
            }
        }
        state.lock.unlock()

        let fresh = NSWorkspace.shared.frontmostApplication
        state.lock.lock()
        state.frontmost = fresh
        state.frontmostDirty = false
        state.lock.unlock()
        return fresh
    }

    static func runningApplications() -> [NSRunningApplication] {
        ensureSynced()
        state.lock.lock()
        let list = Array(state.appsByPID.values)
        state.lock.unlock()
        return list
    }

    static func app(forPID pid: pid_t) -> NSRunningApplication? {
        ensureSynced()
        state.lock.lock()
        let a = state.appsByPID[pid]
        state.lock.unlock()
        return (a?.isTerminated == true) ? nil : a
    }

    static func firstRunningApp(bundleID: String) -> NSRunningApplication? {
        guard !bundleID.isEmpty else { return nil }
        ensureSynced()
        state.lock.lock()
        let pids = state.pidsByBundleID[bundleID]
        let found = pids?.lazy.compactMap { state.appsByPID[$0] }.first { !$0.isTerminated }
        state.lock.unlock()
        return found
    }

    static func containsAnyRunning(bundleIDs: Set<String>) -> Bool {
        ensureSynced()
        state.lock.lock()
        defer { state.lock.unlock() }
        for bid in bundleIDs {
            if let pids = state.pidsByBundleID[bid], pids.contains(where: { state.appsByPID[$0]?.isTerminated == false }) {
                return true
            }
        }
        return false
    }

    static func matchingPIDs(bundleIDs: Set<String>) -> [pid_t: (app: NSRunningApplication, bundleID: String)] {
        ensureSynced()
        state.lock.lock()
        defer { state.lock.unlock() }
        var out: [pid_t: (app: NSRunningApplication, bundleID: String)] = [:]
        for bid in bundleIDs {
            guard let pids = state.pidsByBundleID[bid] else { continue }
            for pid in pids {
                if let app = state.appsByPID[pid], !app.isTerminated {
                    out[pid] = (app, bid)
                }
            }
        }
        return out
    }
}
