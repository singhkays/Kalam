# Security Policy

## Overview

Kalam is a privacy-first local dictation application. All audio processing, transcription, and text processing happens entirely on your device. No audio data, transcriptions, or personal information is ever transmitted to external servers.

## App Sandbox, Entitlements, And Runtime Capabilities

Kalam treats App Sandbox as the intended security posture. The checked-in entitlement file enables `com.apple.security.app-sandbox`, `com.apple.security.device.audio-input`, and `com.apple.security.accessibility`, while deliberately omitting `com.apple.security.network.client`. Outgoing network access is therefore disabled for the sandboxed app.

Runtime behavior still depends on macOS permission grants and target-app support:

- **Global Hotkey Detection** uses the sandbox-compatible Carbon HotKey path where possible.
- **Text Injection** attempts selected-text Accessibility insertion, CGEvent Unicode, then a clipboard-backed Cmd+V. A definitive refusal can allow a fallback. An uncertain write stops automatic delivery and holds the transcript for explicit retry to the original app. Secure fields and global secure input block insertion.
- **System Audio Ducking** uses manual CoreAudio output-volume changes. The app now inspects runtime entitlements and logs capability status because sandboxed/manual CoreAudio behavior can vary by OS and output device. If ducking cannot be performed safely, recording continues without ducking.
- **Models** are user-provisioned from a local folder selected by the user. The app does not download models itself in the sandboxed runtime.

## Data Privacy

### Audio Data
- Recorded audio is held temporarily in memory only during transcription
- Audio sample arrays are cleared after use on best-effort Kalam-owned buffers; downstream framework/runtime copies are governed by their normal memory lifetimes
- Audio is never written to disk or transmitted over the network

### Transcription Data
- Transcribed text is processed entirely locally
- Clipboard-backed injection writes text temporarily with `.currentHostOnly`
- Original pasteboard contents are restored only if the pasteboard still contains Kalam's inserted text and the pasteboard change count has not advanced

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
- **Memory Security**: Kalam clears owned audio buffers after transcription where possible; it does not claim that every downstream framework/runtime copy is cryptographically wiped
- **Network Security**: Kalam is built with **zero network entitlements** in the Xcode project sandbox. This is a deliberate design choice; even if the app tried to make a network request, it would be blocked at the OS level. ASR models are user-provisioned and loaded from local disk only.
- **Update Discovery**: Kalam does not auto-check for updates. The **View Latest Release…** action is user-initiated and opens GitHub in the user's browser; Kalam itself still has no outgoing network entitlement.

## Third-Party Components

| Component | Source | License |
|-----------|--------|---------|
| FluidAudio | github.com/FluidInference/FluidAudio | Apache 2.0 |
| NemoTextProcessing | github.com/FluidInference/text-processing-rs | Apache 2.0 |
| HotKey | github.com/soffes/HotKey | Public Domain |

## Verifying the Build

### NemoTextProcessing Framework

FluidAudio supplies `NemoTextProcessing.xcframework` from the `text-processing-rs` 0.3.4 release. SwiftPM verifies the downloaded archive against the SHA-256 checksum in FluidAudio's package manifest. To check a downloaded copy, compare its checksum with that manifest.

```bash
shasum -a 256 NemoTextProcessing.xcframework.zip
```

### ASR Models

Models are user-provisioned in your selected model library folder (Settings > Models). You can verify integrity of all compiled bundles:

```bash
find <your-model-library-folder> -name "*.mlmodelc" -exec shasum -a 256 {} \;
```

## Reporting Security Issues

If you discover a security vulnerability:

1. **DO NOT** open a public GitHub issue
2. Use GitHub's **Security Advisories** feature:
   - Go to the repository → Security → Advisories → "Report a vulnerability"
3. Include reproduction steps and impact assessment

We will acknowledge receipt within 48 hours and provide a timeline for the fix.

---

Last updated: May 9, 2026
