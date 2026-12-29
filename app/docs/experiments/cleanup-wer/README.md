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

## Scope and findings

This is a manually invoked test tool. The app does not include or call it. See the [dictation experiment decisions](../dictation-decisions.md) for the original scoring audit, rejected changes and criteria for follow-up.
