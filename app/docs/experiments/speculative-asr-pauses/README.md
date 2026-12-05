# Speculative ASR during pauses and resumed speech

Kalam now cancels a pending held decode when the post-snapshot portion of the waveform ring contains a peak above the existing final reuse ceiling. This catches a return to speech followed by quiet within one callback. The current ring already provides the PCM for this check. On the clustered-callback replay, earlier invalidation made room for a replacement decode and cut median key-up-to-text time from 134.2 to 42.5 ms. The six replacements matched the full-capture references exactly.

An already-cancelled request now exits at `ASRService` entry before it can replace the active model or start loading another model. The second check after initialization also protects the current warmup from a request cancelled while initializing.

## Release replay

Run from a checkout containing this change. Pass an already-resolved Xcode `SourcePackages` directory and a local model library containing stock Parakeet v2.

```sh
bash app/docs/experiments/speculative-asr-pauses/run-release.sh /path/to/SourcePackages /path/to/Models 6
```

The replay uses the real recorder capture exchange, session watcher, post-roll stop, preprocessing, Parakeet inference, and text cleanup. It preloads the first 1.4 seconds of the bundled human speech fixture and feeds the remaining selected PCM with timed 20 ms callbacks or the clustered callback specified in the test. It warms the model and rotates the order of the three policies across six repetitions. Each replay also produces a full-capture reference using the drained PCM. It compares strings in memory and exports only counts, timings, frame counts, and equality flags. The isolated Release test host enables testability and disables coverage. The model and audio stay local.

All three arms run the ASR service cancellation checks. **Previous** uses the former held-tail invalidation rule. **Early invalidation** adds the post-snapshot peak check. **Adaptive** also waits for 160 ms of quiet in short, uncommitted dictation after a held-tail invalidation. Its post-roll thresholds are the same as the other arms. The replay ran on an M1 Pro with Xcode 27.2, macOS 27.2.1, and FluidAudio 0.18.5 (`84f3724`). The app sources were based on `a6de2f2`. The worktree is based on the verified upstream successor `e9d99e3`, whose changes were outside the replayed ASR and capture paths. See the [144 replay rows](replay-m1-pro.csv).

| Workload | Previous | Early invalidation | Adaptive |
|---|---:|---:|---:|
| Natural pauses in the unmodified speech excerpt | 168.6 ms | 167.7 ms | 163.9 ms |
| Multiple inserted pauses and resumed speech | 217.3 ms | 219.5 ms | 246.5 ms |
| Immediate release | 212.6 ms | 214.6 ms | 219.2 ms |
| Held through a successful pause | 44.4 ms | 43.9 ms | 43.7 ms |
| Release after a short pause following resumed speech | 68.5 ms | 63.4 ms | 108.8 ms |
| Resumed speech and quiet in one callback | 134.2 ms | 42.5 ms | 80.3 ms |
| Rapid re-recording after the old decode enters prediction | 106.4 ms | 107.4 ms | 106.8 ms |
| Rapid re-recording after the old decode is scheduled | 107.0 ms | 107.4 ms | 107.5 ms |

Times are median wall time from replay key-up to cleaned text. The CSV gives post-drain time and a serial full-capture reference time for every trial. The delay caused by the old request in the rapid re-recording control could not be isolated from scheduling noise. Median text availability was within 1.1 ms across the two rapid cancellation checkpoints in each arm. The prior decode's remaining prediction time fit inside the new recording's post-roll in this workload.

| Speculative decode counts, 48 trials per arm | Previous | Early invalidation | Adaptive |
|---|---:|---:|---:|
| Scheduled | 84 | 90 | 72 |
| Entered at least one Core ML prediction call | 78 | 84 | 66 |
| Reused | 30 | 36 | 36 |
| Discarded | 54 | 54 | 36 |
| Cancelled before any observed prediction | 6 | 6 | 6 |
| Had prediction calls still open after cancellation | 42 | 48 | 30 |
| Total prediction-call time after cancellation | 1,567.0 ms | 1,548.8 ms | 874.1 ms |

Prediction-call time measures monotonic elapsed time inside the recorded Core ML calls after cancellation, including time waiting for Core ML. Cancel-to-return time also includes call teardown and is a separate CSV column. The process CPU column uses the test host's process CPU clock from replay start through text availability. It includes capture, cleanup, and other host threads. The replay did not measure CPU attributed to individual predictions, Neural Engine busy time, or energy.

Early invalidation adds one speculative prediction per clustered trial and saves the final fallback in all six. It leaves the discard count unchanged across this workload mix. On natural pauses the same 12 discards had 144.0 ms of prediction calls still open after cancellation, down from 370.0 ms. That timing is sensitive to callback phase and runtime scheduling. Adaptive waiting cut the pause-heavy workload from 18 to 6 predictions and lowered median host CPU from 221.5 to 147.7 ms versus early invalidation. It also delayed key-up-to-text by 27.0 ms in that workload and by 45.4 ms when the user released after a short second pause. Production keeps the 80 ms held trigger.

## Cancellation and parity

Kalam's task cancellation is cooperative. FluidAudio's batch manager is an actor. Its batch path checks cancellation before the Core ML front end and before the separate encoder. The async Core ML calls suspend the actor, so cancelled predictions can remain in flight while a newer request proceeds. The frame decoder also polls cancellation. Kalam keeps independent decoder state per call and per-generation capture ownership. The replay shows both cancellation before prediction and prediction-call time continuing after cancellation. It provides no guarantee of device-level preemption.

Both candidate arms matched the previous arm exactly on raw and cleaned text across all 48 pairs. Each arm matched the full-capture reference in 24 of 48 trials. The existing mismatches occurred in the natural-pause, held-reuse, and both rapid re-recording workloads, where speculation can reuse shorter prepared audio. The benchmark uses one voice and model on one machine, simulated callback delivery, and a warmed model. It does not exercise a microphone, live Bluetooth, or paste delivery.

The two deterministic regressions failed in the Release host before the changes. The clustered callback left only the original range scheduled and the already-cancelled request cleared the ready v2 model and recorded a setup issue. Both passed after the changes. The 91 focused Release tests covered model selection, speculative policy and session lifecycle, capture generations, chunk promotion, and post-roll Bluetooth safeguards.
