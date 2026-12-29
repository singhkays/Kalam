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
