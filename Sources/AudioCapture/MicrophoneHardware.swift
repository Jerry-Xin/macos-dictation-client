import AudioToolbox
import CoreAudio
import DictationContracts
import Foundation

enum MicrophoneHardware {
    static func availableDevices() -> [MicrophoneDevice] {
        deviceIDs().compactMap { device in
            guard hasInputChannels(device),
                  let id = stringProperty(kAudioDevicePropertyDeviceUID, on: device),
                  let name = stringProperty(kAudioObjectPropertyName, on: device) else { return nil }
            return MicrophoneDevice(id: id, name: name)
        }
        .sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }

    static func selectInput(withUID uid: String, audioUnit: AudioUnit?) -> Bool {
        guard let audioUnit, let device = deviceID(forUID: uid), hasInputChannels(device) else { return false }
        if currentInput(of: audioUnit) == device { return true }

        var selected = device
        let status = AudioUnitSetProperty(
            audioUnit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
            &selected, UInt32(MemoryLayout<AudioDeviceID>.size)
        )
        return status == noErr && currentInput(of: audioUnit) == device
    }

    static func inputUID(of audioUnit: AudioUnit?) -> String? {
        guard let audioUnit, let device = currentInput(of: audioUnit) else { return nil }
        return stringProperty(kAudioDevicePropertyDeviceUID, on: device)
    }

    private static func currentInput(of audioUnit: AudioUnit) -> AudioDeviceID? {
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioUnitGetProperty(
            audioUnit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &device, &size
        )
        return status == noErr && device != kAudioObjectUnknown ? device : nil
    }

    private static func deviceIDs() -> [AudioDeviceID] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var property = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &property, 0, nil, &size) == noErr else { return [] }
        let capacity = Int(size) / MemoryLayout<AudioDeviceID>.stride
        guard capacity > 0 else { return [] }

        var devices = [AudioDeviceID](repeating: kAudioObjectUnknown, count: capacity)
        let status = devices.withUnsafeMutableBufferPointer { buffer in
            AudioObjectGetPropertyData(system, &property, 0, nil, &size, buffer.baseAddress!)
        }
        guard status == noErr else { return [] }
        return Array(devices.prefix(Int(size) / MemoryLayout<AudioDeviceID>.stride))
    }

    private static func deviceID(forUID uid: String) -> AudioDeviceID? {
        var property = address(kAudioHardwarePropertyTranslateUIDToDevice)
        var qualifier = uid as CFString
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = withUnsafePointer(to: &qualifier) {
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject), &property, UInt32(MemoryLayout<CFString>.size),
                $0, &size, &device
            )
        }
        return status == noErr && device != kAudioObjectUnknown ? device : nil
    }

    private static func hasInputChannels(_ device: AudioDeviceID) -> Bool {
        var property = address(kAudioDevicePropertyStreamConfiguration, scope: kAudioDevicePropertyScopeInput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &property, 0, nil, &size) == noErr,
              Int(size) >= MemoryLayout<AudioBufferList>.size else { return false }
        let storage = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { storage.deallocate() }
        let list = storage.bindMemory(to: AudioBufferList.self, capacity: 1)
        guard AudioObjectGetPropertyData(device, &property, 0, nil, &size, list) == noErr else { return false }
        let buffers = UnsafeMutableAudioBufferListPointer(list)
        return buffers.contains { $0.mNumberChannels > 0 }
    }

    private static func stringProperty(_ selector: AudioObjectPropertySelector, on device: AudioDeviceID) -> String? {
        var property = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(device, &property, 0, nil, &size, &value) == noErr,
              let value else { return nil }
        let string = value.takeRetainedValue() as String
        return string.isEmpty ? nil : string
    }

    private static func address(
        _ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain
        )
    }
}
