# Signed-app workflow verification

## Scope

Syllivra is a live-subtitles app: system-audio capture, on-device Nemotron
recognition, an optional MADLAD-400-3B translation, saved transcripts and
export. Press-to-talk dictation, transcript summaries, the other recognition and
translation engines and the dictation-era release quality gate were removed. Items for those
features are not part of this checklist. Earlier versions of this file recorded
status, test counts and build evidence for the pre-reduction code. Those records
do not describe this source and were removed; git history keeps them.

Release readiness does not authorize publication: no push, Pages deployment,
release, tag or appcast update is implied by a passing checklist. Bind every
result to the tested revision/build, hardware, OS, toolchain and model assets.
Results from another Mac or an older revision are not evidence for the current
one.

## Release steps and automatic checks

- `scripts/release.sh <version>` requires a clean tree, builds with
  `scripts/caption-quality.sh` (the caption quality gate below), builds with
  `./build-app.sh --notarize`, runs `scripts/verify-release.sh`, requires a
  completed GUI `--selftest`, signs the archive, writes and validates the
  appcast and only then creates the tag. It needs
  `SYLLIVRA_RELEASE_FIXTURES` and the installed Nemotron model; there is no skip
  switch.
- CI (`.github/workflows/macos.yml`) runs the release Swift tests, the caption
  quality gate and benchmark evidence Python tests (no models or audio), an app build, the signature check, `--selftest`,
  `scripts/verify-release.sh` and `scripts/caption-matrix.sh --check-only`.
- Unit tests, `--selftest` and the signature checks do not establish recognition
  accuracy, device behaviour, installation or Sparkle updating. Everything those
  tests cannot show stays **not verified** until it is observed on a device.

## Caption quality gate

`scripts/release.sh` runs [caption-quality.sh](../scripts/caption-quality.sh)
before it builds. It measures the shipped Nemotron model (1120 ms chunks)
with [caption-matrix.sh](../scripts/caption-matrix.sh) on a local, reviewed
fixture corpus and fails the release if
[docs/benchmarks/caption-quality.json](benchmarks/caption-quality.json) is
violated. It restores the caption half of the earlier quality gate; the
dictation half stays removed.

```sh
SYLLIVRA_RELEASE_FIXTURES=/absolute/verified-fixtures scripts/caption-quality.sh
# Re-check the logs of a finished run without measuring:
SYLLIVRA_RELEASE_FIXTURES=/absolute/verified-fixtures scripts/caption-quality.sh --verify-only
```

Prerequisites: clean tree, the Nemotron model installed (the run never
downloads), fixtures outside the repository with a `manifest.json` whose clips
have reviewed `expectedText`, `expectedLanguages` and `categories`
(`english`, `german`, `mixed`, `noise`, `technical` all covered; at least 4
clips). Evidence goes to `build/release-quality/` (`SYLLIVRA_RELEASE_QUALITY_OUT`),
`captions-1120.log` plus `summary.jsonl`. A different policy file
can be selected with `SYLLIVRA_RELEASE_POLICY` to tighten the gate.

Evidence is fresh only if it comes from a clean checkout of the exact commit
being released, the fixtures, manifest and model files are byte-identical to
the ones now on disk and the hardware, OS build and toolchain are those of the
Mac running the release. Any new commit, model update, fixture edit or OS update
means measuring again. A failure prints one `FATAL: caption quality gate
failed: 1120ms/<clip>: <metric> <value> exceeds <limit>` line per violation, or
names the missing or stale evidence. Details, thresholds and what the gate does
not cover: [docs/benchmarks/README.md](benchmarks/README.md).

## Release observations

The gates below name the behaviour that automated tests cannot show. Each is
**not verified** until someone has observed it on a real build.

