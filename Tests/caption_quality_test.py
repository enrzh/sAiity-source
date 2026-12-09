import copy
import importlib.util
import io
import json
from pathlib import Path
import sys
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
import benchmark_evidence as evidence_module

spec = importlib.util.spec_from_file_location("verify_caption_quality", ROOT / "scripts/verify-caption-quality.py")
gate = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gate)

REVISION = "a" * 40
POLICY = json.loads((ROOT / "docs/benchmarks/caption-quality.json").read_text())
HARDWARE = {"model": "Mac16,10", "arch": "arm64", "memoryBytes": 17179869184, "macOS": "27.0", "osBuild": "27A1",
            "toolchain": "Xcode 27", "swift": "Swift 6.3", "sdk": "27.0"}
FIXTURES = [("en1.wav", ["en"], ["english"]), ("de1.wav", ["de"], ["german"]),
            ("mix.wav", ["en", "de"], ["mixed", "technical"]), ("noise.wav", ["en"], ["noise"])]


def manifest():
    return {"fixtures": [{"audio": name, "expectedText": "reference text", "expectedLanguages": langs,
                          "categories": cats, "maxWER": 0.2} for name, langs, cats in FIXTURES]}


def configuration(tier, runs=5):
    return {"profile": "captions", "language": "auto", "chunkMs": tier, "runs": runs, "realtime": True,
            "preview": None, "cleanup": "off", "cleanupModel": None, "translation": "off", "target": None}


def current(tier):
    return {"schema": 1, "corpus": {"manifestSHA256": "1" * 64, "recordings": {n: "2" * 64 for n, _, _ in FIXTURES},
                                    "corpusSHA256": "3" * 64},
            "models": {f"nemotron-{tier}": "4" * 64}, "hardware": dict(HARDWARE), "configuration": configuration(tier)}


def row(tier, fixture, run, **override):
    value = {"model": f"nemotron-{tier}", "phase": "warm_live_stream", "fixture": fixture, "run": run,
             "configuration": configuration(tier), "audioSeconds": 12.0, "wer": 0.1, "cer": 0.05,
             "missingWords": 0, "languagePreserved": True, "realTimeFactor": 0.03, "peakBacklogSeconds": 0.2,
             "droppedAudioSeconds": 0, "overloadEvents": 0, "firstVolatileSeconds": 1.2 + tier / 1000,
             "firstFinalSeconds": 4.6, "finalizationSeconds": 0.05, "physicalMemoryBytes": 80_000_000}
    value.update(override)
    return value


def log(tier, rows=None, evidence=None, revision=REVISION, source="clean", complete=True, runs=5, cold=True):
    evidence = evidence or current(tier)
    if rows is None:
        rows = [row(tier, name, run) for name, _, _ in FIXTURES for run in range(1, runs + 1)]
    lines = [f"SYLLIVRA_QUALITY_SOURCE {revision} {source}"]
    if cold:
        lines.append("SYLLIVRA_CAPTION_BENCHMARK " + json.dumps({"model": f"nemotron-{tier}", "phase": "cold_prepare",
                     "configuration": configuration(tier), "seconds": 0.4, "physicalMemoryBytes": 1}))
    lines += ["SYLLIVRA_CAPTION_BENCHMARK " + json.dumps(r) for r in rows]
    lines.append("SYLLIVRA_BENCHMARK_EVIDENCE " + json.dumps(evidence, sort_keys=True))
    if complete:
        digest = evidence_module.digest(evidence)
        lines.append("SYLLIVRA_QUALITY_COMPLETE " + json.dumps(
            {"revision": revision, "beforeSHA256": digest, "afterSHA256": digest}, sort_keys=True))
    return "\n".join(lines) + "\n"


def run(logs=None, policy=None, mani=None, now=None, records_only=False):
    logs = logs if logs is not None else {f"captions-{t}.log": log(t) for t in POLICY["tiers"]}
    now = now if now is not None else {t: current(t) for t in POLICY["tiers"]}
    return gate.verify(policy or POLICY, mani or manifest(), logs, REVISION, now, records_only)


