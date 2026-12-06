# Chunked transcript post-processing

The old finalizer formatted each ASR piece independently and joined the outputs. With identical raw words and the same settings, that differed from processing the whole transcript in 8 of 10 fixtures. The differences covered dictionary phrases, currency, a decimal, a date, a correction cue, repeated digits, punctuation, and a mixed-language dictionary phrase. Ordinary word repetition and a second mixed-language control matched. The app regression asserts the expected text and compares the final gate decision and replacement count to the whole-transcript path.

The finalizer now joins the raw pieces and runs cleanup, optional ITN, and dictionary replacement once. A reusable speculative decode that covers the entire recording can still supply already-processed text. Independently decoded chunks have separate clocks. Cleanup retains aligned word pauses inside each chunk even if another chunk has missing or misaligned tokens. The join carries no silence duration.

## Release text stage timing

Run from `app/` with the cached NeMo 0.3.4 macOS binary shipped with FluidAudio 0.18.5.

```sh
docs/experiments/chunked-transcript/run.sh /path/to/NemoTextProcessing.xcframework/macos-arm64_x86_64
```

The harness builds the actual baseline (`4bc6902`) and current engine and processor with Swift 6, `-O`, and whole-module optimization. It uses default cleanup and a compiled dictionary with a phrase crossing a chunk boundary. It holds synthetic, timed ASR text constant and times the text stage from raw chunks to a formatted transcript. The baseline tests two cases, with all results already formatted or with the last chunk still to format. The joined path runs the full pipeline after the final raw chunk is available in both cases. The executable checks the expected replacement behavior in every timed iteration. It reports timing and counts only.

The December 6, 2026 run used an Apple M1 Pro. Seven trials per arm alternate order, with eight warm-up iterations and 40 measured iterations per scenario in each trial. Results below are the median and range of the seven trial p50s, in milliseconds. [Trial results](2026-12-06-m1-pro.csv)

| Raw input | Existing outputs ready, before → after | Tail still needs formatting, before → after |
|---|---:|---:|
| 2 chunks, 216 characters | <0.001 → 3.60 (3.42–3.92) | 1.59 (1.50–1.82) → 3.53 (3.42–3.79) |
| 8 chunks, 780 characters | 0.002 → 13.43 (13.06–13.89) | 1.23 (1.21–1.52) → 13.40 (13.17–14.39) |
| 16 chunks, 1,532 characters | 0.003 → 23.93 (23.64–25.36) | 1.23 (1.21–1.48) → 23.92 (23.65–24.53) |

A separate process sample found NeMo span matching on the formatting worker's hot path. These timings cover text processing only. Physical key-up to paste remains unmeasured.