| Named gate | Required observation |
| --- | --- |
| STOP-ADMISSION | During native drain/stopping, Start, the setup trial and other conflicting capture/model work cannot admit a new session; delayed callbacks cannot repaint or start capture. |
| CAPTURE-ROOT-STORAGE | With disposable roots, race queued writes, save, refresh, retranslation and deletion against root changes; operations stay bound to their captured library/session and cannot publish into another root. A different bundle ID alone does not isolate the fixed transcript root. |
| HISTORY-TRANSLATION | Final translations patch their original committed rows, including rows outside the latest-50 display; target/session changes cannot relabel old translations. While reviewing history, updates do not scroll the reader; Jump to latest resumes follow. |
| SAVE-OVER-50 | Save a session with more than 50 committed lines and pending final translations; every committed line at the save action survives, the latest-50 display cap does not truncate storage, and the saved session opens. Check failure, clear/restart and session/root races without a false success. |
| DELETE-COUNTS | Force single and bulk deletion failures in disposable storage; report actual successful/failed counts, refresh from disk and never claim that failed deletion preserved or removed a transcript without checking. |
| MODEL-RECOVERY | Missing or partial Nemotron and MADLAD downloads stay visibly unavailable with repair actions (Resume, Remove, Delete under Old model files); a failed or cancelled download never marks a model ready. |
| PRESETS-LOCALIZATION-ACCESSIBILITY | Bubble presets and settings show the real state; check minimum/760/980-point widths, de/en/fr/es/ja, light/dark, VoiceOver, keyboard, Increased Contrast and Reduce Motion. Verify the actual system microphone prompt and its localized explanation, including denial and recovery. |
| NATURAL-SPEECH-QUALITY | Recognition and translation quality on authorized natural recordings with reviewed source and target references and recorded provenance or consent, measured with installed models. Not covered by any automated test. |
| DEVICE-UPGRADE | macOS 26 and 27 Bluetooth switching, sleep/wake and previous-release upgrade preserve data and give truthful recovery. Unavailable combinations must be recorded explicitly. |

## Signed-app and device observations

Use a local build (`./build-app.sh`) for local
checks and the notarized app from the actual release DMG for installation and
update checks. Record the source revision, bundle version/build, macOS version,
hardware, installed models and each outcome.

| Workflow | Required observation |
| --- | --- |
| Fresh installation | DMG opens, Applications installation launches, setup offers the Nemotron download and explains the required permission |
| Permission denial/recovery | Setup trial explains Screen & System Audio Recording failure; returning from System Settings and retrying succeeds. With Include my microphone on, the same for Microphone |
| Captions | Start and stop from the menu, the shortcut and Settings; the bubble shows interim and final text from a video with speech |
| Speech model upgrade | An existing 1120 ms install (`encoder.mlmodelc` + marker) starts captions with no download, also with `encoder_v2.mlmodelc` beside it, which is listed under Old model files. An install with only the old 2240 ms model shows a Download control; after it, captions start, and the 2240 ms folder appears under Old model files |
| Translation | With MADLAD installed, whole-sentence and Realtime translation show below the original; stale previews never overwrite final translations; saved transcripts keep the final translation |
| Caption clear/restart | Clear the bubble during continuous speech and during a pause; new speech appears without restarting captioning |
| Caption history | Scroll up while speech continues and translations arrive; the visible row stays in place; Jump to latest and manually reaching the bottom resume following; check the 50-row history limit and clearing |
| Realtime power/load | On a laptop, enable/disable Low Power Mode during a session; repeat under sustained load; interim translations update less frequently, original captions continue, final translations complete |
| Speaker labels | With the Speaker identification model installed, labels appear for two people taking turns; overlap is marked, not separated; overload turns labels off without stopping captions |
| Transcripts and export | Save, search, rename, delete and retention; SRT, WebVTT, Markdown and text export open in a player or editor with the expected text, translation and speaker labels |
| Command line and URL scheme | `Syllivra --list`, `--export`, `--start`, `--stop`, `--toggle`, `--copy` and the `saiity://` verbs act on the running app |
| Models page | Delete one model, Remove All, Interrupted downloads and Old model files behave as labelled and update the sizes shown |
| Devices and sleep | Change input devices and sleep/wake; capture resumes or gives a recovery action rather than silently stalling |
| Appearance and displays | All presets work in light/dark, increased contrast and reduced motion; bubbles stay visible after disconnecting an external display |
| Keyboard and accessibility | Tab/Shift-Tab, Space, Escape, standard editing shortcuts and VoiceOver reach setup and settings controls |
| Upgrade | Sparkle installs the offered notarized version; models, shortcuts, style and saved transcripts survive |

At minimum verify macOS 26 and 27 on Apple Silicon, including the M4 MacBook Air
that previously reproduced crashes. Mark unavailable combinations **not tested**.
Keep recordings and transcripts outside Git; diagnostics should contain timings
and error summaries rather than conversation content.

For broader speech validation, provide an authorized natural-speech corpus with
reviewed reference transcripts and recorded provenance/license or consent.
Include accented speech, quiet/fast speech, proper names and numbers,
within-sentence language switches, competing noise/music, silence followed by
speech, long continuous speech and two-person turn taking/overlap. Speaker
labels may identify turns; overlapping words cannot be separated. Bluetooth
switching and sleep/wake require actual device checks, not merely a recording
played through a model.

`scripts/caption-matrix.sh` can measure these fixtures (the release gate uses a reviewed, bounded set; see above). Run translation off/on with installed models, one after another. Never download
a model silently or treat synthesized fixtures as evidence of natural-speech
accuracy. Record every unavailable combination as **not tested**, and keep
device results separate from mocked tests and local model measurements.
