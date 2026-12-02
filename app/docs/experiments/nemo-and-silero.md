# NeMo and Silero fixture checks

## NeMo 0.3.4

The comparison ran 13 golden fixtures, 17 targeted strings, and one dictionary case through Kalam's post-processor with the original call and the English options API. Both calls used the same 16-token span limit. The English options API with `smallNumbersAsWords` disabled produced identical output to the original call across all 31 cases.

Enabling the option fixed “no 1 knows” but changed the expected digits in two golden fixtures, including “3 bananas” and “1 apple.” It also changed “Call me at 5.” to “Call me at five.” A dictionary rule triggered by `at 5` applied with the current behavior and missed with the option enabled. Protected ranges and dictated digit sequences, currency, dates, compound numbers, and clock times such as “Meeting at ten thirty.” matched across both settings. Kalam keeps the existing NeMo call.

## Offline Silero 6.2.1

The test uses Kalam's production trimmer and energy gate with the standard 300 ms pad. It applies Silero only when the longest above-threshold run is within two 20 ms windows of the energy gate's six-window requirement. It scores the original PCM with FluidAudio's 256 ms model and uses the maximum chunk probability. A probability of at least 0.5 accepts the clip and a probability of 0.2 or less rejects it. The energy decision stands between those thresholds. These thresholds are experiment settings.

The comparison uses four short human speech excerpts at three gain levels, six generated keyboard-like clips, and six generated fan-like clips. The speech excerpts are from LibriSpeech and FLEURS and come from FluidAudio's fixture set. The gain variants share their source recordings, and the generated noise approximates only a few patterns. The results describe these clips and thresholds. [FluidAudio fixture sources and license](https://github.com/FluidInference/FluidAudio/tree/84f3724aa6fd7b53cb90360270acdf0276665fb4/Tests/FluidAudioTests/ASR/Parakeet/SlidingWindow/Fixtures/Vocabulary)

### Results

| Fixture | Clips | Scored by Silero | Energy gate errors | Energy gate with Silero errors |
| --- | ---: | ---: | ---: | ---: |
| Quiet short speech | 12 | 3 | 5 missed | 4 missed |
| Keyboard-like noise | 6 | 0 | 3 accepted | 3 accepted |
| Fan-like noise | 6 | 2 | 3 accepted | 1 accepted |

On an arm64 Mac running macOS 26.5, the five scored clips added 1.55 ms median
wall time after warmup (0.92–2.46 ms) during the full suite. A focused rerun
gave the same error counts with a 3.58 ms median (2.72–16.85 ms). Both runs
timed FluidAudio scoring and the decision after model loading. All three
keyboard false positives fell outside the borderline window. This prototype
runs only in the test target.

### Run locally

Place the compiled model directory on disk from the public FluidInference model repository. The optional XCTest loads it directly through Core ML, runs on CPU, and reports counts and timings. [Silero 6.2.1 Core ML model](https://huggingface.co/FluidInference/silero-vad-coreml/tree/main/silero-vad-unified-256ms-v6.2.1.mlmodelc)

From the repository root, set both variables to absolute paths. The fixture path is inside the FluidAudio checkout resolved for the Xcode project.

```sh
export TEST_RUNNER_KALAM_SILERO_MODEL="/path/to/silero-vad-unified-256ms-v6.2.1.mlmodelc"
export TEST_RUNNER_KALAM_SILERO_SPEECH_FIXTURES="/path/to/FluidAudio/Tests/FluidAudioTests/ASR/Parakeet/SlidingWindow/Fixtures/Vocabulary"
xcodebuild test -project app/Kalam.xcodeproj -scheme Kalam \
  -destination 'platform=macOS' -parallel-testing-enabled NO \
  -only-testing:KalamTests/SileroSpeechGateExperimentTests CODE_SIGNING_ALLOWED=NO
```
