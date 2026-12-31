import Darwin
import Foundation
import os
@preconcurrency import AVFoundation

/// Stable storage avoids overlapping Swift inout accesses across callbacks.
final class CaptureAtomic: @unchecked Sendable {
    private let word = UnsafeMutablePointer<UInt64>.allocate(capacity: 1)
    init() { word.initialize(to: 0) }
    deinit { word.deinitialize(count: 1); word.deallocate() }
    var value: UInt64 {
        get { KalamAtomicLoad(word) }
        set { KalamAtomicStore(word, newValue) }
    }
    func replace(_ old: UInt64, with new: UInt64) -> Bool { KalamAtomicCAS(word, old, new) }
}

/// Thread-safe exchange between the audio render thread (producer) and Kalam's
/// consumer threads (main thread, transcription task).
///
/// render-thread audio lock fix: the render thread must NEVER block. `publish` acquires the lock with a
/// try-lock (`os_unfair_lock_trylock` behind `OSAllocatedUnfairLock.withLockIfAvailable`).
///
/// lossless capture (2026-10-02): the try-lock no longer DISCARDS the buffer on
/// contention. A consumer holding the lock (the overlay's 33 ms waveform poll)
/// used to cost the render thread a whole ~90 ms buffer — observed live as
/// `dropped=5` on every dictation, roughly half a second of speech deleted
/// mid-sentence. The trimmer then bridged each hole (300 ms hangover >> 90 ms
/// gap), so every downstream stage saw "clean continuous speech" and the ASR
/// filled the gaps with wrong syllables. Instead the buffer's samples are
/// copied into a small bounded ring and converted on the next successful
/// acquisition, in order. Blocking stays impossible (the ring never waits on the
/// capture lock) and loss is now bounded to genuine ring overflow, which is
/// counted rather than silent.
///
/// All state is only ever touched inside `lock` (or the small dedicated locks),
/// which is why the `@unchecked Sendable` conformances are sound:
/// `AVAudioConverter` is not `Sendable`, so `State` cannot be plain `Sendable`.
final class AudioCaptureExchange: @unchecked Sendable {

    struct State: @unchecked Sendable {
        var collecting = false
        /// Monotonic capture-session id. `resetForNewSession` bumps it; stop/drain
        /// operations that carry an expected id no-op when it no longer matches,
        /// so a stale teardown can never touch a newer session's buffers.
        var sessionGeneration = 0
        var callbackCount = 0
        var sampleBuffer: [Float] = []
        var remainingCaptureSamples: Int?
        var recentWaveformSamples = [Float](repeating: 0, count: AudioCaptureExchange.waveformCapacity)
        var waveformEnd = 0
        var waveformCount = 0
        var waveformCallbackCount = 0
        var sessionPeakWindowDb: Float = -120
        var converter: AVAudioConverter?
        var converterInputSampleRate: Double = 0
        var converterInputChannelCount: AVAudioChannelCount = 0
        var scratchInputBuffer: AVAudioPCMBuffer?
        var scratchOutputBuffer: AVAudioPCMBuffer?
    }

    /// One deferred capture buffer awaiting conversion. Samples are copied out
    /// on the render thread (the `AVAudioPCMBuffer` is recycled the moment
    /// `publish` returns) but NOT resampled here — resampling needs the
    /// converter, which lives behind the capture lock.
    private final class DeferredChunk: @unchecked Sendable {
        let buffer: AVAudioPCMBuffer

        init(_ buffer: AVAudioPCMBuffer) {
            self.buffer = buffer
        }

        // The queue and its consumer exclusively own this copy.
        deinit {
            AudioCaptureExchange.zeroPCMBuffer(buffer)
        }
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())
    // High half identifies one collection interval (including format resets).
    // Low bit admits input, remaining low bits count callbacks still publishing.
    private static let epochMask: UInt64 = 0xffff_ffff_0000_0000
    private let admission = CaptureAtomic()
    private let pending = CaptureAtomic()
    private let drops = CaptureAtomic()

    private func beginPublication() -> UInt64? {
        let epoch = admission.value & Self.epochMask
        while true {
            let current = admission.value
            guard current & Self.epochMask == epoch, current & 1 != 0 else { return nil }
            if admission.replace(current, with: current + 2) { return epoch }
        }
    }

    private func finishPublication(_ epoch: UInt64) {
        while true {
            let current = admission.value
            guard current & Self.epochMask == epoch, current & 1 != 0 else { return }
            if admission.replace(current, with: current - 2) { return }
        }
    }

    /// A late failure counts as a skipped callback once collection closes.
    private func recordDrop(_ epoch: UInt64) -> Bool {
        while true {
            let current = drops.value
            guard current & Self.epochMask == epoch, admission.value & Self.epochMask == epoch else { return false }
            if drops.replace(current, with: current &+ 1) { return true }
        }
    }

    /// Deferred buffers awaiting conversion. Its own lock: the render thread
    /// must never queue behind the capture lock it just failed to acquire.
    private let deferred = OSAllocatedUnfairLock(initialState: [DeferredChunk]())
    private let spares = OSAllocatedUnfairLock(initialState: [DeferredChunk]())

