# P1 · Conditional Recovery on `SpeechQualityGuard`-Rejected Sustained Speech

**December 29, 2026 · Decision: REJECTED (closed for mainline) — no production change.** Conditional Silero (`CS-Sust` / `CS-SustDef`) beat every energy-only candidate across all three suites while preserving **100%** of `SpeechQualityGuard` acceptances and **zero** fast-path overhead. However, on the frozen independent 6-room DEMAND holdout (`160` low-SNR mixtures at `−6` and `−9 dB`), `SpeechQualityGuard` already admitted `153/160` (`95.6%`) mixtures, leaving only `7` deeply buried rejections (`14` Ultra / `11` v2 recoverable words, `0` final-word matches). Adding a runtime Silero dependency (`libtranscribe.a` + `silero.gguf`) is not justified by that real-room yield, and every energy-only fallback failed either background rejection or broadband recovery (`E-SpeechMod` still admitted `4/4` rejected `cafeLong` clips for `+13` Ultra / `+3` v2 unwanted words and recovered `0/6` `NRIVER` clips). **Do not repeat this study on the `five/` fan/DEMAND corpora** unless bringing real user-captured rejected sustained-speech recordings or a genuinely new idea for separating intended near-field speech from bystander chatter and river noise. Keep P2 blocked / closed (both P0 trimming and P1 recovery failed real-room promotion criteria).

[README & reproduction](README.md) · [Frozen hashes](frozen.sha256) · [Rules](RecoveryRules.swift) · [Harness](ConditionalRecoveryBench.swift) · [Scorer](score.py)

## Experimental setup

- **Fixed production trimming & admission:** `SilenceTrimmer.trimAndNormalizeWithEnergies(..., padMs: 300)` and production `SpeechQualityGuard.diagnose(energiesDb:)`.
- **Hard invariant:** `stockAccept => policyAccept` and `recovery invoked == 0` on every Stock-accepted clip (asserted in Swift and Python across all 5 rotating passes). Verified `lost_acceptances == 0` across all `840` clips × `2` models.
- **Sustained pre-gate (`CS-Sust`, `CS-SustDef`, `E-Hex`, `E-HPF`, `E-SpeechMod`):** `samples.count >= 24_000` (`1.5 s`) and peak amplitude `>= 0.003` (`≈ -50.5 dBFS`), all samples finite.
- **Offline & privacy posture:** `ModelHub.offlineMode = true`, Silero GGUF SHA-256 verified (`0d871a800c420fdd5d1b17a3aea4296d1c39608f0ff4a9295eb76457eb1c88e6`), all PCM buffers zeroed via `secureZero()` / `memset_s`, zero transcript or audio output logged or saved.
- **Freeze protocol:** `E-SpeechMod`'s `minSylRatio` was adjusted once on the `five/` dev set (`0.15 → 0.10`, leaving `E-HPF` completely unmodified); `frozen.sha256` was written **before** running the 6-room DEMAND holdout. Zero tuning on holdout.
- **Parity verified:** `S0 == A`, `CS-All == A || B`, and `E-Hex == E` (when pre-gate eligible) against `five/gate.csv` (440 clips) and `five/sgate.csv` (40 clips). Fresh Parakeet Ultra and v2 decodes achieved **0 diffs** across all `440 + 40 = 480` clips per model vs `five/{ultra,v2,sultra,sv2}.csv` (comparing `ref`, `edits`, `outWords`, and non-empty-ref `finalMatch`).

### Policies compared

| ID | Description |
|---|---|
| `S0` | Stock `SpeechQualityGuard` only |
| `CS-All` | Conditional Silero (`0.4 / 160 ms`) on all Stock rejections |
| `CS-Sust` | Conditional Silero (`0.4 / 160 ms`) on sustained Stock rejections only |
| `CS-SustDef` | Conditional Silero stock default (`0.5 / 250 ms`) on sustained Stock rejections only |
| `E-Hex` | Exact port of Hex `adaptive(_:)` (`>= 1000 ms`) on sustained Stock rejections |
| `E-HPF` | 4th-order Butterworth `220 Hz` HPF side-chain + unmodified `SpeechQualityGuard` (untreated PCM sent to ASR) |
| `E-SpeechMod` | `250–3400 Hz` bandpass side-chain + `>= 18` frames inside `>= 6`-frame runs `>= floor5 + 4 dB` + `3–8 Hz` DFT envelope `modDb >= 1.2` and `sylRatio >= 0.10` |

