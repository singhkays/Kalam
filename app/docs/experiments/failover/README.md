# §1.4 offline integration · December 28, 2026

The integration starts at upstream `4c88bd8` (#116). It ports the start-only cue, independent drain task, quiet-stop callback recheck and drain timing from Latency v8 build 17 into the current app lifecycle. The v8 bundle identity, model configuration and unrelated recognition experiments stay separate. The opt-in backup uses the same input-only HAL implementation as upstream with its own recorder and worker. A processed primary keeps the Voice Processing path. Raw USB and built-in primaries retain upstream binding and stopped-unit checks.

## Regression evidence

- The pre-integration runtime fired two cue probes on ordinary release. A stall with a speech prefix and steady noise on the alternate caused zero decodes and zero deliveries. The integrated replay produced one cue, one decode and one delivery. Silent, tone-only and stationary broadband alternates paired with a silent primary produced zero decodes and deliveries. A speech-quality test cannot attribute speech to a particular person.
- A stale terminate erased the newer generation's buffer. A current terminate left the injected input running and permitted a second finish. The corrected path consumes the generation once, checks ownership and schedules input shutdown and discard on the worker.
- 115 selected XCTest cases passed. Coverage includes default changes during capture and before the next press, disconnect, selection order, device/format validation, startup timeout, blocked backup, interruption, cancellation, rapid re-press, speculative cancellation and one delivery through a fake destination. The synthetic test host returns after enabling offline ASR and before normal app startup. The suite used neither microphone input nor speaker playback.
- Four TLC runs completed without errors. BackupMicrophone explored 207 states, Continuity 64, PrimaryReadiness 138 and VoiceIsolation 398. Mutations admitting room noise, permitting repeat delivery and retaining a stale preview produced counterexamples. Swift traversal reached the same 207 selection and delivery states. Model checking covers the abstract policies. It does not exercise physical driver behavior.

## PR review follow-up · December 29

- The original CI privacy check rejected three public strings. Drain logging now emits integer counts and timings with static field names. The unchanged invariant checker passes.
- The old policy failed five targeted tests. Among 80,000 samples, either one or 1,599 above threshold stranded a usable backup. At 1,600 the primary remains eligible. A 4.5-second replay with one transient now delivers once to the fake editor. The 220 ms boundary counts for readiness and stall monitoring. A 221 ms callback, a dropped buffer or an obsolete generation cannot mask a missing primary.
- The offline suite passed 118 tests. All 30 onset cases matched the previous non-timing columns. No device capture or playback was used.
- TLC found recovery and readiness violations under the old rules. The updated models passed with 239 selection states, 186 readiness states, 64 continuity states and 398 Voice Isolation states. The Swift traversal also reached 239 selection states.

## Opening coverage

Five LibriSpeech dev-clean files (59 words) were each truncated at the front by the specified amount. The primary had either all zeros or the first half of the file. The selector saw the actual duration of the shortened alternate. Both faults selected exactly the same samples at each accepted lag, so Parakeet Ultra decoded each accepted sample set once with a fresh decoder. The [counts](onset.csv) include one row for each distinct decision input to recognition. The healthy-primary and matched full-length controls are separate from this onset check.

| Lag | Selections of backup across both faults | Opening matches | Ending matches | Word edits |
|---|---:|---:|---:|---:|
| 0 ms | 10/10 | 5/5 | 5/5 | 1/59 |
| 160 ms | 10/10 | 4/5 | 5/5 | 2/59 |
| 184 ms | 10/10 | 4/5 | 5/5 | 2/59 |
| 220 ms | 10/10 | 3/5 | 5/5 | 4/59 |
| 221 ms | 0/10 | — | — | — |

At 221 ms the silent primary had no recognition input (edits −1). Decoding the retained half-length primary for diagnosis gave 25 edits and no correct endings. Those diagnostic decodes do not imply a paste. The selection step in this Debug run took a median 478 µs across 30 reported rows (350–634 µs). It excludes recording, recognition and delivery. The separate mixture check exercised 125 inputs × three source conditions (clean and four target-to-background ratios, five start offsets, five files). All selections matched the intended PCM exactly. That check reused the five fixtures and did not repeat 375 model calls.

The 220 ms limit is a coverage policy. It cannot guarantee the first word. A tighter limit would reject otherwise useful speech. An earlier primary prefix and later backup may be misaligned or represent different speakers. Keep whole-source selection and the opt-in default while measuring actual onset in a quiet, authorized hardware session. Verify binding with processing on and off, default changes and unplug, and cold readiness and release latency before shipping. No additional continuity or first-word guarantee follows from these offline checks.

## Open spare-engine lifecycle risk

The v8 investigation reproduced three failures in the original WarmEnginePool using controlled offline interleavings. Engine destruction could reenter the pool and deadlock, a late refill could overwrite a newer spare, and refill could race the recording gate. The serialized prototype passed in isolation. It has not been integrated here. The reported 46,000 offline cycles did not reproduce the AVAudioIOUnit fault or runaway memory growth. Their cause remains open.

## Build 19 pool bypass and live rerun · December 29

On top of the build 17 integration, DictationRuntime now follows build 19 and never owns or schedules a spare pool. This removes the affected lifecycle from dictation. Revalidate teardown, refill ordering and recording ownership before reintroducing it. The v8 ownership test failed before this change and passed afterward along with 51 other targeted tests. This port excludes unrelated v8 diagnostics.

The signed Kalam Failover harness ran with the VM paused, lid open and Mac speakers at 44%. The harness starts playback at primary readiness and calls the recorder and selector directly. Both this harness and the earlier control already omit the optional spare pool in prepare. This comparison cannot estimate a causal effect of removing the pool. Each mode has one fresh process and four warm starts.

| C920 | Cold ready | Warm median | Primary edits | Backup edits | Backup lead |
|---|---:|---:|---:|---:|---:|
| [Voice Processing](live19/1-reading.csv) | 1204 ms | 232.5 ms | 59/59 | 1/59 | 98–204 ms |
| [Raw HAL](live19/2-readingraw.csv) | 325 ms | 311.5 ms | 11/59 | 1/59 | 125–141 ms |

Every backup first and last word matched. Direct-file control had one edit. The raw C920 missed two openings. Voice Processing can suppress local speaker playback, so processed scores cannot establish live dictation accuracy. No reported drops, competing builds or other output clients across 205 monitoring samples. Each real backup was selected against both simulated primary stats (silence and a half-length stall). Count rescues once per clip, as primary and backup rows share that count. No physical disconnect or end-to-end paste was exercised. The VM resumed and the original signed Failover bundle was restored and verified. No recordings or transcripts were retained.

## Reproduction

Run `bash offline.sh FIXTURES SOURCE_PACKAGES` from this directory with a locally populated Xcode SourcePackages directory. The temporary copy and log are kept outside the checkout. The script uses the same test selection and startup bypass as this run. The host needs the local package cache. The fixture directory contains the local parakeet-ultra model folder, refs.tsv (ID and reference separated by a tab), and 1.wav through 5.wav. Use original-gain 16 kHz mono signed 16-bit PCM. In order, the LibriSpeech IDs and numbers of leading frames removed are 1272-128104-0006 (8160), 1462-170138-0014 (7200), 1673-143397-0007 (5120), 174-168635-0001 (8640) and 1919-142785-0009 (0).

For TLC copy each .tla and corresponding .cfg file from ../../specs to a scratch directory and run `java -cp /path/to/tla2tools.jar tlc2.TLC -workers 1 MODULE` for each module above.
