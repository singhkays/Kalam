import CoreAudio

enum MicrophoneRoute: Equatable {
    case engine
    case inputOnly(AudioDeviceID)

    static func select(device: AudioDeviceID?, transport: String, voiceProcessing: Bool) -> Self {
        // Keep AUVoiceIO for processing and let macOS manage Bluetooth and default inputs.
        guard !voiceProcessing, let device, device != kAudioObjectUnknown,
              transport == "usb" || transport == "builtin" else { return .engine }
        return .inputOnly(device)
    }
}

struct MicrophoneCandidatesCache {
    private(set) var cached: [MicrophoneDeviceDescriptor]?

    mutating func resolve(
        forceRefresh: Bool = false,
        loader: () -> [MicrophoneDeviceDescriptor]
    ) -> (candidates: [MicrophoneDeviceDescriptor], fromCache: Bool) {
        if !forceRefresh, let cached {
            return (cached, true)
        }
        let fresh = loader()
        cached = fresh
        return (fresh, false)
    }

    mutating func store(_ candidates: [MicrophoneDeviceDescriptor]) {
        cached = candidates
    }

    mutating func invalidate() {
        cached = nil
    }
}
