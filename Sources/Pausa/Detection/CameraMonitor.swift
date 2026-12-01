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

    private final class DeviceCache: @unchecked Sendable {
        let lock = NSLock()
        var ids: [CMIOObjectID]?
        var listenerInstalled = false
        let listenerQueue = DispatchQueue(label: "pausa.camera.devices", qos: .utility)
    }

    private static let cache = DeviceCache()

    private static func ensureDeviceListenerLocked() {
        guard !cache.listenerInstalled else { return }
        cache.listenerInstalled = true
        var addr = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
        _ = CMIOObjectAddPropertyListenerBlock(CMIOObjectID(kCMIOObjectSystemObject), &addr, cache.listenerQueue) { _, _ in
            cache.lock.lock()
            cache.ids = nil
            cache.lock.unlock()
        }
    }

    private static func cachedDeviceIDs() -> [CMIOObjectID] {
        cache.lock.lock()
        ensureDeviceListenerLocked()
        if let existing = cache.ids {
            cache.lock.unlock()
            return existing
        }
        cache.lock.unlock()

        let loaded = loadDeviceIDs()
        cache.lock.lock()
        cache.ids = loaded
        cache.lock.unlock()
        return loaded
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
        cachedDeviceIDs().map { Camera(name: name($0) ?? "?", isRunning: isRunning($0)) }
    }

    /// Fast path for 1 Hz polling: avoids re-querying device list and `kCMIOObjectPropertyName` strings.
    static func anyRunning() -> Bool {
        cachedDeviceIDs().contains { isRunning($0) }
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
