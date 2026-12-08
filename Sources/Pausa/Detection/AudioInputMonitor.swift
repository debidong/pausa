import CoreAudio
import Foundation

/// Reads whether any *physical* input audio device is running somewhere.
/// Uses kAudioDevicePropertyDeviceIsRunningSomewhere: query only, no TCC prompt.
/// Static device metadata (name, UID, transport, stream check) is cached and invalidated only when
/// CoreAudio notifies `kAudioHardwarePropertyDevices` changes, so per-second ticks only read one
/// `UInt32` (`kAudioDevicePropertyDeviceIsRunningSomewhere`) per non-virtual input device.
struct AudioInputDevice: CustomStringConvertible {
    let id: AudioObjectID
    let name: String
    let uid: String
    let transport: UInt32
    let isRunning: Bool
    let isVirtual: Bool

    var description: String {
        "\(name) [\(transportName)]\(isVirtual ? " (excluded)" : "") running=\(isRunning)"
    }

    var transportName: String {
        switch transport {
        case kAudioDeviceTransportTypeBuiltIn: return "built-in"
        case kAudioDeviceTransportTypeUSB: return "usb"
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: return "bluetooth"
        case kAudioDeviceTransportTypeVirtual: return "virtual"
        case kAudioDeviceTransportTypeAggregate: return "aggregate"
        case kAudioDeviceTransportTypeAutoAggregate: return "auto-aggregate"
        case kAudioDeviceTransportTypeContinuityCaptureWired,
             kAudioDeviceTransportTypeContinuityCaptureWireless: return "continuity"
        case 0: return "unknown"
        default: return String(format: "0x%08x", transport)
        }
    }
}

enum AudioInputMonitor {
    /// Case-insensitive substrings of device names that are never a "meeting".
    static let excludedNameFragments: [String] = [
        "LarkAudioDevice", "Microsoft Teams Audio", "BlackHole", "Loopback",
        "Soundflower", "ZoomAudioDevice", "WeMeet", "腾讯会议", "Krisp",
        "Background Music", "eqMac", "Audio Hijack", "CADefaultDeviceAggregate",
    ]

    private static let excludedLowerFragments: [String] = excludedNameFragments.map { $0.lowercased() }

    private struct CachedDevice {
        let id: AudioObjectID
        let name: String
        let uid: String
        let transport: UInt32
        let isVirtual: Bool
        let hasRunningListener: Bool
    }

    private struct RunningListenerEntry {
        let id: AudioObjectID
        let block: AudioObjectPropertyListenerBlock
    }

    private final class DeviceCache: @unchecked Sendable {
        let lock = NSLock()
        var devices: [CachedDevice]?
        var runningByID: [AudioObjectID: Bool] = [:]
        var runningListeners: [RunningListenerEntry] = []
        var listenerInstalled = false
        var changeListeners: [UUID: @Sendable () -> Void] = [:]
        let listenerQueue = DispatchQueue(label: "pausa.audio.devices", qos: .utility)
    }

    private static let cache = DeviceCache()

    @discardableResult
    static func addChangeListener(_ handler: @escaping @Sendable () -> Void) -> UUID {
        let id = UUID()
        cache.lock.lock()
        ensureDeviceListenerLocked()
        cache.changeListeners[id] = handler
        cache.lock.unlock()
        return id
    }

    static func removeChangeListener(_ id: UUID) {
        cache.lock.lock()
        cache.changeListeners.removeValue(forKey: id)
        cache.lock.unlock()
    }

    private static func notifyChange() {
        cache.lock.lock()
        let listeners = Array(cache.changeListeners.values)
        cache.lock.unlock()
        for fn in listeners { fn() }
    }

    static func isExcluded(name: String, transport: UInt32) -> Bool {
        if transport == kAudioDeviceTransportTypeVirtual
            || transport == kAudioDeviceTransportTypeAggregate
            || transport == kAudioDeviceTransportTypeAutoAggregate {
            return true
        }
        let lower = name.lowercased()
        return excludedLowerFragments.contains { lower.contains($0) }
    }

