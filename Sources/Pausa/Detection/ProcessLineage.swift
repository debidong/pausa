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
        var buf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { return nil }
        return String(cString: buf)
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
}

enum ProcessInfoCache {
    private final class Storage: @unchecked Sendable {
        let lock = NSLock()
        var entries: [pid_t: CachedProcessInfo] = [:]
    }

    private static let storage = Storage()
    private static let maxEntries = 512

    static func lookup(_ pid: pid_t, resolveApp: Bool = true) -> CachedProcessInfo? {
        guard let id = ProcessLineage.identity(of: pid) else {
            remove(pid)
            return nil
        }

        storage.lock.lock()
        let existing = storage.entries[pid]
        storage.lock.unlock()

        if let existing,
           existing.identity.startSec == id.startSec,
           existing.identity.startUsec == id.startUsec {
            if !resolveApp || (existing.didResolveApp && existing.app?.isTerminated != true) {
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
                isRegular: app?.activationPolicy == .regular
            )
            store(upgraded, for: pid)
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
            isRegular: app?.activationPolicy == .regular
        )
        store(entry, for: pid)
        return entry
    }

    private static func remove(_ pid: pid_t) {
        storage.lock.lock()
        storage.entries.removeValue(forKey: pid)
        storage.lock.unlock()
    }

    private static func store(_ entry: CachedProcessInfo, for pid: pid_t) {
        storage.lock.lock()
        if storage.entries.count >= maxEntries && storage.entries[pid] == nil {
            storage.entries.removeAll(keepingCapacity: true)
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