    // Called by the engine worker before the render callback starts. Size for
    // one waveform window or the HAL's advertised maximum slice, whichever is larger.
    private func prepareStorage(format: AVAudioFormat, frames: AVAudioFrameCount, state: inout State) {
        let capacity = max(AVAudioFrameCount(Self.waveformCapacity), frames)
        deferred.withLock { $0.reserveCapacity(Self.deferredCapacity) }
        spares.withLock { pool in
            if let slot = pool.last, slot.buffer.format != format || slot.buffer.frameCapacity < capacity {
                pool.removeAll(keepingCapacity: true)
            }
            pool.reserveCapacity(Self.deferredCapacity)
            while pool.count < Self.deferredCapacity,
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) {
                pool.append(DeferredChunk(buffer))
            }
        }
        _ = reusableInputBuffer(for: format, frameCapacity: capacity, state: &state)
        let converted = ceil(Double(capacity) * targetFormat.sampleRate / format.sampleRate)
        _ = reusableOutputBuffer(frameCapacity: AVAudioFrameCount(converted) + 256, state: &state)
    }

    /// At 1,024 frames per packet the pool holds 512 ms of 48 kHz audio.
    private static let deferredCapacity = 24
    /// Last waveform successfully read, served to the meter when the capture
    /// lock is busy. A display refresh may be one poll stale; that is invisible,
    /// whereas blocking the audio path is not. The render thread never takes
    /// this lock. Display reads and capture boundaries take it before `lock`
    /// so a pre-boundary snapshot cannot be cached after a stop or reset.
    private let waveformCacheLock = OSAllocatedUnfairLock(initialState: [Float]())

    private static let waveformCapacity = 4096
    let recentWaveformCapacity = AudioCaptureExchange.waveformCapacity
    let targetFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 16_000,
        channels: 1,
        interleaved: false
    )!

    private final class OneShotArrivalWaiter: @unchecked Sendable {
        private struct Box: Sendable {
            var continuation: CheckedContinuation<Void, Never>?
            var timeoutTask: Task<Void, Never>?
            var resolved = false
        }
        private let state = OSAllocatedUnfairLock(initialState: Box())
        let afterCallbackCount: Int

        init(afterCallbackCount: Int) {
            self.afterCallbackCount = afterCallbackCount
        }

        func arm(_ continuation: CheckedContinuation<Void, Never>) {
            let alreadyResolved = state.withLock { box -> Bool in
                if box.resolved { return true }
                box.continuation = continuation
                return false
            }
            if alreadyResolved {
                continuation.resume()
            }
        }

        func attachTimeout(_ task: Task<Void, Never>) {
            let shouldCancel = state.withLock { box -> Bool in
                if box.resolved { return true }
                box.timeoutTask = task
                return false
            }
            if shouldCancel {
                task.cancel()
            }
        }

        func resolve() {
            let extracted = state.withLock { box -> (CheckedContinuation<Void, Never>?, Task<Void, Never>?) in
                guard !box.resolved else { return (nil, nil) }
                box.resolved = true
                let c = box.continuation
                let t = box.timeoutTask
                box.continuation = nil
                box.timeoutTask = nil
                return (c, t)
            }
            extracted.1?.cancel()
            extracted.0?.resume()
        }
    }

    private let arrivalQueue = DispatchQueue(label: "singhkays.Kalam.audio.arrival", qos: .userInitiated)
    private let arrivalSignal: DispatchSourceUserDataAdd
    private let arrivalWaiters = OSAllocatedUnfairLock(initialState: [ObjectIdentifier: OneShotArrivalWaiter]())

    #if DEBUG
    var onDeferredAllocationForTesting: (@Sendable () -> Void)?
    func withDeferredLockForTesting(_ body: @Sendable () -> Void) {
        deferred.withLock { _ in body() }
    }
    var afterDeferredCopyForTesting: (@Sendable () -> Void)?
    #endif

    init() {
        let signal = DispatchSource.makeUserDataAddSource(queue: arrivalQueue)
        self.arrivalSignal = signal
        signal.setEventHandler { [weak self] in
            guard let self else { return }
            self.notifyArrivals(callbackCount: self.lock.withLock { $0.callbackCount })
        }
        signal.resume()
    }

    func notifyArrivals(callbackCount readCount: @autoclosure () -> Int) {
        // Most callbacks have no listeners. Registration rechecks stats after
        // insertion, so a concurrent waiter cannot miss this notification.
        guard !arrivalWaiters.withLock({ $0.isEmpty }) else { return }
        let callbackCount = readCount()
        // Dispatch sources may coalesce notifications or deliver an older
        // notification after a waiter has observed the latest callback.
        let ready = self.arrivalWaiters.withLock { waiters in
            let ready = waiters.values.filter { $0.afterCallbackCount < callbackCount }
            for waiter in ready {
                waiters.removeValue(forKey: ObjectIdentifier(waiter))
            }
            return ready
        }
        for waiter in ready {
            waiter.resolve()
        }
    }

    // MARK: - Render thread (never blocks)

    /// Render-thread entry point. Never blocks: try-locks and, when a consumer
    /// holds the lock, DEFERS the buffer into a bounded ring instead of
    /// discarding it (converted in order on the next successful acquisition).
    /// - Returns: `false` only when the deferral ring overflowed, or when the
    ///   session stopped collecting. Buffers arriving after
    ///   `collecting == false` are skipped but return `true` (not a drop).
    @discardableResult
    func publish(_ buffer: AVAudioPCMBuffer) -> Bool {
        guard let epoch = beginPublication() else { return true }
        defer { finishPublication(epoch) }
        if let live = lock.withLockIfAvailable({ state -> Bool in
            guard state.collecting, admission.value & Self.epochMask == epoch else { return false }
            state.callbackCount += 1
            processDeferred(into: &state, rendering: true)
            processLocked(buffer, into: &state)
            return true
        }) {
            if live { arrivalSignal.add(data: 1) }
            return true
        }
        guard deferAudioBufferList(buffer.audioBufferList, frameCount: buffer.frameLength,
                                   format: buffer.format, epoch: epoch) else {
            return !recordDrop(epoch)
        }
        return true
    }

    private struct UncheckedAudioBufferList: @unchecked Sendable {
        let pointer: UnsafePointer<AudioBufferList>
    }

    /// Render-thread entry point for `AVAudioSinkNode` (raw `AudioBufferList`
    /// from the HAL). Never blocks; zero heap allocation on the steady-state
    /// fast path.
    @discardableResult
    func publish(
        audioBufferList: UnsafePointer<AudioBufferList>,
        frameCount: AVAudioFrameCount,
        format: AVAudioFormat
    ) -> Bool {
        guard frameCount > 0, format.sampleRate > 0, format.channelCount > 0 else { return true }
        guard let epoch = beginPublication() else { return true }
        defer { finishPublication(epoch) }
        let srcList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: audioBufferList))
        let expectedPlanes = format.isInterleaved ? 1 : Int(format.channelCount)
        let expectedPlaneChannels: UInt32 = format.isInterleaved ? format.channelCount : 1
        let bytesPerFrame = format.streamDescription.pointee.mBytesPerFrame
        guard srcList.count == expectedPlanes, bytesPerFrame > 0 else {
            return !recordDrop(epoch)
        }
        var availableFrames = frameCount
        for plane in srcList {
            guard plane.mData != nil else { return true }
            if plane.mNumberChannels != 0 && plane.mNumberChannels != expectedPlaneChannels {
                return !recordDrop(epoch)
            }
            availableFrames = min(availableFrames, plane.mDataByteSize / bytesPerFrame)
        }
        let clampedFrames = availableFrames
        guard clampedFrames > 0 else { return true }

        let wrappedList = UncheckedAudioBufferList(pointer: audioBufferList)
        if let publishedLive = lock.withLockIfAvailable({ state -> Bool in
            guard state.collecting, admission.value & Self.epochMask == epoch else { return false }
            state.callbackCount += 1
            processDeferred(into: &state, rendering: true)
            if Self.isDirectTargetFormat(format) {
                if let existing = state.converter, existing.inputFormat != format {
                    drain(existing, into: &state.sampleBuffer, remaining: &state.remainingCaptureSamples)
                    state.converter = nil
                    state.converterInputSampleRate = 0
                    state.converterInputChannelCount = 0
                }
                let directList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: wrappedList.pointer))
                if let first = directList.first, let ptr = first.mData?.assumingMemoryBound(to: Float.self) {
                    let count = Int(clampedFrames)
                    if count > 0 {
                        append(UnsafeBufferPointer(start: ptr, count: count), into: &state)
                    }
                    return true
                }
            }
            guard let scratchInput = reusableInputBuffer(for: format, frameCapacity: clampedFrames, state: &state) else {
                var mono = extractMonoFloatSamples(from: wrappedList.pointer, frameCount: clampedFrames, format: format)
                appendResampledMonoFallback(consume mono, sampleRate: format.sampleRate, into: &state)
                return true
            }
            scratchInput.frameLength = clampedFrames
            copyAudioBufferList(wrappedList.pointer, into: scratchInput)
            processLocked(scratchInput, into: &state)
            Self.zeroPCMBuffer(scratchInput)
            scratchInput.frameLength = 0
            return true
        }) {
            if publishedLive {
                arrivalSignal.add(data: 1)
            }
            return true
        }

        guard deferAudioBufferList(audioBufferList, frameCount: clampedFrames, format: format, epoch: epoch) else {
            return !recordDrop(epoch)
        }
        return true
    }

    /// Copies the incoming buffer into the deferral ring. Uses its own lock, so
    /// it cannot queue behind the consumer that caused the contention.
    private func deferAudioBufferList(
        _ audioBufferList: UnsafePointer<AudioBufferList>,
        frameCount: AVAudioFrameCount,
        format: AVAudioFormat, epoch: UInt64
    ) -> Bool {
        guard frameCount > 0, format.sampleRate > 0, format.channelCount > 0 else { return false }
        let source = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: audioBufferList))
        let planeCount = format.isInterleaved ? 1 : Int(format.channelCount)
        let bytesPerFrame = format.streamDescription.pointee.mBytesPerFrame
        guard source.count == planeCount, bytesPerFrame > 0 else { return false }
        var availableFrames = frameCount
        for plane in source {
            guard plane.mData != nil else { return false }
            availableFrames = min(availableFrames, plane.mDataByteSize / bytesPerFrame)
        }
        guard availableFrames > 0 else { return false }
        let frames = availableFrames
        let slot = spares.withLockIfAvailable { pool -> DeferredChunk? in
            guard let last = pool.last, last.buffer.format == format, last.buffer.frameCapacity >= frames
            else { return nil }
            return pool.popLast()
        } ?? nil
        let chunk: DeferredChunk
        if let slot {
            chunk = slot
        } else {
            // Unexpected format or slice growth. Preserve the audio even if
            // the graph has not yet been rebuilt for the new format.
            #if DEBUG
            onDeferredAllocationForTesting?()
            #endif
            guard let copy = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return false }
            chunk = DeferredChunk(copy)
        }
        let buffer = chunk.buffer
        buffer.frameLength = frames
        copyAudioBufferList(audioBufferList, into: buffer)
        #if DEBUG
        afterDeferredCopyForTesting?()
        #endif
        return deferred.withLockIfAvailable { queue -> Bool in
            guard admission.value & Self.epochMask == epoch else { return true }
            guard queue.count < Self.deferredCapacity else { return false }
            queue.append(chunk)
            pending.value = UInt64(queue.count)
            return true
        } ?? false
    }

    private func copyAudioBufferList(_ source: UnsafePointer<AudioBufferList>, into buffer: AVAudioPCMBuffer) {
        let srcList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: source))
        let dstList = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        for index in 0..<min(srcList.count, dstList.count) {
            if let srcData = srcList[index].mData, let dstData = dstList[index].mData {
                let byteCount = min(srcList[index].mDataByteSize, dstList[index].mDataByteSize)
                if byteCount > 0 {
                    memcpy(dstData, srcData, Int(byteCount))
                }
                dstList[index].mDataByteSize = byteCount
            }
        }
    }

    private func recycle(_ queue: inout [DeferredChunk]) {
        for chunk in queue { Self.zeroPCMBuffer(chunk.buffer) }
        spares.withLockIfAvailableUnchecked { pool in
            for chunk in queue where pool.count < Self.deferredCapacity {
                if let sample = pool.last?.buffer,
                   sample.format != chunk.buffer.format || sample.frameCapacity != chunk.buffer.frameCapacity {
                    continue
                }
                pool.append(chunk)
            }
        }
        queue.removeAll(keepingCapacity: true)
        pending.value = 0
    }

    private func clearDeferred() {
        deferred.withLock { recycle(&$0) }
    }

    /// The capture lock protects conversion. Stop and reset may wait for
    /// the producer's final enqueue. Neither render path can wait here.
    private func processDeferred(into state: inout State, rendering: Bool = false) {
        guard pending.value != 0 else { return }
        func consumeQueue(_ queue: inout [DeferredChunk]) {
            for chunk in queue { processLocked(chunk.buffer, into: &state) }
            recycle(&queue)
        }
        if rendering {
            deferred.withLockIfAvailableUnchecked(consumeQueue)
        } else {
            deferred.withLockUnchecked(consumeQueue)
        }
    }

    /// Deferred chunks still awaiting conversion at session end. Folded into the
    /// drained audio so a stop that races the last buffers loses nothing.
    func drainDeferredChunks(expectedGeneration: Int?) -> [Float] {
        lock.withLock { state -> [Float] in
            guard expectedGeneration == nil || state.sessionGeneration == expectedGeneration else { return [] }
            let baseCount = state.sampleBuffer.count
            processDeferred(into: &state)
            guard state.sampleBuffer.count > baseCount else { return [] }
            let out = Array(state.sampleBuffer[baseCount...])
            state.sampleBuffer.withUnsafeMutableBufferPointer { buffer in
                let bytes = (buffer.count - baseCount) * MemoryLayout<Float>.stride
                _ = memset_s(buffer.baseAddress! + baseCount, bytes, 0, bytes)
            }
            state.sampleBuffer.removeSubrange(baseCount...)
            return out
        }
    }

    // MARK: - Consumer side (may block)

    func withExclusiveAccess<R: Sendable>(_ body: @Sendable (inout State) throws -> R) rethrows -> R {
        try lock.withLock(body)
    }

    /// Deferred buffers are session-scoped: a new session must never inherit
    /// the previous one's queued audio.
    func resetForNewSession(maxSamples: Int? = nil) {
        withCaptureBoundary { state in
            clearDeferred()
            state.sessionGeneration += 1
            state.collecting = true
            state.callbackCount = 0
            state.sampleBuffer.secureZero()
            state.sampleBuffer.removeAll(keepingCapacity: true)
            state.remainingCaptureSamples = maxSamples
            state.sampleBuffer.reserveCapacity(maxSamples ?? 16_000 * 15)
            Self.zeroPCMBuffer(state.scratchInputBuffer)
            Self.zeroPCMBuffer(state.scratchOutputBuffer)
            state.converter?.reset()
        }
    }

    /// Current captured 16 kHz sample count for `expectedGeneration`, or 0 when
    /// inactive/stale. Used by speculative pre-key-up ASR.
    func capturedSampleCount(expectedGeneration: Int) -> Int {
        lock.withLock { state in
            guard state.collecting, state.sessionGeneration == expectedGeneration else { return 0 }
            return state.sampleBuffer.count
        }
    }

    /// Copies the current 16 kHz capture buffer for speculative ASR without
    /// interrupting live capture. Caller owns and must `secureZero()` the copy.
    func snapshotSamples(expectedGeneration: Int) -> [Float]? {
        lock.withLock { state in
            guard state.collecting,
                  state.sessionGeneration == expectedGeneration,
                  !state.sampleBuffer.isEmpty else { return nil }
            // Array(Array) shares storage until the render callback appends.
            // Copy here so the caller can hold and wipe its own PCM.
            return state.sampleBuffer.withUnsafeBufferPointer { Array($0) }
        }
    }

    /// Copies a slice of the current 16 kHz capture buffer without interrupting
    /// live capture. Caller owns and must `secureZero()` the copy.
    func snapshotSamples(expectedGeneration: Int, range: Range<Int>) -> [Float]? {
        guard range.lowerBound >= 0, !range.isEmpty else { return nil }
        return lock.withLock { state in
            guard state.collecting,
                  state.sessionGeneration == expectedGeneration,
                  range.upperBound <= state.sampleBuffer.count else { return nil }
            // A full ArraySlice can share capture storage and force the next
            // render callback to copy it. Copy the requested samples here.
            return state.sampleBuffer.withUnsafeBufferPointer { buffer in
                Array(UnsafeBufferPointer(rebasing: buffer[range]))
            }
        }
    }

    /// The current capture-session id (captured by callers at session start).
    func currentGeneration() -> Int {
        lock.withLock { $0.sessionGeneration }
    }

    /// Wipes any audio and stale converter accumulated before a post-start
    /// format-mismatch rebuild, keeping the current capture generation active.
    func resetForFormatRebuild(maxSamples: Int? = nil) {
        withCaptureBoundary { state in
            clearDeferred()
            state.collecting = true
            state.callbackCount = 0
            state.sampleBuffer.secureZero()
            state.sampleBuffer.removeAll(keepingCapacity: true)
            state.remainingCaptureSamples = maxSamples
            Self.zeroPCMBuffer(state.scratchInputBuffer)
            Self.zeroPCMBuffer(state.scratchOutputBuffer)
            state.scratchInputBuffer = nil
            state.scratchOutputBuffer = nil
            state.converter = nil
            state.converterInputSampleRate = 0
            state.converterInputChannelCount = 0
        }
    }

    /// Clears a prebuilt converter before any callbacks have arrived for the
    /// active session (or while not collecting), preventing a stale converter
    /// from carrying across a sink rebuild.
    func clearConverterIfIdle() {
        lock.withLock { state in
            guard !state.collecting || state.callbackCount == 0 else { return }
            state.converter = nil
            state.converterInputSampleRate = 0
            state.converterInputChannelCount = 0
        }
    }

    /// K-49 lever (b): build the resample converter eagerly at session start
    /// so the render thread's FIRST buffer does not pay construction on the
    /// critical path. Mirrors the rebuild conditions in `processLocked`; a
    /// mismatched request is ignored once audio has started flowing (render
    /// thread rebuilds lazily), or replaced immediately when `replaceIfIdle`
    /// is true and no callbacks have arrived yet. Returns true when a converter
    /// is in place for precisely this input format.
    @discardableResult
    func prebuildConverter(
        inputSampleRate: Double,
        inputChannelCount: AVAudioChannelCount,
        replaceIfIdle: Bool = false
    ) -> Bool {
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: inputSampleRate,
            channels: inputChannelCount,
            interleaved: false
        ) else {
            return false
        }
        return prebuildConverter(inputFormat: format, replaceIfIdle: replaceIfIdle)
    }

    private func makeConverter(from inputFormat: AVAudioFormat) -> AVAudioConverter? {
        guard let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
            return nil
        }
        // Discrete microphone arrays have no implicit speaker-to-mono mix.
        // Without a channel map the converter can emit entirely silent PCM.
        if inputFormat.channelLayout?.layoutTag == (kAudioChannelLayoutTag_DiscreteInOrder | inputFormat.channelCount) {
            converter.channelMap = [0]
        }
        return converter
    }

    /// Prebuilds a converter directly from a live `AVAudioFormat` (preserving
    /// channel layouts required when `channels > 2`, e.g. 4-channel `AUVoiceIO`).
    @discardableResult
    func prebuildConverter(
        inputFormat: AVAudioFormat,
        replaceIfIdle: Bool = false,
        maximumFrames: AVAudioFrameCount = 0
    ) -> Bool {
        let inputSampleRate = inputFormat.sampleRate
        let inputChannelCount = inputFormat.channelCount
        return lock.withLock { state in
            if let converter = state.converter {
                let matches = converter.inputFormat == inputFormat
                if matches {
                    if !state.collecting || state.callbackCount == 0 {
                        prepareStorage(format: inputFormat, frames: maximumFrames, state: &state)
                    }
                    return true
                }
                guard replaceIfIdle && (!state.collecting || state.callbackCount == 0) else {
                    // A tap callback may already have created the active stream.
                    return false
                }
            }
            guard let converter = makeConverter(from: inputFormat) else {
                return false
            }
            prepareStorage(format: inputFormat, frames: maximumFrames, state: &state)
            state.converter = converter
            state.converterInputSampleRate = inputSampleRate
            state.converterInputChannelCount = inputChannelCount
            return true
        }
    }

    /// The recorded input format of the converter currently in place, or nil
    /// when none exists.
    var converterFormatInfo: (sampleRate: Double, channelCount: AVAudioChannelCount)? {
        lock.withLock { state in
            guard state.converter != nil else { return nil }
            return (state.converterInputSampleRate, state.converterInputChannelCount)
        }
    }

    /// Test seam: the recorded input format of the converter currently in
    /// place, or nil when none exists.
    var converterInfoForTesting: (sampleRate: Double, channelCount: AVAudioChannelCount)? {
        converterFormatInfo
    }

    /// Stops capture and returns the samples only when `expectedGeneration`
    /// still matches. A stale stop (belonging to an older session) no-ops and
    /// returns empty — it must never drain a newer session's audio.
    func stopCapture(expectedGeneration: Int?) -> [Float] {
        stopCapture(expectedGeneration: expectedGeneration, ifCallbacksEqual: nil) ?? []
    }

    /// Check the quiet decision under the same lock that closes collection.
    /// A mismatch leaves the waveform, cache and samples intact for another poll.
    func stopCapture(expectedGeneration: Int?, ifCallbacksEqual count: Int?, trace: CaptureDrainTrace? = nil) -> [Float]? {
        withCaptureBoundary(expectedGeneration: expectedGeneration, expectedCallbacks: count, trace: trace) { state in
            state.collecting = false
            var out: [Float] = []
            swap(&out, &state.sampleBuffer)
            Self.zeroPCMBuffer(state.scratchInputBuffer)
            Self.zeroPCMBuffer(state.scratchOutputBuffer)
            return out
        }
    }

    /// Unconditional stop (test seam / legacy): ignores generations.
    func stopCapture() -> [Float] {
        stopCapture(expectedGeneration: nil)
    }

    /// Display-only read. If capture is busy, copy the last display snapshot
    /// without waiting for capture. If the cache itself is busy, skip the frame.
    func waveform(sampleCount: Int) -> [Float] {
        waveformCacheLock.withLockIfAvailable { cache in
            guard let snapshot = lock.withLockIfAvailable({ state in
                self.copyWaveform(sampleCount: sampleCount, state: state)
            }) else {
                return cache.withUnsafeBufferPointer { Array($0) }
            }
            cache.secureZero()
            // Array assignment would share storage with the returned snapshot.
            // Make the cache its sole owner so the next wipe zeros its bytes.
            cache = snapshot.withUnsafeBufferPointer { Array($0) }
            return snapshot
        } ?? []
    }

    struct WaveformSnapshot: Sendable {
        var samples: [Float]
        let callbackCount: Int
        let capturedSampleCount: Int
        let sessionPeakDb: Float?

        init(
            samples: [Float],
            callbackCount: Int,
            capturedSampleCount: Int,
            sessionPeakDb: Float? = nil
        ) {
            self.samples = samples
            self.callbackCount = callbackCount
            self.capturedSampleCount = capturedSampleCount
            self.sessionPeakDb = sessionPeakDb
        }
    }

    /// An owned copy for analysis. The generation, callback that produced PCM,
    /// and sample count are checked/read together, with no display fallback.
    /// Pass nil for a one-shot read at key-up. The caller wipes `samples`.
    func freshWaveform(
        sampleCount: Int,
        expectedGeneration: Int,
        afterCallbackCount: Int? = nil
    ) -> WaveformSnapshot? {
        lock.withLockIfAvailable { state -> WaveformSnapshot? in
            guard state.collecting, state.sessionGeneration == expectedGeneration,
                  state.waveformCount > 0,
                  state.waveformCallbackCount > (afterCallbackCount ?? 0) else { return nil }
            return WaveformSnapshot(
                samples: self.copyWaveform(sampleCount: sampleCount, state: state),
                callbackCount: state.waveformCallbackCount,
                capturedSampleCount: state.sampleBuffer.count,
                sessionPeakDb: state.sessionPeakWindowDb > -120 ? state.sessionPeakWindowDb : nil
            )
        } ?? nil
    }

    private func copyWaveform(sampleCount: Int, state: borrowing State) -> [Float] {
        let count = min(max(8, sampleCount), state.waveformCount)
        let start = (state.waveformEnd + recentWaveformCapacity - count) % recentWaveformCapacity
        let end = min(start + count, recentWaveformCapacity)
        return state.recentWaveformSamples.withUnsafeBufferPointer { ring in
            var result: [Float] = []
            result.reserveCapacity(count)
            result.append(contentsOf: UnsafeBufferPointer(rebasing: ring[start..<end]))
            result.append(contentsOf: UnsafeBufferPointer(rebasing: ring[..<(count - (end - start))]))
            return result
        }
    }

    @discardableResult
    private func withCaptureBoundary<Result: Sendable>(
        expectedGeneration: Int? = nil, expectedCallbacks: Int? = nil, trace: CaptureDrainTrace? = nil,
        _ update: @Sendable (inout State) -> Result
    ) -> Result? {
        let (result, delta) = waveformCacheLock.withLock { cache in
            let pair = lock.withLock { state -> (Result?, Int) in
                guard expectedGeneration == nil || state.sessionGeneration == expectedGeneration else { return (nil, -1) }
                guard expectedCallbacks == nil || state.callbackCount == expectedCallbacks else {
                    return (nil, state.callbackCount - (expectedCallbacks ?? state.callbackCount))
                }
                // Serialize enqueue with close. A quiet decision must still be
                // current, including copies that have yet to reach the queue.
                let nextEpoch = (admission.value & Self.epochMask) &+ (1 << 32)
                let closed = deferred.withLock { queue in
                    if expectedCallbacks != nil {
                        let idle = (admission.value & Self.epochMask) | 1
                        return queue.isEmpty && admission.replace(idle, with: nextEpoch)
                    }
                    admission.value = nextEpoch
                    return true
                }
                guard closed else {
                    let count = pending.value
                    if count > 0 {
                        state.callbackCount += Int(count)
                        processDeferred(into: &state)
                        arrivalSignal.add(data: 1)
                    }
                    return (nil, max(1, Int(count)))
                }
                // Fence an in-flight drop CAS while preserving the final count
                // for diagnostics. Only a new collecting interval resets it.
                drops.value = nextEpoch | (drops.value & ~Self.epochMask)
                self.clearWaveform(&state)
                let result = update(&state)
                if state.collecting {
                    drops.value = nextEpoch
                    admission.value = nextEpoch | 1
                }
                return (result, expectedCallbacks == nil ? -1 : 0)
            }
            if pair.0 != nil {
                cache.secureZero()
                cache.removeAll()
            }
            return pair
        }
        // Record only after releasing both capture locks.
        if let trace {
            let end = ContinuousClock.now
            let accepted = result != nil
            trace.mark {
                if $0.firstVisit == nil { $0.firstDelta = delta }
                if accepted { $0.closed = end }
                else if delta > 0 && $0.firstReject == nil { $0.firstReject = end }
            }
        }
        return result
    }

    /// Deferred buffers are session-scoped: a new session must not inherit the
    /// previous one's queued audio.
    func stats() -> (callbacks: Int, dropped: Int) {
        lock.withLock { ($0.callbackCount, Int(drops.value & ~Self.epochMask)) }
    }

    /// Suspends until a new audio buffer increments `callbackCount` past
    /// `afterCallbackCount`, the timeout or earlier deadline expires, or the task is
    /// canceled. Each consumer is registered independently so the post-roll
    /// recorder and speculative watcher can await the same buffer.
    func waitForNextBufferOrTimeout(
        afterCallbackCount: Int,
        timeoutNanoseconds: UInt64,
        deadline: ContinuousClock.Instant? = nil,
        onRegistered: (@Sendable () -> Void)? = nil
    ) async {
        guard !Task.isCancelled else { return }
        if stats().callbacks > afterCallbackCount { return }
        let waiter = OneShotArrivalWaiter(afterCallbackCount: afterCallbackCount)
        let id = ObjectIdentifier(waiter)
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                arrivalWaiters.withLock { $0[id] = waiter }
                waiter.arm(continuation)
                // A buffer or cancellation may have arrived before registration.
                if Task.isCancelled || stats().callbacks > afterCallbackCount {
                    removeArrivalWaiter(id)
                    waiter.resolve()
                    return
                }
                // Anchor the wait before scheduling the timer. A late timer
                // must not start another full interval at the end of a drain.
                let nextPoll = ContinuousClock.now + .nanoseconds(timeoutNanoseconds)
                let wake = min(nextPoll, deadline ?? nextPoll)
                let timeoutTask = Task { [weak self] in
                    try? await Task.sleep(until: wake, clock: .continuous)
                    guard !Task.isCancelled else { return }
                    self?.removeArrivalWaiter(id)
                    waiter.resolve()
                }
                waiter.attachTimeout(timeoutTask)
                onRegistered?()
            }
        } onCancel: {
            removeArrivalWaiter(id)
            waiter.resolve()
        }
    }

    private func removeArrivalWaiter(_ id: ObjectIdentifier) {
        _ = arrivalWaiters.withLock { $0.removeValue(forKey: id) }
    }

    var pendingArrivalWaiterCountForTesting: Int {
        arrivalWaiters.withLock { $0.count }
    }

    /// Drain residual converter frames at stream end (~10–30 ms of audio).
    /// Stale drains no-op: a newer session already owns the converter state.
    func drainConverterRemainder(expectedGeneration: Int?) -> [Float] {
        lock.withLock { state in
            guard expectedGeneration == nil || state.sessionGeneration == expectedGeneration else { return [] }
            var leftovers: [Float] = []
            drain(state.converter, into: &leftovers, remaining: &state.remainingCaptureSamples)
            return leftovers
        }
    }

    private func drain(_ converter: AVAudioConverter?, into samples: inout [Float], remaining: inout Int?) {
        guard let converter,
              let out = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: 2048) else { return }
        defer { converter.reset() }
        var error: NSError?
        repeat {
            out.frameLength = 0
            let status = converter.convert(to: out, error: &error) { _, inputStatus in
                inputStatus.pointee = .endOfStream
                return nil
            }
            let frames = Int(out.frameLength)
            if frames > 0, let channel = out.floatChannelData?[0] {
                Self.appendCapture(UnsafeBufferPointer(start: channel, count: frames), to: &samples, remaining: &remaining)
                let byteCount = frames * MemoryLayout<Float>.stride
                _ = memset_s(channel, byteCount, 0, byteCount)
            }
            if status != .haveData || frames == 0 { break }
        } while true
    }

    func discardCapture(expectedGeneration: Int) {
        withCaptureBoundary(expectedGeneration: expectedGeneration) { state in
            clearDeferred()
            state.collecting = false
            drops.value = admission.value & Self.epochMask
            state.sampleBuffer.secureZero()
            state.sampleBuffer.removeAll(keepingCapacity: true)
            Self.zeroPCMBuffer(state.scratchInputBuffer)
            Self.zeroPCMBuffer(state.scratchOutputBuffer)
            state.scratchInputBuffer = nil
            state.scratchOutputBuffer = nil
            state.converter?.reset()
        }
    }

    /// Unconditional drain (test seam / legacy): ignores generations.
    func drainConverterRemainder() -> [Float] {
        drainConverterRemainder(expectedGeneration: nil)
    }

    // MARK: - Conversion under the exchange lock

    private func clearWaveform(_ state: inout State) {
        state.recentWaveformSamples.secureZero()
        state.waveformEnd = 0
        state.waveformCount = 0
        state.waveformCallbackCount = 0
        state.sessionPeakWindowDb = -120
    }

    private func append(_ samples: UnsafeBufferPointer<Float>, into state: inout State) {
        Self.appendCapture(samples, to: &state.sampleBuffer, remaining: &state.remainingCaptureSamples)
        // The final deferred drain still contributes to ASR input after stop.
        // It must not repopulate the waveform ring.
        guard state.collecting, !samples.isEmpty else { return }
        state.waveformCallbackCount = state.callbackCount
        Self.updatePeakWindowDb(samples, peakDb: &state.sessionPeakWindowDb)
        let recent = samples.suffix(recentWaveformCapacity)
        let firstCount = min(recent.count, recentWaveformCapacity - state.waveformEnd)
        state.recentWaveformSamples.replaceSubrange(
            state.waveformEnd..<(state.waveformEnd + firstCount), with: recent.prefix(firstCount))
        state.recentWaveformSamples.replaceSubrange(0..<(recent.count - firstCount), with: recent.dropFirst(firstCount))
        state.waveformEnd = (state.waveformEnd + recent.count) % recentWaveformCapacity
        state.waveformCount = min(state.waveformCount + recent.count, recentWaveformCapacity)
    }

    private static func updatePeakWindowDb(_ samples: UnsafeBufferPointer<Float>, peakDb: inout Float) {
        let count = samples.count
        guard count >= 64 else { return }
        let windowSize = 320 // 20 ms @ 16 kHz
        var offset = 0
        while offset < count {
            let end = min(offset + windowSize, count)
            let span = end - offset
            if span >= 64 {
                var sumSq: Float = 0
                for idx in offset..<end {
                    let s = samples[idx]
                    sumSq += s * s
                }
                let meanSq = sumSq / Float(span)
                if meanSq > 1e-12 {
                    let db = 10 * log10f(meanSq)
                    if db > peakDb { peakDb = db }
                }
            }
            offset = end
        }
    }

    private static func appendCapture(
        _ samples: UnsafeBufferPointer<Float>, to buffer: inout [Float], remaining: inout Int?
    ) {
        let needed = buffer.count + min(remaining ?? samples.count, samples.count)
        ensureSecureCapacity(needed, for: &buffer)
        if let available = remaining {
            let count = min(samples.count, available)
            buffer.append(contentsOf: samples.prefix(count))
            remaining = available - count
        } else {
            buffer.append(contentsOf: samples)
        }
    }

    static func ensureSecureCapacity(_ count: Int, for buffer: inout [Float]) {
        guard count > buffer.capacity else { return }
        var expanded = [Float]()
        expanded.reserveCapacity(max(count, buffer.capacity * 2))
        expanded.append(contentsOf: buffer)
        buffer.secureZero()
        swap(&expanded, &buffer)
    }

    private static func isDirectTargetFormat(_ format: AVAudioFormat) -> Bool {
        format.sampleRate == 16_000
            && format.channelCount == 1
            && !format.isInterleaved
            && format.commonFormat == .pcmFormatFloat32
    }

    private static func zeroPCMBuffer(_ buffer: AVAudioPCMBuffer?) {
        guard let buffer else { return }
        if buffer.format.commonFormat == .pcmFormatFloat32, let channels = buffer.floatChannelData {
            let channelCount = buffer.format.isInterleaved ? 1 : Int(buffer.format.channelCount)
            let sampleCount = Int(buffer.frameCapacity) * (buffer.format.isInterleaved ? Int(buffer.format.channelCount) : 1)
            let byteCount = sampleCount * MemoryLayout<Float>.stride
            for c in 0..<channelCount where byteCount > 0 {
                _ = memset_s(channels[c], byteCount, 0, byteCount)
            }
            return
        }
        let list = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        for i in 0..<list.count {
            let byteCount = Int(buffer.frameCapacity) * Int(buffer.format.streamDescription.pointee.mBytesPerFrame)
            if let data = list[i].mData, byteCount > 0 {
                _ = memset_s(data, byteCount, 0, byteCount)
            }
        }
    }

    private func reusableInputBuffer(
        for format: AVAudioFormat,
        frameCapacity: AVAudioFrameCount,
        state: inout State
    ) -> AVAudioPCMBuffer? {
        if let existing = state.scratchInputBuffer,
           existing.format == format,
           existing.frameCapacity >= frameCapacity {
            return existing
        }
        Self.zeroPCMBuffer(state.scratchInputBuffer)
        let allocated = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: max(frameCapacity, 1024))
        state.scratchInputBuffer = allocated
        return allocated
    }

    private func reusableOutputBuffer(
        frameCapacity: AVAudioFrameCount,
        state: inout State
    ) -> AVAudioPCMBuffer? {
        if let existing = state.scratchOutputBuffer, existing.frameCapacity >= frameCapacity {
            return existing
        }
        Self.zeroPCMBuffer(state.scratchOutputBuffer)
        let allocated = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: max(frameCapacity, 1024))
        state.scratchOutputBuffer = allocated
        return allocated
    }

    private func processLocked(_ buffer: AVAudioPCMBuffer, into state: inout State) {
        let inputFormat = buffer.format
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0, buffer.frameLength > 0 else { return }

        if Self.isDirectTargetFormat(inputFormat), let channel = buffer.floatChannelData?[0] {
            if let existing = state.converter, existing.inputFormat != inputFormat {
                drain(existing, into: &state.sampleBuffer, remaining: &state.remainingCaptureSamples)
                state.converter = nil
                state.converterInputSampleRate = 0
                state.converterInputChannelCount = 0
            }
            append(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)), into: &state)
            return
        }

        if state.converter?.inputFormat != inputFormat {
            drain(state.converter, into: &state.sampleBuffer, remaining: &state.remainingCaptureSamples)
            state.converter = makeConverter(from: inputFormat)
            state.converterInputSampleRate = inputFormat.sampleRate
            state.converterInputChannelCount = inputFormat.channelCount
        }

        let ratio = targetFormat.sampleRate / inputFormat.sampleRate
        let capacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio)) + 256
        guard let converter = state.converter,
              let out = reusableOutputBuffer(frameCapacity: capacity, state: &state) else {
            appendPCMBufferFallback(buffer, into: &state)
            return
        }

        var supplied = false
        var error: NSError?
        repeat {
            out.frameLength = 0
            let status = converter.convert(to: out, error: &error) { _, inputStatus in
                guard !supplied else {
                    inputStatus.pointee = .noDataNow
                    return nil
                }
                supplied = true
                inputStatus.pointee = .haveData
                return buffer
            }
            let frames = Int(out.frameLength)
            if let channel = out.floatChannelData?[0], frames > 0 {
                if status != .error {
                    append(UnsafeBufferPointer(start: channel, count: frames), into: &state)
                }
                let byteCount = frames * MemoryLayout<Float>.stride
                _ = memset_s(channel, byteCount, 0, byteCount)
            }
            if status == .error {
                converter.reset()
                if !supplied { appendPCMBufferFallback(buffer, into: &state) }
                break
            }
            if status != .haveData || frames == 0 { break }
        } while true
    }

    private func appendPCMBufferFallback(_ buffer: AVAudioPCMBuffer, into state: inout State) {
        var mono = extractMonoFloatSamples(from: buffer)
        appendResampledMonoFallback(consume mono, sampleRate: buffer.format.sampleRate, into: &state)
    }

    @discardableResult
    private func appendResampledMonoFallback(
        _ mono: consuming [Float],
        sampleRate: Double,
        into state: inout State
    ) -> (wipedInPlace: Bool, resampledWipedInPlace: Bool) {
        var mutableMono = consume mono
        var resampled: [Float] = []
        if sampleRate == targetFormat.sampleRate {
            swap(&mutableMono, &resampled)
        } else {
            resampled = resampleLinear(mutableMono, from: sampleRate, to: targetFormat.sampleRate)
        }
        let monoBaseBefore = mutableMono.withUnsafeBufferPointer { UInt(bitPattern: $0.baseAddress) }
        mutableMono.secureZero()
        let monoBaseAfter = mutableMono.withUnsafeBufferPointer { UInt(bitPattern: $0.baseAddress) }
        resampled.withUnsafeBufferPointer { append($0, into: &state) }
        let resampledBaseBefore = resampled.withUnsafeBufferPointer { UInt(bitPattern: $0.baseAddress) }
        resampled.secureZero()
        let resampledBaseAfter = resampled.withUnsafeBufferPointer { UInt(bitPattern: $0.baseAddress) }
        return (monoBaseBefore == monoBaseAfter, resampledBaseBefore == resampledBaseAfter)
    }

    #if DEBUG
    private final class ConsumedPCMBox: @unchecked Sendable {
        var samples: [Float]
        init(_ samples: consuming [Float]) { self.samples = consume samples }
        func take() -> [Float] {
            var out: [Float] = []
            swap(&out, &samples)
            return out
        }
    }

    var hasBufferedAudioForTesting: Bool {
        waveformCacheLock.withLock { cache in
            let stateNonZero = lock.withLock { state in
                state.sampleBuffer.contains { $0 != 0 } || state.recentWaveformSamples.contains { $0 != 0 }
            }
            return stateNonZero || cache.contains { $0 != 0 }
        }
    }

    func appendResampledMonoFallbackWipesInPlaceForTesting(
        _ mono: consuming [Float],
        sampleRate: Double
    ) -> (monoWipedInPlace: Bool, resampledWipedInPlace: Bool) {
        let box = ConsumedPCMBox(consume mono)
        return lock.withLock { state in
            appendResampledMonoFallback(box.take(), sampleRate: sampleRate, into: &state)
        }
    }
    #endif

    private func extractMonoFloatSamples(
        from audioBufferList: UnsafePointer<AudioBufferList>,
        frameCount: AVAudioFrameCount,
        format: AVAudioFormat
    ) -> [Float] {
        let frames = Int(frameCount)
        guard frames > 0 else { return [] }
        let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: audioBufferList))
        guard let first = list.first, let data = first.mData else { return [] }
        let stride = format.isInterleaved ? max(1, Int(format.channelCount)) : 1
        switch format.commonFormat {
        case .pcmFormatFloat32:
            let ptr = data.assumingMemoryBound(to: Float.self)
            let available = Int(first.mDataByteSize) / MemoryLayout<Float>.stride / stride
            let count = min(frames, available)
            guard count > 0 else { return [] }
            if stride == 1 {
                return Array(UnsafeBufferPointer(start: ptr, count: count))
            }
            return (0..<count).map { ptr[$0 * stride] }
        case .pcmFormatInt16:
            let ptr = data.assumingMemoryBound(to: Int16.self)
            let available = Int(first.mDataByteSize) / MemoryLayout<Int16>.stride / stride
            let count = min(frames, available)
            guard count > 0 else { return [] }
            return (0..<count).map { Float(ptr[$0 * stride]) / Float(Int16.max) }
        case .pcmFormatInt32:
            let ptr = data.assumingMemoryBound(to: Int32.self)
            let available = Int(first.mDataByteSize) / MemoryLayout<Int32>.stride / stride
            let count = min(frames, available)
            guard count > 0 else { return [] }
            return (0..<count).map { Float(ptr[$0 * stride]) / Float(Int32.max) }
        default:
            return []
        }
    }

    private func extractMonoFloatSamples(from buffer: AVAudioPCMBuffer) -> [Float] {
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return [] }

        switch buffer.format.commonFormat {
        case .pcmFormatFloat32:
            guard let channel = buffer.floatChannelData?[0] else { return [] }
            return Array(UnsafeBufferPointer(start: channel, count: frames))

        case .pcmFormatInt16:
            guard let channel = buffer.int16ChannelData?[0] else { return [] }
            return (0..<frames).map { Float(channel[$0]) / Float(Int16.max) }

        case .pcmFormatInt32:
            guard let channel = buffer.int32ChannelData?[0] else { return [] }
            return (0..<frames).map { Float(channel[$0]) / Float(Int32.max) }

        default:
            return []
        }
    }

    private func resampleLinear(_ input: [Float], from inRate: Double, to outRate: Double) -> [Float] {
        guard !input.isEmpty else { return [] }
        guard inRate > 0, outRate > 0 else { return [] }

        let outputCount = Int(Double(input.count) * outRate / inRate)
        guard outputCount > 0 else { return [] }

        var output = [Float](repeating: 0, count: outputCount)
        let scale = inRate / outRate
        for i in 0..<outputCount {
            let src = Double(i) * scale
            let lo = Int(src)
            let hi = min(lo + 1, input.count - 1)
            let frac = Float(src - Double(lo))
            output[i] = input[lo] * (1 - frac) + input[hi] * frac
        }
        return output
    }

    deinit {
        arrivalSignal.cancel()
        let waiters = arrivalWaiters.withLock { pending in
            let snapshot = pending
            pending.removeAll()
            return snapshot
        }
        for waiter in waiters.values {
            waiter.resolve()
        }
        clearDeferred()
        withCaptureBoundary { state in
            state.sampleBuffer.secureZero()
            Self.zeroPCMBuffer(state.scratchInputBuffer)
            Self.zeroPCMBuffer(state.scratchOutputBuffer)
            state.scratchInputBuffer = nil
            state.scratchOutputBuffer = nil
        }
    }
}
