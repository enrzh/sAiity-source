# Benchmarks

The only supported benchmark is the file-fed live-caption benchmark,
`scripts/caption-matrix.sh`. Run on its own it is a manual measurement. The
release gate `scripts/caption-quality.sh`, which `scripts/release.sh` runs
before building, wraps it and blocks a release that misses the
[caption quality policy](#caption-quality-gate). The dictation pipeline
benchmarks, the other engines' harnesses and the dictation half of the earlier
release quality gate (`quality-matrix.sh`, `model-matrix.sh`,
`verify-quality.py`, `release-quality.json`) were removed when the app was
reduced to live subtitles. The notes in [Historical notes](#historical-notes)
are kept only as dated records.

## Caption benchmark

It streams local WAV files through the Nemotron caption backend at the pace of
real time (or faster), the way the app feeds captions, and records time to the
first interim and first final caption, backlog, dropped audio, real-time factor
and physical memory. It can also run MADLAD translation beside recognition. It
never downloads model weights: a missing Nemotron or MADLAD install fails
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

Only `audio` is required, and the file name must be unique in the manifest. The release gate additionally needs `expectedText`, `expectedLanguages` and
`categories` (a list of labels such as `english`, `german`, `mixed`, `noise`,
`technical`; the Swift benchmark ignores it).
`expectedText` adds WER, CER and missing-word counts. `maxWER` (0 to 1) fails the
run when a clip exceeds it. `expectedLanguages` checks the ordered language
sequence of the output. `expectedTranslations` is keyed by target language;
`reviewed` must be `true`, and optional `alternatives` (at most eight distinct
strings) are scored as separate complete references. `scoring`
(`language`, `wordUnit: "natural-language"`, `normalization: "nfc-grapheme-v1"`)
selects language-aware word and grapheme scoring. The fields are defined in
`Tests/SyllivraTests/CaptionBenchmarking.swift` (test target only; the app does not ship it).

### Run

```sh
SYLLIVRA_CAPTION_BENCHMARK_DIR=/absolute/fixtures scripts/caption-matrix.sh
```

| Variable | Meaning | Default |
| --- | --- | --- |
| `SYLLIVRA_CAPTION_BENCHMARK_DIR` | fixture directory (required) | none |
| `SYLLIVRA_CAPTION_BENCHMARK_CHUNK_MS` | Nemotron chunk size; only `1120`, the shipped model, is accepted and it must be installed | `1120` |
| `SYLLIVRA_CAPTION_BENCHMARK_RUNS` | warm repetitions per clip, 1 to 10 | `3` |
| `SYLLIVRA_CAPTION_BENCHMARK_REALTIME` | `1` paces audio at real time (200 ms steps), `0` feeds it as fast as possible | `1` |
| `SYLLIVRA_CAPTION_BENCHMARK_MODELS` | `nemotron` is the only accepted value | `nemotron` |
| `SYLLIVRA_CAPTION_BENCHMARK_TRANSLATION` | `off` or `madlad` | `off` |
| `SYLLIVRA_CAPTION_BENCHMARK_TARGET` | target language when translation is on | `de` |
| `SYLLIVRA_CAPTION_MATRIX_OUT` | report directory | `build/caption-matrix` |
| `SYLLIVRA_CAPTION_MATRIX_REQUIRE_MACOS27` | `1` requires macOS 27 on Apple Silicon | unset |
| `SYLLIVRA_BENCHMARK_INCLUDE_TEXT` | `1` writes transcript text to the log; leave unset for shared reports | unset |

Run translation off and on one after another, not at the same time. Do not compare cold preparation with warm live
streaming; the log records them as separate phases (`cold_prepare`,
`warm_live_stream`).

With `SYLLIVRA_CAPTION_BENCHMARK_TRANSLATION=madlad`:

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
  hardware model, memory, fixture directory, WAV count, chunk size, runs, realtime
  flag, models, translation), plus `latest.log` and `latest.meta`.
- The log has one `SYLLIVRA_CAPTION_BENCHMARK {json}` line per measurement. The
  script fails if there are none, or if a `cold_prepare` or `warm_live_stream`
  record is missing.
- A final `SYLLIVRA_BENCHMARK_EVIDENCE {json}` line from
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

Read results the same way every time: same fixtures, same model, same settings,
same Mac. Reports without verified references cannot establish accuracy.
Process footprint excludes memory held by system services and is not total
model memory. Real microphone recordings, device switching and sleep/wake
cannot be covered by a file-fed run; see the
[release checklist](../release-checklist.md).

### Caption quality gate

```sh
SYLLIVRA_RELEASE_FIXTURES=/absolute/verified-fixtures scripts/caption-quality.sh
```

Steps: validate the policy and manifest (before any native work), measure the
speech model named in the policy with `caption-matrix.sh` at `minimumRuns` repetitions, real
time pacing, no translation and downloads disabled, stamp each log with the
clean Git revision and a completion marker, then run
`scripts/verify-caption-quality.py`. `--verify-only` skips measuring and checks
the existing logs. Output: `build/release-quality/captions-1120.log` and
`summary.jsonl` (`SYLLIVRA_RELEASE_QUALITY_OUT`). The policy file is
[caption-quality.json](caption-quality.json) (`SYLLIVRA_RELEASE_POLICY`).

Corpus rules (every fixture in `manifest.json`): `expectedText`,
`expectedLanguages` (known, two or more for `mixed`), optional `categories` and
`maxWER`; the corpus needs at least `minimumFixtures` clips and every
`requiredCategories` entry. A recording without a manifest entry, or the
reverse, fails.

| Policy field | Value | Meaning |
| --- | --- | --- |
| `tiers` | 1120 | the shipped speech model (1120 ms chunks); the only accepted value |
| `minimumRuns` | 5 | warm runs per clip; runs 1..N each exactly once |
| `minimumFixtures` | 4 | an empty or one-clip run cannot pass |
| `requiredCategories` | german, english, mixed, noise, technical | each covered by a clip |
| `limits.wer` | 0.25 | worst run; a clip's own `maxWER` can only tighten it |
| `limits.missingWords` | 2 | worst run |
| `limits.droppedAudioSeconds`, `limits.overloadEvents` | 0 | worst run |
| `limits.realTimeFactor` | 1.0 | p95 |
| `limits.peakBacklogSeconds` | 2.0 | p95 |
| `limits.firstVolatileSlackSeconds` | 2.5 | first interim text within the 1120 ms chunk length plus this, p95 |
| `limits.firstFinalSeconds` | 8.0 | p95 |
| `limits.finalizationSeconds` | 5.0 | p95 after stop |

Also required: `languagePreserved` on every run, a `cold_prepare` record, no
measured clip without a reference, every record carrying the same fingerprinted
configuration, and no null or non-finite metric. A missing record fails; the
Swift test itself also aborts when a clip exceeds its `maxWER`.

Freshness: the log must carry `SYLLIVRA_QUALITY_SOURCE <HEAD> clean` and end with
a `SYLLIVRA_QUALITY_COMPLETE` marker whose before/after fingerprint matches the
`SYLLIVRA_BENCHMARK_EVIDENCE` line. The verifier recomputes the corpus, model and
hardware fingerprints (`benchmark_evidence.py`) and requires them to equal the
log's. Failures read like
`FATAL: caption quality gate failed: 1120ms/en2.wav: wer 0.343 (worst run) exceeds 0.250`
or `... stale evidence: model files differ from the models now installed`;
all violations are listed, then `FATAL: caption quality gate: N violation(s)`.

`verify-caption-quality.py --records-only --manifest M logs-or-jsonl` checks the
thresholds on bare records (for analysis). It skips freshness and is never
release evidence; the release script does not use it.

Not covered: accuracy on natural speech (synthetic or TTS clips only show
regressions), translation latency or quality (MADLAD runs stay opt-in and
unmeasured by the gate), real devices, Bluetooth, sleep/wake and long sessions;
those stay on the [release checklist](../release-checklist.md). The tests are
`python3 Tests/caption_quality_test.py`.

## Historical notes

Everything below is a dated record from before the app was reduced to live
subtitles. It was measured on other revisions and hardware and has not been
re-run on this source. Most of the original log covered features, models and
scripts that no longer exist: press-to-talk dictation and its cleanup
pipeline, Whisper, Qwen3-ASR, Granite and Parakeet recognition, Hy-MT2,
TranslateGemma and local-LLM translation, transcript summaries and the release
quality gate. That material was removed from this file; `git log -- docs/benchmarks/README.md`
and the `v2.7.0` tag keep it.

### FluidAudio 0.18.6, 9 December 2026 (not adopted)

FluidAudio 0.15.5 → 0.18.6 (`encoder_v2`), 1120 ms, Apple M6 Mac mini, macOS 27,
four fixtures (two English, two German), three warm runs each, real-time
pacing, translation off, no weights fetched.

| Fixture | First interim text | Recognition RTF | WER |
| --- | --- | --- | --- |
| en1 | 1.095 s | 0.045 | 0.027 |
| en2 | 1.092 s | 0.045 | 0.343 |
| de1 | 1.097 s | 0.042 | 0.030 |
| de2 | 3.399 s | 0.041 | 0.276 |

WER is identical to 0.15.5 on the same fixtures; RTF moved from about 0.044 to
0.043, so on this Mac the new encoder did not halve compute. It would have
made every existing install download a 566 MB `encoder_v2.mlmodelc` again, so
the app stays on FluidAudio 0.15.5 (`encoder.mlmodelc`).

### Nemotron chunk sizes, 3 October 2026

Historical: the app then shipped two models, 1120 ms and 2240 ms. Only the
1120 ms model remains.

Baseline `9c8c91e` on `main`, Mac mini M1 / 16 GB, macOS 27.0, Xcode 27.0. Five
fixtures (German, English, mixed speech, noise, technical wording) were paced in
real time, three repetitions each, translation off, no weights fetched.

| Cohort | First interim text p50 | Recognition RTF p50 | Process footprint p50 | Worst WER | Dropped audio |
| --- | --- | --- | --- | --- | --- |
| Balanced (2240 ms) before | 2.425 s | 0.046 | 76.4 MiB | 0.091 | 0 s |
| Balanced (2240 ms) after | 2.432 s | 0.045 | 65.2 MiB | 0.091 | 0 s |
| Realtime (1120 ms) after | 1.586 s | 0.258 | 1365.3 MiB | 0.091 | 0 s |

In that fixture set the 1120 ms tier reached first text about 35% sooner, with
materially more compute and process memory. These were observed trade-offs
for three warm observations per clip, not a production tail estimate, not an
improvement to Nemotron and not a general subsecond promise.

### Other dated notes

- 10 October 2026: a text-span helper microbenchmark (50 warm repetitions per
  canned text, Apple M4 / 16 GB / macOS 27.0.1) measured p95 below 1 ms for every
  case. It involved no audio, recognition or translation and says nothing about
  speech accuracy.
- Speaker labels (10 December 2026, Mac mini M4, macOS 27.2; LS-EEND DIHARD III
  100 ms, about 45 MB, CPU). Caption benchmark on `W/fixtures`, 2 × 3 runs per
  fixture, OFF and ON interleaved (`SYLLIVRA_CAPTION_BENCHMARK_SPEAKERS`): first
  words median 1.083 s both; mean RTF 0.0299 OFF vs 0.0294 ON (spread
  0.013–0.072 either way, run order dominates); identical caption text; no
  dropped audio. The diarizer attaches 0.2 s into the stream and trails the
  audio by 1.1–1.2 s. Quality (`SYLLIVRA_SPEAKER_BENCHMARK_DIR`, synthetic `say`
  dialogue, each recogniser line scored by text against its reference turn,
  recognition lag 1.0 s): two distinct English voices 14/14 lines right; three
  voices 10/11; rapid turns (0.25 s gaps) 12/12; one voice stays Speaker 1
  12/12; overlap 7/9 right plus 2 flagged as overlap, 20 of 24 overlap frames
  detected. Two similar male US voices and a German pair were merged into one
  speaker (6/12 and 5/7 correct): such lines all read Speaker 1, never
  flicker. Frame accuracy 0.88–0.90 where voices differ, 0.47–0.48 where they
  merge. A 60-minute soak through the real worker kept two minutes of frames
  and a flat 21–23 MB footprint. Live system audio and real (non-synthetic)
  multi-person speech were not measured.
- The 12-cohort natural-speech language evidence contract (9 October 2026) was
  part of the removed quality gate. The natural-speech cohorts stayed
  **UNVERIFIED**.
