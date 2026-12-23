# VoiceNote

A lightweight macOS menu-bar audio recorder that appends multiple pause/resume clips into a single WAV file without stealing window focus. Built for handing raw audio directly to multimodal AI agents (Gemini, Codex) and recording lossless 48 kHz / 24-bit studio takes.

```text
Tap Right ⌘+⇧  ──▶  Appends to ~/voice-notes/latest.wav  ──▶  2× Right ⌘+⇧  ──▶  Copies .wav file for ⌘V
```

## Controls

| Gesture | Action |
| --- | --- |
| **Single tap `Right ⌘ + Right ⇧`** | Start, pause, or resume appending into the current `.wav` |
| **Double-tap `Right ⌘ + Right ⇧`** | Seal the current `.wav` and copy the file to the macOS clipboard (`⌘V` attaches it directly in apps like T3 Code) |

- Pressing any regular key or mouse button while holding the modifiers cancels the chord (`Right ⌘+⇧+Z` never misfires).
- `Right ⌥` and all left-side modifiers are excluded so dictation hotkeys like Superwhisper stay untouched.
- Pausing stops `AVCaptureSession` completely (releasing the mic so Bluetooth/headphone playback stays full quality) and flushes a valid 44-byte RIFF/WAVE header immediately.
- Resuming appends a 250 ms silence gap before the next segment.
- Uses custom synthesized cues (rising fifth on start, mirror falling fifth on pause, 3-note crystal triad on finish & copy, muted low double-knock on error/discard) rather than macOS system alert sounds.

## Recording Modes

Switch modes from the menu bar or CLI:

| Mode | Format | Destination | Menu bar (idle) |
| --- | --- | --- | --- |
| **Voice Note** | 16 kHz · 16-bit mono WAV (~1.9 MB/min) | `~/voice-notes/` (`latest.wav`) | Minimal mic icon |
| **Studio Script** | 48 kHz · 24-bit mono WAV (~8.6 MB/min) | `~/voice-notes/scripts/` (`scripts/latest.wav`) | Short active mic name (green = external, amber = `Built-in`, red = pinned mic unplugged) |

In Studio mode, CoreAudio listens for hardware plug/unplug events and default input changes in real time. You can follow macOS System Default or pin a specific microphone from **Input Microphone** in the menu bar.

## Install (macOS 14+)

Requires Swift 6 / Xcode Command Line Tools.

```bash
git clone https://github.com/skyerus/voice-note.git
cd voice-note
./install.sh
```

`install.sh` builds a release `.app` bundle at `~/Applications/VoiceNote.app` (signed with your local Developer ID / Apple Development identity if present so macOS permissions persist across rebuilds), links `~/.local/bin/voice-note`, and installs a LaunchAgent so it runs at login.

### Permissions

1. **Microphone** — prompted on first start.
2. **Input Monitoring** — click the menu-bar mic icon → **Grant Input Monitoring for Right ⌘+⇧…** → enable **VoiceNote** (then click **Relaunch VoiceNote** if needed).

## CLI

```bash
voice-note status            # JSON state (mode, mic, duration, permissions)
voice-note latest            # Resolved path to latest Voice Note WAV
voice-note latest --studio   # Resolved path to latest Studio Script WAV
voice-note toggle            # Start / pause / resume
voice-note finish            # Seal current recording and copy .wav to clipboard
voice-note studio            # Switch to Studio mode (48 kHz / 24-bit)
voice-note voicenote         # Switch to Voice Note mode (16 kHz / 16-bit)
voice-note list [--studio]   # List recorded WAV files
```

## Tests

```bash
swift test
```

Covers the `Right ⌘ + Right ⇧` single/double-tap state machine, multi-segment 16-bit and 24-bit WAV writing (verified with `/usr/bin/afinfo`), symlink separation, and short mic labels.
