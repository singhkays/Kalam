# P1 Conditional Recovery Experiment Harness

Offline, isolated experiment evaluating **conditional Silero VAD** vs **energy-only recovery** strictly on `SpeechQualityGuard`-rejected sustained speech, with fixed production trimming (`SilenceTrimmer.trimAndNormalizeWithEnergies(..., padMs: 300)`) and 100% preservation of existing acceptances.

**Status: REJECTED (closed for mainline).** Do not re-run this sweep on the `five/` fan/DEMAND corpora without real user-captured rejected dictation or a genuinely new bystander-separating idea. See [REPORT.md](REPORT.md) for the full evidence and rejection rationale.

## Files

- `RecoveryRules.swift` — Pure Swift 6 DSP & recovery policies (`S0`, `CS-All`, `CS-Sust`, `CS-SustDef`, `E-Hex`, `E-HPF`, `E-SpeechMod`), `SustainedPreGate`, `vDSP_biquad` Butterworth cascade, and self-test suite.
- `ConditionalRecoveryBench.swift` — Standalone CLI supporting `--mode self-test | inspect-dev | gate | decode` across `main` (440 clips), `stress` (40 clips), and `holdout` (360 clips from DEMAND + LibriSpeech `dev-clean`).
- `run.sh` — Parameterized build-and-run wrapper (zero hardcoded user paths; writes compiled binary, cache, and raw CSVs to `--out-dir`).
- `score.py` — Standard-library scorer enforcing 5-pass determinism, 100% Stock-acceptance preservation, optional parity checks against `five/gate.csv` and `five/sgate.csv`, and 40-reader paired bootstrap 95% CIs on holdout.
- `test_score.py` — `unittest` suite covering invariant enforcement and exact metric calculations.
- `frozen.sha256` — SHA-256 checksums of `RecoveryRules.swift` and `ConditionalRecoveryBench.swift` frozen before holdout execution.

## Reproduction

Requires the read-only local `five/` artifact tree (FluidAudio Release objects, `libtranscribe.a`, `silero.gguf`, staged fixtures, and DEMAND/LibriSpeech holdout files) plus local Parakeet Ultra/v2 models outside git.

```bash
# Verify frozen rule hashes
(cd docs/experiments/conditional-recovery && shasum -a256 -c frozen.sha256)

# Run scorer unit tests
python3 -m unittest discover -s docs/experiments/conditional-recovery -p 'test_*.py' -v

# Build and run self-test only
bash docs/experiments/conditional-recovery/run.sh \
  --five-dir /path/to/latency-drain-v8/five \
  --out-dir /tmp/p1-conditional-recovery \
  --build-only

# Full benchmark run (writes CSVs to --out-dir)
bash docs/experiments/conditional-recovery/run.sh \
  --five-dir /path/to/latency-drain-v8/five \
  --out-dir /tmp/p1-conditional-recovery

# Score each suite
python3 docs/experiments/conditional-recovery/score.py \
  --suite main \
  --gate /tmp/p1-conditional-recovery/main-gate.csv \
  --ultra /tmp/p1-conditional-recovery/main-ultra.csv \
  --v2 /tmp/p1-conditional-recovery/main-v2.csv \
  --ref-gate /path/to/latency-drain-v8/five/gate.csv
```

## Privacy & Offline Guarantees

- Enables `ModelHub.offlineMode = true`, silences `transcribe_log_set` and console mirroring before loading models.
- Verifies Silero GGUF SHA-256 (`0d871a800c420fdd5d1b17a3aea4296d1c39608f0ff4a9295eb76457eb1c88e6`).
- Zeroes all PCM buffers (`secureZero()` / `memset_s`) and emits only integer counts, verdicts, and monotonic/CPU nanosecond timings — never audio or transcript text.
- No fixtures, models, binaries, or raw CSVs are committed to git.