    private static func runningPropertyAddress() -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
    }

    private static func detachRunningListeners(_ entries: [RunningListenerEntry]) {
        guard !entries.isEmpty else { return }
        var addr = runningPropertyAddress()
        for entry in entries {
            _ = AudioObjectRemovePropertyListenerBlock(entry.id, &addr, cache.listenerQueue, entry.block)
        }
    }

    private static func ensureDeviceListenerLocked() {
        guard !cache.listenerInstalled else { return }
        cache.listenerInstalled = true
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        _ = AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, cache.listenerQueue) { _, _ in
            cache.lock.lock()
            let oldListeners = cache.runningListeners
            cache.runningListeners = []
            cache.runningByID.removeAll()
            cache.devices = nil
            cache.lock.unlock()
            detachRunningListeners(oldListeners)
            notifyChange()
        }
    }

    private static func cachedInputDevices() -> ([CachedDevice], [AudioObjectID: Bool]) {
        cache.lock.lock()
        ensureDeviceListenerLocked()
        if let existing = cache.devices {
            let running = cache.runningByID
            cache.lock.unlock()
            return (existing, running)
        }
        cache.lock.unlock()

        let (loaded, running, listeners) = loadStaticInputDevices()
        var staleListeners: [RunningListenerEntry] = []
        cache.lock.lock()
        if let raced = cache.devices {
            let racedRunning = cache.runningByID
            cache.lock.unlock()
            detachRunningListeners(listeners)
            return (raced, racedRunning)
        }
        staleListeners = cache.runningListeners
        cache.devices = loaded
        cache.runningByID = running
        cache.runningListeners = listeners
        cache.lock.unlock()
        detachRunningListeners(staleListeners)
        return (loaded, running)
    }

    private static func loadStaticInputDevices() -> ([CachedDevice], [AudioObjectID: Bool], [RunningListenerEntry]) {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr else {
            return ([], [:], [])
        }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else {
            return ([], [:], [])
        }

        var devices: [CachedDevice] = []
        var runningMap: [AudioObjectID: Bool] = [:]
        var listeners: [RunningListenerEntry] = []
        var runAddr = runningPropertyAddress()

        for id in ids {
            guard hasInputStreams(id) else { continue }
            let name = stringProp(id, kAudioObjectPropertyName) ?? "?"
            let uid = stringProp(id, kAudioDevicePropertyDeviceUID) ?? ""
            let transport = u32Prop(id, kAudioDevicePropertyTransportType) ?? 0
            let virtual = isExcluded(name: name, transport: transport)
            var listened = false
            if !virtual {
                let block: AudioObjectPropertyListenerBlock = { _, _ in
                    let active = isDeviceRunning(id)
                    cache.lock.lock()
                    let changed = cache.runningByID[id] != active
                    cache.runningByID[id] = active
                    cache.lock.unlock()
                    if changed { notifyChange() }
                }
                if AudioObjectAddPropertyListenerBlock(id, &runAddr, cache.listenerQueue, block) == noErr {
                    listened = true
                    listeners.append(RunningListenerEntry(id: id, block: block))
                    runningMap[id] = isDeviceRunning(id)
                }
            }
            devices.append(CachedDevice(id: id, name: name, uid: uid, transport: transport,
                                        isVirtual: virtual, hasRunningListener: listened))
        }
        return (devices, runningMap, listeners)
    }

    static func inputDevices() -> [AudioInputDevice] {
        let (devices, runningMap) = cachedInputDevices()
        return devices.map { d in
            let running = d.hasRunningListener ? (runningMap[d.id] ?? false) : isDeviceRunning(d.id)
            return AudioInputDevice(id: d.id, name: d.name, uid: d.uid, transport: d.transport,
                                    isRunning: running, isVirtual: d.isVirtual)
        }
    }

    /// True if any non-excluded input device is running (event-driven via CoreAudio property listeners).
    static func anyPhysicalInputRunning() -> Bool {
        cache.lock.lock()
        ensureDeviceListenerLocked()
        if let devices = cache.devices {
            var needsFallback: [AudioObjectID] = []
            for d in devices where !d.isVirtual {
                if d.hasRunningListener {
                    if cache.runningByID[d.id] == true {
                        cache.lock.unlock()
                        return true
                    }
                } else {
                    needsFallback.append(d.id)
                }
            }
            cache.lock.unlock()
            return needsFallback.contains(where: isDeviceRunning)
        }
        cache.lock.unlock()

        let (devices, runningMap) = cachedInputDevices()
        return devices.contains { d in
            guard !d.isVirtual else { return false }
            return d.hasRunningListener ? (runningMap[d.id] ?? false) : isDeviceRunning(d.id)
        }
    }

    private static func isDeviceRunning(_ id: AudioObjectID) -> Bool {
        (u32Prop(id, kAudioDevicePropertyDeviceIsRunningSomewhere) ?? 0) != 0
    }

    private static func hasInputStreams(_ id: AudioObjectID) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr && size > 0
    }

    private static func u32Prop(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector) -> UInt32? {
        var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var v: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &v) == noErr ? v : nil
    }

    private static func stringProp(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector) -> String? {
        var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var v: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &v) == noErr, let s = v else { return nil }
        return s.takeRetainedValue() as String
    }
}
