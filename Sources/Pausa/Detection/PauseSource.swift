import AppKit
import Carbon
import CoreAudio
import PausaCore

/// What is holding a pause, for the menu status line (Mitchell draws icon + text).
/// `appName` / `bundleID` are nil when Pausa can't tell which app it is: then no icon and no
/// app line. Icon: `NSWorkspace.shared.icon(forFile:)` on
/// `NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)`.
/// `website` is for meetings in a browser (e.g. "Google Meet"); nil when not determinable
/// (today always nil: reading tab URLs/titles would need Automation or Screen Recording).
public struct PauseSource: Hashable {
    public enum Kind: Hashable { case meeting, screenSharing, video, fullscreen }
    public var kind: Kind
    public var appName: String?
    public var bundleID: String?
    public var website: String?

    public init(kind: Kind, appName: String? = nil, bundleID: String? = nil, website: String? = nil) {
        self.kind = kind; self.appName = appName; self.bundleID = bundleID; self.website = website
    }

    init(kind: Kind, app: NSRunningApplication?) {
        self.init(kind: kind, appName: app?.localizedName, bundleID: app?.bundleIdentifier)
    }

    /// Name on the app line: website for browser meetings, else app name.
    public var displayName: String? { website ?? appName }

    public var core: PausaCore.PauseReason {
        switch kind {
        case .meeting: return .meeting
        case .screenSharing: return .screenSharing
        case .video: return .video
        case .fullscreen: return .fullscreen
        }
    }

    /// Line 1 of the status: the reason only, 「暂停中：正在开会」 / "Paused: in a meeting".
    /// The app (icon + `displayName`) is line 2, drawn by the popover; no parenthesis.
    public var statusText: String {
        let base: String
        switch kind {
        case .meeting: base = "pause.source.meeting"
        case .screenSharing: base = "pause.source.sharing"
        case .video: base = "pause.source.video"
        case .fullscreen: base = "pause.source.fullscreen"
        }
        return L(base)
    }
}

/// Which app is using a microphone. Public CoreAudio process objects (macOS 14+), query only,
/// no microphone permission. Helper processes (e.g. Chrome Helper) map to their parent app.
enum MicUserMonitor {
    struct InputSummary {
        /// `nil` on < macOS 14 where process-level audio state isn't exposed (caller falls back to device state).
        let nonInputMethodActive: Bool?
        let apps: [NSRunningApplication]
    }

    /// Pids currently recording from an input device; nil when the API is unavailable (< macOS 14).
    static func inputPids() -> [pid_t]? {
        guard #available(macOS 14.0, *) else { return nil }
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        let sys = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(sys, &addr, 0, nil, &size) == noErr, size > 0 else { return nil }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(sys, &addr, 0, nil, &size, &ids) == noErr else { return nil }
        var out: [pid_t] = []
        for id in ids {
            var a = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyIsRunningInput,
                                               mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var running: UInt32 = 0; var s = UInt32(MemoryLayout<UInt32>.size)
            guard AudioObjectGetPropertyData(id, &a, 0, nil, &s, &running) == noErr, running != 0 else { continue }
            a.mSelector = kAudioProcessPropertyPID
            var pid: pid_t = 0; s = UInt32(MemoryLayout<pid_t>.size)
            guard AudioObjectGetPropertyData(id, &a, 0, nil, &s, &pid) == noErr else { continue }
            out.append(pid)
        }
        return out
    }

    /// Input methods (e.g. WeChat IME voice typing) are typing, not a meeting. Identified by type,
    /// not a list: installed input sources from Text Input Sources (public HIToolbox), plus any
    /// bundle living in an "Input Methods" folder. macOS's own speech service (Siri, Dictation:
    /// corespeechd) is voice input too; it can hold the mic for long stretches.
    static func isInputMethod(_ pid: pid_t) -> Bool {
        guard let path = ProcessLineage.path(of: pid) else { return false }
        if path.contains("/Input Methods/") || path.hasPrefix("/System/Library/PrivateFrameworks/CoreSpeech.framework/") { return true }
        let outer = ProcessLineage.outerAppBundle(path) ?? path
        guard let id = Bundle(path: outer)?.bundleIdentifier else { return false }
        return inputMethodBundleIDs().contains(id)
    }

