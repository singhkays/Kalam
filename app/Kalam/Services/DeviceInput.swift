import AudioToolbox
import CoreAudio
import Foundation
@preconcurrency import AVFoundation

protocol LocalMicrophone: AnyObject, Sendable {
    var currentDevice: AudioDeviceID? { get }
    var running: Bool { get }
    func prepare(device: AudioDeviceID) throws
    func matches(_ device: AudioDeviceID) -> Bool
    func start(cancelled: () -> Bool) throws
    func suspend() -> Bool
    func stop()
}

/// An input-only HAL unit prepared while stopped. Configuration and destruction belong
/// to the recorder's serial worker. The callback only owns the scratch buffer.
final class DeviceInput: LocalMicrophone, @unchecked Sendable {
    private let lifecycleLock = NSLock()
    private var disposed = false

    private func valueUnlocked(_ id: AudioUnitPropertyID) -> UInt32? {
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout.size(ofValue: value))
        guard AudioUnitGetProperty(unit, id, kAudioUnitScope_Global, 0, &value, &size) == noErr else { return nil }
        return value
    }

    private func value(_ id: AudioUnitPropertyID) -> UInt32? {
        lifecycleLock.withLock {
            guard !disposed else { return nil }
            return valueUnlocked(id)
        }
    }
    var currentDevice: AudioDeviceID? { value(kAudioOutputUnitProperty_CurrentDevice) }
    var running: Bool { value(kAudioOutputUnitProperty_IsRunning) == 1 }

    private let unit: AudioUnit
    private let exchange: AudioCaptureExchange
    private let timing: SessionTimingMarks
    private var scratch: AVAudioPCMBuffer?

    init(exchange: AudioCaptureExchange, timing: SessionTimingMarks) throws {
        self.exchange = exchange
        self.timing = timing
        var description = AudioComponentDescription(componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput, componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0, componentFlagsMask: 0)
        var instance: AudioUnit?
        guard let component = AudioComponentFindNext(nil, &description),
              AudioComponentInstanceNew(component, &instance) == noErr, let instance
        else { throw AudioRecorderError.invalidInputFormat }
        unit = instance
    }

    private func check(_ status: OSStatus) throws {
        guard status == noErr else {
            throw AudioRecorderError.engineStartFailed(NSError(domain: NSOSStatusErrorDomain, code: Int(status)))
        }
    }

    private func set<T>(_ property: AudioUnitPropertyID, _ scope: AudioUnitScope,
                        _ bus: UInt32, _ value: T) throws {
        try withUnsafeBytes(of: value) { bytes in
            try check(AudioUnitSetProperty(unit, property, scope, bus, bytes.baseAddress!, UInt32(bytes.count)))
        }
    }

    static func clientFormat(rate: Double, channels: UInt32) -> AVAudioFormat? {
        guard rate > 0, channels > 0 else { return nil }
        if channels <= 2 { return AVAudioFormat(standardFormatWithSampleRate: rate, channels: channels) }
        // The count-only initializer accepts mono and stereo. A raw microphone
        // array exposes discrete input channels, not a surround speaker layout.
        guard channels <= UInt16.max,
              let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | channels)
        else { return nil }
        return AVAudioFormat(standardFormatWithSampleRate: rate, channelLayout: layout)
    }

    func matches(_ device: AudioDeviceID) -> Bool {
        lifecycleLock.withLock {
            guard !disposed,
                  valueUnlocked(kAudioOutputUnitProperty_CurrentDevice) == device,
                  valueUnlocked(kAudioOutputUnitProperty_IsRunning) != 1,
                  let scratch, let maximum = valueUnlocked(kAudioUnitProperty_MaximumFramesPerSlice),
                  maximum > 0, maximum <= scratch.frameCapacity else { return false }
            let format = scratch.format
            var live = AudioStreamBasicDescription()
            var size = UInt32(MemoryLayout.size(ofValue: live))
            return AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input,
                                        1, &live, &size) == noErr &&
                live.mSampleRate == format.sampleRate && live.mChannelsPerFrame == format.channelCount
        }
    }

    func prepare(device: AudioDeviceID) throws {
        try lifecycleLock.withLock {
            guard !disposed else { throw AudioRecorderError.invalidInputFormat }
            try set(kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, UInt32(0))
            try set(kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, UInt32(1))
            try set(kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, device)
            var hardware = AudioStreamBasicDescription()
            var size = UInt32(MemoryLayout.size(ofValue: hardware))
            try check(AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1, &hardware, &size))
            guard let format = Self.clientFormat(rate: hardware.mSampleRate, channels: hardware.mChannelsPerFrame)
            else { throw AudioRecorderError.invalidInputFormat }
            try set(kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, format.streamDescription.pointee)
            var capacity: UInt32 = 0
            size = UInt32(MemoryLayout.size(ofValue: capacity))
            try check(AudioUnitGetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice,
                                           kAudioUnitScope_Global, 0, &capacity, &size))
            guard capacity > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity)
            else { throw AudioRecorderError.invalidInputFormat }
            _ = exchange.prebuildConverter(inputFormat: format, replaceIfIdle: true, maximumFrames: capacity)
            scratch = buffer
            let callback = AURenderCallbackStruct(inputProc: { context, flags, time, _, frames, _ in
                let input = Unmanaged<DeviceInput>.fromOpaque(context).takeUnretainedValue()
                return input.render(flags, time, frames)
            }, inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
            try set(kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0, callback)
            try check(AudioUnitInitialize(unit))
        }
    }

    func start(cancelled: () -> Bool) throws {
        try lifecycleLock.withLock {
            guard !disposed else { throw AudioRecorderError.invalidInputFormat }
            guard !cancelled() else { throw CancellationError() }
            try check(AudioOutputUnitStart(unit))
        }
    }

    private func render(_ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
                        _ time: UnsafePointer<AudioTimeStamp>, _ frames: UInt32) -> OSStatus {
        guard let scratch, frames <= scratch.frameCapacity else { return kAudioUnitErr_TooManyFramesToProcess }
        scratch.frameLength = frames
        let list = scratch.mutableAudioBufferList
        defer {
            for plane in UnsafeMutableAudioBufferListPointer(list) {
                if let data = plane.mData {
                    let bytes = Int(plane.mDataByteSize)
                    _ = memset_s(data, bytes, 0, bytes)
                }
            }
        }
        let status = AudioUnitRender(unit, flags, time, 1, frames, list)
        if status == noErr && frames > 0 {
            timing.markFirstBufferIfNeeded()
            _ = exchange.publish(scratch)
        }
        return status
    }

    func suspend() -> Bool {
        lifecycleLock.withLock {
            guard !disposed else { return false }
            return AudioOutputUnitStop(unit) == noErr && valueUnlocked(kAudioOutputUnitProperty_IsRunning) != 1
        }
    }

    func stop() {
        lifecycleLock.withLock {
            guard !disposed else { return }
            disposed = true
            AudioOutputUnitStop(unit)
            scratch = nil
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
        }
    }

    deinit {
        stop()
    }
}
