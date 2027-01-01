# Security Policy

## Overview

Kalam is a privacy-first local dictation application. All audio processing, transcription, and text processing happens entirely on your device. No audio data, transcriptions, or personal information is ever transmitted to external servers.

## App Sandbox, Entitlements, And Runtime Capabilities

Kalam treats App Sandbox as the intended security posture. The checked-in entitlement file enables `com.apple.security.app-sandbox`, `com.apple.security.device.audio-input`, `com.apple.security.accessibility`, `com.apple.security.files.bookmarks.app-scope` and `com.apple.security.files.user-selected.read-only` directly, while deliberately omitting `com.apple.security.network.client`. Outgoing network access is therefore disabled for the sandboxed app.

It also declares `com.apple.security.temporary-exception.mach-lookup.local-name` and `com.apple.security.temporary-exception.mach-lookup.global-name` scoped exclusively to `com.apple.axserver` so macOS App Sandbox allows Accessibility API (`AXUIElement`) IPC for Tier-1 AX insertion and focused-window screen vocabulary while keeping App Sandbox enabled and outgoing network access disabled.

Runtime behavior still depends on macOS permission grants and target-app support:

- **Global Hotkey Detection** uses the sandbox-compatible Carbon HotKey path where possible.
- **Text Injection** attempts verified native Accessibility insertion, CGEvent Unicode, then clipboard-backed Cmd+V. Secure fields and Secure Input block insertion. Secure Input also blocks clipboard prefetch. Web content skips AX writes and uses bounded caret context. Incomplete classification skips both formatting and AX writes, and requires a validated focused field for key events. Kalam checks live modifiers before every burst and Cmd+V post. An uncertain or partial write stops automatic delivery and requires explicit retry to the original app.
- **System Audio Ducking** uses manual CoreAudio output-volume changes. The app now inspects runtime entitlements and logs capability status because sandboxed/manual CoreAudio behavior can vary by OS and output device. If ducking cannot be performed safely, recording continues without ducking.
- **Models** are user-provisioned from a local folder selected by the user. The app does not download models itself in the sandboxed runtime.

## Data Privacy

### Audio Data & Sensitive Memory Lifetimes
- Recorded audio is held temporarily in memory only during transcription and never written to disk or transmitted over the network.
- Kalam-owned PCM buffers use `memset_s`-backed `secureZero()` / `zeroPCMBuffer()` across `AudioCaptureExchange` (capture buffer, waveform ring, display cache, scratch input/output `AVAudioPCMBuffer`s, `DeferredChunk`s, and `consuming` fallback resampling without Swift copy-on-write aliases), `AudioRecorder` (`CapturedPCM`, post-roll snapshots, drained tails), `AudioPreparation`, `SilenceTrimmer.WindowReusePreparation` (including cancelled previews and `stop()`), `SpeculativeASRSession`, `ASRService.transcribe`, `DictationOverlayController` waveform polling, and `DictationRuntime` (`finalizeTranscription`, `discardRecordingAudio`, `handleSystemWake`, and `terminate()`).
- **Irreducible framework & runtime boundaries**:
  - **Swift `String` & `Data`**: Transcript strings (`ASRTranscript`, `TranscriptPostProcessor`, `HeldTranscript`) and `PasteboardSnapshot` bytes are immutable/ARC-managed types cleared by dropping references (`committedText = nil`, `discardHeldTranscript()`, `terminate()`) rather than overwritten in place.
  - **`FluidAudio` / CoreML / ANE / `AVAudioConverter`**: `FluidAudio`'s recording-scoped `BatchWindowReuseContext` retains up to 16 decoded window PCM `Data` keys until the session ends; CoreML `MLMultiArray` tensors including `HexCleanupService` inputs and outputs, Apple Neural Engine driver buffers, and `AVAudioConverter` internal ring buffers live outside Kalam's direct `memset_s` control and follow framework/OS deallocation lifetimes.
  - **`NSPasteboard`**: Clipboard-backed paste (`NSPasteboard`) hands text to the system pasteboard daemon; Kalam limits clipboard exposure via `.currentHostOnly` and immediate/guarded restore. Transcript text is no longer passed to `NSSpellChecker`.

### Transcription Data
- Transcribed text is processed entirely locally
- Clipboard-backed injection writes text temporarily with `.currentHostOnly`
- Original pasteboard contents are restored only if the pasteboard still contains Kalam's inserted text and the pasteboard change count has not advanced

