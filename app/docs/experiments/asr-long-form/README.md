# Long-form chunk scheduling replay

The current seal budget counts chunks for the lifetime of a recording. On a dense-pause fixture, the twelfth seal lands at 53.1 seconds across four callback sizes. After the uncommitted audio grows past 15 seconds, the watcher can no longer seal it or start ordinary tail speculation. Window previews can still prime the batch recognizer.

## Reproduce

Run this from the repository root on an Apple Silicon Mac with Xcode.

```sh
bash app/docs/experiments/asr-long-form/run-release.sh /path/to/Xcode/SourcePackages /path/to/Models
```

Supply an existing Xcode package cache containing the project's pinned dependencies and a local library with Parakeet v2 and Ultra. Omit the model library for the scheduling test alone. The runner copies the app and package cache into a new temporary directory, builds a Release XCTest host with an empty SwiftUI scene, and exports the reports from the test result bundle. It does not start the recording, hotkey, or paste services. The reports contain counts, timings and equality flags.

To prove the regression is sensitive to the old behavior, rerun the scheduling test with `KALAM_LONG_FORM_FORCE_BASELINE=1` and no model argument. This applies the same 15-second tail bound to the shipping lifetime cap. Expect eight assertion failures across the 123.7- and 176.8-second clips. The 61.7-second clip is the below-bound control.

## Scheduling

The fixture repeats the first 8.4 seconds of the bundled WAV, trimming unused trailing audio and inserting 450 ms of quiet between repetitions. A sample clock drives 171-, 320-, 640- and 1,280-frame packets through the production ring analysis, pause tracker, seal gates and preview eligibility function. The replay computes the session peak using the capture exchange's per-packet window rules. The 118 ms of quiet at the end represents a fixed drain. The test checks contiguous sample coverage and queue bounds.

Both arms simulate one serial worker with fixed service times of 500 ms, 6 s or 30 s per seal. The shipping-policy arm charges every seal against the 12-chunk budget. The FIFO arm admits up to two outstanding seals, including the running job. Completed results retain their position and release their job slot. If the FIFO is full, the input stays uncommitted so a later eligible pause can seal it. If the uncommitted range passes the seal ceiling first, it stays on the batch path.

At 500 ms of service per seal, every job completed before stop. Ranges below span the four packet sizes.

| Capture | Seals, cap / FIFO | Tail with cap | Tail with FIFO | Preview requests, cap / FIFO |
| --- | ---: | ---: | ---: | ---: |
| 61.7 s | 12 / 13 | 8.70–8.74 s | 4.22–4.26 s | 0 / 0 |
| 123.7 s | 12 / 27 | 70.65–70.69 s | 4.25 s | 5 / 0 |
| 176.8 s | 12 / 39 | 123.75–123.79 s | 4.23–4.25 s | 9 / 0 |

The FIFO used at most 835 KiB of outstanding input PCM across all workloads, measured as frame counts times four bytes. With 30-second jobs the lifetime-cap arm reached 11 outstanding jobs and 2.97 MiB of input PCM. The FIFO admitted only two seals and then took the batch path for the rest. Its tail was about 168 seconds in the longest fixture. At the intermediate service rate, the FIFO still admitted 21 or 30 seals in the longer fixtures, with about 6.8 or 7.7 seconds of simulated backlog at stop. These backlog times are results of the imposed service rate.

## Recognition measurement

The model test uses the 320-frame plans at 500 ms service. It serially decodes planned seal snapshots, then runs the production incremental preview preparer and FluidAudio window cache on the remaining audio before final tail preparation and decoding. The production whole-transcript processor formats the joined raw results once, with their per-segment timing inputs. The test compares raw and formatted output against both the lifetime-cap arm and a full-capture decode of the same fixture and model. Raw word edits count case and punctuation differences in whitespace-separated tokens. The full-capture output is a comparison without a human label.

`release_tail_ms` measures work from making the final tail snapshot to completing its decode. It excludes input drain, backlog wait and formatting. `sealed_decode_ms` and `preview_ms` measure separately where work moves during the hold. `preview_only_misses_lower_bound` subtracts final cache hits from preview misses, floored at zero. Repeated lookups can make this underestimate the unused inference. `zero_hit_preview_ms` charges all elapsed preview work when the final tail had zero cache hits. It includes preparation and merging, and cannot isolate Core ML prediction time. The report includes cache PCM and retained preview PCM measurements. Host RSS is a process-wide high-water mark across both arms and includes model memory, so use the buffer counts for component comparisons.

### Results

One Release run per model and clip on an Apple M1 Pro with Xcode 27.2 and FluidAudio 0.18.5. Both arms used the same local model and fixture in each comparison.

| Model | Capture | Final tail work, cap → FIFO | Raw word edits vs full, cap → FIFO | FIFO raw and formatted match cap |
| --- | ---: | ---: | ---: | --- |
| v2 | 61.7 s | 88 → 95 ms | 9 → 11 | No |
| Ultra | 61.7 s | 150 → 68 ms | 19 → 19 | Yes |
| v2 | 123.7 s | 141 → 72 ms | 11 → 21 | No |
| Ultra | 123.7 s | 200 → 104 ms | 24 → 37 | No |
| v2 | 176.8 s | 147 → 71 ms | 10 → 30 | No |
| Ultra | 176.8 s | 205 → 67 ms | 33 → 54 | No |

The longer shipping-policy tails reused four and eight final windows, respectively, per model. The previews took 0.76–1.69 s per run and had at least five or nine inference misses that the final tail did not claim. On the longest Ultra clip, the largest retained preview buffer had 8.5 MiB of PCM capacity and the window cache held up to 14.6 MiB of PCM. The FIFO arm requested no previews on these fast-worker runs. Summing sealed, preview and final-tail wall time on the longest clip gives 2.70 → 3.37 s for v2 and 2.89 → 3.21 s for Ultra. These sums exclude formatting and worker overlap.

The FIFO changed the shipping-policy transcript on both long clips. Both arms also differed from full-capture recognition in every model/clip comparison. The extra splits leave less recognition context at each boundary. These results show a transcript parity failure, with no human reference to establish word accuracy. Keep the FIFO experimental.

[Scheduling matrix](schedule.csv) · [Recognition measurements](recognition-m1-pro.csv)

This replay models the scheduling decision surface. It assumes a ready model, one watcher analysis per callback, and completed previews at stop. It uses fresh seal snapshots and a final tail decode, so it omits the watcher's pending-tail promotion, cancellations and post-roll reuse. Service stress is simulated and neither live microphone delivery nor editor insertion is exercised.
