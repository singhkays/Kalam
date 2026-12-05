# AX paste verification profile

From the `app` directory, compare upstream `e9d99e3` with the working copy.

```sh
docs/experiments/paste-verification/run.sh e9d99e3 shared 120
docs/experiments/paste-verification/run.sh e9d99e3 copy 120
docs/experiments/paste-verification/run.sh e9d99e3 appkit 12
```

The probe compiles `PasteService` and its paste dependencies with Swift 6, `-O`,
and whole-module optimization. The arms run serially in baseline, candidate,
candidate, baseline order. The fixtures are 10,000, 100,000, 1,000,000, and
5,000,000 UTF-8 bytes. Each replaces a central three-unit selection with a short
string containing a surrogate pair. Results include the whole `PasteService`
call through immediate verification. Document generation and reset are outside
the timer. Each successful sample must perform one write and two whole-value
reads. The CSVs report microseconds, counts, and fixture labels. The generated
document and replacement stay in memory and never enter the clipboard.

- **Shared** returns prebuilt native Swift strings. This measures the paste
  control path and verifier with negligible read time.
- **Copy** decodes a new native Swift string from bytes on each value read. This
  adds a synthetic document copy to each read.
- **AppKit** calls the accessibility value, selection, and replacement methods of
  an actual in-process `NSTextView` and checks its final value. The local probe
  process lacked macOS Accessibility trust, so cross-process AX, production AX
  transport latency, and third-party editor behavior remain unmeasured.

## Results

Apple M1 Pro, macOS 27.2.1, Xcode 27.2. Each cell shows the median of the two
run medians in milliseconds, rounded. Each fixture has 120 measured samples per
synthetic arm and 12 per AppKit arm after warmup.

| Document | Shared ASCII / Unicode | Copy ASCII / Unicode | AppKit ASCII / Unicode |
| --- | --- | --- | --- |
| 10 KB | 0.0064 → 0.0032 / 0.0064 → 0.0033 | 0.010 → 0.007 / 0.033 → 0.029 | 1.11 → 0.12 / 1.14 → 0.14 |
| 100 KB | 0.051 → 0.020 / 0.051 → 0.020 | 0.087 → 0.056 / 0.298 → 0.270 | 9.21 → 0.63 / 9.82 → 0.84 |
| 1 MB | 0.492 → 0.187 / 0.492 → 0.186 | 0.863 → 0.550 / 2.998 → 2.691 | 114.65 → 5.56 / 97.82 → 7.64 |
| 5 MB | 2.497 → 0.933 / 2.498 → 0.935 | 4.346 → 2.839 / 15.006 → 13.453 | 513.61 → 27.23 / 485.77 → 37.44 |

At 5 MB, the corresponding AppKit p95 was 550.63 → 27.77 ms for ASCII and
495.87 → 37.74 ms for Unicode. These p95s summarize small runs and are sensitive to
machine load. Sampling the upstream probe showed per-code-unit traversal of
NSString-backed AppKit text during expected-string construction, UTF-16 index
conversion, and equality. Comparing native UTF-8 spans alone helped the synthetic
fixtures. Bulk NSString conversion also removed most of that AppKit traversal.
The conversion can allocate transient storage for a bridged value. Peak memory
was outside this experiment's scope.

## Verification evidence

`AXNumberOfCharacters`, `AXStringForRange`, and `AXSelectedTextRange` could all
agree with the expected insertion during a same-length edit elsewhere in the
document. They also come from separate AX reads with no shared document revision.
The verifier keeps whole-value snapshots and compares the complete prefix,
insertion, and suffix. It constructs the full expected Swift string when the byte
comparison cannot confirm the edit, preserving canonical equality. A missing or
unusable selection keeps the existing whole-value-to-transcript check. An unreadable
original skips the selection and post-write probes and leaves a successful write
unconfirmed. A messaging failure also leaves delivery unconfirmed. Either outcome
stops fallback to avoid a second insertion.