### Held Transcript Lifetime And Disposal
- When automatic delivery fails, is unconfirmed, or is superseded by a rapid re-record, the resulting `HeldTranscript` is kept strictly in memory (never written to disk) for explicit retry or manual discard
- Held transcripts and associated recovery state (including pending preservation from a superseded ASR task) are automatically cleared on:
  - **Inactivity timeout**: 5 minutes (`300 s`) measured on a monotonic `ContinuousClock` (reset when a held transcript is replaced or retried)
  - **Screen lock**: `DistributedNotificationCenter.default()` `com.apple.screenIsLocked`
  - **System sleep** via `NSWorkspace.willSleepNotification`
  - **Screen sleep**: `NSWorkspace.shared.notificationCenter` `NSWorkspace.screensDidSleepNotification`
  - **User switching / session resignation**: `NSWorkspace.shared.notificationCenter` `NSWorkspace.sessionDidResignActiveNotification`
  - **App termination**
- Lock, sleep and session resignation revoke active delivery, cancel pending work and clear captured screen vocabulary. Already dispatched events cannot be recalled.
- Users can also discard held text immediately via the overlay **Discard** button or the menu bar **Discard Held Transcript** item
- On delivery, expiration, or discard, Kalam releases the in-memory `HeldTranscript`, cancels any in-flight retry task, dismisses the held-transcript overlay banner, hides the menu bar recovery items, and logs only the fixed clear reason (`privacy: .public`) with no transcript text or destination identity

### Focused-Window Screen Vocabulary

Kalam 1.6 disables window vocabulary for both new and upgraded installations. The runtime skips the vocabulary task before it can read the window or collect terms. This is independent of the Accessibility checks for paste targeting, cursor formatting and delivery verification. There is no preference to enable vocabulary in this version.

- In explicitly enabled tests, `ScreenVocabularyWorker` performs a single bounded (`400 ms` wall-clock, `0.25 s` per-message timeout, max depth `6`, max `48` nodes, max `12,000` chars) off-main Accessibility read on an isolated `.utility` serial queue to extract up to **24** filenames, code identifiers, acronyms, and uncommon proper nouns for that dictation only.
- **Secure exclusion.** Capture checks Secure Input before AX work. It validates the focused element and its ancestors before reading window content. Missing roles, failed security reads and secure fields block reads of the affected subtree. An unsupported optional subrole is allowed.
- **Strict per-dictation lifetime & privacy:** Terms are generation-tagged, held strictly in memory on the active `Session`, consumed during finalization when needed for processing, never persisted to disk, never carried into `HeldTranscript` retries, and cleared on commit, Escape cancel, supersede, screen lock, screen sleep, session resignation, wake, and app termination. `.info` diagnostics log integer counts and timings only (`screenVocabTerms`, `screenVocabMatches`, and `ScreenVocabulary capture` counts/timings).

### Logging
- The app logs timing and performance metrics for debugging
- Audio diagnostics record nonidentifying metadata such as transport, channel and sample counts, timings, fixed reasons, and numeric error codes. They exclude audio content, microphone names, device UIDs and prefixes, and Core Audio device IDs.
- Paste diagnostics record delivery stages, counts, and timings. Transcript text, document contents, and destination identities are excluded.

### Copy diagnostics

In Settings → Maintenance, Copy diagnostics replaces the clipboard with an allowlisted snapshot of app, macOS, model, and ITN versions, model and dictionary counts, microphone transport and channel counts, and settings, permission, and entitlement flags.

The bundle contains no log excerpts, audio, transcripts, paths, device identifiers, dictionary contents, or shortcut text. It omits failure history and last-dictation fields because the export has no source for them.

## Security Measures

- **Hardened Runtime**: Enabled to prevent code injection and tampering
- **Library Validation**: Prevents malicious dynamic library injection
- **Memory Security**: Kalam wipes owned PCM buffers after transcription, cancellation, and termination with `memset_s`; irreducible downstream copies (Swift `String`s, `FluidAudio` `BatchWindowReuseContext`, CoreML/`MLMultiArray`/ANE buffers, `NSPasteboard`) follow framework/OS lifetimes and are not claimed to be cryptographically wiped.
- **ASR model integrity.** All four ASR variants currently use local trust on first import. A `kalam-manifest.json` sidecar supplies an optional first comparison. Kalam has no embedded ASR pins. First import and on-demand verification hash files offline with SHA-256. Launch checks compare paths, sizes, modification times, inode numbers and change times to the last verified local manifest. A freshness change triggers hashing on launch. Older records without file identity or change times require full verification against their saved digests before migration. Import rejects symbolic links in intermediate folders before probing a nested model. A local baseline cannot establish upstream provenance or defend against an actor able to replace both the files and the saved baseline. The ASR loader reopens paths after verification, so changes between verification and open remain possible.
- **Hex cleanup integrity.** The five-file upstream pin for `CleanupTaggerV3` comes from the `anomalyco/hex` release `model-cleanup-tagger-3` (`HexCleanupTagger-3-macos.zip`, SHA-256 `7fe0c6d2d0330ad0ed7ceaf82c518cef4c04b12b28dfd12490a7dca9cdc1f603`). Kalam checks the JSON bytes it decodes against those pins. Before compiling or rebuilding, Kalam hashes the source bundle against the embedded manifest. Compiled Core ML artifacts are device-specific. Kalam hashes the cached output against a local baseline recorded after compilation and requires a verified source to rebuild missing or changed caches. Local freshness records and compiled artifacts share the local trust limitations above.
- **Network Security**: Kalam is built with **zero network entitlements** in the Xcode project sandbox. This is a deliberate design choice; even if the app tried to make a network request, it would be blocked at the OS level. ASR models are user-provisioned and loaded from local disk only.
- **Update Discovery**: Kalam does not auto-check for updates. The **View Latest Release…** action is user-initiated and opens GitHub in the user's browser; Kalam itself still has no outgoing network entitlement.

