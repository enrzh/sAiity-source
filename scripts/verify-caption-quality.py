#!/usr/bin/env python3
"""Check live-caption benchmark logs against the checked-in caption quality policy.

Release use (what scripts/caption-quality.sh runs):
    verify-caption-quality.py --fixtures DIR --revision GIT_SHA LOG [LOG ...]
Preflight, before any native work:
    verify-caption-quality.py --check-manifest --fixtures DIR
Analysis of bare records, never release evidence:
    verify-caption-quality.py --records-only --manifest FILE LOG_OR_JSONL [...]

Every violation is reported; the exit status is 1 if there is at least one.
"""
import argparse
import json
import math
from pathlib import Path
import statistics
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
import benchmark_evidence

PREFIX = "SYLLIVRA_CAPTION_BENCHMARK "
EVIDENCE = "SYLLIVRA_BENCHMARK_EVIDENCE "
SOURCE = "SYLLIVRA_QUALITY_SOURCE "
COMPLETE = "SYLLIVRA_QUALITY_COMPLETE "
# Worst run decides these; everything else is judged on its p95 across runs.
WORST_RUN = ("wer", "missingWords", "droppedAudioSeconds", "overloadEvents")
HARDWARE_KEYS = ("model", "arch", "memoryBytes", "macOS", "osBuild", "toolchain", "swift", "sdk")


class Gate:
    def __init__(self):
        self.errors = []

    def fail(self, label, message):
        self.errors.append(f"{label}: {message}")


def number(value):
    if isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(value) or value < 0:
        raise ValueError("missing, negative or non-finite measurement")
    return value


def p95(values):
    return sorted(values)[math.ceil(len(values) * 0.95) - 1]


def is_sha(value):
    return isinstance(value, str) and len(value) == 64 and all(c in "0123456789abcdef" for c in value)


def check_policy(policy):
    """Reject a policy that cannot gate anything (an empty policy must not pass)."""
    if not isinstance(policy, dict) or policy.get("schema") != 1:
        raise ValueError("policy: unsupported schema")
    if type(policy.get("minimumRuns")) is not int or not 5 <= policy["minimumRuns"] <= 10:
        raise ValueError("policy: minimumRuns must be an integer from 5 to 10")
    if type(policy.get("minimumFixtures")) is not int or policy["minimumFixtures"] < 2:
        raise ValueError("policy: minimumFixtures must be an integer of at least 2")
    categories = policy.get("requiredCategories")
    if not isinstance(categories, list) or not categories or any(not isinstance(c, str) for c in categories):
        raise ValueError("policy: requiredCategories cannot be empty")
    tiers = policy.get("tiers")
    if (not isinstance(tiers, list) or not tiers or len(set(tiers)) != len(tiers)
            or any(t not in (1120, 2240) for t in tiers)):
        raise ValueError("policy: tiers must be a nonempty list of 1120 and/or 2240")
    limits = policy.get("limits")
    needed = ("wer", "missingWords", "droppedAudioSeconds", "overloadEvents", "realTimeFactor", "peakBacklogSeconds",
              "firstVolatileSlackSeconds", "firstFinalSeconds", "finalizationSeconds")
    if not isinstance(limits, dict) or any(key not in limits for key in needed):
        raise ValueError("policy: every limit is required: " + ", ".join(needed))
    for key in needed:
        number(limits[key])
    if not 0 < limits["wer"] <= 1:
        raise ValueError("policy: wer limit must be in (0, 1]")


