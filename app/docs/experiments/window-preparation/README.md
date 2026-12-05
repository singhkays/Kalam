# Incremental long-form preview preparation

`run.sh` runs a Release XCTest replay using a locally provisioned stock Parakeet TDT v2 and an already resolved Xcode SourcePackages directory. It creates a scratch Xcode project so testability and the test host name stay out of the shipping configuration.

```sh
export KALAM_MODEL_LIBRARY=/path/to/Models
app/docs/experiments/window-preparation/run.sh /path/to/SourcePackages
app/docs/experiments/window-preparation/run.sh /path/to/SourcePackages a6de2f2
```

The second invocation replays the old locked-anchor path at the baseline revision. The first compares incremental preparation with full adaptive preparation at every preview. Both run three warm trials per workload on the same bundled speech fixture, with 16-second and 13-second scheduling boundaries, a stock on-device model and four FluidAudio workers. The 30-second hum case uses the fixture with synthetic 60 Hz hum and a 500 ms hum-only tail.

The CSV records cumulative mid-hold work and key-up preparation plus recognition. Preparation time excludes FluidAudio calls. The sampled process footprint includes model and allocator state. Retained prepared capacity and bytes held in the FluidAudio context are measured separately. The materialized-sample count measures the prepared suffix and excludes reallocations that copy an unchanged prefix. Exact PCM, raw transcript and speech-gate parity are compared to a fresh adaptive decode of the same final PCM. The replay emits metrics and parity flags without saving PCM or transcripts.

## Release results on Apple M1 Pro

Each timing is the median of three trials. The capture and materialization columns count PCM samples across previews. The two preparation timings compare full adaptive snapshots with incremental snapshots. The key-up column compares incremental previews followed by adaptive final preparation with a fresh adaptive decode.

| Hold | Copied PCM, full → incremental | Materialized PCM, full → incremental | Prep wall, full → incremental | All preview wall, full → incremental | Key-up, incremental / fresh | Final cache hits | Retained prepared capacity |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 30 s | 720,000 → 464,000 | 694,400 → 448,640 | 1.15 → 0.96 ms | 319 → 329 ms | 81 / 172 ms | 2 | 1.91 MiB |
| 45 s | 1,392,000 → 672,000 | 1,336,000 → 641,600 | 2.22 → 1.88 ms | 450 → 444 ms | 140 / 219 ms | 2 | 3.81 MiB |
| 60 s | 2,272,000 → 884,800 | 2,185,280 → 849,280 | 3.38 → 2.57 ms | 655 → 635 ms | 149 / 270 ms | 3 | 3.81 MiB |
| 120 s | 7,872,000 → 1,716,800 | 7,592,960 → 1,651,840 | 11.17 → 7.66 ms | 1,416 → 1,390 ms | 187 / 463 ms | 7 | 7.63 MiB |
| 160 s | 16,800,000 → 2,548,800 | 16,222,720 → 2,459,840 | 25.50 → 16.15 ms | 2,173 → 2,134 ms | 154 / 582 ms | 11 | 15.25 MiB |
| 30 s hum | 720,000 → 465,280 | 246,720 → 170,880 | 0.65 → 0.60 ms | 0.65 → 0.60 ms | 115 / 111 ms | 0 | 0.66 MiB |

At 160 seconds, the incremental path copied 85% fewer PCM samples from capture and materialized 85% fewer. Cumulative preparation wall time fell by 9.4 ms. Total preview wall time varied across workloads because FluidAudio still receives contiguous PCM, matches exact windows and performs merge and gap repair on each call. Both adaptive strategies produced the same final cache-hit counts. At 160 seconds, FluidAudio held 14.03 MiB of exact-match PCM in each strategy in addition to the incremental preparer's 15.25 MiB of reserved capacity.

The incremental path matched final adaptive PCM, raw transcript and speech-gate verdict in all 18 trials. The noisy final input stayed below one batch window and got no cache hits. Key-up measurements begin with captured PCM available and end after model recognition. The replays use preloaded fixtures and completed previews. They exclude live microphone callbacks, post-roll, physical key-up, paste and Core ML contention from a preview cancelled at key-up.

## Locked-anchor baseline

The 30-second hum reproduction had 10.3 dB of speech-to-floor headroom after full adaptive preparation. The locked path supplied 448,640 samples, compared with 170,880 from adaptive preparation, and produced different text. In the Release matrix the locked path also differed on this particular repeated clean fixture. All 18 locked trials matched the reference speech-gate verdict, but none matched both prepared PCM and the raw transcript.

| Hold | Locked prep wall | Locked total preview wall | Locked key-up | Locked final cache hits |
| --- | ---: | ---: | ---: | ---: |
| 30 s | 0.97 ms | 334 ms | 93 ms | 2 |
| 45 s | 1.74 ms | 481 ms | 100 ms | 3 |
| 60 s | 2.81 ms | 630 ms | 115 ms | 4 |
| 120 s | 8.64 ms | 1,199 ms | 157 ms | 8 |
| 160 s | 18.57 ms | 1,871 ms | 121 ms | 12 |
| 30 s hum | 0.83 ms | 167 ms | 173 ms | 1 |

The locked policy forced the prepared prefix to remain stable and gained one extra final cache hit in the 45-, 60-, 120- and 160-second runs while changing the model input. The adaptive incremental path spent 33 ms longer at key-up in the 160-second comparison and matched the fresh decode. In the 30-second hum case, both adaptive preview strategies avoided a FluidAudio call because the prepared audio fit within one model window.