DSP self-test passed: `hpf=[−37.88, −13.52, −0.00, 0.00] dB` (`74 / 150 / 1000 / 6000 Hz`), `bp=[−42.32, −0.02, −19.49] dB` (`74 / 1000 / 6000 Hz`), `5 Hz` sine `mod=(2.83 dB, 1.000)`, `0.25 Hz` square wave `mod=(0.37 dB, 0.022)`.

## Fast-path latency (Stock-accepted clips — zero overhead)

| Suite (accepted / total) | `S0` p50 / mean ms | All 6 conditional policies p50 / mean ms | Invoked |
|---|---:|---:|---:|
| `main` (319 / 440) | `0.0128 / 0.0586` | `0.0126–0.0128 / 0.0581–0.0604` | `0 / 319` |
| `holdout` (334 / 360) | `0.1311 / 0.1385` | `0.1306–0.1327 / 0.1385–0.1388` | `0 / 334` |

*(In `stress`, `0 / 40` clips were Stock-accepted.)*

## 1. Main suite (`440` clips · `121` Stock-rejected · `37` sustained Stock-rejected)

| Policy | Invoked | Gate p95 / CPU mean ms | `fan-all` /60 (WER U / v2) | `fan` recov words (U / v2) | `fan` final (U / v2) | `reply-168` exact (U / v2) | `bg-96` admit | `bg-96` unw clips (U / v2) | `bg-96` unw words (U / v2) | Add BG CPU ms (U / v2) | `steady` /20 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `S0` | `0/440` | `0.226 / 0.061` | `47` (`45.17% / 46.22%`) | `+0 / +0` | `34 / 34` | `136 / 76` | `36` | `7 / 14` | `29 / 29` | `0.0 / 0.0` | `0` |
| `CS-All` | `121/440` | `7.606 / 3.317` | `60` (`28.14% / 29.72%`) | `+259 / +251` | `46 / 44` | `141 / 80` | `46` | `12 / 23` | `46 / 50` | `330.0 / 353.0` | `0` |
| `CS-Sust` | `37/440` | `7.360 / 2.042` | `60` (`28.14% / 29.72%`) | `+259 / +251` | `46 / 44` | `136 / 76` | `37` | `7 / 15` | `29 / 30` | `28.6 / 32.3` | `0` |
| `CS-SustDef` | `37/440` | `8.067 / 2.133` | `60` (`28.14% / 29.72%`) | `+259 / +251` | `46 / 44` | `136 / 76` | `37` | `7 / 15` | `29 / 30` | `28.6 / 32.3` | `0` |
| `E-Hex` | `37/440` | `0.841 / 0.117` | `47` (`45.17% / 46.22%`) | `+0 / +0` | `34 / 34` | `136 / 76` | `36` | `7 / 14` | `29 / 29` | `0.0 / 0.0` | `0` |
| `E-HPF` | `37/440` | `0.835 / 0.118` | `60` (`28.14% / 29.72%`) | `+259 / +251` | `46 / 44` | `136 / 76` | `40` | `9 / 17` | `42 / 32` | `486.0 / 136.6` | `0` |
| `E-SpeechMod` | `37/440` | `1.300 / 0.159` | `60` (`28.14% / 29.72%`) | `+259 / +251` | `46 / 44` | `136 / 76` | `40` | `9 / 17` | `42 / 32` | `486.0 / 136.6` | `0` |

- **Pre-gating `CS-All → CS-Sust`:** cuts Silero invocations `121 → 37` (`−69%`), cuts mean gate CPU `3.317 → 2.042 ms`, eliminates `9/10` added background admits (`+10 → +1`, cutting unwanted Ultra `+5 clips / +17 words → 0 / 0` and v2 `+9 / +21 → +1 / +1`, and cutting wasted BG CPU by `91%`), and eliminates the `speech-320` net edit loss (`−4 U / −9 v2 → 0 / 0`), while preserving `100%` of fan recoveries (`12/12` at `−3 dB`, `1/1` at `0 dB`). The sole trade-off is skipping `+4` Ultra / `+2` v2 short café replies that Stock had rejected.
- **`CS-Sust` vs `CS-SustDef`:** produced identical verdicts on **all 840 clips** across `main`, `stress`, and `holdout`.
- **Energy-only on `main`:** `E-Hex` recovered `0/13` fan mixtures. Both `E-HPF` and `E-SpeechMod` matched Silero's `13/13` fan recoveries (`+259w U / +251w v2`) at `~13–17×` lower gate CPU (`0.118–0.159` vs `2.042 ms`), but admitted all `4/4` rejected `cafeLong` clips (`+2` Ultra clips / `+13` words, `486.0 ms` CPU; `+3` v2 clips / `+3` words, `136.6 ms` CPU) vs only `1/4` (`id=158`, `0 U / 1 v2` word) for `CS-Sust`.
- **Modeled E2E (`all 440`):** Ultra mean wall/CPU: `S0` `107.2 / 71.3 ms`, `CS-Sust` `118.2 / 83.1 ms`, `E-HPF` `119.0 / 82.2 ms`, `CS-All` `121.6 / 86.1 ms`. v2 mean wall/CPU: `S0` `148.2 / 43.4 ms`, `CS-Sust` `156.5 / 50.5 ms`, `E-HPF` `157.3 / 48.8 ms`, `CS-All` `168.1 / 53.8 ms`.

