# Benchmarks

The only supported benchmark is the file-fed live-caption benchmark,
`scripts/caption-matrix.sh`. It is a manual measurement. No release step runs it
and no result blocks a release. The release quality gate
(`quality-matrix.sh`, `model-matrix.sh`, `verify-quality.py`,
`release-quality.json`), the dictation pipeline benchmarks and the other
engines' harnesses were removed when the app was reduced to live subtitles.
The notes in [Historical notes](#historical-notes) are kept only as dated
records.

## Caption benchmark

It streams local WAV files through the Nemotron caption backend at the pace of
real time (or faster), the way the app feeds captions, and records time to the
first interim and first final caption, backlog, dropped audio, real-time factor
and physical memory. It can also run MADLAD translation beside recognition. It
never downloads model weights: a missing Nemotron tier or MADLAD install fails
the run.

Keep recordings outside the repository.

### Fixture directory

- 1 to 12 WAV files, mono Float32, 16 kHz, longer than 0 and at most 60 seconds.
- A `manifest.json` beside them (the script refuses to run without one).

```json
{
  "fixtures": [
    {
      "audio": "clip.wav",
      "expectedText": "Reference transcript.",
      "expectedLanguages": ["en"],
      "maxWER": 0.25,
      "expectedTranslations": {
        "de": { "text": "Referenzübersetzung.", "reviewed": true }
      }
    }
  ]
}
```

Only `audio` is required, and the file name must be unique in the manifest.
`expectedText` adds WER, CER and missing-word counts. `maxWER` (0 to 1) fails the
run when a clip exceeds it. `expectedLanguages` checks the ordered language
sequence of the output. `expectedTranslations` is keyed by target language;
`reviewed` must be `true`, and optional `alternatives` (at most eight distinct
strings) are scored as separate complete references. `scoring`
(`language`, `wordUnit: "natural-language"`, `normalization: "nfc-grapheme-v1"`)
selects language-aware word and grapheme scoring. The fields are defined in
`Sources/sAiity/CaptionBenchmarking.swift`.

### Run

```sh
SAIITY_CAPTION_BENCHMARK_DIR=/absolute/fixtures scripts/caption-matrix.sh
```

| Variable | Meaning | Default |
| --- | --- | --- |
| `SAIITY_CAPTION_BENCHMARK_DIR` | fixture directory (required) | none |
| `SAIITY_CAPTION_BENCHMARK_CHUNK_MS` | Nemotron tier, `1120` or `2240`; the tier must be installed | `2240` |
| `SAIITY_CAPTION_BENCHMARK_RUNS` | warm repetitions per clip, 1 to 10 | `3` |
| `SAIITY_CAPTION_BENCHMARK_REALTIME` | `1` paces audio at real time (200 ms steps), `0` feeds it as fast as possible | `1` |
| `SAIITY_CAPTION_BENCHMARK_MODELS` | `nemotron` is the only accepted value | `nemotron` |
| `SAIITY_CAPTION_BENCHMARK_TRANSLATION` | `off` or `madlad` | `off` |
| `SAIITY_CAPTION_BENCHMARK_TARGET` | target language when translation is on | `de` |
| `SAIITY_CAPTION_MATRIX_OUT` | report directory | `build/caption-matrix` |
| `SAIITY_CAPTION_MATRIX_REQUIRE_MACOS27` | `1` requires macOS 27 on Apple Silicon | unset |
| `SAIITY_BENCHMARK_INCLUDE_TEXT` | `1` writes transcript text to the log; leave unset for shared reports | unset |

Run one tier per invocation; run both tiers and translation off/on one after
another, not at the same time. Do not compare cold preparation with warm live
streaming; the log records them as separate phases (`cold_prepare`,
`warm_live_stream`).

With `SAIITY_CAPTION_BENCHMARK_TRANSLATION=madlad`:

- MADLAD must be installed.
- `build/Syllivra.app` must exist, from `./build-app.sh`. The script runs
  `swift test --list-tests` once, then `scripts/stage-mlx-metallib.sh` to copy
  MLX's Metal library into the test bundle, and runs the test with
  `--skip-build`.
- Every fixture needs a reviewed `expectedTranslations` entry for the target.
- Translation runs through the same serialized gate and four-request bound as
  the app. Records include skipped translations, native failures, gate wait and
  drain time.

`scripts/caption-matrix.sh --check-only` prints the macOS version, architecture
and developer directory and exits; CI runs it. `--help` prints the usage text.

### Output

- `<out>/caption-matrix-<UTC time>.log` and `.meta` (date, macOS, architecture,
  hardware model, memory, fixture directory, WAV count, tier, runs, realtime
  flag, models, translation), plus `latest.log` and `latest.meta`.
- The log has one `SAIITY_CAPTION_BENCHMARK {json}` line per measurement. The
  script fails if there are none, or if a `cold_prepare` or `warm_live_stream`
  record is missing.
- A final `SAIITY_BENCHMARK_EVIDENCE {json}` line from
  `scripts/benchmark_evidence.py` holds SHA-256 hashes of every WAV, the
  manifest and the complete model files, plus hardware, macOS build, Xcode
  toolchain and the benchmark settings. It contains no transcript text. The
  script computes it before and after the run and fails if the fixtures or
  models changed during measurement.

To fingerprint a corpus without running the benchmark:

```sh
python3 scripts/benchmark_evidence.py /absolute/fixtures --profile captions
```

(`--model-root` defaults to `~/Library/Application Support/de.aiity.saiity/Models`.)
`python3 Tests/benchmark_evidence_test.py` checks this script and runs in CI.

Read results the same way every time: same fixtures, same tier, same settings,
same Mac. Reports without verified references cannot establish accuracy.
Process footprint excludes memory held by system services and is not total
model memory. Real microphone recordings, device switching and sleep/wake
cannot be covered by a file-fed run; see the
[release checklist](../release-checklist.md).

### Speaker identification

The opt-in test `CaptionSpeakerTests.installedModel` needs the Speaker
identification model installed and `SAIITY_SPEAKER_BENCHMARK_DIR` pointing to a
directory with `speakers.wav` (16 kHz mono PCM, at most 60 seconds) and
`speakers.json` (a `turns` array of `start`, `end`, `speaker`, `overlapping`).
Reference speaker names need not match the model's anonymous numbers. It has no
published result in this repository.

```sh
SAIITY_SPEAKER_BENCHMARK_DIR=/absolute/speaker-fixtures \
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
xcrun swift test -c release -Xswiftc -enable-testing -Xswiftc -DSAIITY_TEST_HOOKS \
  --filter CaptionSpeakerTests.installedModel
```

## Historical notes

Everything below is a dated record from before the app was reduced to live
subtitles. It was measured on other revisions and hardware and has not been
re-run on this source. Most of the original log covered features, models and
scripts that no longer exist: press-to-talk dictation and its cleanup
pipeline, Whisper, Qwen3-ASR, Granite and Parakeet recognition, Hy-MT2,
TranslateGemma and local-LLM translation, transcript summaries and the release
quality gate. That material was removed from this file; `git log -- docs/benchmarks/README.md`
and the `v2.7.0` tag keep it.

### Nemotron tiers, 3 October 2026

Baseline `9c8c91e` on `main`, Mac mini M1 / 16 GB, macOS 27.0, Xcode 27.0. Five
fixtures (German, English, mixed speech, noise, technical wording) were paced in
real time, three repetitions each, translation off, no weights fetched.

| Cohort | First interim text p50 | Recognition RTF p50 | Process footprint p50 | Worst WER | Dropped audio |
| --- | --- | --- | --- | --- | --- |
| Balanced (2240 ms) before | 2.425 s | 0.046 | 76.4 MiB | 0.091 | 0 s |
| Balanced (2240 ms) after | 2.432 s | 0.045 | 65.2 MiB | 0.091 | 0 s |
| Realtime (1120 ms) after | 1.586 s | 0.258 | 1365.3 MiB | 0.091 | 0 s |

In that fixture set the 1120 ms tier reached first text about 35% sooner, with
materially more compute and process memory. These are observed tier trade-offs
for three warm observations per clip, not a production tail estimate, not an
improvement to Nemotron and not a general subsecond promise.

### Other dated notes

- 10 October 2026: a text-span helper microbenchmark (50 warm repetitions per
  canned text, Apple M4 / 16 GB / macOS 27.0.1) measured p95 below 1 ms for every
  case. It involved no audio, recognition or translation and says nothing about
  speech accuracy.
- Speaker labels (2 October 2026): the implementation uses FluidAudio's LS-EEND
  DIHARD III model with a bounded CPU queue. No diarization accuracy or latency
  claim was ever established; real speaker weights and multi-person audio were
  not installed when the notes were written.
- The 12-cohort natural-speech language evidence contract (9 October 2026) was
  part of the removed quality gate. The natural-speech cohorts stayed
  **UNVERIFIED**.
