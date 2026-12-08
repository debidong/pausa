import CoreMediaIO
import Foundation

/// Reads whether any camera is running somewhere via CoreMediaIO.
/// Query only, no camera permission needed.
enum CameraMonitor {
    struct Camera: CustomStringConvertible {
        let name: String
        let isRunning: Bool
        var description: String { "\(name) running=\(isRunning)" }
    }

    private struct CachedCamera {
        let id: CMIOObjectID
        let hasRunningListener: Bool
    }

    private struct RunningListenerEntry {
        let id: CMIOObjectID
        let block: CMIOObjectPropertyListenerBlock
    }

    private final class DeviceCache: @unchecked Sendable {
        let lock = NSLock()
        var cameras: [CachedCamera]?
        var runningByID: [CMIOObjectID: Bool] = [:]
        var runningListeners: [RunningListenerEntry] = []
        var listenerInstalled = false
        var changeListeners: [UUID: @Sendable () -> Void] = [:]
        let listenerQueue = DispatchQueue(label: "pausa.camera.devices", qos: .utility)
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

    private static func runningPropertyAddress() -> CMIOObjectPropertyAddress {
        CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIODevicePropertyDeviceIsRunningSomewhere),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeWildcard),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementWildcard))
    }

    private static func detachRunningListeners(_ entries: [RunningListenerEntry]) {
        guard !entries.isEmpty else { return }
        var addr = runningPropertyAddress()
        for entry in entries {
            _ = CMIOObjectRemovePropertyListenerBlock(entry.id, &addr, cache.listenerQueue, entry.block)
        }
    }

    private static func ensureDeviceListenerLocked() {
        guard !cache.listenerInstalled else { return }
        cache.listenerInstalled = true
        var addr = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
        _ = CMIOObjectAddPropertyListenerBlock(CMIOObjectID(kCMIOObjectSystemObject), &addr, cache.listenerQueue) { _, _ in
            cache.lock.lock()
            let oldListeners = cache.runningListeners
            cache.runningListeners = []
            cache.runningByID.removeAll()
            cache.cameras = nil
            cache.lock.unlock()
            detachRunningListeners(oldListeners)
            notifyChange()
        }
    }

    private static func cachedCameras() -> ([CachedCamera], [CMIOObjectID: Bool]) {
        cache.lock.lock()
        ensureDeviceListenerLocked()
        if let existing = cache.cameras {
            let running = cache.runningByID
            cache.lock.unlock()
            return (existing, running)
        }
        cache.lock.unlock()

        let ids = loadDeviceIDs()
        var loaded: [CachedCamera] = []
        loaded.reserveCapacity(ids.count)
        var runningMap: [CMIOObjectID: Bool] = [:]
        var listeners: [RunningListenerEntry] = []
        var runAddr = runningPropertyAddress()

        for id in ids {
            let block: CMIOObjectPropertyListenerBlock = { _, _ in
                let active = isRunning(id)
                cache.lock.lock()
                let changed = cache.runningByID[id] != active
                cache.runningByID[id] = active
                cache.lock.unlock()
                if changed { notifyChange() }
            }
            if CMIOObjectAddPropertyListenerBlock(id, &runAddr, cache.listenerQueue, block) == noErr {
                listeners.append(RunningListenerEntry(id: id, block: block))
                runningMap[id] = isRunning(id)
                loaded.append(CachedCamera(id: id, hasRunningListener: true))
            } else {
                loaded.append(CachedCamera(id: id, hasRunningListener: false))
            }
        }

        var staleListeners: [RunningListenerEntry] = []
        cache.lock.lock()
        if let raced = cache.cameras {
            let racedRunning = cache.runningByID
            cache.lock.unlock()
            detachRunningListeners(listeners)
            return (raced, racedRunning)
        }
        staleListeners = cache.runningListeners
        cache.cameras = loaded
        cache.runningByID = runningMap
        cache.runningListeners = listeners
        cache.lock.unlock()
        detachRunningListeners(staleListeners)
        return (loaded, runningMap)
    }

    private static func loadDeviceIDs() -> [CMIOObjectID] {
        var addr = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
        var size: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(CMIOObjectID(kCMIOObjectSystemObject), &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [CMIOObjectID](repeating: 0, count: Int(size) / MemoryLayout<CMIOObjectID>.size)
        var used: UInt32 = 0
        guard CMIOObjectGetPropertyData(CMIOObjectID(kCMIOObjectSystemObject), &addr, 0, nil, size, &used, &ids) == noErr else { return [] }
        return ids
    }

    static func cameras() -> [Camera] {
        let (list, runningMap) = cachedCameras()
        return list.map { c in
            let running = c.hasRunningListener ? (runningMap[c.id] ?? false) : isRunning(c.id)
            return Camera(name: name(c.id) ?? "?", isRunning: running)
        }
    }

    /// Fast path for steady-state polling: event-driven via CoreMediaIO property listeners with zero XPC/allocs.
    static func anyRunning() -> Bool {
        cache.lock.lock()
        ensureDeviceListenerLocked()
        if let list = cache.cameras {
            var needsFallback: [CMIOObjectID] = []
            for c in list {
                if c.hasRunningListener {
                    if cache.runningByID[c.id] == true {
                        cache.lock.unlock()
                        return true
                    }
                } else {
                    needsFallback.append(c.id)
                }
            }
            cache.lock.unlock()
            return needsFallback.contains(where: isRunning)
        }
        cache.lock.unlock()

        let (list, runningMap) = cachedCameras()
        return list.contains { c in
            c.hasRunningListener ? (runningMap[c.id] ?? false) : isRunning(c.id)
        }
    }

    private static func isRunning(_ id: CMIOObjectID) -> Bool {
        var addr = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIODevicePropertyDeviceIsRunningSomewhere),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeWildcard),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementWildcard))
        var v: UInt32 = 0
        var used: UInt32 = 0
        let size = UInt32(MemoryLayout<UInt32>.size)
        return CMIOObjectGetPropertyData(id, &addr, 0, nil, size, &used, &v) == noErr && v != 0
    }

    private static func name(_ id: CMIOObjectID) -> String? {
        var addr = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOObjectPropertyName),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeWildcard),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementWildcard))
        var v: Unmanaged<CFString>?
        var used: UInt32 = 0
        let size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard CMIOObjectGetPropertyData(id, &addr, 0, nil, size, &used, &v) == noErr, let s = v else { return nil }
        return s.takeRetainedValue() as String
    }
}
