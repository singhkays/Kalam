# Comparing dictation releases offline

Use the same clips, references, device, software and model files on both revisions. Keep the run directory outside the repository. No microphone, Accessibility permission or account is needed for the offline replay. Nothing runs inside the shipping app.

## Record a baseline

On an Apple Silicon Mac with Xcode, Python 3.9+ and an installed Samantha voice, start at the repository root. Set `DD` to the DerivedData directory of a local **Release** build with FluidAudio objects and its matching SourcePackages checkout. Use the [replay prerequisites](README.md#local-inputs-kept-outside-git). Use a clean checkout and build each revision with the same Xcode version. The tool records the Git HEADs of Kalam and the FluidAudio checkout. It cannot verify that cached objects correspond to those revisions.

```bash
bench=app/docs/experiments/ending-replay
runs=$(mktemp -d)
echo "$runs"
python3 -B "$bench/sample.py" "$runs/clips"

python3 -B "$bench/benchmark.py" run --fixtures "$runs/clips" \
  --derived-data "$DD" --model-version v2 --model-dir "$KALAM_MODEL_LIBRARY/parakeet-tdt-0.6b-v2" \
  --output "$runs/base.json"
```

Keep this directory for the next revision. Use the **same** clips. Regenerating them may change the audio. For Ultra, use `--model-version ultra` and its local `parakeet-ultra` directory, with a separate baseline.

```bash
python3 -B "$bench/benchmark.py" run --fixtures "$runs/clips" \
  --derived-data "$NEXT_DD" --model-version v2 --model-dir "$KALAM_MODEL_LIBRARY/parakeet-tdt-0.6b-v2" \
  --output "$runs/next.json"
python3 -B "$bench/benchmark.py" report "$runs/next.json" \
  --baseline "$runs/base.json" --fail-on-regression
```

`run` also accepts the comparison flags. It refuses to overwrite an existing result. Each JSON contains measurements, counts, the hardware model, OS version, revisions and combined SHA-256 fingerprints of the corpus and model. Keep these local. Different fingerprints, model choices, FluidAudio revisions, hardware models, macOS versions, padding or coverage invalidate the comparison. Start a new series when these change. The hardware model alone cannot establish that both runs used the same computer.

## Read the results

- The sample generates eight synthetic English phrases at two volume levels. A warm-up decode is discarded. Each phrase runs at full length and with 40, 80, 160, 320 and 640 ms removed from the end, for 96 measured decodes. The longest deliberate cutoff checks sensitivity to lost endings. The observations share recordings and are correlated.
- Bring your own consented corpus with `original/001.wav`, `normalized/001.wav`, etc. Use paired 16 kHz mono WAV files long enough for the cuts. Supply `references.tsv` without a header, one row per clip in order, with three tab-separated columns for the one-based ID, spoken reference and intended written reference. The sample normalizes peak amplitude to 90% of full scale. For soft endings or resumed speech, include representative recordings in both directories.
- Each level and cut gets its own row. Literal and written-reference WER use the same prediction and separate corpus denominators. Each is the sum of word-level edit distances divided by the sum of reference word counts. Tokenization lowercases, removes apostrophes and splits on non-alphanumeric characters. Punctuation and capitalization need separate review. The written reference is supplied independently of the recognizer. No production text cleanup or ITN runs here.
- First, final and last-three are counts of exact token matches against the spoken reference. Compare the same clip, level and cut across releases. `--fail-on-regression` exits 1 if either WER increases in any group or any previously correct opening or ending is lost, even if another clip improves. It does not gate on timing. Invalid data or an incomplete run exits 2. A successful comparison exits 0.
- Decode time covers only the FluidAudio transcription call after trimming. CPU time and process energy cover the measured decodes, excluding warm-up. Footprint shows first, largest sampled and last process footprint after decode. Unavailable energy or footprint counters show NA. These process measurements exclude work billed elsewhere and cannot establish whole-system power use, leaks or background app cost.
- Quantiles use nearest rank. For eight clips p95 and p99 are both the maximum. Alternate baseline and candidate at least five times under comparable load before assessing performance. Compare the median and range of the runs. Verify quality and actual delivery before interpreting a change. An isolated replay cannot measure key-to-insertion latency or microphone behavior.

## Score observed live sessions separately

Use one CSV per build and setup. Match the **same numbered attempts** on the same device, app, model, microphone route, Voice Isolation setting and prompts. Include every attempt, including failures. The following example is synthetic.

```csv
id,firstSpeechMs,insertMs,insertions,words,corrections,recoveryMs
1,120,195,1,10,1,
2,140,,0,,,
3,118,,2,,,360
```

```bash
python3 -B "$bench/benchmark.py" sessions "$runs/live.csv" --expected 3
python3 -B "$bench/benchmark.py" sessions "$runs/live.csv" --expected 3 \
  --baseline "$runs/prior-live.csv" --fail-on-regression
```

1. Use IDs 1 through the planned count. Record whole milliseconds from key-down to first captured speech and from key-up to verified insertion. Measure recovery from disconnect to the first usable backup speech. Leave unavailable speech and recovery timings blank. Do not substitute a first callback for speech, a paste request for verified insertion or a dispatch time for recovery.
2. Record the actual insertion count. For a single insertion, enter insertion latency, positive intended word count and observed correction count. Count each user edit needed to repair a dictation error once. With zero or multiple insertions leave these three cells empty. The report counts failed and duplicate attempts separately. Corrections per 1,000 words uses only single insertions with observed edits. No transcript, app names or audio belong in this file.
3. No single insertion exits 1. Otherwise the optional gate fails if a previously single insertion becomes missing or duplicated. Inspect measured coverage, latency and corrections separately. Entry is manual and the tool cannot independently verify timing sources or matched prompts.

## Verification

Run `python3 -B -m unittest discover -s app/docs/experiments/ending-replay` at the repository root. CI checks the scorer, comparison and shared Swift sources without a model. Use the local replay for actual inference.
