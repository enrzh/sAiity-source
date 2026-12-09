#!/usr/bin/env python3
"""Fingerprint local benchmark inputs without retaining transcript contents."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import subprocess
import sys


def digest(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True, separators=(",", ":")).encode()).hexdigest()


def file_hash(path):
    result = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            result.update(block)
    return result.hexdigest()


def tree_hash(path):
    if path.is_file():
        return file_hash(path)
    files = sorted(p for p in path.rglob("*") if p.is_file())
    if not files:
        raise ValueError(f"missing or empty model: {path.name}")
    return digest({p.relative_to(path).as_posix(): file_hash(p) for p in files})


def corpus(directory):
    manifest = directory / "manifest.json"
    files = sorted(p for p in directory.iterdir() if p.suffix.lower() == ".wav" and p.is_file())
    if not files:
        raise ValueError("no benchmark recordings")
    recordings = {p.name: file_hash(p) for p in files}
    return {"manifestSHA256": file_hash(manifest), "recordings": recordings,
            "corpusSHA256": digest(recordings)}


def command(*args):
    return subprocess.check_output(args, text=True, stderr=subprocess.DEVNULL).strip()


def configuration(profile, environment=os.environ):
    if profile != "captions":
        raise ValueError("unknown benchmark profile")
    prefix = "SYLLIVRA_CAPTION_BENCHMARK_"
    chunk = int(environment.get(prefix + "CHUNK_MS", "1120"))
    runs = int(environment.get(prefix + "RUNS", "3"))
    realtime = environment.get(prefix + "REALTIME", "1")
    translation = environment.get(prefix + "TRANSLATION", "off")
    target = environment.get(prefix + "TARGET", "de") if translation != "off" else None
    if chunk != 1120 or not 1 <= runs <= 10 or realtime not in ("0", "1"):
        raise ValueError("unsupported benchmark chunk size (the app ships 1120 ms), runs or realtime setting")
    if translation not in ("off", "madlad"):
        raise ValueError("unknown translation engine")
    if target is not None and (not target.strip() or target in ("auto", "und", "unknown")):
        raise ValueError("translation requires an explicit target language")
    return {"profile": profile, "language": "auto", "chunkMs": chunk, "runs": runs,
            "realtime": realtime == "1", "preview": None,
            "cleanup": "off", "cleanupModel": None, "translation": translation, "target": target}


def capture(directory, profile, model_root, environment=os.environ):
    config = configuration(profile, environment)
    chunk = config["chunkMs"]
    models = environment.get("SYLLIVRA_CAPTION_BENCHMARK_MODELS", "nemotron").split(",")
    paths = {}
    for model in models:
        if model == "nemotron": paths[f"nemotron-{chunk}"] = model_root / "nemotron-multilingual/multilingual" / f"{chunk}ms"
        else: raise ValueError(f"unknown benchmark model: {model}")
    translation = config["translation"]
    if translation == "madlad": paths["madlad"] = model_root / "madlad/int4"
    elif translation != "off": raise ValueError("unknown translation engine")
    hardware = {"model": command("sysctl", "-n", "hw.model"), "arch": platform.machine(),
                "memoryBytes": int(command("sysctl", "-n", "hw.memsize")),
                "macOS": command("sw_vers", "-productVersion"), "osBuild": command("sw_vers", "-buildVersion"),
                "toolchain": command("xcodebuild", "-version"), "swift": command("xcrun", "swift", "--version"),
                "sdk": command("xcrun", "--sdk", "macosx", "--show-sdk-version")}
    return {"schema": 1, "corpus": corpus(directory), "models": {name: tree_hash(path) for name, path in paths.items()},
            "hardware": hardware, "configuration": config}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("fixtures", type=Path)
    parser.add_argument("--profile", required=True, choices=("captions",))
    parser.add_argument("--model-root", type=Path, default=Path.home() / "Library/Application Support/de.aiity.saiity/Models")
    args = parser.parse_args()
    try:
        print(json.dumps(capture(args.fixtures, args.profile, args.model_root), sort_keys=True, allow_nan=False))
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        print(f"FATAL: benchmark evidence unavailable: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
