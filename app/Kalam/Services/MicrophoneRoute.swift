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
