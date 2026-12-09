# Syllivra

For compatibility, the app keeps its existing bundle identifier, local data/model directories and `saiity://` links. The Swift modules, source directories and internal names use Syllivra, as do new app bundles and downloads.

When upgrading from an older version installed from the DMG, quit it and replace its app bundle with Syllivra. Keep only one installed copy; removing the old app bundle does not remove the separately stored settings, models or transcripts.

Live subtitles for whatever your Mac is playing.

Syllivra is a macOS menu-bar app. It listens to system audio, recognises the speech with an on-device model, and shows the text in a floating caption bubble. It can translate the captions on the Mac and save sessions as searchable transcripts that export to SRT, WebVTT, Markdown or plain text.

No account and no API key. Audio is not uploaded: recognition and translation run on the Mac.

This README describes the source on the `slim-captions` branch, where the app was reduced to live subtitles. The published release may still contain features that are not described here, see [Release](#release).

## Requirements

- macOS 26 or later (`LSMinimumSystemVersion` and `Package.swift`).
- Apple Silicon. The models run through CoreML and MLX; the repository does not enforce this with a check.
- Free disk space for the models you download: Nemotron is about 664 MB, MADLAD-400-3B about 1.86 GB. The app checks free space before a download starts.

## Install

Download the DMG or ZIP from the [Release downloads](#release) and drag Syllivra to Applications. The app has no Dock icon; it lives in the menu bar. The Sparkle update feed is listed in the same section.

## First run

Setup is one screen. Press **Turn On Captions**: Syllivra asks macOS for **Screen & System Audio Recording** and downloads the speech model (about 664 MB, from Hugging Face) at the same time, then starts captions by itself. macOS has no audio-only permission for capturing what the Mac plays, so the prompt sounds broader than what the app does. If macOS asks you to quit and reopen the app, setup continues where it stopped. The same screen asks whether to check for updates automatically (off until you choose it, about once a day).

You can open setup again from Settings → General → **Run Setup Again…**.

The **Microphone** permission is not part of setup. macOS asks for it only when you turn on **Include my microphone** (see below).

## Using captions

- Start and stop captions from the menu-bar item, with the global shortcut, or from Settings → Captions.
- The caption bubble floats above other windows. Drag its edge to change the width and drag it to move it; **Reset Position** puts it back. By default clicks pass through the bubble to what is underneath (**Let clicks pass through the bubble**); only its top strip can then be dragged.
- Appearance presets are Minimal, Balanced, Readable and Liquid Glass, with a text size slider and a transparent-background option.
- The bubble shows the latest 50 lines. Scrolling up pauses following; **Jump to latest** resumes. **Show captions on screen** can be turned off to keep recognition and transcripts running with nothing on screen.
- Recognition decodes in 1120 ms chunks and shows words about a second after they are spoken. There is one speech model and no speed setting.
- Recognition language is detected automatically. The app does not declare a list of supported spoken languages, and detection does not guarantee equal quality in every language.

Under **Advanced** on the Captions page:

- **Listen to**: everything the Mac plays, or one running app.
- **Include my microphone**: mixes your own voice into recognition, for calls, where system audio carries only the other side. Off by default.
- **Identify speakers**: labels voices in captions and transcripts (up to 10 speakers; overlapping voices are marked, not separated). Needs a separate **Speaker identification** model download from the Models page. Off by default; applies from the next session.
- **End a sentence on a pause**, with an adjustable pause length.
- **Vocabulary**: up to 50 names and terms to spell your way, and explicit whole-phrase corrections (heard text and its replacement). Nothing is learned automatically.
- **Announce captions to VoiceOver**.

## Translation

Pick a language under **Translate to** on the Captions page. Translation uses MADLAD-400-3B on MLX, a separate download of about 1.86 GB from the Models page. The picker lists MADLAD's target languages (roughly 450); it is a target list, not a promise of equal quality in every language.

- **Translation timing**: **Whole sentences** translates when a sentence ends. **Realtime** translates interim words as the sentence grows and may change them; saved transcripts keep only the final translation.
- **Show translation on screen** controls whether the translation appears below the original.
- When translation falls behind, some lines stay untranslated and the Captions page says so. The original caption is not delayed.

Saved sessions can be translated again later from the Transcripts page.

## Transcripts and export

**Save transcripts of sessions** (Settings → Transcripts) is off by default. When on, each captioned session is stored on this Mac with its translation and speaker labels. **Keep transcripts** can delete sessions after 7, 30 or 90 days; choosing a shorter period deletes older sessions immediately after a confirmation. The Transcripts page offers search across all sessions, renaming, deletion and export to SRT, WebVTT, Markdown or plain text. In the bubble, **Save** stores all committed lines of the running session, including lines beyond the latest 50 that are displayed.

Sessions are stored under `~/Library/Application Support/de.aiity.saiity/Sessions`, one directory per session with `meta.json` and `segments.jsonl`. Audio is not saved.

## Hotkeys

Global shortcuts use Carbon hot keys and need no extra permission. Each one can be changed or cleared under Settings → Captions. A shortcut needs at least one of Control, Option or Command.

| Action | Default |
| --- | --- |
| Start or stop captions | ⌥⌘C |
| Show or hide the caption bubble | ⌥⌘B |
| Show the last few captions | ⌥⌘R |
| Clear the caption | ⌥⌘X |
| Copy the current caption | none |

## Command line and URL scheme

The executable inside the app bundle accepts these options:

    Syllivra --version
    Syllivra --list
    Syllivra --export srt|vtt|md|txt [sessionId]
    Syllivra --toggle | --start | --stop | --copy
    Syllivra --selftest [seconds]

- `--version` prints the version and build. `--list` prints saved sessions (id, start time, locale, line count).
- `--export` prints one session to standard output in the given format; `txt` is the default and also the fallback for an unknown format. Without an id it exports the most recent session. It exits 1 if there is no such session.
- `--toggle`, `--start`, `--stop` and `--copy` are passed to the running app through the URL scheme (and start the app if it is not running). `--start` does nothing while captions run, and `--stop` does nothing while idle.
- `--selftest` launches the app, checks that its window appears, and exits (see [Build from source](#build-from-source-and-tests)).
- Any other `--` option prints a usage line and exits 2.

The `saiity://` scheme accepts the verbs `toggle`, `start`, `stop`, `copy`, `copyall` (the whole running session), `bubble`, `recent` and `preview`, for example from Shortcuts' Open URL action or a script: `open saiity://start`.

## Privacy

- System audio is captured with ScreenCaptureKit, gated by the Screen & System Audio Recording permission. Syllivra's own audio is excluded from the capture.
- The microphone is opened only while **Include my microphone** is on. The usage description in `Info.plist` and the audio-input entitlement exist for that setting alone. There is no camera access.
- Recognition, translation, speaker labels and transcripts run on the Mac. Audio is not written to disk.
- Network access, as far as the app's own code goes: model downloads from huggingface.co (Nemotron, MADLAD-400-3B and the speaker-identification model), started by a Download button in Setup, Captions or Models, or by a session that needs a model that is missing (the code downloads Nemotron and MADLAD in that case), and Sparkle update checks against the feed `https://enrzh.github.io/sAiity/appcast.xml`. Automatic update checks are off until you choose them; **Check for Updates…** in the menu checks on request. The app code contains no other network calls. The Nemotron and speaker-identification downloads are made by the FluidAudio library; the MADLAD download is made by the app's own `HubFileDownloader` (`Vendor/MADLADKit/HubFileDownloader.swift`).
- Diagnostics (Settings → General → **Save Diagnostics…**) write a text file with timings and settings for bug reports, without your words.

Data lives under `~/Library/Application Support/de.aiity.saiity/`: `Models/` for downloaded weights and `Sessions/` for transcripts. Settings → Models can delete each model, all models, interrupted downloads and old model files (see Troubleshooting).

## Models

| Model | Use | Download | Terms shown in the app |
| --- | --- | --- | --- |
| NVIDIA Nemotron multilingual streaming (1120 ms chunks) | Recognition, via FluidAudio on CoreML | about 664 MB, huggingface.co/FluidInference | NVIDIA Open Model License |
| MADLAD-400-3B (int4) | Translation, on MLX | about 1.86 GB, huggingface.co/aufklarer | Apache-2.0 (Google MADLAD-400) |
| Speaker identification (LS-EEND, DIHARD III variant) | Optional speaker labels | no size declared, downloaded by FluidAudio from Hugging Face | not shown in the app |

The app does not ship model weights. Downloads are staged; they can be cancelled and interrupted ones resumed or removed from the Models page.

## Build from source and tests

The app is assembled as a signed bundle because macOS permissions are bound to the application identity, not to a bare SwiftPM executable. Full Xcode and its Metal Toolchain are required (`xcodebuild -downloadComponent MetalToolchain`); the scripts use `/Applications/Xcode.app/Contents/Developer` unless `DEVELOPER_DIR` is set and do not change `xcode-select`. Use a full git checkout, not a shallow clone: the version comes from `git describe --tags` and the build number from `git rev-list --count HEAD`, and a depth-1 clone is read as an unstamped bundle.

    ./build-app.sh
    ./build-app.sh --install
    ./build-app.sh --notarize

| Command | Signature | For |
| --- | --- | --- |
| `./build-app.sh` | Developer ID if available, else Apple Development, else ad-hoc | local builds, CI verification |
| `./build-app.sh --notarize` | requires Developer ID and a stored notarytool profile | a release |

`--install` copies the built app to `/Applications`. `scripts/verify-release.sh [app] [version]` rejects a bundle whose executable contains test-only code and checks version stamp, bundled Metal library and signature; it does not prove notarization.

To check that a bundle really launches (real `NSApplication`, real `AppDelegate`, one run-loop turn, a window the window server agrees exists):

    build/Syllivra.app/Contents/MacOS/Syllivra --selftest

It exits 0 on success, 1 if a check failed and 70 if the launch never finished. Over a plain ssh session, where there is no window server, it reports a skip and exits 0. The test presents each bubble preset, clears and resumes caption content, and lays out the setup trial. It captures no audio.

Tests:

    DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}" xcrun swift test -c release -Xswiftc -enable-testing
    python3 Tests/benchmark_evidence_test.py

This is the command CI runs (`.github/workflows/macos.yml`), followed by an app build, `--selftest`, `scripts/verify-release.sh` and `scripts/caption-matrix.sh --check-only`. Tests that load real models are opt-in and skipped by default, for example `SYLLIVRA_MADLAD_SMOKE=1 … --filter MADLADRealModelTests` (needs MADLAD installed and the Metal library, see Troubleshooting).

`scripts/release.sh <version>` builds, notarizes, verifies, runs `--selftest` and writes the signed Sparkle appcast entry; it requires a clean working tree. `scripts/make-dmg.sh` and `scripts/make-local-dmg.sh` build the disk image.

## Benchmarks

`scripts/caption-matrix.sh` measures live-caption behaviour with local audio files: time to the first interim and first final caption, backlog, dropped audio and real-time factor. `scripts/caption-quality.sh` runs it on the shipped speech model and checks the result against `docs/benchmarks/caption-quality.json`; `scripts/release.sh` runs that gate before it builds, so a release needs a verified fixture set (`SYLLIVRA_RELEASE_FIXTURES`). It never downloads model weights; a missing model fails the run. See [docs/benchmarks/README.md](docs/benchmarks/README.md).

Keep recordings outside the repository. The fixture directory holds 1 to 12 mono Float32 16 kHz WAV files of at most 60 seconds each, and a `manifest.json`:

```json
{
  "fixtures": [
    {
      "audio": "clip.wav",
      "expectedText": "Reference transcript.",
      "expectedLanguages": ["en"],
      "maxWER": 0.25
    }
  ]
}
```

Only `audio` is required per entry. `expectedText` adds WER, CER and missing-word counts; `maxWER` (0 to 1) fails the run when exceeded; `expectedLanguages` checks the language sequence of the output.

    SYLLIVRA_CAPTION_BENCHMARK_DIR=/absolute/fixtures scripts/caption-matrix.sh

| Variable | Meaning | Default |
| --- | --- | --- |
| `SYLLIVRA_CAPTION_BENCHMARK_DIR` | fixture directory (required) | none |
| `SYLLIVRA_CAPTION_BENCHMARK_CHUNK_MS` | Nemotron chunk size; only `1120`, the shipped model, is accepted (it must be installed) | `1120` |
| `SYLLIVRA_CAPTION_BENCHMARK_RUNS` | warm repetitions, 1 to 10 | `3` |
| `SYLLIVRA_CAPTION_BENCHMARK_REALTIME` | `1` feeds audio at real-time pace, `0` as fast as possible | `1` |
| `SYLLIVRA_CAPTION_BENCHMARK_MODELS` | `nemotron` (the only value) | `nemotron` |
| `SYLLIVRA_CAPTION_BENCHMARK_TRANSLATION` | `off` or `madlad` | `off` |
| `SYLLIVRA_CAPTION_BENCHMARK_TARGET` | target language when translation is on | `de` |
| `SYLLIVRA_CAPTION_MATRIX_OUT` | report directory | `build/caption-matrix` |
| `SYLLIVRA_CAPTION_MATRIX_REQUIRE_MACOS27` | `1` requires macOS 27 on Apple Silicon | unset |
| `SYLLIVRA_BENCHMARK_INCLUDE_TEXT` | `1` writes transcript text to the log | unset |

With `madlad`, MADLAD must be installed, every fixture needs a manifest entry `expectedTranslations` for the target (`{"<target>": {"text": "...", "reviewed": true}}`), and `build/Syllivra.app` must exist so the script can stage the Metal library. The script writes `caption-matrix-<time>.log` and `.meta` plus `latest.log` and `latest.meta` to the report directory. The log holds one `SYLLIVRA_CAPTION_BENCHMARK` JSON line per measurement and a `SYLLIVRA_BENCHMARK_EVIDENCE` line with hashes of the fixtures, models and hardware (`scripts/benchmark_evidence.py`). `scripts/caption-matrix.sh --check-only` only reports the OS, architecture and developer directory.

## Troubleshooting

- **No captions, or the status stays idle after Start.** Open Settings → General and check Screen & System Audio Recording. macOS shows its prompt once; later requests open System Settings. A list entry left by an older copy of the app can look enabled while belonging to another signature; running setup again re-requests access for this build.
- **A Download button on the Captions page.** The speech model is not installed, or is incomplete. Download it from the Captions or Models page. An install that only has the removed 2240 ms "Balanced" model needs this download once, as does a 1120 ms folder that is missing a file the model loads (for example `encoder.mlmodelc`, which a test build replaced with `encoder_v2.mlmodelc`); the download fetches only the missing files. Start fetches it too and shows "Downloading speech model…" in the status; a complete model is never re-checked online.
- **Not enough free space.** The app compares the advertised model size with free disk space before it downloads.
- **An interrupted download.** The Models page lists it with **Resume** and **Remove**, and **Interrupted downloads → Clear…** removes all of them; inside a complete model it removes only the leftover `.partial` files of a transfer, never the model.
- **Old model files.** If the models folder holds files that no current model owns, such as downloads of engines removed from the app, the removed 2240 ms speech model, or the `encoder_v2.mlmodelc` and `encoder-v2` folder a test build on FluidAudio 0.18.6 fetched, the Models page shows an **Old model files** row with **Delete…**. These are not used by the app.
- **No translation.** Check that the MADLAD download is complete on the Models page. When translation falls behind, lines are left untranslated and the Captions page says so.
- **No speaker labels.** **Identify speakers** applies from the next session and needs the Speaker identification model.
- **Tests abort with "Failed to load the default metallib".** MLX needs its compiled Metal library, which `swift test` does not stage. Run `./build-app.sh`, then `scripts/stage-mlx-metallib.sh` (`--check` prints the paths). The default target is `.build/out/Products/Release/SyllivraTests.xctest`; set `SYLLIVRA_TEST_BUNDLE` to use another one. Run it again after every test rebuild, because SwiftPM clears the staged files. `scripts/caption-matrix.sh` does this itself for `madlad` runs.
- **Bug reports.** Settings → General shows the version; `Syllivra --version` prints it. **Save Diagnostics…** writes timings and settings without your words.

## Layout

| Path | Responsibility |
| --- | --- |
| Sources/Syllivra/SystemAudioCapture.swift | ScreenCaptureKit capture and optional microphone mix |
| Sources/Syllivra/StreamingASRBackend.swift | Streaming recognition, partial text, pauses and sentence commits |
| Sources/Syllivra/SpeechModel.swift | The speech model's files, install check, download and backend |
| Sources/Syllivra/NemotronBackend.swift | Nemotron CoreML streaming engine |
| Sources/Syllivra/TranslationModel.swift | The translation model's asset, translator and timing |
| Sources/Syllivra/ModelRegistry.swift | Model rows, removal and old model files |
| Sources/Syllivra/Translators.swift | MADLAD translation lifecycle |
| Sources/Syllivra/TranslationRuntime.swift | Resident translator, native serialization and lifetime leases |
| Sources/Syllivra/CaptionSessionResources.swift | Caption audio delivery and pooled backend lease |
| Sources/Syllivra/OverlayWindow.swift | Caption bubble geometry and presentation |
| Sources/Syllivra/TranscriptStore.swift | Local transcript storage and retention |
| Sources/Syllivra/Export.swift | SRT, WebVTT, Markdown and text export |
| Sources/Syllivra/ModelRegistry.swift | Model catalogue, download state and removal |
| Vendor/MADLADKit | Vendored MADLAD runtime, see its README |
| Resources/Localizable.xcstrings | User-facing localization catalog (en, de, fr, es, ja) |

## Source policy

This repository is public for inspection. No license is granted to copy, modify, or redistribute the source.

The release page is the supported way to obtain the application. Security
reports can be sent through [aiity.de](https://aiity.de).

## Credits

The app uses FluidAudio (Nemotron on CoreML), the MADLAD runtime from speech-swift (vendored in `Vendor/MADLADKit` under its Apache-2.0 licence; the package itself is no longer a dependency), mlx-swift, swift-transformers and Sparkle. The build writes the licence texts of its package checkouts into the app bundle as `Credits.txt`; Settings → General → **Show Credits…** displays it. Model weights are not part of the app and carry their own terms, shown per model on the Models page.

## Release

The current signed and notarized release is [Syllivra 2.7.0](https://github.com/enrzh/sAiity/releases/tag/v2.7.0).

- [Download the DMG](https://github.com/enrzh/sAiity/releases/download/v2.7.0/Syllivra-2.7.0.dmg)
- [Download the ZIP](https://github.com/enrzh/sAiity/releases/download/v2.7.0/Syllivra-2.7.0.zip)
- [Sparkle update feed](https://enrzh.github.io/sAiity/appcast.xml)

Version 2.7.0 was published before the app was reduced to live subtitles. Its [release notes](docs/release-notes-2.7.0.md) describe features, such as press-to-talk dictation and additional recognition and translation engines, that this branch no longer contains.

Syllivra is part of the [aiity](https://aiity.de) family.