def check_manifest(policy, manifest, gate):
    """Return {audio: fixture}. Reports reference and cohort problems on gate."""
    fixtures = {}
    categories = set()
    rows = manifest.get("fixtures") if isinstance(manifest, dict) else None
    if not isinstance(rows, list):
        gate.fail("manifest", "fixtures array is missing")
        return fixtures
    for fixture in rows:
        audio = fixture.get("audio") if isinstance(fixture, dict) else None
        if not isinstance(audio, str) or Path(audio).name != audio or not audio.endswith(".wav") or audio in fixtures:
            gate.fail("manifest", f"duplicate or invalid fixture name: {audio!r}")
            continue
        fixtures[audio] = fixture
        if not isinstance(fixture.get("expectedText"), str) or not fixture["expectedText"].strip():
            gate.fail(audio, "verified expectedText is required")
        languages = fixture.get("expectedLanguages")
        if (not isinstance(languages, list) or not languages
                or any(not isinstance(x, str) or not x.strip() for x in languages)):
            gate.fail(audio, "expectedLanguages is required")
        elif {x.strip().replace("_", "-").split("-")[0].lower() for x in languages} & {"auto", "und", "unknown", ""}:
            gate.fail(audio, "reference languages must be known")
        labels = fixture.get("categories", [])
        if not isinstance(labels, list) or any(not isinstance(x, str) for x in labels):
            gate.fail(audio, "invalid categories")
        else:
            categories.update(labels)
            if "mixed" in labels and isinstance(languages, list) and len(set(languages)) < 2:
                gate.fail(audio, "mixed speech needs multiple reference languages")
        maximum = fixture.get("maxWER")
        if maximum is not None and (isinstance(maximum, bool) or not isinstance(maximum, (int, float))
                                    or not 0 <= maximum <= 1):
            gate.fail(audio, "maxWER must be a number from 0 to 1")
    if len(fixtures) < policy["minimumFixtures"]:
        gate.fail("manifest", f"{len(fixtures)} fixtures, at least {policy['minimumFixtures']} are required")
    missing = sorted(set(policy["requiredCategories"]) - categories)
    if missing:
        gate.fail("manifest", "corpus is missing required speech categories: " + ", ".join(missing))
    return fixtures


def parse_log(text):
    """Split a log (or bare JSON lines) into records, evidence headers and markers."""
    parsed = {"records": [], "evidence": [], "source": [], "complete": [], "last": None}
    lines = [line for line in text.splitlines() if line.strip()]
    parsed["last"] = lines[-1] if lines else None
    for line in lines:
        if line.startswith(PREFIX):
            parsed["records"].append(json.loads(line[len(PREFIX):]))
        elif line.startswith("{"):
            parsed["records"].append(json.loads(line))
        elif line.startswith(EVIDENCE):
            parsed["evidence"].append(json.loads(line[len(EVIDENCE):]))
        elif line.startswith(SOURCE):
            parsed["source"].append(line)
        elif line.startswith(COMPLETE):
            parsed["complete"].append(line)
    if any(not isinstance(r, dict) for r in parsed["records"]):
        raise ValueError("benchmark record is not an object")
    return parsed


def check_evidence(policy, parsed, revision, current, name, gate):
    """Freshness and fingerprints of one log. Returns the evidence or None."""
    if parsed["source"] != [f"{SOURCE}{revision} clean"]:
        gate.fail(name, "missing, dirty or stale source revision (the log must come from a clean checkout of "
                        f"{revision})")
    evidence = parsed["evidence"][0] if parsed["evidence"] else None
    if not evidence or any(header != evidence for header in parsed["evidence"]) or not isinstance(evidence, dict):
        gate.fail(name, "missing or inconsistent input fingerprints")
        return None
    fingerprint = benchmark_evidence.digest(evidence)
    expected = {"revision": revision, "beforeSHA256": fingerprint, "afterSHA256": fingerprint}
    try:
        complete = (len(parsed["complete"]) == 1 and parsed["last"] == parsed["complete"][0]
                    and json.loads(parsed["complete"][0][len(COMPLETE):]) == expected)
    except ValueError:
        complete = False
    if not complete:
        gate.fail(name, "missing, duplicate or inconsistent post-run completion marker "
                        "(the run did not finish unchanged, or the log was edited)")
    if evidence.get("schema") != 1:
        gate.fail(name, "unsupported evidence schema")
    hardware = evidence.get("hardware")
    if not isinstance(hardware, dict) or not all(hardware.get(key) for key in HARDWARE_KEYS):
        gate.fail(name, "incomplete hardware/toolchain evidence")
    models = evidence.get("models")
    if not isinstance(models, dict) or not models or not all(is_sha(v) for v in models.values()):
        gate.fail(name, "missing model checksums")
    if current is not None:
        for part, label in (("corpus", "recordings or reference manifest differ from the fixtures now on disk"),
                            ("models", "model files differ from the models now installed"),
                            ("hardware", "measured on different hardware, OS or toolchain than this Mac")):
            if evidence.get(part) != current.get(part):
                gate.fail(name, f"stale evidence: {label}")
    config = evidence.get("configuration")
    if not isinstance(config, dict):
        gate.fail(name, "missing benchmark settings")
        return None
    if (config.get("profile") != "captions" or config.get("language") != "auto" or config.get("realtime") is not True
            or config.get("translation") != "off" or config.get("target") is not None
            or config.get("cleanup") != "off"):
        gate.fail(name, "benchmark settings differ from the release settings (captions, auto language, "
                        "paced real time, no translation)")
    runs = config.get("runs")
    if type(runs) is not int or not policy["minimumRuns"] <= runs <= 10:
        gate.fail(name, f"benchmark ran {runs!r} repetitions per clip, at least {policy['minimumRuns']} are required")
    return evidence


