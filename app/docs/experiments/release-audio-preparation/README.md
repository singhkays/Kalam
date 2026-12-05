# Release audio preparation comparison

The baseline is upstream `e9d99e3` (PR #52). Run from the app directory on Apple silicon.

```sh
docs/experiments/release-audio-preparation/run-probe.sh
docs/experiments/release-audio-preparation/run-replay.sh /path/to/Xcode/SourcePackages /path/to/model/library
```

The probe builds baseline and current code with Swift 6, `-O`, whole-module optimization, and an arm64 macOS 14.6 target. It runs the implementations in before/after/after/before order. Each arm measures 31 batches and reports the median and nearest-rank p95 of per-call batch means. Ring and SNR timing use 16 sections of the bundled TTS speech fixture, with 128 calls per batch. The capture count uses 16 calls per batch and measures only the scan. The 60-second workload repeats the fixture and the 30-second silence workload is digital zero.

| Workload | Before p50 / p95 (µs) | After p50 / p95 (µs) |
|---|---:|---:|
| Aligned key-up ring, 3,840 frames | 0.660–0.662 / 0.667–0.682 | 0.504–0.505 / 0.507–0.515 |
| Unaligned key-up ring, 4,096 frames | 1.115–1.118 / 1.125–1.126 | 0.531 / 0.532–0.537 |
| SNR estimate, 4,096 frames | 0.716 / 0.716–0.718 | 0.482 / 0.483 |
| Nonzero count, 9.3-second fixture | 72.6–72.7 / 74.2–75.5 | 25.2 / 25.3–25.5 |
| Nonzero count, 60-second repeated fixture | 477.0–477.1 / 478.6–478.7 | 163.5 / 164.1–165.4 |
| Nonzero count, 30-second digital silence | 171.4–171.7 / 172.3–174.7 | 81.5 / 82.4–83.1 |

The probe also compares window energies and all four key-up ring fields bit for bit across 8,750 generated inputs. It covers every leading remainder at four rate/window combinations, including empty and single-partial-window inputs. The 121 focused Xcode tests passed. XCTest exercises the recorder with strict threshold ties, both signs, NaNs, infinities, odd lengths, converter-tail accounting, deferred callbacks, and stale generations.

The Release fixture replay builds both revisions in a temporary project, enables testability for the app, and preserves Release optimization. The model library must contain the stock `parakeet-tdt-0.6b-v2` model. Each build submits the fixture and a three-clip repeat through the recorder in 320- or 1,280-frame chunks, runs the SNR-aware stop path with a zero ceiling, and then runs preparation, real Core ML ASR, and cleanup. Each case uses five warmed repetitions and compares captured PCM, the nonzero count, raw ASR, and cleaned text to its input or direct batch reference in memory. The drain measurement includes the requested 1 ms wakeup. The fixture replay does not drive physical microphones, Bluetooth hardware, a real hold, speculative scheduling, or OS paste.

All 20 replay trials per revision passed PCM, count, and raw and cleaned transcript parity. Observed medians follow.

| Fixture repeats | Frames per callback | Key-up to drain before → after (ms) | Key-up to cleaned text before → after (ms) |
|---:|---:|---:|---:|
| 1 | 320 | 2.230 → 2.158 | 99.7 → 96.8 |
| 1 | 1,280 | 2.247 → 2.165 | 99.2 → 94.0 |
| 3 | 320 | 2.385 → 2.267 | 187.3 → 177.9 |
| 3 | 1,280 | 2.423 → 2.219 | 188.4 → 182.8 |

The replay ran the before build first. The end-to-end differences include scheduler and Core ML variation and cannot isolate the effect of this patch. The microbenchmarks isolate the ring analysis and stop-time scan.

The work branches checked for overlap were `codex/incremental-window-previews` at `ebfe215` and `codex/speculative-asr-resumed-speech` at `5280ef3`. The incremental preview branch computes adaptive preparation in its own actor and removes the first-anchor calculation. This patch confines production changes to post-roll analysis and counting at stop.