*(Note: `cycling-20` was already `20/20` accepted by `S0` with `0` words; `clean` was `20/20` accepted by `S0`.)*

## 2. Boundary stress suite (`40` clips · `0` Stock-accepted)

| Policy | Gate p95 / CPU mean ms | `capped-20` admit | `capped` recov words (U / v2) | `capped` final (U / v2) | `pulse-20` admit | Extra BG CPU ms (U / v2) |
|---|---:|---:|---:|---:|---:|---:|
| `S0` | `0.322 / 0.204` | `0/20` | `+0 / +0` | `0 / 0` | `0/20` | `0.0 / 0.0` |
| `CS-All` | `12.487 / 25.389` | `20/20` | `+451 / +447` | `17 / 18` | `0/20` | `0.0 / 0.0` |
| `CS-Sust` | `12.986 / 27.062` | `20/20` | `+451 / +447` | `17 / 18` | `0/20` | `0.0 / 0.0` |
| `CS-SustDef` | `12.826 / 25.684` | `20/20` | `+451 / +447` | `17 / 18` | `0/20` | `0.0 / 0.0` |
| `E-Hex` | `1.303 / 0.906` | `13/20` | `+300 / +294` | `12 / 12` | **`20/20`** | **`7549.8 / 961.5`** |
| `E-HPF` | `1.328 / 0.921` | `20/20` | `+451 / +447` | `17 / 18` | `0/20` | `0.0 / 0.0` |
| `E-SpeechMod` | `2.297 / 1.463` | `18/20` | `+424 / +422` | `15 / 16` | `0/20` | `0.0 / 0.0` |

`E-Hex` failed catastrophically on `pulse-20` (`20/20` false admits, `7.55 s` wasted Ultra CPU). Both `E-HPF` and `E-SpeechMod` rejected `20/20` `pulse` controls and recovered `20/20` and `18/20` `capped` speech clips respectively.

## 3. Frozen independent 6-room DEMAND holdout (`360` clips · `26` Stock-rejected)

`160` low-SNR mixtures (40 unseen LibriSpeech `dev-clean` readers × `{−6, −9 dB}` over `DWASHING`, `OOFFICE`, `STRAFFIC`, `DKITCHEN`, `NRIVER`, `TCAR`), plus `120` non-overlapping `5 s` DEMAND noise controls and `80` full-length DEMAND noise controls. `--decode-scope rejected-only` decoded every Stock-rejected clip once.

- Stock rejected only **`7 / 160`** speech mixtures (`1` `STRAFFIC -9 dB`, `2` `NRIVER -6 dB`, `4` `NRIVER -9 dB`; `0` in `DWASHING`, `OOFFICE`, `DKITCHEN`, `TCAR`) and **`19 / 200`** background controls (`8` `n5s-STRAFFIC`, `7` `n5s-NRIVER`, `4` `nfull`).
- **Oracle ceiling on the 7 rejected mixtures:** **`14`** recoverable words / **`0`** final-word matches (Ultra); **`11`** recoverable words / **`0`** final-word matches (v2).