def check_tier(policy, fixtures, name, parsed, evidence, gate, summaries):
    limits = policy["limits"]
    records = parsed["records"]
    config = evidence["configuration"] if evidence else None
    chunk_values = {(r.get("configuration") or {}).get("chunkMs") for r in records}
    if not records:
        gate.fail(name, "no benchmark records (an empty run cannot pass)")
        return None
    if len(chunk_values) != 1 or None in chunk_values or next(iter(chunk_values)) not in (1120, 2240):
        gate.fail(name, "records do not name exactly one Nemotron tier")
        return None
    tier = next(iter(chunk_values))
    model = f"nemotron-{tier}"
    if config is not None and config.get("chunkMs") != tier:
        gate.fail(name, "records belong to a different tier than the evidence header")
    for record in records:
        if config is not None and record.get("configuration") != config:
            gate.fail(name, "a record's configuration differs from the fingerprinted configuration")
            break
    if any(r.get("model") != model for r in records):
        gate.fail(name, f"a record was measured on a model other than {model}")
    if evidence is not None and model not in evidence.get("models", {}):
        gate.fail(name, f"{model} has no checksum in the evidence")
    if not any(r.get("phase") == "cold_prepare" and r.get("model") == model for r in records):
        gate.fail(name, "cold preparation record is missing")
    live = [r for r in records if r.get("phase") == "warm_live_stream"]
    unknown = sorted({str(r.get("fixture")) for r in live} - set(fixtures))
    if unknown:
        gate.fail(name, "measured fixtures without a reviewed reference: " + ", ".join(unknown))
    expected_runs = config.get("runs") if config else None
    for audio, fixture in fixtures.items():
        label = f"{tier}ms/{audio}"
        rows = [r for r in live if r.get("fixture") == audio]
        runs = [r.get("run") for r in rows]
        wanted = set(range(1, (expected_runs or max(runs, default=0)) + 1))
        if (len(rows) < policy["minimumRuns"] or any(type(x) is not int or x < 1 for x in runs)
                or len(set(runs)) != len(runs) or set(runs) != wanted):
            gate.fail(label, f"missing or duplicate warm runs ({len(rows)} records, "
                             f"at least {policy['minimumRuns']} distinct runs are required)")
            continue
        if any(r.get("languagePreserved") is not True for r in rows):
            gate.fail(label, "language preservation failed or was not measured")
        chunk_seconds = tier / 1000
        case = dict(limits)
        case["wer"] = min(limits["wer"], fixture["maxWER"]) if fixture.get("maxWER") is not None else limits["wer"]
        case["firstVolatileSeconds"] = chunk_seconds + limits["firstVolatileSlackSeconds"]
        del case["firstVolatileSlackSeconds"]
        summary = {"case": label, "runs": len(rows), "metrics": {}}
        for metric, limit in case.items():
            try:
                values = [number(r.get(metric)) for r in rows]
            except ValueError:
                gate.fail(label, f"{metric} is missing, negative or non-finite in at least one run")
                continue
            observed = max(values) if metric in WORST_RUN else p95(values)
            statistic = "worst run" if metric in WORST_RUN else "p95"
            if observed > limit:
                gate.fail(label, f"{metric} {observed:.3f} ({statistic}) exceeds {limit:.3f}")
            summary["metrics"][metric] = {"p50": statistics.median(values), "p95": p95(values), "max": max(values)}
        memory = [r.get("physicalMemoryBytes") for r in rows]
        if all(isinstance(m, (int, float)) and not isinstance(m, bool) for m in memory):
            summary["metrics"]["physicalMemoryBytes"] = {"p50": statistics.median(memory), "max": max(memory)}
        summaries.append(summary)
    return tier


