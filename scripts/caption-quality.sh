#!/bin/bash
# Caption quality release gate: measure the shipped Nemotron model (1120 ms)
# on the reviewed fixtures, then enforce docs/benchmarks/caption-quality.json.
#
#   SYLLIVRA_RELEASE_FIXTURES=/absolute/verified-fixtures scripts/caption-quality.sh
#   SYLLIVRA_RELEASE_FIXTURES=... scripts/caption-quality.sh --verify-only
#
# --verify-only re-checks the logs already in SYLLIVRA_RELEASE_QUALITY_OUT
# (captions-<tier>.log) without measuring. They must still match this clean
# revision, these fixtures, these model files and this Mac.
set -euo pipefail
cd "$(dirname "$0")/.."

verify_only=0
case "${1:-}" in
    "") ;;
    --verify-only) verify_only=1 ;;
    --help) sed -n '2,11p' "$0"; exit 0 ;;
    *) echo "FATAL: unknown argument: $1" >&2; exit 1 ;;
esac

fixtures="${SYLLIVRA_RELEASE_FIXTURES:?Set SYLLIVRA_RELEASE_FIXTURES to a verified local speech corpus}"
report_dir="${SYLLIVRA_RELEASE_QUALITY_OUT:-build/release-quality}"
policy="${SYLLIVRA_RELEASE_POLICY:-docs/benchmarks/caption-quality.json}"
revision=$(git rev-parse HEAD)
[ -z "$(git status --porcelain)" ] || { echo "FATAL: release quality requires clean source before inference." >&2; exit 1; }
mkdir -p "$report_dir"

# Reject missing references or cohort coverage before any native command.
python3 scripts/verify-caption-quality.py --check-manifest --policy "$policy" --fixtures "$fixtures"

read -r -a tiers < <(python3 -c 'import json,sys; print(" ".join(str(t) for t in json.load(open(sys.argv[1]))["tiers"]))' "$policy")
runs=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["minimumRuns"])' "$policy")

# Stamp every log independently. Old, dirty and skipped runs cannot satisfy the
# gate just because another report contains the required record names.
run_tier() {
    local tier="$1" log="$report_dir/captions-$1.log" inner="$report_dir/captions-$1" before after
    before=$(SYLLIVRA_CAPTION_BENCHMARK_CHUNK_MS="$tier" python3 scripts/benchmark_evidence.py "$fixtures" --profile captions)
    rm -f "$inner/latest.log"
    printf 'SYLLIVRA_QUALITY_SOURCE %s clean\n' "$revision" > "$log"
    SYLLIVRA_CAPTION_BENCHMARK_CHUNK_MS="$tier" SYLLIVRA_CAPTION_MATRIX_OUT="$inner" scripts/caption-matrix.sh
    [ -f "$inner/latest.log" ] || { echo "FATAL: caption matrix left no log for ${tier}ms." >&2; return 1; }
    cat "$inner/latest.log" >> "$log"
    after=$(SYLLIVRA_CAPTION_BENCHMARK_CHUNK_MS="$tier" python3 scripts/benchmark_evidence.py "$fixtures" --profile captions)
    [ "$before" = "$after" ] || { echo "FATAL: benchmark inputs changed during ${tier}ms captions." >&2; return 1; }
    [ "$(git rev-parse HEAD)" = "$revision" ] && [ -z "$(git status --porcelain)" ] || {
        echo "FATAL: source changed during ${tier}ms captions." >&2; return 1;
    }
    python3 - "$revision" "$before" "$after" >> "$log" <<'PY'
import json, sys
sys.path.insert(0, "scripts")
from benchmark_evidence import digest
print("SYLLIVRA_QUALITY_COMPLETE " + json.dumps({"revision": sys.argv[1],
    "beforeSHA256": digest(json.loads(sys.argv[2])), "afterSHA256": digest(json.loads(sys.argv[3]))}, sort_keys=True))
PY
}

logs=()
if [ "$verify_only" = 0 ]; then
    export SYLLIVRA_CAPTION_BENCHMARK_DIR="$fixtures"
    export SYLLIVRA_CAPTION_BENCHMARK_RUNS="$runs"
    export SYLLIVRA_CAPTION_BENCHMARK_MODELS=nemotron
    export SYLLIVRA_CAPTION_BENCHMARK_REALTIME=1
    export SYLLIVRA_CAPTION_BENCHMARK_TRANSLATION=off
    export SYLLIVRA_BENCHMARK_INCLUDE_TEXT=0
    # Never permit inherited developer options to fetch model weights.
    export SYLLIVRA_CAPTION_BENCHMARK_DOWNLOAD=0
    for tier in "${tiers[@]}"; do run_tier "$tier"; done
fi
for tier in "${tiers[@]}"; do
    [ -f "$report_dir/captions-$tier.log" ] || { echo "FATAL: no caption evidence for the ${tier}ms tier in $report_dir." >&2; exit 1; }
    logs+=("$report_dir/captions-$tier.log")
done
if [ "$(git rev-parse HEAD)" != "$revision" ] || [ -n "$(git status --porcelain)" ]; then
    echo "FATAL: quality measurements require unchanged, clean source." >&2
    exit 1
fi
python3 scripts/verify-caption-quality.py --revision "$revision" --policy "$policy" --fixtures "$fixtures" \
    "${logs[@]}" | tee "$report_dir/summary.jsonl"
