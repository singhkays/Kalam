# Joined formatting during a pause

This standalone experiment runs Kalam's real `TranscriptPostProcessor` on one complete, timed candidate from sealed chunks plus a decoded tail. [The existing whole-transcript pipeline](../chunked-transcript/README.md) supplies the release-only comparison. The experiment compiles outside the app target and has no microphone, input event, clipboard, or paste integration.

## Run

From the repository root, using the macOS slice of the NeMo XCFramework already resolved for Kalam:

```sh
probe=app/docs/experiments/joined-formatting/run.sh
bash "$probe" /path/to/NemoTextProcessing.xcframework/macos-arm64_x86_64 --checks
bash "$probe" /path/to/NemoTextProcessing.xcframework/macos-arm64_x86_64 20
bash "$probe" /path/to/NemoTextProcessing.xcframework/macos-arm64_x86_64 --release-only
```

The last command deliberately disables release-time reuse and exits 1 on the same completed-hit assertion that passes with the candidate. The checks also cover a ready result invalidated by resumed speech, early release, a cancelled release task, rejected tail validation, changes to capture generation or tail revision, a different formatting snapshot, canonical Unicode equivalents with different bytes, altered timings and chunk boundaries, and the storage limits. Pipeline fixtures pin cross-boundary dictionary, currency and correction behavior, a correction with a pause inside its chunk, fallback from the cleanup gate, the cleanup master switch, and ITN span configuration captured before a defaults change. The timing runs compare text bytes, gate output, cleanup statistics and ITN/replacement flags with fresh joined processing. They exclude elapsed-time fields from that comparison.

## Reuse conditions

The probe schedules at most one attempt per recording generation. A caller must supply a complete speculative decode and independently validate reuse of that same tail against the drained capture before consuming the result. The trial drives that decision as an input to the experiment. The existing audio suffix check is a prerequisite in the app and would remain in charge of tail validation. A hit requires the same generation, tail revision, frozen processor snapshot, chunk order, UTF-8 bytes and timing bit patterns. If no valid output has been published by release, the probe closes the candidate and immediately runs normal joined formatting. The worker receives cancellation, but a synchronous cleanup or NeMo call already in progress can run to completion. A cancelled task cannot publish a result. The trial drains it after measuring release and before beginning the next trial.

The candidate caps its input at 13 chunks, 2,048 timing pieces and 16 KiB of chunk and timing-piece UTF-8, and caps retained formatted text at 32 KiB. These are fixture policy limits, separate from audio limits. They cap retained candidate data, plus object and array overhead. Temporary formatter allocations may exceed those limits, including when replacements expand text. An enabled grammar pass is ineligible. AppKit spelling uses current environment state and a per-call wall-clock deadline, so exact recognition input alone cannot establish parity between early and late grammar runs. The grammar length guard also applies after earlier cleanup rules, so a raw character count is insufficient to prove the pass will skip.

## Measurements

The [December 11, 2026 run](2026-12-11-m1-pro.csv) used an Apple M1 Pro, Xcode 27.2, Swift 6.4.2 in Swift 6 mode with `-O` and whole-module optimization, and NeMo 0.3.4 from the cached FluidAudio 0.18.5 package. It alternated arms within each scenario, with three warm-up pairs and 30 measured pairs per row. All 1,080 measured outputs matched the corresponding fresh joined result.

| Chunks | Observed median lead for the candidate | Reuse | Release-only p50 / p95 | Candidate p50 / p95 |
| ---: | ---: | ---: | ---: | ---: |
| 2 | 34.3 ms | 30/30 | 5.942 / 16.160 ms | 0.014 / 0.026 ms |
| 8 | 35.2 ms | 30/30 | 15.676 / 17.073 ms | 0.011 / 0.059 ms |
| 13 | 32.7 ms | 30/30 | 20.360 / 21.037 ms | 0.014 / 0.019 ms |

These rows use the requested 30 ms delay. The observed scheduler delays are in the CSV. With the shorter requested 10 ms delay, median candidate lead was 12.3–12.8 ms. Reuse fell to 14/30 at eight chunks and 0/30 at 13 chunks. At 13 chunks the median release-stage time rose from 20.731 to 22.234 ms, with about 22.6 ms of discarded formatter work per trial. Resumed speech and rejected tails discarded every early result, averaging 3.4–21.5 ms of formatter work per attempt depending on chunk count and scenario. The immediate and default grammar controls ran zero early formatter calls.

The CSV contains only counts, scenario labels and timings. The clock starts immediately before cache lookup or the equivalent baseline call and stops when joined text is available. The artificial lead times start when a complete candidate can be scheduled. The immediate case releases before the worker can run. The resumed and rejected scenarios use a different final tail and exercise final formatting after losing the speculative result. Discarded work is the elapsed time of attempted full formatter calls whose results were not consumed. It includes the off-main hop and the return to the main actor and is a wall-clock proxy for waste. The probe does not establish how often a usable tail is ready before key-up, CPU or energy savings, impact on subsequent ASR, or real key-up-to-paste latency.

Keep the experiment isolated. The completed-hit arm estimates the upper bound available after recognition hands off a stable candidate. The default grammar configuration remains ineligible, and the December 11 replay did not establish a population of stable, fully decoded tails before release. Even the key-up retry hit could still be waiting for recognition. A production decision needs measured recognition-ready lead time and discard rates, including natural resumed speech and consecutive recordings, before extending the capture or ASR lifecycle.