## Third-Party Components

| Component | Source | License |
|-----------|--------|---------|
| FluidAudio | github.com/FluidInference/FluidAudio | Apache 2.0 |
| NemoTextProcessing | github.com/FluidInference/text-processing-rs | Apache 2.0 |
| HotKey | github.com/soffes/HotKey | Public Domain |
| Hex Cleanup Tagger (Swift decoder + optional `CleanupTaggerV3` model) | github.com/anomalyco/hex (`model-cleanup-tagger-3`) | MIT (code) / Apache 2.0 (`jhu-clsp/ettin-encoder-32m` weights) |

## Verifying the Build

### NemoTextProcessing Framework

FluidAudio supplies `NemoTextProcessing.xcframework` from the `text-processing-rs` 0.3.4 release. SwiftPM verifies the downloaded archive against the SHA-256 checksum in FluidAudio's package manifest. To check a downloaded copy, compare its checksum with that manifest.

```bash
shasum -a 256 NemoTextProcessing.xcframework.zip
```

### ASR Models

Models are user-provisioned in your selected model library folder (Settings → The Engine). Kalam verifies models offline via `ModelIntegrityVerifier` (`CryptoKit` SHA-256 on import/first-load/on-demand, local file metadata checks on normal launches, and symlink rejection). You can also inspect bundle hashes manually in Terminal:

```bash
find <your-model-library-folder> -type f -exec shasum -a 256 {} \;
```

### Release Artifacts & Provenance

Release builds run `.github/workflows/release.yml` with pinned GitHub Actions, verify the packaged `Kalam.app` signature and entitlements, publish a SHA-256 checksum (`Kalam.dmg.sha256`), and attach a GitHub build provenance attestation to `Kalam.dmg`:

```bash
shasum -a 256 -c Kalam.dmg.sha256
gh attestation verify Kalam.dmg --owner singhkays
```

To inspect the packaged app bundle directly after mounting `Kalam.dmg`:

```bash
codesign --verify --deep --strict /Volumes/"Kalam Installer"/Kalam.app
codesign -dvv /Volumes/"Kalam Installer"/Kalam.app
codesign --display --entitlements - --xml /Volumes/"Kalam Installer"/Kalam.app
```

Expected posture: Hardened Runtime (`flags=...runtime`), App Sandbox enabled (`com.apple.security.app-sandbox=true`), library validation enabled (`com.apple.security.cs.disable-library-validation=false`), and no `com.apple.security.network.client` entitlement.

### Developer ID Signing & Notarization Readiness

By default, `./build.sh` falls back to ad-hoc signing (`CODE_SIGN_IDENTITY=-`) when `SIGNING_IDENTITY` is unset so local and CI builds work without Apple Developer credentials. To graduate releases to Developer ID signing and Apple notarization without breaking ad-hoc local builds:

- [ ] Configure repository/environment secrets for the **Developer ID Application** `.p12` certificate, certificate password, keychain password, and App Store Connect API key (`APPLE_API_KEY_ID`, `APPLE_API_ISSUER_ID`, `APPLE_API_KEY_P8`).
- [ ] In CI only when signing secrets are present, import the certificate into an ephemeral keychain, pass `SIGNING_IDENTITY="Developer ID Application: ..."` to `./build.sh`, and keep ad-hoc fallback intact when secrets are absent.
- [ ] Submit the signed `Kalam.dmg` with `xcrun notarytool submit ... --wait`, run `xcrun stapler staple build/Kalam.dmg`, and verify Gatekeeper acceptance (`spctl -a -t open --context context:primary-signature -v build/Kalam.dmg`) before attesting and uploading the DMG.

## Reporting Security Issues

If you discover a security vulnerability:

1. **DO NOT** open a public GitHub issue
2. Use GitHub's **Security Advisories** feature:
   - Go to the repository → Security → Advisories → "Report a vulnerability"
3. Include reproduction steps and impact assessment

We will acknowledge receipt within 48 hours and provide a timeline for the fix.

---

Last updated: December 6, 2026
