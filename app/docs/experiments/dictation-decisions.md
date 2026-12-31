# Dictation experiment decisions

Updated December 29, 2026. These decisions cover cleanup, audio preparation and the wait for trailing audio after key release. The restart and cleanup replays used snapshot `4c88bd8`, Parakeet Ultra and Hex. Earlier studies are identified separately. Check the current implementation before treating an old result as current behavior.

## When to reopen a question

Find the closest decision below. If the same mechanism, inputs and metrics would answer the same question, reuse the result. A new hypothesis, independent evidence, a reproducible counterexample or a flaw in the old comparison can justify a new test. Explain the gap and predict what would change before running it. A new build number or a new threshold on the same examples alone is weak evidence.

Append a dated entry when a test changes or challenges a conclusion. Preserve the old decision and link its successor. Record the baseline revision, one changed variable, independent inputs, success and rejection criteria, paired results, limitations and next decision. Link a reproducible test or aggregate evidence. Keep transcripts, recordings and private machine paths out of this record.

## Recognition and capture

### Keep recognition overlapping the final audio wait

[PR #98](https://github.com/singhkays/Kalam/pull/98) already starts eligible recognition at release and retains candidates for validation. Its 388 paired trials reported no final-word regressions. In a separate protected-wait replay, starting early saved a median 120 ms on 18 selected eligible recordings compared with starting at the same protected stop. All 18 retained their endings. In a stress run, 43 of 64 speculative starts were discarded. The selected saving does not establish an improvement over ordinary capture. See also the [pause and resumed-speech replay](speculative-asr-pauses/README.md).

Reopen if a trace shows avoidable idle time or a new way to validate an early result. Include cancelled work, misses and fresh decodes. Compare against the existing overlap path. Preserve final validation.

### Park shorter silence waits and callback-aligned thresholds

The detector examines a 60 ms tail. Callback alignment can move a trough across its three 20 ms windows. In the original synthetic restart grid, 960-frame callbacks captured 64 of 80 complete stronger endings and 1024-frame callbacks captured 12. At 16 release offsets the counts ranged from 6 to 80 and 8 to 29. Periodic noise aligned with the test windows and sometimes kept capture open accidentally.

A fixed sample grid reduced variation but could stop before resumed speech. Requiring the current stop as a lower bound protected captured audio at the cost of longer waits. The conservative **955.5 ms** median is simulated capture duration on the stronger restart grid. It is not typical release-to-paste latency. Ordinary clips had a 40 ms median.

| Candidate | Observation | Decision |
| --- | --- | --- |
| Shorten the quiet requirement after a restart | Median fell to 896.25 ms. Two offsets lost 4 and 8 previously correct endings despite unchanged total edits. | Reject. |
| Remove one quiet check or pad a shorter capture with silence | Six lost endings in 236 comparisons and eight in 251 respectively. | Reject both. |
| Limit acceleration to early restarts | All 1,087 changed primary pairs matched. On 41 shortened supplemental pairs, three previous tokens disappeared even as last-word matches increased. | Reject the unguarded version. |
| Add level and trim-stability checks | Median fell to 946.6 ms. P95 stayed at 1,501 ms. All 675 shortened primary pairs matched, but neither arm recognized the target ending in any of them. Only eight of 32 shortened quieter follow-ups had a correct ending to preserve. | Park. The small gain and weak positive controls do not justify rollout. |

The 410 primary and 672 stress cases were replayed at 32 schedules each. The 80 stronger restarts used only two prefixes. The 168 weakest splices never had complete coverage. Two additional sets of 108 splices reused ending excerpts. Thresholds were tuned after failures. Repeated schedules are not independent speakers.

Reopen with independent natural restarts where the baseline gets the ending right, or a new signal that distinguishes returning speech from fluctuating noise. Include matched noise-only controls and pauses that extend beyond the proposed cutoff. Check all words, negations, final three words and actual insertion. Report median and p95 separately for routine and challenging speech. Reject lost previously correct words even when aggregate WER improves.

### Keep existing trimming

On the original 26 files, retaining the beginning reduced final edits from 39 to 31. One clip contributed six of those eight edits. On 200 independent LibriSpeech-PC clips, edits instead rose from 152 to 155. Bypassing all trimming tied at 152. Across three warm repetitions on the 26 clips, median paired total processing changed by −0.27 ms for leading preservation and +0.88 ms for bypass. Neither showed a clear speed advantage.

The trimmer kept every fully captured target interval in the 248 short splices. It removed some partial fragments, but restoring them recovered no endings. Two long restart probes placed their final word about 2.38 seconds after release, beyond the 1.5-second cap. They cannot diagnose final-word trimming.

Reopen with a reproducible loss inside fully captured audio. Inspect every retained sample range, compare the same PCM with matched gain and quality screening, and include a duration-matched silence control. See the [audio preparation harness](release-audio-preparation/README.md).

## Cleanup and scoring

### Keep verified Hex and existing corrections

[PR #112](https://github.com/singhkays/Kalam/pull/112) covers the verified-model default and opt-outs. [PR #115](https://github.com/singhkays/Kalam/pull/115) addresses ITN period handling and dictionary regressions. Preserve these behaviors.

On 200 LibriSpeech-PC clips, raw recognition had 108 literal edits. Hex removed six reference words across three clips. Formatting left the count at 114. Inverse text normalization (ITN) brought it to 152. With the same normalization applied to the reference, all 38 additional differences disappeared. Final rates were 152/4003 (3.80%) and 114/4001 (2.85%). Shared normalization can hide mistakes in meaning.

| Final normalized-reference WER | Existing Hex | Broad deletion guard | Deletion-only guard |
| --- | ---: | ---: | ---: |
| First 200 audiobook clips | 2.85% | 2.75% | 2.70% |
| Second 200 audiobook clips | 2.39% | 2.39% | 2.39% |
| 151 Voice Arena intended messages | 6.37% | 7.84% | 8.00% |

Reject both guards. The deletion-only rule recovered the six audiobook words but worsened 39 intended messages and improved two. Verbatim references can reward keeping words that the speaker corrected. Reopen with evidence that distinguishes literal speech from a correction, such as a model action or timing signal. Require independent intended-message tests alongside verbatim retention checks.

Use the [offline WER reporter](cleanup-wer/README.md) with separate denominators. Record stage-level changes and per-clip regressions. Score punctuation separately because token WER ignores it. The reporter is test-only and does not run during dictation.

### Stop expanding the earlier punctuation rules and keep slower models off synchronous delivery

In the V4.2 review, all 18 changes in 422 eligible comparisons came from 50 targeted prompts. None came from the 200 human LibriSpeech cases. Reopen with an independently observed error class and held-out conversational punctuation labels.

In 84 logged worker jobs, median final computation was 295 ms for S1-mini, 308 ms for Muesli Lite and 9.8 ms for Hex. These were post-paste measurements, not quality scores or measured insertion delays. Reopen synchronous delivery only with a materially different execution path or measured quality benefit and a paired end-to-end latency comparison.

## December 29, 2026 · Inference scheduling and pause coverage

Compared with `f41b135` (Wave 5B). The new evidence concerns which recording gets a busy backend next and which samples a sealed chunk actually covers. The release wait, trigger times, trimming policy and device settings stayed fixed.

### Prioritize the active dictation

With the backend occupied, the previous 12,000-sample recording ran before the current 32,000-sample recording, even though the older one was now being saved for later. The corrected replay ran the current final first, pasted it and retained the earlier transcript for its original destination. An already-running owner must still finish before another call enters the backend. The deterministic ordering test covers all five priorities, equal-priority arrival order, a queued promotion and cancellation. See `ReleaseReplayRegressionTests.testCurrentFinalOvertakesAlreadyQueuedPreservation` and `ASRServiceWarmUpTests.testInferenceOrdersWorkByPurposeThenFIFOAndSkipsCancelledWaiters`.

### Require the ending to reach the decoder

When a new background level fills all complete analysis windows, an intervening soft sound can look quiet relative to the newer floor. The delayed-poll fixture starts with 192,000 samples at 16 kHz. The next callback arrives 240 ms later. Sealing reserves 100 ms for the tail. The old session claimed coverage through sample 194,240 with only 192,000 samples decoded. The missing 2,240 samples cover 140 ms.

Keep the snapshot's quiet threshold as an additional upper bound on the gap check. A changed background can cost a fresh decode. The ordinary quiet control still reuses the earlier result. The probe exercises the real ring analysis, session, handoff, drain and chunk finalizer with a controlled decoder that reports whether it received the inserted signal. It tests sample coverage and assembly. Natural-speech recognition quality remains unmeasured.

### Keep the current verification and device settings

- **Hex verification.** With a local pinned cleanup-v3 library and an isolated trust store, the initial full hash took 31.675 ms. The next 100 metadata checks used by cleanup took 0.660 ms at the median, 0.710 ms at p95 and 1.104 ms at the maximum. This Debug measurement covers verification alone. Keep the existing per-call file checks. Reconsider another cache only if paired end-to-end measurements justify it and file replacement, legacy metadata and symlink tests still pass.
- **Input buffers.** Built-in and USB at 48 kHz reported 512 frames (10.67 ms). Another USB input at 16 kHz reported 512 frames (32 ms). The stopped units reported 512 maximum frames per slice. These nominal values do not measure callback cadence, capture gaps or the final word. Keep the existing HAL policy until matched live trials establish a benefit without more restarts or lost endings.
- **Modifier settle.** Real scheduler sleeps with injected flags produced the timings below. The ordinary route simulated 700 ms since key release. The retry activated a different target first. Each row reports three trials per route. Both routes refused all three attempts when the modifier stayed down for 400 ms.

| Simulated release (ms) | Ordinary median (ms) | Activated retry median (ms) | Posts per route |
|---:|---:|---:|---:|
| 0 | 0 | 0 | 3 |
| 37 | 47 | 46 | 3 |
| 117 | 119 | 126 | 3 |
| 240 | 246 | 247 | 3 |
| 400 | 252 | 251 | 0 |

A deterministic clock also covered release at 250 ms, release at 251 ms and persistent Shift after Command released. Keep 250 ms provisional. These fixtures do not establish what macOS reports for real Sticky Keys, or how quickly users release a physical chord. The scheduler can wake after the nominal limit.

### Reproduce the probes

Run from the app directory. The input snapshot reads device properties and configures disposable input units without starting them or changing shared hardware settings. The Swift tests use fake paste dispatch. Set `MODEL_LIBRARY` to the parent directory of a verified cleanup-v3 folder. The optional spoken fixture uses 140 ms from the start of a synthetic, mono 16 kHz WAV. Voices and rendering vary by host. The generated signal cases run without this file.

```sh
xcrun swift docs/experiments/input-buffer-snapshot.swift
scratch=$(mktemp -d)
say -r 300 -o "$scratch/soft.aiff" "no"
afconvert "$scratch/soft.aiff" "$scratch/soft.wav" -f WAVE -d LEI16@16000 -c 1
TEST_RUNNER_KALAM_SOFT_SUFFIX_WAV="$scratch/soft.wav" \
TEST_RUNNER_KALAM_HEX_PROFILE_LIBRARY="$MODEL_LIBRARY" \
TEST_RUNNER_KALAM_PROFILE_MODIFIERS=1 \
xcodebuild test -project Kalam.xcodeproj -scheme Kalam -destination 'platform=macOS' \
  CODE_SIGNING_ALLOWED=NO -parallel-testing-enabled NO \
  -only-testing:KalamTests/ASRServiceWarmUpTests \
  -only-testing:KalamTests/ReleaseReplayRegressionTests/testCurrentFinalOvertakesAlreadyQueuedPreservation \
  -only-testing:KalamTests/SpeculativeASRSessionTests/testDelayedPollSealsSoftVoicedGapUsingActualRingAndCapturePCM \
  -only-testing:KalamTests/HexCleanupModelSupportTests/testProfileVerifiedHexWhenLocalLibraryProvided \
  -only-testing:KalamTests/PasteServiceTier1Tests
```

## December 31, 2026 · Dictation quality after v1.5

We compared v1.5 with `03de892` through both text paths, using the same
audio and separate spoken and intended references. We tested the effect
of removing commas before Hex sees the text. The deletion guards and
speculative timing policies stayed the same.

Across 151 Voice Arena clips, raw recognition had 631 word edits for V2 and
680 for Ultra against 7,193 spoken words on both builds. On 200 LibriSpeech
clips the respective counts were 118 and 113 against 4,072 words on both
builds. Word scoring here splits on nonletters and nonnumbers. Compare
within this run because earlier reports used different scoring conventions.

| Voice Arena configuration | Word edits against 6,716 intended words (V2 / Ultra) | Matching punctuation sequences out of 151 (V2 / Ultra) |
| --- | ---: | ---: |
| v1.5 with Hex | 507 / 498 | 30 / 36 |
| Current deterministic cleanup | 588 / 606 | 21 / 28 |
| Current with Hex | 505 / 500 | 21 / 22 |
| Current with Hex, bypass repunctuation in a test build | 507 / 496 | 30 / 36 |
| Current with Hex, keep commas during preparation in a test build | 498 / 492 | 29 / 33 |

Both test variants ran on the same clips that revealed the problem. The
second variant changed only the comma in the preparer's list of removable
marks. It retained split-sentence repair but produced 413 and 372 commas
against 350 intended, up from 158 and 159. Punctuation sequence matching
ignores word positions. Both model paths retained the intended last word on
the same 137 of 151 clips per model as v1.5.

### Which commas to keep

Keep a comma after a lowercase word when another token follows on the same
line, except beside a known single-word filler. The real Hex archive test
showed that keeping commas around “uh” changed punctuation earlier in the
sentence even after the model removed the hesitation. Keep the
existing rules for capitalized words, acronyms, technical tokens, line endings
and split questions. All other settings stay the same.

We compared merged `d58c771` with this rule on Voice Arena and a fresh
200-clip LibriSpeech sample. The second set uses 100 test-clean and 100
test-other recordings from 72 speakers, with punctuated LibriSpeech-PC
references. It excludes the first 200 recording IDs and reference texts.
The selection favors recordings with commas and multiple sentences. It
tests read speech, so it cannot establish a typical dictation error rate.

Commas count only when they follow the same aligned word. The scoring
excludes commas inside numbers, leaving 324 of 350 Voice Arena commas.
Each column shows the baseline followed by the candidate. All clips ran
through Hex in both builds.

| Set and model | Correctly placed | All produced | Precision | Recall | Word edits |
|---|---:|---:|---:|---:|---:|
| Voice Arena V2 | 61 → 165 | 137 → 325 | 44.5% → 50.8% | 18.8% → 50.9% | 505 → 501 |
| Voice Arena Ultra | 61 → 164 | 138 → 293 | 44.2% → 56.0% | 18.8% → 50.6% | 500 → 494 |
| LibriSpeech V2 | 65 → 191 | 125 → 273 | 52.0% → 70.0% | 24.8% → 72.9% | 133 → 133 |
| LibriSpeech Ultra | 63 → 187 | 129 → 275 | 48.8% → 68.0% | 24.0% → 71.4% | 141 → 141 |

No clip lost a previously matching first or last word. Ultra recovered
one opening. Extra commas remain a tradeoff. V2 produced 160 unmatched
commas on Voice Arena, up from 76. Ultra produced 129, up from 77.
Some individual messages also had more word edits (three on V2 and one
on Ultra). Check both precision and recall before extending the rule.

See the [local quality replay](../DEVELOPER_GUIDE.md#local-dictation-quality-comparison)
for the input format and how to run the production paths without bundling
recordings or models.
