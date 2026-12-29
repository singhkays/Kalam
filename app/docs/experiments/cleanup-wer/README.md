# Measuring cleanup word error rate

Use both scores when cleanup changes the written form of spoken numbers. Run from the repository root with Python 3.9 or later. The reporter consumes numeric counts from a replay and uses only the standard library. It does not run ASR or load recordings.

```sh
cd app/docs/experiments/cleanup-wer
python3 -B -m unittest -v
python3 -B report.py example.csv
```

The example is synthetic. Stage 0 uses the spoken form and stage 1 uses the written form. In stage 1 the literal score is 2/10 (20%) and the normalized-reference score is 0/9 (0%).

## Input contract

Supply one CSV per corpus, configuration and reference choice. Use one row per clip per stage. Keep transcripts and audio out of the CSV.

| Field | Meaning |
| --- | --- |
| id | Numeric clip ID, unique within a stage |
| stage | Numeric pipeline stage ID |
| words | Word count of the original reference |
| edits | Word-level Levenshtein distance between the original reference and this stage's output |
| normalizedWords | Word count after applying inverse text normalization (ITN) to the reference |
| matchedITN | Distance from that transformed reference to the **same** stage output |

Tokenize all strings consistently. Divide total edits by total corresponding reference words across clips, then multiply by 100. Extra columns are ignored. Older exports without normalizedWords retain the edit count and yield NA for the normalized rate. The CLI checks for duplicates, inconsistent lengths and mismatched clip sets. Check expected stage IDs and total clip count separately because a stage or clip absent everywhere cannot be detected.

For conversational cleanup, choose a reference that represents the intended written message. A verbatim reference may reward retaining a correction the speaker asked to remove. Applying the same ITN to references and predictions can also hide a shared mistake. Inspect final-word retention and individual regressions separately. WER alone cannot show that a negation survived or that punctuation improved.

## Offline decision record

Experiments used the 4c88bd8 snapshot with Parakeet Ultra and Hex. These are aggregate observations from local replays. The example demonstrates the arithmetic only.

* On 200 LibriSpeech-PC clips, raw recognition had 108 literal errors. The Hex response had 114, formatting stayed at 114, and ITN brought the final count to 152. With the reference normalized, the final count was 114. The two final rates were 152/4003 (3.80%) and 114/4001 (2.85%). All 38 extra ITN edits disappeared under matched scoring.
* A deletion guard recovered six reference words on that set. On another 200 audiobook clips the final normalized count stayed at 87. On 151 Voice Arena intended-text references it rose from 411 to 516 out of 6453 words. Keep the existing cleanup behavior.
* A shorter post-release wait with onset, level and trimming checks reduced median simulated capture time from 955.5 to 946.6 ms on 80 synthetic stronger restarts at 32 schedules each. The 675 shortened pairs retained the same normalized words, but neither arm correctly recognized the target ending on any of those pairs. These repeated schedules share two prefixes. This is insufficient evidence to change capture defaults. A useful follow-up needs independent restarts with correctly recognized endings and actual insertion timing.
