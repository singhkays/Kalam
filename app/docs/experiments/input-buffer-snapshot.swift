// Read the HAL's advertised buffer settings without opening any streams.
// Run with xcrun swift docs/experiments/input-buffer-snapshot.swift from app/.
import AudioToolbox
import CoreAudio
import Foundation

func address(_ selector: AudioObjectPropertySelector, input: Bool = false) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector,
        mScope: input ? kAudioDevicePropertyScopeInput : kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
}

func read<T: BitwiseCopyable>(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector, into value: inout T) -> Bool {
    var key = address(selector)
    var size = UInt32(MemoryLayout<T>.size)
    return withUnsafeMutableBytes(of: &value) {
        AudioObjectGetPropertyData(id, &key, 0, nil, &size, $0.baseAddress!) == noErr && size == $0.count
    }
}

func inputDevices() throws -> [AudioDeviceID] {
    let system = AudioObjectID(kAudioObjectSystemObject)
    var key = address(kAudioHardwarePropertyDevices)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(system, &key, 0, nil, &size) == noErr, size > 0 else {
        throw CocoaError(.fileReadUnknown)
    }
    let stride = MemoryLayout<AudioDeviceID>.stride
    var devices = [AudioDeviceID](repeating: 0, count: Int(size) / stride)
    guard AudioObjectGetPropertyData(system, &key, 0, nil, &size, &devices) == noErr else {
        throw CocoaError(.fileReadUnknown)
    }
    return devices.prefix(Int(size) / stride).filter { device in
        var streams = address(kAudioDevicePropertyStreams, input: true)
        var bytes: UInt32 = 0
        return AudioObjectGetPropertyDataSize(device, &streams, 0, nil, &bytes) == noErr && bytes > 0
    }
}

// Mirror DeviceInput's stopped input-only unit. All writes are local to
// this disposable instance. Never initialize, start or set HAL device buffers.
func maximumFrames(_ device: AudioDeviceID) -> UInt32? {
    var description = AudioComponentDescription(componentType: kAudioUnitType_Output,
        componentSubType: kAudioUnitSubType_HALOutput, componentManufacturer: kAudioUnitManufacturer_Apple,
        componentFlags: 0, componentFlagsMask: 0)
    var instance: AudioUnit?
    guard let component = AudioComponentFindNext(nil, &description),
          AudioComponentInstanceNew(component, &instance) == noErr, let unit = instance else { return nil }
    defer { AudioComponentInstanceDispose(unit) }
    func set(_ property: AudioUnitPropertyID, _ scope: AudioUnitScope, _ bus: UInt32, _ value: UInt32) -> Bool {
        var word = value
        return AudioUnitSetProperty(unit, property, scope, bus, &word, UInt32(MemoryLayout.size(ofValue: word))) == noErr
    }
    guard set(kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, 0),
          set(kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, 1),
          set(kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, device) else { return nil }
    var frames: UInt32 = 0
    var size = UInt32(MemoryLayout.size(ofValue: frames))
    guard AudioUnitGetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice,
                               kAudioUnitScope_Global, 0, &frames, &size) == noErr else { return nil }
    return frames
}

guard let devices = try? inputDevices() else {
    print("HAL device list unavailable")
    exit(1)
}
for device in devices {
    var transport: UInt32 = 0
    guard read(device, kAudioDevicePropertyTransportType, into: &transport) else { continue }
    let route: String
    switch transport {
    case kAudioDeviceTransportTypeBuiltIn: route = "built-in"
    case kAudioDeviceTransportTypeUSB: route = "USB"
    default: continue
    }
    var frames: UInt32 = 0
    var rate: Float64 = 0
    var range = AudioValueRange()
    guard read(device, kAudioDevicePropertyBufferFrameSize, into: &frames),
          read(device, kAudioDevicePropertyNominalSampleRate, into: &rate),
          rate.isFinite, rate > 0 else {
        print("\(route) current setting unavailable")
        continue
    }
    let limits = read(device, kAudioDevicePropertyBufferFrameSizeRange, into: &range)
        ? "\(range.mMinimum)...\(range.mMaximum)" : "unknown"
    let ms = String(format: "%.2f", 1000 * Double(frames) / rate)
    let maximum = maximumFrames(device).map(String.init) ?? "unknown"
    print("\(route) maxSlice=\(maximum) frames=\(frames) range=\(limits) rateHz=\(rate) nominalMs=\(ms)")
}
