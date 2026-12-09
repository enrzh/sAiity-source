# MADLADKit

The MADLAD-400-3B-MT translation runtime (a T5 encoder-decoder on MLX) as a
repository-owned SwiftPM target. Syllivra no longer depends on the
`speech-swift` package; everything it used from it lives here.

## Provenance

Copied from `https://github.com/soniqo/speech-swift` at revision
`37c99dd856cfacfe952b2e48ecdb3c9dedc77625`, which is the upstream state
verified when this was written. `LICENSE` is that repository's Apache-2.0
licence file, byte-identical, and is bundled into the app's `Credits.txt` by
`build-app.sh`.

| File here | Upstream path | Status |
| --- | --- | --- |
| `MADLADConfig.swift` | `Sources/MADLADTranslation/` | unchanged |
| `MADLADTranslationError.swift` | `Sources/MADLADTranslation/` | unchanged |
| `MADLADModel.swift` | `Sources/MADLADTranslation/` | edited (see below) |
| `MADLADTokenizer.swift` | `Sources/MADLADTranslation/` | edited (see below) |
| `MADLADTranslator.swift` | `Sources/MADLADTranslation/` | rewritten in part (see below) |
| `MADLADWeightLoading.swift` | `Sources/MADLADTranslation/` | edited (see below) |
| `WeightLoading.swift` | `Sources/MLXCommon/` | byte-identical |
| `PreQuantizedEmbedding.swift` | `Sources/MLXCommon/` | byte-identical |
| `QuantizedMLP.swift` | `Sources/MLXCommon/` | byte-identical (WeightLoading references it) |

`MLXCommon` is not a public upstream product, so its three files are copied
instead of imported. The local target has no dependency on it, on
`AudioCommon`, or on any other speech-swift module.

## Changes to the copied files

- `import MLXCommon` was removed from `MADLADModel`, `MADLADTranslator` and
  `MADLADWeightLoading`, and `import AudioCommon` from `MADLADTranslator`
  (nothing in the file used it).
- Upstream entry points the app never calls were removed: `fromPretrained` and
  its `Quantization` enum (it downloaded and loaded in one step), `translateStream`,
  `MADLADTokenizer.decodeToken`, and the unused private
  `relativePositionBucket` and `greedyArgmax`. The app loads with `fromLocal`
  and translates with `translate`.
- Greedy decoding runs on MLX: logits are cast to Float32, sliced to the
  configured vocabulary, NaN scores become negative infinity (matching the old
  CPU loop, which ignored NaNs) and one argmax index is read back. Three
  internal helpers (`selectToken`, `decodeTokens`, `checkAdmission`) share
  token termination, cancellation and deadline admission between the decoder
  paths. Positive-temperature sampling keeps the upstream CPU helper.
- The translation and generation methods take an optional
  `deadline: ContinuousClock.Instant? = nil`. Exhaustion throws the existing
  `inferenceFailed` error with reason `Translation deadline exceeded`;
  cancellation throws `CancellationError`. A long synchronous MLX evaluation can
  still overrun the deadline before control returns to the next check.

Public model, tokenizer, configuration and loading APIs keep their upstream
names and signatures otherwise.

## Own code in this directory

`HubFileDownloader.swift` is not from upstream. It replaces speech-swift's
`HuggingFaceDownloader` for the one thing the app used it for: fetching a named
list of files from a Hugging Face model repository.

- Files land at `<directory>/<path in repo>` (for MADLAD:
  `<Models>/madlad/int4/model.safetensors` and its four JSON siblings), the same
  layout the previous downloader produced, so existing installs are recognised
  without moving or re-downloading anything.
- A file exists at its final path only when complete: it is written to
  `<directory>/.incomplete/`, checked against the size and (for LFS files) the
  SHA-256 from the Hub tree listing, and renamed into place.
- If every file is already present nothing touches the network.
- An interrupted transfer, whether cancelled, dropped or relaunched, resumes
  from the partial file with an HTTP `Range` request; a server that ignores
  `Range` restarts that file. Network errors are retried a few times.
- Progress is the fraction of all requested bytes. Cancelling the calling task
  stops the transfer and keeps the partial file.

Deliberately not carried over from upstream: concurrent ranged chunks,
`HF_ENDPOINT` / `HF_TOKEN` handling, and resuming the old downloader's
`.incomplete` chunk files (an interrupted download started by an older build is
fetched again from the start). The model repository is public.

## Verification

`Tests/SyllivraTests/MADLADNativeLoopTests.swift` covers token selection with
synthetic scores; `Tests/SyllivraTests/MADLADDownloadTests.swift` covers the
downloader against a URLProtocol fake of the Hub (layout, offline when
complete, resume, ignored `Range`, checksum failure, refusals, cancellation).
`Tests/SyllivraTests/MADLADRealModelTests.swift` loads the real model and is
opt-in (`SYLLIVRA_MADLAD_SMOKE=1`; needs the model installed). A real download
against huggingface.co has not been exercised end to end.
