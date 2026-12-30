import Foundation

/// A new press may wait for an older drain. Its completion must not clear
/// either slot unless it still owns that slot.
@MainActor
final class AudioCaptureCoordinator<Owner: AnyObject> {
    var audio = AudioRecorder()
    private(set) var pendingStart: Owner?
    private(set) var drainingSession: Owner?
    var deliveryPreparation: Task<Void, Never>?
    var idleAudioRefreshTask: Task<Void, Never>?
    var inputRefreshPending = false
    var microphoneCandidatesCache = MicrophoneCandidatesCache()

    func isIdle(recording: Bool, pending: Bool) -> Bool {
        pendingStart == nil && !recording && !pending && !audio.engineIsBusy && drainingSession == nil
    }

    func inputChanged() {
        microphoneCandidatesCache.invalidate()
        deliveryPreparation?.cancel()
        inputRefreshPending = true
    }

    func beginStart(_ owner: Owner) {
        deliveryPreparation?.cancel()
        pendingStart = owner
    }

    @discardableResult
    func endStart(_ owner: Owner) -> Bool {
        guard pendingStart === owner else { return false }
        pendingStart = nil
        return true
    }

    func beginDrain(_ owner: Owner) { drainingSession = owner }

    @discardableResult
    func endDrain(_ owner: Owner) -> Bool {
        guard drainingSession === owner else { return false }
        drainingSession = nil
        return true
    }
}
