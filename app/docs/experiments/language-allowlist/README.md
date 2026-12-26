# Ultra language allowlist replay · 2026-12-26

**§2.3 complete for Parakeet Ultra.** The replay passed with FluidAudio 0.18.7 on the updated ASR backend. All four CSV reports matched the earlier 0.18.5 run byte for byte.

The installed Parakeet Ultra model decoded 277 offline macOS speech synthesis clips.
The original replay covers 247 clips. Switch tests add 24 and Greek ending controls add six.
Each clip used fresh decoder state. In the original replay both Auto and the selected languages processed
the same decode through Kalam's TranscriptPostProcessor with an empty dictionary.
The comparison measures changes caused by the allowlist. It does not measure word
error rate or performance on human recordings.

| Input | Result |
| --- | --- |
| 72 noisy English clips, three utterances × four noise profiles × six SNR levels (+10 to −15 dB) | No stray letters in Auto. All 72 outputs unchanged. 15 raw decodes contained no letters. |
| 160 noisy English fragments | 68 raw decodes contained no letters. One of the remaining 92 produced three Cyrillic letters in Auto. English-only removed all three. All other outputs were byte-identical. |
| 3 clean English and 4 standalone French, Greek, Russian and Ukrainian samples | Expected scripts detected. All seven allowed outputs were byte-identical to Auto. |
| 8 bilingual clips in both language orders | All eight matched the ordered words from the two independent decodes, both directly and after standard audio preparation. The six cross-script clips each recovered 46 English letters. French/English stayed unchanged. |
| 8 additional chunk joins using the independently decoded clean segments | Both language orders preserved Auto output byte for byte. Both scripts were present in all six cross-script joins. |

## Why the English segment disappeared

The WAVs contained the complete English sample. In the six English/Greek,
English/Russian and English/Ukrainian clips, the first Ultra pass produced
zero Latin letters in both the timed tokens and the decoded text. When English
came first, token coverage began 2.88–2.96 seconds into the recording. When
English came last, coverage ended 3.15–3.44 seconds before the end. The two
French/English clips covered both segments. This localizes the loss to the
single-pass recognizer before cleanup and filtering. It does not establish
the model's internal cause.

[First-pass token diagnostics](diagnostics.csv) record seconds and counts.
[Replay counts](counts.csv) report the ASR output after recovery and before
cleanup in the raw columns. The first gap-recovery change affected six rows. The English-only setting kept the recovered Latin words, and allowing
both languages preserved both segments. The test checks the word sequence
against the standalone model outputs, ignoring case, punctuation and digits.

The sole noisy positive (`noise_partial_158`) was a 533 ms English fragment at
+2.31 dB SNR. English-only removed all three Cyrillic letters and returned
empty text. No punctuation-only results remained. One positive is too little
evidence to estimate effectiveness in noisy rooms.

## Interior and continuous switches

[Switch results](switches.csv) compare the unassisted Ultra pass with recovery
on 24 additional clips. The same four languages each have six arrangements.
`interior` and `innerLocal` place English or the other language in the middle,
with half-second pauses. `continuous` and `joinedLocal` repeat these patterns
without pauses. `first` and `last` test both directions at a single switch.
The generator trims synthesized silence before joining the segments. These
are hard joins between synthetic voices. They cannot establish the performance
of a single person switching languages naturally.

| Cases | Complete first pass | Complete after recovery | After audio preparation and recovery |
| --- | ---: | ---: | ---: |
| Paused | 4/8 | 8/8 | 8/8 |
| Continuous | 2/16 | 16/16 | 16/16 |

Complete means the expected word count and every English phrase in its
expected position. All 18 gap repairs matched the ordered standalone words.
Five other clips already matched on the first pass and remained byte-identical.
The remaining clip, `interior_el`, required spelling review. Agreement with
standalone words rose from 23/24 to 24/24, both directly and after standard
audio preparation. Comparisons ignore case, punctuation and digits.

### Greek spelling investigation

In `interior_el` the same Greek sentence occurs on both sides of English.
The first and fifth words differed on each side. The model substituted υ for
η and ε for αι. Each Greek passage matched its standalone decode at three
different audio cuts. At the timed script boundaries the mean token confidence
rose from 0.921 to 1.000 and from 0.936 to 0.988. A constrained spelling review
applies those changes without replacing the English words or shifting timing.
Only the Greek spelling case changed among the 24 switch results.

### Greek final sigma

Neither vocabulary JSON in the installed Ultra folder contains ς. The raw
model dropped all three final sigmas in the original 13-word Greek sentence.
The stricter standalone and bilingual checks now compare against the full
synthesis script, including every final sigma. Those checks failed before
the change and passed with acoustic restoration enabled.

[Final sigma counts](sigma.csv) cover nine existing Greek clips and six new
controls. In both direct and prepared audio the detector recovered 37 of 37
endings at the expected word positions. Three negative controls stayed unchanged,
including a valid vowel ending before a word beginning with σ. Among the
247 original count rows, only el, mixed_el and reverse_el changed, each
gaining three Greek letters. The 24 switch results stayed identical.

The Greek voice is Melina. These figures count repeated phrases and cannot
predict performance on other voices, microphones or noise. A faint final
sound can be missed and a nearby high-frequency sound can be misattributed.

The first pass left gaps in token coverage even where there was no silence.
It sometimes omitted English on both sides of Ukrainian, and French showed
that the problem could occur within one alphabet. Recovery uses those gaps
and speech energy instead of requiring a script change or a pause. Extra
decodes can add latency. Short gaps, more than two gaps, unsupported gap
layouts, and omissions without a timing gap remain outside this policy.
Gap insertion accepts Latin phrases only. Greek review runs separately.

## Reproduce from app/

Requires local Ultra in ../Models/parakeet-ultra and the macOS voices listed in
fixtures.py. Generated audio stays in /tmp/kalam23-replay. The test writes only
fixture IDs, timings, counts and flags to the replay CSV files. A run without a noisy positive
reports a skip to distinguish missing evidence from success.

```sh
python3 docs/experiments/language-allowlist/fixtures.py
xcodebuild test -project Kalam.xcodeproj -scheme Kalam -destination 'platform=macOS' \
  -disableAutomaticPackageResolution -only-testing:KalamTests/LanguageAllowlistReplayTests \
  CODE_SIGNING_ALLOWED=NO
```