    /// Text Input Sources must be read on the main thread: macOS 27.2 asserts the main queue inside
    /// TISCreateInputSourceList and kills the process. Read there, at start and whenever the enabled
    /// input sources change; the detector queue only reads this copy.
    private final class IMCache: @unchecked Sendable {
        let lock = NSLock()
        var ids: Set<String> = []
        var observerInstalled = false
    }
    private static let imCache = IMCache()

    static func inputMethodBundleIDs() -> Set<String> {
        imCache.lock.lock(); defer { imCache.lock.unlock() }
        return imCache.ids
    }

    static func watchInputMethods() {
        imCache.lock.lock()
        let already = imCache.observerInstalled
        imCache.observerInstalled = true
        imCache.lock.unlock()
        guard !already else { return }

        DispatchQueue.main.async {
            reloadInputMethods()
            DistributedNotificationCenter.default().addObserver(
                forName: Notification.Name(kTISNotifyEnabledKeyboardInputSourcesChanged as String),
                object: nil, queue: .main) { _ in reloadInputMethods() }
        }
    }

    private static func reloadInputMethods() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard let list = TISCreateInputSourceList(nil, true)?.takeRetainedValue() as? [TISInputSource] else { return }
        var out = Set<String>()
        for src in list {
            guard let raw = TISGetInputSourceProperty(src, kTISPropertyBundleID) else { continue }
            out.insert(Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String)
        }
        imCache.lock.lock(); imCache.ids = out; imCache.lock.unlock()
    }

    /// Single-pass evaluation of CoreAudio process objects + running-app resolution for one tick.
    static func inspectActiveInputs(snapshot: DetectionSnapshot? = nil) -> InputSummary {
        guard let pids = inputPids() else { return InputSummary(nonInputMethodActive: nil, apps: []) }
        let nonIMPids = pids.filter { !isInputMethod($0) }
        guard !nonIMPids.isEmpty else { return InputSummary(nonInputMethodActive: false, apps: []) }
        let snap = snapshot ?? DetectionSnapshot()
        var out: [NSRunningApplication] = []
        for pid in nonIMPids {
            if let app = owningApp(pid, snapshot: snap), !out.contains(app) { out.append(app) }
        }
        return InputSummary(nonInputMethodActive: true, apps: out)
    }

    /// Is anything other than an input method recording? nil = can't tell (fall back to device state).
    static func nonInputMethodInUse() -> Bool? {
        guard let pids = inputPids() else { return nil }
        return pids.contains { !isInputMethod($0) }
    }

    static func appsUsingInput(snapshot: DetectionSnapshot? = nil) -> [NSRunningApplication] {
        inspectActiveInputs(snapshot: snapshot).apps
    }

    /// Resolves the regular app owning `pid` via `ProcessInfoCache` first, avoiding full
    /// `NSWorkspace.shared.runningApplications` enumeration during active calls.
    static func owningApp(_ pid: pid_t, snapshot: DetectionSnapshot) -> NSRunningApplication? {
        for p in ProcessLineage.lineage(of: pid) {
            if let info = ProcessInfoCache.lookup(p, resolveApp: true), info.isRegular, let app = info.app {
                return app
            }
        }
        if let outer = ProcessInfoCache.lookup(pid, resolveApp: false)?.outerBundlePath {
            return snapshot.runningApps.first { $0.bundleURL?.path == outer }
        }
        return nil
    }

    /// The regular app a pid belongs to (itself, an ancestor, or the outer .app bundle).
    static func owningApp(_ pid: pid_t, apps: [NSRunningApplication]) -> NSRunningApplication? {
        for p in ProcessLineage.lineage(of: pid) {
            if let a = apps.first(where: { $0.processIdentifier == p && $0.activationPolicy == .regular }) { return a }
        }
        if let path = ProcessLineage.path(of: pid), let outer = ProcessLineage.outerAppBundle(path) {
            return apps.first { $0.bundleURL?.path == outer }
        }
        return nil
    }

    /// Best app to name for a meeting: a known meeting app, then a browser, then anything.
    static func meetingApp(_ users: [NSRunningApplication] = appsUsingInput()) -> NSRunningApplication? {
        pickMeetingOwner(users, bundleID: { $0.bundleIdentifier })
    }

    static func pickMeetingOwner<Owner>(_ users: [Owner], bundleID: (Owner) -> String?) -> Owner? {
        users.first { ScreenShareMonitor.meetingBundleIDs.contains(bundleID($0) ?? "") }
            ?? users.first { BrowserVideoMonitor.browserBundleIDs.contains(bundleID($0) ?? "") }
            ?? users.first
    }
}
