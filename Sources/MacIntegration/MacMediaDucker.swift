import AudioToolbox
import CoreAudio
import Foundation
import OSLog

public protocol MacAudioOutputVolumeBackend: AnyObject {
    func defaultOutputDevice() -> (id: AudioDeviceID, uid: String)?
    func deviceID(forUID uid: String) -> AudioDeviceID?
    func readVolume(of device: AudioDeviceID) -> Float?
    func setVolume(_ volume: Float, on device: AudioDeviceID) -> Bool
    func startObservingDefaultDeviceChange(_ onChange: @escaping @Sendable () -> Void)
    func stopObservingDefaultDeviceChange()
}

/// Lowers system output volume to 20% of its pre-recording level during dictation (`P0-3`),
/// restores on stop or mid-recording output device switch, and recovers from abnormal termination at launch.
@MainActor
public final class MacMediaDucker {
    public static let duckRatio: Float = 0.20
    public static let recoveryDefaultsKey = "heytype.mediaDuckRecovery.v1"

    private struct RecoveryRecord: Codable, Equatable {
        let deviceUID: String
        let originalVolume: Float
    }

    private let backend: any MacAudioOutputVolumeBackend
    private let defaults: UserDefaults
    private let logger = Logger(subsystem: "com.jerryxin.voicedraft", category: "media-ducker")
    private var activeDuck: (deviceID: AudioDeviceID, deviceUID: String, originalVolume: Float)?

    public init(
        backend: any MacAudioOutputVolumeBackend = CoreAudioOutputVolumeBackend(),
        defaults: UserDefaults = .standard
    ) {
        self.backend = backend
        self.defaults = defaults
    }

    public var isDucked: Bool { activeDuck != nil }

    /// Restores output volume if a previous process crashed while ducked. Call once on app launch.
    public func recoverIfNeeded() {
        guard let data = defaults.data(forKey: Self.recoveryDefaultsKey) else { return }
        defaults.removeObject(forKey: Self.recoveryDefaultsKey)
        guard let record = try? JSONDecoder().decode(RecoveryRecord.self, from: data),
              (0.0...1.0).contains(record.originalVolume),
              let deviceID = backend.deviceID(forUID: record.deviceUID) else {
            return
        }
        _ = backend.setVolume(record.originalVolume, on: deviceID)
        logger.notice("recovered ducked volume uid=\(record.deviceUID, privacy: .public)")
    }

    /// Ducks the current output device to 20% of its current volume when `enabled == true`.
    public func duckIfEnabled(_ enabled: Bool) {
        guard enabled, activeDuck == nil else { return }
        guard let device = backend.defaultOutputDevice(),
              let current = backend.readVolume(of: device.id),
              current > 0.01 else {
            return
        }
        let target = max(0.0, min(1.0, current * Self.duckRatio))
        guard target < current else { return }

        // Save crash-recovery marker before mutating hardware volume.
        if let encoded = try? JSONEncoder().encode(RecoveryRecord(deviceUID: device.uid, originalVolume: current)) {
            defaults.set(encoded, forKey: Self.recoveryDefaultsKey)
        }
        guard backend.setVolume(target, on: device.id) else {
            defaults.removeObject(forKey: Self.recoveryDefaultsKey)
            return
        }
        activeDuck = (device.id, device.uid, current)
        backend.startObservingDefaultDeviceChange { [weak self] in
            Task { @MainActor in
                self?.handleDefaultOutputChanged()
            }
        }
        logger.info("ducked output volume original=\(current, privacy: .public) target=\(target, privacy: .public)")
    }

    /// Restores the original volume on the device that was ducked.
    public func restore() {
        guard let active = activeDuck else { return }
        activeDuck = nil
        backend.stopObservingDefaultDeviceChange()
        defaults.removeObject(forKey: Self.recoveryDefaultsKey)
        let targetID = backend.deviceID(forUID: active.deviceUID) ?? active.deviceID
        _ = backend.setVolume(active.originalVolume, on: targetID)
        logger.info("restored output volume original=\(active.originalVolume, privacy: .public)")
    }

