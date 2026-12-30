# Portable Offline Final-Word Ending Replay

For matched release runs, see the [offline dictation benchmark](BENCHMARK.md). It adds a synthetic corpus, separate spoken and written references, process measurements and a way to score observed live sessions without saving their text.

Offline regression suite for evaluating how trailing audio cutoffs affect Parakeet word errors and final-word retention across two paired fixture sets (**original** and **normalized** level) with full-length (`cutMs=0`) controls. Ported from the local `latency-drain-v8/offline/` harness into repo tooling with zero hardcoded build paths or SDK versions.

## Files

- `Replay.swift` — Standalone Swift 6 CLI probe running `SilenceTrimmer.trimAndNormalize` and FluidAudio ASR offline.
- `replay.sh` — Links local FluidAudio objects and extracts buffer clearing and capture statistics from `AudioRecorder.swift` and `AudioCapturePolicy.swift`. Run `bash replay.sh --check-sources` from this directory to typecheck shared Swift sources without models or DerivedData.
- `score.py` — Standard-library Python 3 scorer emitting the summary table, per-clip regressions vs. `cutMs=0`, and optional paired `--baseline` comparisons.
- `test_score.py` — `unittest` suite verifying summary parity, regression flagging, and error handling.

## Local inputs (kept outside git)

No audio fixtures, reference transcripts, or model weights are stored in the repository. Provide:

1. **DerivedData** with built `FluidAudio.o`, `FastClusterWrapper.o`, `MachTaskSelfWrapper.o`, and `LuxTtsG2pResources.o` (`Release` by default, or pass `--configuration Debug`).
2. **Local Parakeet model directory** (`parakeet-ultra` or `parakeet-tdt-0.6b-v2`, defaulting to `${KALAM_MODEL_LIBRARY:-<repo>/Models}/<model>`).
3. **Original fixture directory** containing `001.wav..NNN.wav` (16 kHz mono Float32 PCM) and `selection.tsv` (tab-separated, reference text in column 2).
4. **Normalized fixture directory** containing matching `001.wav..NNN.wav` files.

## Usage

Compile-only check (no models or fixtures required):

```bash
bash docs/experiments/ending-replay/replay.sh \
  --derived-data /path/to/DerivedData \
  --build-only
```

Run a full replay and score it:

```bash
bash docs/experiments/ending-replay/replay.sh \
  --derived-data /path/to/DerivedData \
  --model-dir /path/to/Models/parakeet-ultra \
  --original-dir /path/to/original-fixtures \
  --normalized-dir /path/to/normalized-fixtures \
  --references /path/to/original-fixtures/selection.tsv \
  --output /tmp/ending-results.csv
```

Compare a candidate run against a saved baseline and fail if any ending regresses:

```bash
bash docs/experiments/ending-replay/replay.sh \
  --derived-data /path/to/DerivedData \
  --model-dir /path/to/Models/parakeet-ultra \
  --original-dir /path/to/original-fixtures \
  --normalized-dir /path/to/normalized-fixtures \
  --output /tmp/ending-candidate.csv \
  --baseline /tmp/ending-baseline.csv \
  --fail-on-regression
```

Score an existing CSV standalone:

```bash
python3 docs/experiments/ending-replay/score.py /tmp/ending-candidate.csv \
  --baseline /tmp/ending-baseline.csv \
  --fail-on-regression
```

## Privacy & Offline Guarantees

- Sets `ModelHub.offlineMode = true`, `AppLogger.minimumLevel = .warning`, and `AppLogger.mirrorsToConsole = false` before any FluidAudio call.
- Zeroes every audio buffer (`AVAudioPCMBuffer` channel data via `memset_s`, plus `source`, `raw`, and `input` via `secureZero()` in `defer`).
- Emits only integer counts, clip indices, cut offsets, and timings — never transcript text, reference text, or audio samples.
- Validates all `%03d.wav` fixture files and `AsrModels.modelsExist(...)` before loading models.

## Scope & Caveats

- Multiple cut offsets from the same recordings are correlated observations, not independent speakers.
- Always inspect per-clip newly lost endings (`baseline.last == 1` → `candidate.last == 0`) even when aggregate WER improves.
- This offline suite does not validate Voice Processing, Silero VAD, live microphone capture, or physical paste latency.