| Policy | Gate p95 / CPU mean ms | Mix recov /7 | Words recov (U / v2) | 40-reader 95% CI pp (U) | 40-reader 95% CI pp (v2) | BG +admit /200 | BG +unw clips (U / v2) | BG +unw words (U / v2) | Extra BG CPU ms (U / v2) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `S0` | `0.275 / 0.133` | `0` | `+0 / +0` | `[+0.00, +0.00]` | `[+0.00, +0.00]` | `0` | `+0 / +0` | `+0 / +0` | `0.0 / 0.0` |
| `CS-All` | `3.035 / 1.003` | `6` | **`+14 / +11`** | `[-0.77, +0.00]` | `[-0.64, -0.02]` | `0` | `+0 / +0` | `+0 / +0` | `0.0 / 0.0` |
| `CS-Sust` | `3.039 / 0.942` | `6` | **`+14 / +11`** | `[-0.77, +0.00]` | `[-0.64, -0.02]` | `0` | `+0 / +0` | `+0 / +0` | `0.0 / 0.0` |
| `CS-SustDef` | `3.056 / 0.977` | `6` | **`+14 / +11`** | `[-0.77, +0.00]` | `[-0.64, -0.02]` | `0` | `+0 / +0` | `+0 / +0` | `0.0 / 0.0` |
| `E-Hex` | `0.319 / 0.153` | `0` | `+0 / +0` | `[+0.00, +0.00]` | `[+0.00, +0.00]` | `0` | `+0 / +0` | `+0 / +0` | `0.0 / 0.0` |
| `E-HPF` | `0.326 / 0.154` | `2` | `+7 / +7` | `[-0.52, +0.00]` | `[-0.52, +0.00]` | **`4`** | `+0 / +1` | `+0 / +1` | **`513.4 / 108.8`** |
| `E-SpeechMod` | `0.443 / 0.165` | `1` | `+7 / +7` | `[-0.52, +0.00]` | `[-0.52, +0.00]` | `0` | `+0 / +0` | `+0 / +0` | `0.0 / 0.0` |

### Holdout per-clip breakdown (7 Stock-rejected speech mixes)

- `mix-STRAFFIC-m9` (`id=34`, `12` ref words): recovered by `CS-Sust`, `CS-SustDef`, `E-HPF`, `E-SpeechMod` (`+7w U / +7w v2`, `fin=0`).
- `mix-NRIVER` (`6` clips): `CS-Sust`/`CS-SustDef` recovered `5/6` (`+7w U / +4w v2`, `100%` of Oracle); `E-HPF` recovered `1/6` (`+0w / +0w`); `E-SpeechMod` and `E-Hex` recovered `0/6`.
- `n5s-STRAFFIC` (`8` rejected controls): `E-HPF` falsely admitted `4/8` (`id=282, 285, 290, 297`; `id=285` produced `+1` unwanted v2 word). All other policies admitted `0/19` background controls.

## Rejection rationale & do-not-repeat guard

**Status: REJECTED (closed for mainline).** No production code was modified.

### Why rejected
1. **Synthetic fan does not represent real rooms:** `SpeechQualityGuard` rejected `12/20` synthetic `−3 dB` fan clips (pure `74 Hz`/`150 Hz` sinusoids), but on the frozen 6-room real-world DEMAND holdout (`160` mixes at `−6` and `−9 dB`) it already admitted **`153/160` (`95.6%`)**, leaving only `7` deeply buried rejections with **`14` Ultra / `11` v2 recoverable words and `0` recoverable final words**.
2. **Conditional Silero (`CS-Sust` / `CS-SustDef`) cannot justify its runtime cost:** Adding a C++/GGUF runtime dependency (`libtranscribe.a` + `silero.gguf`) plus `3–8 ms` p95 gate latency for `14/11` partial words (`0` endings) in extreme river noise is rejected. *(Algorithmically, `CS-SustDef` — stock `0.5 / 250 ms` behind `SpeechQualityGuard` + `>= 1.5 s` / peak `>= 0.003` pre-gate — produced identical verdicts to `CS-Sust` across all `840` clips, matched `CS-All` on sustained recoveries, rejected `0/240` steady/pulse/DEMAND controls, and admitted `1/4` `cafeLong` clips.)*
3. **Energy-only fallbacks fail either background rejection or broadband recovery:** `E-Hex` recovered `0/13` fan and falsely admitted `20/20` `pulse` controls (`7.55 s` wasted Ultra CPU); `E-HPF` (`220 Hz` HPF) leaked `4/8` real `n5s-STRAFFIC` noise controls (`+1` v2 unwanted word) and `4/4` `cafeLong`; `E-SpeechMod` (`250–3400 Hz` + `3–8 Hz` modulation) passed `0/200` DEMAND controls but still admitted `4/4` `cafeLong` (`+13` Ultra / `+3` v2 unwanted words) and recovered `0/6` `NRIVER` clips.

### Do not repeat guard
- **Do NOT re-run** Silero threshold sweeps, HPF side-chains, or envelope-modulation gates on the `five/` fan/DEMAND corpora looking for a conditional-recovery win — that search space is closed.
- **Reopen only with genuinely new evidence or a new idea:**
  1. Real user-captured sustained-speech recordings (airplane/HVAC/fan) where `SpeechQualityGuard` actually rejects intelligible dictation, **or**
  2. A fundamentally new signal able to separate intended near-field speech from café bystander chatter and stationary river noise without adding a heavy runtime dependency.
- **P2 stays blocked / closed:** both P0 trimming (natural-pause validation) and P1 conditional recovery failed real-room promotion criteria.