    private func handleDefaultOutputChanged() {
        guard let active = activeDuck else { return }
        if let current = backend.defaultOutputDevice(), current.id == active.deviceID {
            return
        }
        // Output switched (e.g. AirPods connected/disconnected): restore the original device immediately.
        restore()
    }
}

public final class CoreAudioOutputVolumeBackend: MacAudioOutputVolumeBackend {
    private var listenerBlock: AudioObjectPropertyListenerBlock?

    public init() {}

    public func defaultOutputDevice() -> (id: AudioDeviceID, uid: String)? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        )
        guard status == noErr, deviceID != kAudioObjectUnknown, let uid = uid(of: deviceID) else {
            return nil
        }
        return (deviceID, uid)
    }

    public func deviceID(forUID targetUID: String) -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr,
              size >= UInt32(MemoryLayout<AudioDeviceID>.size) else {
            return nil
        }
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var devices = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &devices) == noErr else {
            return nil
        }
        return devices.first { uid(of: $0) == targetUID }
    }

    public func readVolume(of device: AudioDeviceID) -> Float? {
        for address in volumeAddresses(of: device, requireSettable: true) {
            var addr = address
            var volume: Float32 = 0
            var size = UInt32(MemoryLayout<Float32>.size)
            if AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &volume) == noErr, volume.isFinite {
                return min(1, max(0, volume))
            }
        }
        return nil
    }

    public func setVolume(_ volume: Float, on device: AudioDeviceID) -> Bool {
        let addresses = volumeAddresses(of: device, requireSettable: true)
        guard !addresses.isEmpty else { return false }
        var clamped = Float32(min(1, max(0, volume)))
        let size = UInt32(MemoryLayout<Float32>.size)
        var anySucceeded = false
        for address in addresses {
            var addr = address
            if AudioObjectSetPropertyData(device, &addr, 0, nil, size, &clamped) == noErr {
                anySucceeded = true
            }
        }
        return anySucceeded
    }

    public func startObservingDefaultDeviceChange(_ onChange: @escaping @Sendable () -> Void) {
        stopObservingDefaultDeviceChange()
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { _, _ in onChange() }
        if AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            DispatchQueue.main,
            block
        ) == noErr {
            listenerBlock = block
        }
    }

    public func stopObservingDefaultDeviceChange() {
        guard let block = listenerBlock else { return }
        listenerBlock = nil
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            DispatchQueue.main,
            block
        )
    }

    private func uid(of device: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &value) { ptr in
            AudioObjectGetPropertyData(device, &address, 0, nil, &size, ptr)
        }
        guard status == noErr, let cf = value?.takeUnretainedValue() else { return nil }
        return cf as String
    }

    private func volumeAddresses(of device: AudioDeviceID, requireSettable: Bool) -> [AudioObjectPropertyAddress] {
        let virtualMain = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        if isSupported(virtualMain, on: device, requireSettable: requireSettable) {
            return [virtualMain]
        }
        let mainScalar = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        if isSupported(mainScalar, on: device, requireSettable: requireSettable) {
            return [mainScalar]
        }
        let stereo = [UInt32(1), UInt32(2)].map {
            AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: $0
            )
        }.filter { isSupported($0, on: device, requireSettable: requireSettable) }
        return stereo
    }

    private func isSupported(_ address: AudioObjectPropertyAddress, on device: AudioDeviceID, requireSettable: Bool) -> Bool {
        var addr = address
        guard AudioObjectHasProperty(device, &addr) else { return false }
        guard requireSettable else { return true }
        var settable = DarwinBoolean(false)
        return AudioObjectIsPropertySettable(device, &addr, &settable) == noErr && settable.boolValue
    }
}
