import AVFoundation
import Combine
import CoreAudio
import os

protocol MicrophoneLevelCapture: Actor {
    func start(selectedUID: String?) async throws
    func readLevel() async throws -> Double
    func stop() async
}

/// Owns a single preview through teardown, including when a stop arrives during startup.
@MainActor
final class MicrophoneSetupCheck: ObservableObject {
    enum Phase: Equatable {
        case idle
        case starting
        case checking
        case stopping
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var level: Double = 0

    private let capture: any MicrophoneLevelCapture
    private let isAuthorized: () -> Bool
    private let duration: Duration
    private var run: Task<Void, Never>?

    init(
        capture: any MicrophoneLevelCapture = MicrophoneCaptureMeter(),
        duration: Duration = .seconds(10),
        isAuthorized: @escaping () -> Bool = { AVCaptureDevice.authorizationStatus(for: .audio) == .authorized }
    ) {
        self.capture = capture
        self.isAuthorized = isAuthorized
        self.duration = duration
    }

    @discardableResult
    func start(selectedUID: String?) -> Task<Void, Never>? {
        guard run == nil, isAuthorized() else { return nil }
        phase = .starting
        let task = Task { await check(selectedUID: selectedUID) }
        run = task
        return task
    }

    func stop() {
        guard let run else {
            phase = .idle
            return
        }
        run.cancel()
        phase = .stopping
        level = 0
    }

    func stopAndWait() async {
        guard let run else { return }
        stop()
        await run.value
    }

    private func check(selectedUID: String?) async {
        var failure: String?
        do {
            try Task.checkCancellation()
            try await capture.start(selectedUID: selectedUID)

            let clock = ContinuousClock()
            let end = clock.now + duration
            while clock.now < end {
                try Task.checkCancellation()
                guard isAuthorized() else { throw MicrophoneCheckError.permissionLost }
                let reading = try await capture.readLevel()
                try Task.checkCancellation()
                guard isAuthorized() else { throw MicrophoneCheckError.permissionLost }
                level = reading
                phase = .checking
                try await clock.sleep(for: .milliseconds(80))
            }
        } catch MicrophoneCheckError.permissionLost {
            failure = "Microphone access is off. Check System Settings and try again."
        } catch {
            failure = "Kalam couldn’t check this input. Check the connection and try again."
        }

        await capture.stop()
        level = 0
        if let failure, !Task.isCancelled {
            phase = .failed(failure)
        } else {
            phase = .idle
        }
        run = nil
    }
}

private enum MicrophoneCheckError: Error {
    case permissionLost
    case inputUnavailable
}

/// AVCaptureAudioChannel provides power readings without delivering PCM to Kalam.
/// This actor owns the session and runs its blocking AVFoundation calls off the UI thread.
private actor MicrophoneCaptureMeter: MicrophoneLevelCapture {
    private var session: AVCaptureSession?
    private var connection: AVCaptureConnection?
    private var errorObserver: (any NSObjectProtocol)?
    private var runtimeFailed: OSAllocatedUnfairLock<Bool>?

    func start(selectedUID: String?) throws {
        try Task.checkCancellation()
        let uid: String
        if let selectedUID {
            uid = selectedUID
        } else {
            let (deviceID, status) = AudioDeviceDebug.defaultInputDeviceID()
            guard status == noErr, let defaultUID = AudioDeviceDebug.deviceUID(for: deviceID) else {
                throw MicrophoneCheckError.inputUnavailable
            }
            uid = defaultUID
        }
        guard let device = AVCaptureDevice(uniqueID: uid), device.hasMediaType(.audio) else {
            throw MicrophoneCheckError.inputUnavailable
        }

        let session = AVCaptureSession()
        let input = try AVCaptureDeviceInput(device: device)
        let output = AVCaptureAudioDataOutput()
        guard session.canAddInput(input) else { throw MicrophoneCheckError.inputUnavailable }
        session.addInput(input)
        guard session.canAddOutput(output) else { throw MicrophoneCheckError.inputUnavailable }
        session.addOutput(output)
        guard let connection = output.connection(with: .audio) else {
            throw MicrophoneCheckError.inputUnavailable
        }

        let runtimeFailed = OSAllocatedUnfairLock(initialState: false)
        self.runtimeFailed = runtimeFailed
        errorObserver = NotificationCenter.default.addObserver(
            forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil
        ) { _ in
            runtimeFailed.withLock { $0 = true }
        }
        self.session = session
        self.connection = connection
        try Task.checkCancellation()
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            throw MicrophoneCheckError.permissionLost
        }
        session.startRunning()
        guard session.isRunning else { throw MicrophoneCheckError.inputUnavailable }
    }

    func readLevel() throws -> Double {
        guard session?.isRunning == true,
              runtimeFailed?.withLock({ $0 }) == false,
              let channels = connection?.audioChannels,
              let power = channels.map(\.averagePowerLevel).filter({ !$0.isNaN }).max() else {
            throw MicrophoneCheckError.inputUnavailable
        }
        return Double(IndicatorWaveformMath.level(windowDb: CGFloat(power), ceilingDb: 0))
    }

    func stop() {
        session?.stopRunning()
        if let errorObserver { NotificationCenter.default.removeObserver(errorObserver) }
        errorObserver = nil
        connection = nil
        session = nil
        runtimeFailed = nil
    }
}