def verify(policy, manifest, logs, revision=None, current=None, records_only=False):
    """logs: {name: text}. current: {tier: evidence}. Returns (summaries, errors)."""
    gate = Gate()
    summaries = []
    check_policy(policy)
    fixtures = check_manifest(policy, manifest, gate)
    seen = []
    if not logs:
        gate.fail("logs", "no benchmark logs (an empty run cannot pass)")
    for name, text in logs.items():
        try:
            parsed = parse_log(text)
        except ValueError as error:
            gate.fail(name, f"unreadable log: {error}")
            continue
        evidence = None
        if not records_only:
            tier_guess = next(((r.get("configuration") or {}).get("chunkMs") for r in parsed["records"]), None)
            evidence = check_evidence(policy, parsed, revision, (current or {}).get(tier_guess), name, gate)
            if current is not None and tier_guess not in current:
                gate.fail(name, "no current model/hardware fingerprint for this tier")
        tier = check_tier(policy, fixtures, name, parsed, evidence, gate, summaries)
        if tier is not None:
            seen.append(tier)
    if len(set(seen)) != len(seen):
        gate.fail("logs", "more than one log for the same tier")
    missing = sorted(set(policy["tiers"]) - set(seen))
    if missing:
        gate.fail("logs", "no passing-shape evidence for shipped tier(s): " + ", ".join(f"{t}ms" for t in missing))
    extra = sorted(set(seen) - set(policy["tiers"]))
    if extra:
        gate.fail("logs", "evidence for tier(s) the policy does not ship: " + ", ".join(f"{t}ms" for t in extra))
    return summaries, gate.errors


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--policy", type=Path,
                        default=Path(__file__).resolve().parents[1] / "docs/benchmarks/caption-quality.json")
    parser.add_argument("--fixtures", type=Path, help="fixture directory (contains manifest.json)")
    parser.add_argument("--manifest", type=Path, help="manifest file (default: FIXTURES/manifest.json)")
    parser.add_argument("--revision", help="exact clean Git revision every log must have measured")
    parser.add_argument("--model-root", type=Path, default=Path.home() / "Library/Application Support/de.aiity.saiity/Models")
    parser.add_argument("--check-manifest", action="store_true", help="validate policy and manifest only")
    parser.add_argument("--records-only", action="store_true",
                        help="check thresholds on bare records; skips freshness and fingerprints, so it is NOT release evidence")
    parser.add_argument("logs", nargs="*", type=Path)
    args = parser.parse_args()
    manifest_path = args.manifest or (args.fixtures / "manifest.json" if args.fixtures else None)
    try:
        if manifest_path is None:
            raise ValueError("--fixtures or --manifest is required")
        policy = json.loads(args.policy.read_text())
        manifest = json.loads(manifest_path.read_text())
        if args.check_manifest:
            check_policy(policy)
            gate = Gate()
            check_manifest(policy, manifest, gate)
            return report(gate.errors, [], "caption fixture manifest")
        logs = {path.name: path.read_text() for path in args.logs}
        current = None
        if not args.records_only:
            if not args.fixtures or not args.revision:
                raise ValueError("--fixtures and --revision are required (or --records-only for analysis)")
            names = {path.name for path in args.fixtures.glob("*.wav")}
            listed = {f.get("audio") for f in manifest.get("fixtures", []) if isinstance(f, dict)}
            if names != listed:
                raise ValueError("recordings and reviewed manifest fixtures differ")
            current = {tier: benchmark_evidence.capture(
                args.fixtures, "captions", args.model_root,
                {"SYLLIVRA_CAPTION_BENCHMARK_CHUNK_MS": str(tier), "SYLLIVRA_CAPTION_BENCHMARK_MODELS": "nemotron"})
                for tier in policy.get("tiers", [])}
        summaries, errors = verify(policy, manifest, logs, args.revision, current, args.records_only)
    except (OSError, ValueError, KeyError, TypeError, AttributeError, subprocess.CalledProcessError) as error:
        print(f"FATAL: caption quality gate failed: {error}", file=sys.stderr)
        return 1
    status = report(errors, summaries, "caption quality gate")
    if status == 0 and args.records_only:
        print("records-only: thresholds met, freshness and fingerprints NOT checked; this is not release evidence",
              file=sys.stderr)
    return status


def report(errors, summaries, title):
    for error in errors:
        print(f"FATAL: caption quality gate failed: {error}", file=sys.stderr)
    if errors:
        print(f"FATAL: {title}: {len(errors)} violation(s)", file=sys.stderr)
        return 1
    for summary in summaries:
        print(json.dumps(summary, sort_keys=True, allow_nan=False))
    print(f"{title} passed: {len(summaries)} tier/fixture cases")
    return 0


if __name__ == "__main__":
    sys.exit(main())