class CaptionQualityTests(unittest.TestCase):
    def assertFails(self, text, **kwargs):
        _, errors = run(**kwargs)
        self.assertTrue(any(text in error for error in errors), errors)

    def test_complete_fresh_evidence_passes_for_every_shipped_tier(self):
        summaries, errors = run()
        self.assertEqual(errors, [])
        self.assertEqual(len(summaries), len(FIXTURES) * len(POLICY["tiers"]))

    def test_each_threshold_is_enforced(self):
        cases = {"wer": 0.21, "missingWords": 3, "droppedAudioSeconds": 0.2, "overloadEvents": 1,
                 "realTimeFactor": 1.5, "peakBacklogSeconds": 3.0, "firstVolatileSeconds": 9.0,
                 "firstFinalSeconds": 8.5, "finalizationSeconds": 6.0}
        for metric, value in cases.items():
            with self.subTest(metric=metric):
                rows = [row(2240, n, r, **({metric: value} if r == 3 else {})) for n, _, _ in FIXTURES for r in range(1, 6)]
                logs = {"a.log": log(1120), "b.log": log(2240, rows)}
                self.assertFails(f"{metric} ", logs=logs)

    def test_policy_wer_applies_when_the_fixture_allows_more(self):
        mani = manifest()
        for fixture in mani["fixtures"]:
            fixture["maxWER"] = 1.0
        rows = [row(1120, n, r, wer=0.3) for n, _, _ in FIXTURES for r in range(1, 6)]
        self.assertFails("wer 0.300 (worst run) exceeds 0.250", logs={"a": log(1120, rows), "b": log(2240)}, mani=mani)

    def test_fixture_maxwer_is_stricter_than_policy(self):
        rows = [row(1120, n, r, wer=0.22) for n, _, _ in FIXTURES for r in range(1, 6)]
        self.assertFails("exceeds 0.200", logs={"a": log(1120, rows), "b": log(2240)})

    def test_first_words_allow_chunk_length_plus_slack(self):
        limit = 1.12 + POLICY["limits"]["firstVolatileSlackSeconds"]
        ok = [row(1120, n, r, firstVolatileSeconds=limit - 0.01) for n, _, _ in FIXTURES for r in range(1, 6)]
        _, errors = run(logs={"a": log(1120, ok), "b": log(2240)})
        self.assertEqual(errors, [])
        bad = [row(1120, n, r, firstVolatileSeconds=limit + 0.01) for n, _, _ in FIXTURES for r in range(1, 6)]
        self.assertFails("firstVolatileSeconds", logs={"a": log(1120, bad), "b": log(2240)})

    def test_missing_null_and_unpreserved_measurements_fail(self):
        for override, text in (({"firstVolatileSeconds": None}, "firstVolatileSeconds is missing"),
                               ({"overloadEvents": None}, "overloadEvents is missing"),
                               ({"languagePreserved": False}, "language preservation"),
                               ({"wer": float("nan")}, "wer is missing")):
            with self.subTest(override=override):
                rows = [row(1120, n, r, **(override if (n, r) == ("de1.wav", 2) else {}))
                        for n, _, _ in FIXTURES for r in range(1, 6)]
                self.assertFails(text, logs={"a": log(1120, rows), "b": log(2240)})

    def test_missing_fixture_runs_and_cold_record_fail(self):
        rows = [row(1120, n, r) for n, _, _ in FIXTURES for r in range(1, 6) if (n, r) != ("mix.wav", 5)]
        self.assertFails("missing or duplicate warm runs", logs={"a": log(1120, rows), "b": log(2240)})
        dup = [row(1120, n, 1 if r == 2 else r) for n, _, _ in FIXTURES for r in range(1, 6)]
        self.assertFails("missing or duplicate warm runs", logs={"a": log(1120, dup), "b": log(2240)})
        self.assertFails("cold preparation record is missing", logs={"a": log(1120, cold=False), "b": log(2240)})
        self.assertFails("without a reviewed reference", logs={
            "a": log(1120, [row(1120, "ghost.wav", 1)] + [row(1120, n, r) for n, _, _ in FIXTURES for r in range(1, 6)]),
            "b": log(2240)})

    def test_too_few_repetitions_cannot_pass(self):
        self.assertFails("at least 5", logs={"a": log(1120, runs=3,
            evidence=dict(current(1120), configuration=configuration(1120, 3))), "b": log(2240)})

    def test_empty_and_one_clip_runs_cannot_pass(self):
        self.assertFails("no benchmark records", logs={"a": log(1120, rows=[], cold=False), "b": log(2240)})
        self.assertFails("missing or duplicate warm runs", logs={"a": log(1120, rows=[]), "b": log(2240)})
        self.assertFails("no benchmark logs", logs={})
        self.assertFails("shipped tier", logs={"a": log(1120)})
        one = {"fixtures": manifest()["fixtures"][:1]}
        rows = [row(1120, "en1.wav", r) for r in range(1, 6)]
        self.assertFails("at least 4 are required", logs={"a": log(1120, rows), "b": log(2240, [row(2240, "en1.wav", r) for r in range(1, 6)])}, mani=one)

    def test_required_categories_and_references_are_enforced(self):
        mani = manifest()
        mani["fixtures"][3]["categories"] = ["english"]
        self.assertFails("missing required speech categories: noise", mani=mani)
        mani = manifest()
        del mani["fixtures"][0]["expectedText"]
        self.assertFails("expectedText is required", mani=mani)

    def test_stale_revision_dirty_source_and_missing_completion_fail(self):
        self.assertFails("stale source revision", logs={"a": log(1120, revision="b" * 40), "b": log(2240)})
        self.assertFails("dirty or stale", logs={"a": log(1120, source="dirty"), "b": log(2240)})
        self.assertFails("completion marker", logs={"a": log(1120, complete=False), "b": log(2240)})
        tampered = log(1120).replace('"wer": 0.1', '"wer": 0.1').rstrip("\n") + "\nextra line\n"
        self.assertFails("completion marker", logs={"a": tampered, "b": log(2240)})

    def test_wrong_fingerprint_is_stale_evidence(self):
        for part, change in (("models", {"nemotron-1120": "9" * 64}),
                             ("corpus", {"manifestSHA256": "8" * 64, "recordings": {}, "corpusSHA256": "7" * 64}),
                             ("hardware", dict(HARDWARE, osBuild="27A2"))):
            with self.subTest(part=part):
                now = {1120: dict(current(1120), **{part: change}), 2240: current(2240)}
                self.assertFails("stale evidence", now=now)

    def test_evidence_settings_must_be_release_settings(self):
        for key, value in (("realtime", False), ("translation", "madlad"), ("cleanup", "rules")):
            with self.subTest(key=key):
                config = dict(configuration(1120), **{key: value})
                evidence = dict(current(1120), configuration=config)
                self.assertFails("differ from the release settings", logs={"a": log(1120, evidence=evidence), "b": log(2240)})

    def test_record_configuration_must_match_evidence_and_model_must_match_tier(self):
        rows = [row(1120, n, r) for n, _, _ in FIXTURES for r in range(1, 6)]
        rows[0]["configuration"] = configuration(1120, runs=9)
        self.assertFails("configuration differs", logs={"a": log(1120, rows), "b": log(2240)})
        rows = [row(1120, n, r, model="nemotron-2240") for n, _, _ in FIXTURES for r in range(1, 6)]
        self.assertFails("model other than nemotron-1120", logs={"a": log(1120, rows), "b": log(2240)})

    def test_policy_cannot_be_emptied(self):
        for update in ({"tiers": []}, {"minimumRuns": 1}, {"minimumFixtures": 1}, {"requiredCategories": []},
                       {"limits": {}}):
            with self.subTest(update=update), self.assertRaises(ValueError):
                gate.check_policy(dict(POLICY, **update))

    def test_records_only_skips_freshness_but_not_thresholds(self):
        bare = {t: "\n".join(line.split(" ", 1)[1] for line in log(t).splitlines() if line.startswith("SYLLIVRA_CAPTION"))
                for t in POLICY["tiers"]}
        _, errors = run(logs=bare, records_only=True)
        self.assertEqual(errors, [])
        bare[1120] = bare[1120].replace('"droppedAudioSeconds": 0', '"droppedAudioSeconds": 1', 1)
        self.assertFails("droppedAudioSeconds", logs=bare, records_only=True)
        self.assertFails("source revision", logs=bare)  # the same input is no release evidence

    def test_cli_reads_files_recomputes_current_fingerprints_and_reports_all_violations(self):
        with tempfile.TemporaryDirectory(prefix="syllivra-caption-gate-") as directory:
            root = Path(directory)
            for name, _, _ in FIXTURES:
                (root / name).write_bytes(name.encode())
            (root / "manifest.json").write_text(json.dumps(manifest()))
            real = {t: evidence_module.corpus(root) for t in POLICY["tiers"]}

            def capture(fixtures, profile, model_root, environment):
                tier = int(environment["SYLLIVRA_CAPTION_BENCHMARK_CHUNK_MS"])
                return dict(current(tier), corpus=real[tier])

            def write(tier, text):
                path = root / f"captions-{tier}.log"
                path.write_text(text)
                return str(path)

            def main(*logs):
                out, err = io.StringIO(), io.StringIO()
                argv = ["verify", "--fixtures", str(root), "--revision", REVISION, *logs]
                with patch.object(evidence_module, "capture", capture), patch.object(sys, "argv", argv), \
                        redirect_stdout(out), redirect_stderr(err):
                    return gate.main(), out.getvalue(), err.getvalue()

            good = [write(t, log(t, evidence=dict(current(t), corpus=real[t]))) for t in POLICY["tiers"]]
            status, out, err = main(*good)
            self.assertEqual((status, err), (0, ""), err)
            self.assertIn("passed", out)
            bad_rows = [row(1120, n, r, droppedAudioSeconds=1, overloadEvents=2) for n, _, _ in FIXTURES for r in range(1, 6)]
            bad = write(1120, log(1120, bad_rows, evidence=dict(current(1120), corpus=real[1120])))
            status, _, err = main(bad, good[1])
            self.assertEqual(status, 1)
            self.assertIn("droppedAudioSeconds", err)
            self.assertIn("overloadEvents", err)
            (root / "en1.wav").write_bytes(b"changed")
            real = {t: evidence_module.corpus(root) for t in POLICY["tiers"]}
            status, _, err = main(*good)
            self.assertEqual(status, 1)
            self.assertIn("stale evidence", err)

    def test_checked_in_policy_is_complete(self):
        gate.check_policy(copy.deepcopy(POLICY))
        self.assertEqual(POLICY["tiers"], [1120, 2240])


if __name__ == "__main__":
    unittest.main()
