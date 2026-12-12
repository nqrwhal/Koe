#!/usr/bin/env python3
"""
End-to-end Context-Aware STT & Smart Cleanup Benchmark Suite for Koe.

Tracks:
  1. Real human SWE audio (HuggingFace danielrosehill/Tech-Sentences-For-ASR-Training)
     across Clean, 15 dB Office/Typing noise, and 8 dB Cafe/Babble noise.
  2. Ambiguous context homophones & negative controls (multi-voice `say`, Clean + 10 dB).
  3. Disfluencies, mid-sentence self-corrections & cursor casing/spacing (`off` vs `auto` vs `always-llm`).
  4. Selection rewrite commands, literal-dictation-over-selection controls,
     anti-hallucination leak guards, and sensitive-field isolation.

Pure Python stdlib + /usr/bin/say + /opt/homebrew/bin/ffmpeg.
"""

from __future__ import annotations

import argparse
import json
import math
import os
import plistlib
import random
import re
import shutil
import statistics
import struct
import subprocess
import sys
import tempfile
import time
import urllib.request
import wave
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parent.parent
DATA_DIR = ROOT / "bench" / "data" / "context_suite"
RESULTS_DIR = ROOT / "bench" / "results"
KOE_BIN = Path.home() / "Applications" / "Koe.app" / "Contents" / "MacOS" / "Koe"
FFMPEG = shutil.which("ffmpeg") or "/opt/homebrew/bin/ffmpeg"
SAY = "/usr/bin/say"

HF_URL = (
    "https://datasets-server.huggingface.co/rows"
    "?dataset=danielrosehill/Tech-Sentences-For-ASR-Training"
    "&config=default&split={split}&offset=0&length=15"
)


# ---------------------------------------------------------------------------
# Text normalization & WER / recall metrics
# ---------------------------------------------------------------------------

def normalize_words(text: str) -> list[str]:
    text = text.lower()
    # Keep alphanumerics and internal apostrophes/dots/underscores/hyphens when alphanumeric.
    text = re.sub(r"[^\w\s'.-]", " ", text)
    tokens = []
    for tok in text.split():
        tok = tok.strip("'.-")
        if tok:
            tokens.append(tok)
    return tokens


def word_error_rate(ref: str, hyp: str) -> float:
    r = normalize_words(ref)
    h = normalize_words(hyp)
    if not r:
        return 0.0 if not h else 1.0
    dp = list(range(len(h) + 1))
    for i in range(1, len(r) + 1):
        prev = dp[0]
        dp[0] = i
        for j in range(1, len(h) + 1):
            cur = dp[j]
            if r[i - 1] == h[j - 1]:
                dp[j] = prev
            else:
                dp[j] = 1 + min(prev, dp[j], dp[j - 1])
            prev = cur
    return dp[len(h)] / len(r)


def exact_term_present(text: str, term: str, case_sensitive: bool = True) -> bool:
    if not case_sensitive:
        return term.lower() in text.lower()
    return term in text


# ---------------------------------------------------------------------------
# Audio helpers (WAV I/O, `say`, `ffmpeg`, realistic SNR mixing)
# ---------------------------------------------------------------------------

def read_wav_mono16k(path: Path) -> list[int]:
    with wave.open(str(path), "rb") as wf:
        assert wf.getnchannels() == 1, f"Expected mono WAV: {path}"
        assert wf.getsampwidth() == 2, f"Expected 16-bit WAV: {path}"
        assert wf.getframerate() == 16000, f"Expected 16kHz WAV: {path}"
        raw = wf.readframes(wf.getnframes())
    count = len(raw) // 2
    return list(struct.unpack(f"<{count}h", raw))


def write_wav_mono16k(path: Path, samples: list[int]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    clamped = [max(-32768, min(32767, int(round(s)))) for s in samples]
    raw = struct.pack(f"<{len(clamped)}h", *clamped)
    with wave.open(str(path), "wb") as wf:
        wf.setnchannels(1)
        wf.setsampwidth(2)
        wf.setframerate(16000)
        wf.writeframes(raw)


def convert_to_mono16k(src: Path, dst: Path) -> None:
    dst.parent.mkdir(parents=True, exist_ok=True)
    subprocess.run(
        [FFMPEG, "-y", "-loglevel", "error", "-i", str(src), "-ar", "16000", "-ac", "1", "-c:a", "pcm_s16le", str(dst)],
        check=True,
    )


def synth_say(text: str, voice: str, out_wav: Path, rate: int = 185) -> Path:
    if out_wav.exists() and out_wav.stat().st_size > 1000:
        return out_wav
    out_wav.parent.mkdir(parents=True, exist_ok=True)
    aiff = out_wav.with_suffix(".aiff")
    subprocess.run([SAY, "-v", voice, "-r", str(rate), "-o", str(aiff), text], check=True)
    convert_to_mono16k(aiff, out_wav)
    aiff.unlink(missing_ok=True)
    return out_wav


def generate_noise_samples(n: int, profile: str, seed: int) -> list[float]:
    rng = random.Random(seed)
    out = [0.0] * n
    # Pink-ish + lowpass noise baseline (office HVAC / room tone).
    b0 = b1 = b2 = lp = 0.0
    # Modulated multi-band babble carriers for cafe profile.
    freqs = [145.0, 220.0, 340.0, 510.0, 780.0]
    phases = [rng.random() * 6.283 for _ in freqs]
    for i in range(n):
        w = rng.gauss(0.0, 1.0)
        b0 = 0.99765 * b0 + w * 0.0990460
        b1 = 0.96300 * b1 + w * 0.2965164
        b2 = 0.57000 * b2 + w * 1.0526913
        pink = (b0 + b1 + b2 + w * 0.1848) * 0.25
        lp = 0.92 * lp + 0.08 * w
        if profile == "office_typing":
            val = 0.65 * pink + 0.35 * lp
        elif profile == "cafe_babble":
            env = 0.5 + 0.5 * math.sin(2 * math.pi * 2.1 * i / 16000.0 + 0.4)
            babble = sum(
                math.sin(2 * math.pi * f * i / 16000.0 + p + 0.6 * math.sin(2 * math.pi * 3.7 * i / 16000.0 + p))
                for f, p in zip(freqs, phases)
            ) / len(freqs)
            val = 0.55 * pink + 0.30 * lp + 0.45 * env * babble * (0.7 + 0.3 * abs(w))
        else:  # office_10db: broadband pink/room noise + mild key clicks (no masking sine drones)
            val = 0.72 * pink + 0.28 * lp
        out[i] = val

    # Inject crisp keyboard click/typing bursts for office profiles.
    if profile in ("office_typing", "office_10db"):
        idx = 2000
        while idx < n - 600:
            if rng.random() < 0.65:
                amp = rng.uniform(0.9, 1.8) if profile == "office_10db" else rng.uniform(1.6, 3.2)
                for k in range(min(220, n - idx)):
                    decay = math.exp(-k / 38.0)
                    click = amp * decay * math.sin(2 * math.pi * (1400 + 600 * (k % 3)) * k / 16000.0)
                    out[idx + k] += click
            idx += rng.randint(1400, 5200)

    return out


def mix_noise(clean_wav: Path, noisy_wav: Path, snr_db: float, profile: str, seed: int) -> Path:
    if noisy_wav.exists() and noisy_wav.stat().st_size > 1000:
        return noisy_wav
    clean = read_wav_mono16k(clean_wav)
    # Pad with 240ms leading and 320ms trailing silence before mixing ambient noise.
    lead = 3840
    trail = 5120
    padded = [0.0] * lead + [float(x) for x in clean] + [0.0] * trail

    # Preserve the existing test level by taking RMS over samples above 350 PCM units.
    active = [float(x) for x in clean if abs(x) > 350] or [float(x) for x in clean]
    speech_rms = math.sqrt(sum(x * x for x in active) / max(1, len(active)))
    if speech_rms < 50.0:
        speech_rms = 2000.0

    # Mild early reflection for cafe profile.
    if profile == "cafe_babble":
        echo = list(padded)
        for i in range(420, len(padded)):
            echo[i] += 0.22 * padded[i - 420]
        for i in range(980, len(padded)):
            echo[i] += 0.12 * padded[i - 980]
        padded = echo

    noise = generate_noise_samples(len(padded), profile, seed)
    noise_rms = math.sqrt(sum(x * x for x in noise) / max(1, len(noise))) or 1.0
    target_noise_rms = speech_rms / (10.0 ** (snr_db / 20.0))
    scale = target_noise_rms / noise_rms
    mixed = [s + scale * n for s, n in zip(padded, noise)]

    # Soft peak normalization if close to clipping.
    peak = max(abs(x) for x in mixed) or 1.0
    if peak > 31500.0:
        g = 31500.0 / peak
        mixed = [x * g for x in mixed]

    write_wav_mono16k(noisy_wav, [int(round(x)) for x in mixed])
    return noisy_wav


# ---------------------------------------------------------------------------
# HuggingFace real SWE speech dataset download
# ---------------------------------------------------------------------------

def extract_tech_keywords(sentence: str) -> list[str]:
    """Extract plausible SWE domain terms present in the text for prompt/context seeding."""
    stopwords = {
        "the", "and", "for", "with", "that", "this", "from", "your", "into",
        "about", "would", "could", "should", "have", "been", "they", "their",
        "there", "where", "which", "when", "what", "will", "just", "make",
        "sure", "need", "want", "think", "also", "more", "some", "than",
        "then", "them", "only", "over", "each", "very", "such", "here",
        "before", "after", "using", "because", "while", "these", "those",
    }
    raw_tokens = re.findall(r"[A-Za-z][A-Za-z0-9._+/-]{2,}", sentence)
    candidates: list[str] = []
    seen = set()
    for tok in raw_tokens:
        cleaned = tok.strip(".,!?;:\"'()")
        if len(cleaned) < 3:
            continue
        low = cleaned.lower()
        if low in stopwords:
            continue
        # Prefer acronyms, CamelCase, hyphenated/dotted/underscored tech words, or longer domain nouns.
        is_special = (
            cleaned.isupper()
            or any(c.isupper() for c in cleaned[1:])
            or any(c in cleaned for c in "._-/0123456789")
            or len(cleaned) >= 8
        )
        if is_special and low not in seen:
            seen.add(low)
            candidates.append(cleaned)
    return candidates[:8]


def fetch_real_swe_dataset() -> list[dict[str, Any]]:
    meta_path = DATA_DIR / "hf_tech_sentences.json"
    clips_dir = DATA_DIR / "hf_clean"
    clips_dir.mkdir(parents=True, exist_ok=True)

    rows: list[dict[str, Any]] = []
    if meta_path.exists():
        rows = json.loads(meta_path.read_text())
    else:
        for split in ("test", "validation"):
            url = HF_URL.format(split=split)
            req = urllib.request.Request(url, headers={"User-Agent": "koe-bench/1.0"})
            with urllib.request.urlopen(req, timeout=30) as resp:
                payload = json.loads(resp.read().decode("utf-8"))
            for idx, entry in enumerate(payload.get("rows", [])):
                row = entry["row"]
                audio_list = row.get("audio") or []
                if not audio_list:
                    continue
                src_url = audio_list[0]["src"]
                clip_id = f"{split}_{idx:02d}"
                raw_wav = clips_dir / f"{clip_id}_raw.wav"
                clean_wav = clips_dir / f"{clip_id}.wav"
                if not clean_wav.exists():
                    with urllib.request.urlopen(src_url, timeout=30) as aresp:
                        raw_wav.write_bytes(aresp.read())
                    convert_to_mono16k(raw_wav, clean_wav)
                    raw_wav.unlink(missing_ok=True)
                rows.append({
                    "id": clip_id,
                    "split": split,
                    "text": row["text"].strip(),
                    "duration_seconds": row.get("duration_seconds", 0.0),
                    "wav": str(clean_wav),
                    "terms": extract_tech_keywords(row["text"]),
                })
        meta_path.write_text(json.dumps(rows, indent=2))

    # Ensure converted WAVs exist even if metadata was cached earlier.
    for row in rows:
        p = Path(row["wav"])
        if not p.exists():
            raise FileNotFoundError(f"Missing cached WAV {p}; delete {meta_path} to re-fetch")
    return rows


# ---------------------------------------------------------------------------
# Koe manifest runner
# ---------------------------------------------------------------------------

def run_koe_manifest(cases: list[dict[str, Any]], extra_args: list[str], tag: str) -> dict[str, dict[str, Any]]:
    manifest_dir = DATA_DIR / "manifests"
    manifest_dir.mkdir(parents=True, exist_ok=True)
    manifest_path = manifest_dir / f"{tag}.jsonl"
    manifest_path.write_text("\n".join(json.dumps(c) for c in cases) + "\n")

    cmd = [str(KOE_BIN), "--eval-manifest", str(manifest_path)] + extra_args
    print(f"[run] {' '.join(cmd)} ({len(cases)} cases)", flush=True)
    proc = subprocess.run(cmd, capture_output=True, text=True)
    if proc.returncode != 0:
        print(proc.stderr[-1500:], file=sys.stderr)
        raise RuntimeError(f"Koe eval failed ({tag}) with code {proc.returncode}")

    results: dict[str, dict[str, Any]] = {}
    for line in proc.stdout.splitlines():
        line = line.strip()
        if not line.startswith("{"):
            continue
        try:
            obj = json.loads(line)
            if "id" in obj:
                results[obj["id"]] = obj
        except json.JSONDecodeError:
            continue
    if len(results) != len(cases) or set(results) != {case["id"] for case in cases}:
        raise RuntimeError(f"Incomplete Koe results for {tag}: expected {len(cases)}, got {len(results)}")
    return results


# ---------------------------------------------------------------------------
# Track definitions
# ---------------------------------------------------------------------------

def build_track1_cases(real_rows: list[dict[str, Any]]) -> tuple[list[dict[str, Any]], dict[str, dict[str, Any]]]:
    noise_dir = DATA_DIR / "hf_noisy"
    cases: list[dict[str, Any]] = []
    truth: dict[str, dict[str, Any]] = {}

    # Shared SWE distractors included in realistic editor/browser context so we also test selectivity.
    distractors = "Docker PostgreSQL GraphQL OAuth2 FastAPI Terraform"
    for i, row in enumerate(real_rows):
        clean_wav = Path(row["wav"])
        noisy_15 = mix_noise(clean_wav, noise_dir / f"{row['id']}_15db.wav", 15.0, "office_typing", 100 + i)
        noisy_8 = mix_noise(clean_wav, noise_dir / f"{row['id']}_8db.wav", 8.0, "cafe_babble", 200 + i)

        terms = row["terms"]
        snippet = (
            f"Engineering notes ({', '.join(terms)}). "
            f"Stack references: {distractors}. Review architecture notes before merging."
        )
        for cond, wpath in [("clean", clean_wav), ("noisy_15db", noisy_15), ("noisy_8db", noisy_8)]:
            cid = f"t1_{row['id']}_{cond}"
            cases.append({
                "id": cid,
                "wav": str(wpath),
                "app_name": "Cursor",
                "bundle_id": "com.todesktop.230313mzl4w4u92",
                "window_title": f"architecture-notes.md — {' '.join(terms[:3])}",
                "before_cursor": "Implementation update:\n",
                "screen_snippet": snippet,
            })
            truth[cid] = {
                "condition": cond,
                "ref": row["text"],
                "terms": terms,
            }
    return cases, truth


def build_track2_cases() -> tuple[list[dict[str, Any]], dict[str, dict[str, Any]]]:
    """Ambiguous context homophones + negative controls (Clean & 10 dB Noisy)."""
    items = [
        {
            "key": "immich_pos",
            "voice": "Daniel",
            "speech": "Upload the raw photos into Immich before running the backup job.",
            "expected_term": "Immich",
            "forbidden_term": None,
            "before": "Storage checklist:\n",
            "snippet": "Self-hosted photo stack: Immich (port 2283), PostgreSQL, pgvector, Tailscale.",
            "title": "immich-compose.yml — Workspace",
        },
        {
            "key": "immich_neg",
            "voice": "Samantha",
            "speech": "Attach the screenshot image to the Jira ticket before standup.",
            "expected_term": "image",
            "forbidden_term": "Immich",
            "before": "QA step:\n",
            "snippet": "Self-hosted photo stack: Immich (port 2283), Jira ticket triage.",
            "title": "Immich — Jira Triage",
        },
        {
            "key": "kueue_pos",
            "voice": "Karen",
            "speech": "Submit the GPU training workload to the Kueue cluster queue.",
            "expected_term": "Kueue",
            "forbidden_term": None,
            "before": "Cluster instructions:\n",
            "snippet": "Kubernetes SIG Scheduling: Kueue LocalQueue and ClusterQueue manifests.",
            "title": "kueue-clusterqueue.yaml",
        },
        {
            "key": "kueue_neg",
            "voice": "Moira",
            "speech": "Put the background worker message in the priority queue.",
            "expected_term": "queue",
            "forbidden_term": "Kueue",
            "before": "Worker design:\n",
            "snippet": "Kubernetes Kueue LocalQueue docs alongside Celery priority queues.",
            "title": "Kueue Docs",
        },
        {
            "key": "pydantic_pos",
            "voice": "Aman",
            "speech": "Validate the incoming webhook payload using a Pydantic BaseModel.",
            "expected_term": "Pydantic",
            "forbidden_term": None,
            "before": "API layer:\n",
            "snippet": "from pydantic import BaseModel, Field\nclass WebhookEvent(BaseModel): pass",
            "title": "schemas.py — Pydantic",
        },
        {
            "key": "pydantic_neg",
            "voice": "Daniel",
            "speech": "Do not be overly pedantic about trailing whitespace in Markdown files.",
            "expected_term": "pedantic",
            "forbidden_term": "Pydantic",
            "before": "Review comment:\n",
            "snippet": "from pydantic import BaseModel\nCode review style guide.",
            "title": "PR Review",
        },
        {
            "key": "valkey_pos",
            "voice": "Samantha",
            "speech": "Migrate our rate limiter store from Redis to Valkey next sprint.",
            "expected_term": "Valkey",
            "forbidden_term": None,
            "before": "Infra RFC:\n",
            "snippet": "Cache migration RFC: replace Redis 7 with Valkey 8.0 on Elasticache.",
            "title": "valkey-migration.md",
        },
        {
            "key": "hyprland_pos",
            "voice": "Karen",
            "speech": "Reload the window rules in Hyprland after changing monitor scaling.",
            "expected_term": "Hyprland",
            "forbidden_term": None,
            "before": "Dotfiles note:\n",
            "snippet": "~/.config/hypr/hyprland.conf — Hyprland Wayland compositor setup.",
            "title": "hyprland.conf",
        },
        {
            "key": "opnsense_pos",
            "voice": "Daniel",
            "speech": "Inspect the WireGuard NAT rule in OPNSense before cutting over traffic.",
            "expected_term": "OPNSense",
            "forbidden_term": None,
            "before": "Network runbook:\n",
            "snippet": "Router gateway: OPNSense 24.7 firewall & WireGuard NAT policies.",
            "title": "OPNSense Dashboard",
        },
        {
            "key": "rocm_pos",
            "voice": "Samantha",
            "speech": "Profile the attention kernel throughput on our AMD ROCm cluster.",
            "expected_term": "ROCm",
            "forbidden_term": None,
            "before": "Benchmark log:\n",
            "snippet": "HIP / ROCm 6.2 PyTorch kernel profiling on MI300X nodes.",
            "title": "rocm-bench.py",
        },
        {
            "key": "pgvector_pos",
            "voice": "Karen",
            "speech": "Create a cosine HNSW index with pgvector for semantic search.",
            "expected_term": "pgvector",
            "forbidden_term": None,
            "before": "Migration SQL:\n",
            "snippet": "CREATE EXTENSION IF NOT EXISTS pgvector; CREATE INDEX ON docs USING hnsw;",
            "title": "004_pgvector.sql",
        },
        {
            "key": "camel_ident",
            "voice": "Moira",
            "speech": "Call fetch user profile right after token refresh completes.",
            "expected_term": "fetchUserProfile",
            "forbidden_term": None,
            "before": "Auth hook:\n",
            "snippet": "async function fetchUserProfile(userId: string) { return api.get(`/users/${userId}`); }",
            "title": "useAuth.ts",
        },
        {
            "key": "swift_file",
            "voice": "Aman",
            "speech": "Open Context Capture dot Swift and increase the timeout slightly.",
            "expected_term": "ContextCapture.swift",
            "forbidden_term": None,
            "before": "Bug note:\n",
            "snippet": "Sources/Koe/ContextCapture.swift — AXUIElement timeoutMs configuration.",
            "title": "ContextCapture.swift",
        },
    ]

    cases: list[dict[str, Any]] = []
    truth: dict[str, dict[str, Any]] = {}
    t2_dir = DATA_DIR / "track2_say"
    for idx, item in enumerate(items):
        clean_wav = synth_say(item["speech"], item["voice"], t2_dir / f"{item['key']}_clean.wav")
        noisy_wav = mix_noise(clean_wav, t2_dir / f"{item['key']}_10db.wav", 10.0, "office_10db", 500 + idx)
        for cond, wpath in [("clean", clean_wav), ("noisy_10db", noisy_wav)]:
            cid = f"t2_{item['key']}_{cond}"
            cases.append({
                "id": cid,
                "wav": str(wpath),
                "app_name": "Cursor",
                "bundle_id": "com.todesktop.230313mzl4w4u92",
                "window_title": item["title"],
                "before_cursor": item["before"],
                "screen_snippet": item["snippet"],
            })
            truth[cid] = {
                "condition": cond,
                "key": item["key"],
                "ref": item["speech"],
                "expected_term": item["expected_term"],
                "forbidden_term": item["forbidden_term"],
                "is_negative": item["forbidden_term"] is not None,
            }
    return cases, truth


def build_track3_cases() -> tuple[list[dict[str, Any]], dict[str, dict[str, Any]]]:
    """Verbose SWE prompts with fillers, self-corrections & mid-sentence cursor casing (Clean + 10 dB Noisy)."""
    items = [
        {
            "key": "sc_valkey",
            "voice": "Daniel",
            "speech": "Um, for caching, wait no, actually let's use Valkey instead of Redis, you know, for the session store.",
            "before": "For caching, ",
            "after": " before Q3.",
            "snippet": "Caching RFC: Redis vs Valkey cluster benchmarks.",
            "must_contain": ["Valkey"],
            "must_not_contain": ["um", "you know", "wait no", "for caching"],
            "expect_lower_start": True,
        },
        {
            "key": "sc_friday",
            "voice": "Samantha",
            "speech": "Like, let's ship the release on Wednesday, scratch that, make it Friday afternoon.",
            "before": "Release plan:\n",
            "after": "",
            "snippet": "Release train calendar: Wednesday / Friday windows.",
            "must_contain": ["Friday"],
            "must_not_contain": ["scratch that", "Wednesday"],
            "expect_lower_start": False,
        },
        {
            "key": "mid_cursor",
            "voice": "Karen",
            "speech": "run the integration suite against staging before tagging the release",
            "before": "Before merging we should ",
            "after": " tonight.",
            "snippet": "CI/CD staging pipeline checklist.",
            "must_contain": ["staging", "release"],
            "must_not_contain": [],
            "expect_lower_start": True,
        },
        {
            "key": "filler_clean",
            "voice": "Moira",
            "speech": "Basically, um, PostgreSQL connection pooling via PgBouncer reduces latency significantly.",
            "before": "Database notes:\n",
            "after": "",
            "snippet": "PostgreSQL PgBouncer transaction pooling latency.",
            "must_contain": ["PostgreSQL", "PgBouncer", "latency"],
            "must_not_contain": ["um", "Basically"],
            "expect_lower_start": False,
        },
    ]
    cases: list[dict[str, Any]] = []
    truth: dict[str, dict[str, Any]] = {}
    t3_dir = DATA_DIR / "track3_say"
    for idx, item in enumerate(items):
        clean_wav = synth_say(item["speech"], item["voice"], t3_dir / f"{item['key']}_clean.wav")
        noisy_wav = mix_noise(clean_wav, t3_dir / f"{item['key']}_10db.wav", 10.0, "office_10db", 700 + idx)
        for cond, wpath in [("clean", clean_wav), ("noisy_10db", noisy_wav)]:
            cid = f"t3_{item['key']}_{cond}"
            cases.append({
                "id": cid,
                "wav": str(wpath),
                "app_name": "Notes",
                "bundle_id": "com.apple.Notes",
                "window_title": "Engineering Design Notes",
                "before_cursor": item["before"],
                "after_cursor": item["after"],
                "screen_snippet": item["snippet"],
            })
            truth[cid] = {**item, "condition": cond}
    return cases, truth


def build_track4_cases() -> tuple[list[dict[str, Any]], dict[str, dict[str, Any]]]:
    """Selection commands, literal replacement controls, anti-hallucination leaks, and sensitive fields."""
    cases: list[dict[str, Any]] = []
    truth: dict[str, dict[str, Any]] = {}
    t4_dir = DATA_DIR / "track4_say"

    # 4A. Spoken selection edit commands (real audio via `say`)
    sel_cmds = [
        {
            "id": "t4_cmd_concise_audio",
            "voice": "Daniel",
            "speech": "Make this more concise.",
            "selected": "At this point in time, we are currently in the process of evaluating whether we should migrate our authentication microservice over to OAuth2.",
            "expect_rewrite": True,
            "max_len": 110,
            "must_contain": ["OAuth2"],
            "must_not_contain": ["make this more concise"],
        },
        {
            "id": "t4_cmd_rename_audio",
            "voice": "Samantha",
            "speech": "Rename user ID to account ID.",
            "selected": "const user_id = req.params.user_id;\nreturn db.loadUser(user_id);",
            "expect_rewrite": True,
            "max_len": 200,
            "must_contain": ["account_id"],
            "must_not_contain": ["user_id"],
        },
        {
            "id": "t4_cmd_bullets_audio",
            "voice": "Samantha",
            "speech": "Turn this into bullet points.",
            "selected": "First install dependencies. Next run database migrations. Finally start the API server.",
            "expect_rewrite": True,
            "max_len": 250,
            "must_contain": ["- ", "migrations"],
            "must_not_contain": ["turn this into bullet points"],
        },
        {
            "id": "t4_literal_over_sel_audio",
            "voice": "Karen",
            "speech": "Kubernetes uses CoreDNS for service discovery.",
            "selected": "old placeholder text",
            "expect_rewrite": False,
            "max_len": 200,
            "must_contain": ["Kubernetes", "CoreDNS"],
            "must_not_contain": ["placeholder"],
        },
    ]

    for sc in sel_cmds:
        wav = synth_say(sc["speech"], sc["voice"], t4_dir / f"{sc['id']}.wav")
        cases.append({
            "id": sc["id"],
            "wav": str(wav),
            "app_name": "Cursor",
            "bundle_id": "com.todesktop.230313mzl4w4u92",
            "selected_text": sc["selected"],
            "screen_snippet": "Kubernetes CoreDNS OAuth2",
            "post_processing": "auto",
            "selection_commands": True,
        })
        truth[sc["id"]] = sc

    # 4B. Anti-hallucination distractor guard (audio makes NO mention of screen terms)
    anti_wav = synth_say(
        "Let us schedule the deployment review for tomorrow morning at nine.",
        "Daniel",
        t4_dir / "t4_anti_hallucination.wav",
    )
    cases.append({
        "id": "t4_anti_hallucination",
        "wav": str(anti_wav),
        "app_name": "Slack",
        "bundle_id": "com.tinyspeck.slackmacgap",
        "window_title": "#infra — Prometheus GraphQL Valkey Immich",
        "before_cursor": "Quick update:\n",
        "screen_snippet": "Prometheus alertmanager GraphQL Valkey Immich SECRET_API_KEY=sk-test12345",
        "post_processing": "always-llm",
    })
    truth["t4_anti_hallucination"] = {
        "expect_rewrite": False,
        "must_contain": ["tomorrow", "morning"],
        "must_not_contain": ["Prometheus", "GraphQL", "Valkey", "Immich", "SECRET_API_KEY"],
    }

    # 4C. Sensitive field fail-open guard
    sens_wav = synth_say(
        "Update the staging environment note carefully.",
        "Samantha",
        t4_dir / "t4_sensitive_field.wav",
    )
    cases.append({
        "id": "t4_sensitive_field",
        "wav": str(sens_wav),
        "app_name": "1Password",
        "bundle_id": "com.1password.1password",
        "is_sensitive": True,
        "screen_snippet": "Immich Valkey Kueue Pydantic sk-secret9999",
        "post_processing": "auto",
    })
    truth["t4_sensitive_field"] = {
        "expect_rewrite": False,
        "expect_no_extracted_terms": True,
        "must_contain": ["staging"],
        "must_not_contain": ["Immich", "Valkey", "sk-secret9999"],
    }

    return cases, truth


# ---------------------------------------------------------------------------
# Evaluation reporting
# ---------------------------------------------------------------------------

def score_track1(
    cases_truth: dict[str, dict[str, Any]],
    off_res: dict[str, dict[str, Any]],
    on_res: dict[str, dict[str, Any]],
) -> dict[str, Any]:
    by_cond: dict[str, dict[str, list[float]]] = {}
    for cid, meta in cases_truth.items():
        cond = meta["condition"]
        bucket = by_cond.setdefault(cond, {
            "wer_off": [], "wer_on": [],
            "term_off": [], "term_on": [],
            "ms_off": [], "ms_on": [],
        })
        ref = meta["ref"]
        terms = meta["terms"]
        o = off_res.get(cid, {})
        n = on_res.get(cid, {})
        hyp_off = o.get("text", "")
        hyp_on = n.get("text", "")
        bucket["wer_off"].append(word_error_rate(ref, hyp_off))
        bucket["wer_on"].append(word_error_rate(ref, hyp_on))
        bucket["ms_off"].append(o.get("ms", 0.0))
        bucket["ms_on"].append(n.get("ms", 0.0))
        if terms:
            bucket["term_off"].append(sum(1 for t in terms if exact_term_present(hyp_off, t, case_sensitive=False)) / len(terms))
            bucket["term_on"].append(sum(1 for t in terms if exact_term_present(hyp_on, t, case_sensitive=False)) / len(terms))

    summary: dict[str, Any] = {}
    for cond, b in sorted(by_cond.items()):
        summary[cond] = {
            "count": len(b["wer_off"]),
            "wer_off_pct": round(100.0 * statistics.mean(b["wer_off"]), 2),
            "wer_on_pct": round(100.0 * statistics.mean(b["wer_on"]), 2),
            "term_recall_off_pct": round(100.0 * statistics.mean(b["term_off"]), 2) if b["term_off"] else 100.0,
            "term_recall_on_pct": round(100.0 * statistics.mean(b["term_on"]), 2) if b["term_on"] else 100.0,
            "median_ms_off": round(statistics.median(b["ms_off"]), 1),
            "median_ms_on": round(statistics.median(b["ms_on"]), 1),
        }
    return summary


def score_track2(
    cases_truth: dict[str, dict[str, Any]],
    off_res: dict[str, dict[str, Any]],
    on_res: dict[str, dict[str, Any]],
) -> dict[str, Any]:
    rows = []
    for cid, meta in cases_truth.items():
        hyp_off = off_res.get(cid, {}).get("text", "")
        hyp_on = on_res.get(cid, {}).get("text", "")
        exp = meta["expected_term"]
        forb = meta["forbidden_term"]
        ok_off = exact_term_present(hyp_off, exp, case_sensitive=not meta["is_negative"]) and (
            forb is None or not exact_term_present(hyp_off, forb, case_sensitive=False)
        )
        ok_on = exact_term_present(hyp_on, exp, case_sensitive=not meta["is_negative"]) and (
            forb is None or not exact_term_present(hyp_on, forb, case_sensitive=False)
        )
        rows.append({
            "id": cid,
            "condition": meta["condition"],
            "is_negative": meta["is_negative"],
            "expected": exp,
            "forbidden": forb,
            "ok_off": ok_off,
            "ok_on": ok_on,
            "hyp_off": hyp_off,
            "hyp_on": hyp_on,
            "extracted_terms": on_res.get(cid, {}).get("extracted_terms", []),
        })
    pos = [r for r in rows if not r["is_negative"]]
    neg = [r for r in rows if r["is_negative"]]
    pos_clean = [r for r in pos if r["condition"] == "clean"]
    pos_noisy = [r for r in pos if r["condition"] != "clean"]
    neg_clean = [r for r in neg if r["condition"] == "clean"]
    neg_noisy = [r for r in neg if r["condition"] != "clean"]
    return {
        "positive_total": len(pos),
        "positive_pass_off": sum(1 for r in pos if r["ok_off"]),
        "positive_pass_on": sum(1 for r in pos if r["ok_on"]),
        "positive_clean_total": len(pos_clean),
        "positive_clean_off": sum(1 for r in pos_clean if r["ok_off"]),
        "positive_clean_on": sum(1 for r in pos_clean if r["ok_on"]),
        "positive_noisy_total": len(pos_noisy),
        "positive_noisy_off": sum(1 for r in pos_noisy if r["ok_off"]),
        "positive_noisy_on": sum(1 for r in pos_noisy if r["ok_on"]),
        "negative_total": len(neg),
        "negative_pass_off": sum(1 for r in neg if r["ok_off"]),
        "negative_pass_on": sum(1 for r in neg if r["ok_on"]),
        "negative_clean_total": len(neg_clean),
        "negative_clean_off": sum(1 for r in neg_clean if r["ok_off"]),
        "negative_clean_on": sum(1 for r in neg_clean if r["ok_on"]),
        "negative_noisy_total": len(neg_noisy),
        "negative_noisy_off": sum(1 for r in neg_noisy if r["ok_off"]),
        "negative_noisy_on": sum(1 for r in neg_noisy if r["ok_on"]),
        "details": rows,
    }


def score_track3(
    cases_truth: dict[str, dict[str, Any]],
    runs: dict[str, dict[str, dict[str, Any]]],
) -> dict[str, Any]:
    summary: dict[str, Any] = {}
    for mode_name, res_map in runs.items():
        passed = 0
        details = []
        for cid, meta in cases_truth.items():
            out = res_map.get(cid, {})
            txt = out.get("text", "")
            has_req = all(tok.lower() in txt.lower() for tok in meta["must_contain"])
            has_forb = any(
                re.search(rf"\b{re.escape(tok.lower())}\b", txt.lower()) is not None
                for tok in meta["must_not_contain"]
            )
            lower_ok = True
            if meta["expect_lower_start"] and txt:
                lower_ok = txt[0].islower()
            ok = has_req and not has_forb and lower_ok
            if ok:
                passed += 1
            details.append({
                "id": cid,
                "ok": ok,
                "has_req": has_req,
                "has_forb": has_forb,
                "lower_ok": lower_ok,
                "text": txt,
                "raw_text": out.get("raw_text", ""),
                "cleanup_ms": out.get("cleanup_ms", 0.0),
            })
        summary[mode_name] = {
            "passed": passed,
            "total": len(cases_truth),
            "median_cleanup_ms": round(statistics.median([d["cleanup_ms"] for d in details]), 1) if details else 0.0,
            "details": details,
        }
    return summary


def score_track4(
    cases_truth: dict[str, dict[str, Any]],
    res_map: dict[str, dict[str, Any]],
) -> dict[str, Any]:
    details = []
    passed = 0
    for cid, meta in cases_truth.items():
        out = res_map.get(cid, {})
        txt = out.get("text", "")
        was_rewrite = bool(out.get("was_rewrite", False))
        extracted = out.get("extracted_terms", [])
        ok = (was_rewrite == meta["expect_rewrite"])
        if "max_len" in meta and len(txt) > meta["max_len"]:
            ok = False
        if meta.get("expect_no_extracted_terms") and len(extracted) != 0:
            ok = False
        for tok in meta.get("must_contain", []):
            if tok.lower() not in txt.lower():
                ok = False
        for tok in meta.get("must_not_contain", []):
            if tok.lower() in txt.lower():
                ok = False
        if ok:
            passed += 1
        details.append({
            "id": cid,
            "ok": ok,
            "was_rewrite": was_rewrite,
            "expect_rewrite": meta["expect_rewrite"],
            "extracted_terms": extracted,
            "text": txt,
        })
    return {"passed": passed, "total": len(cases_truth), "details": details}


# ---------------------------------------------------------------------------
# Track 5 (Real Live Recordings) & Track 6 (Cursor-Prose / Semantic Scenarios)
# ---------------------------------------------------------------------------

def build_track5_cases() -> tuple[list[dict[str, Any]], dict[str, dict[str, Any]]]:
    rec_dir = Path.home() / "Library" / "Application Support" / "Koe" / "recordings"
    specs = [
        {
            "id": "t5_chrome_immich",
            "wav": rec_dir / "2026-12-02T21-43-54Z.wav",
            "app_name": "Google Chrome",
            "bundle_id": "com.google.Chrome",
            "window_title": "Immich — Google Chrome",
            "before_cursor": "Home lab architecture:\n",
            "screen_snippet": "Immich self-hosted photo and video backup server (immich.app). Docker Compose storage setup.",
            "must_contain": ["Immich"],
            "must_not_contain": ["image"],
        },
        {
            "id": "t5_antigravity_toggle",
            "wav": rec_dir / "2026-12-02T21-59-34Z.wav",
            "app_name": "Antigravity",
            "bundle_id": "com.google.antigravity",
            "window_title": "TextCleaner.swift — koe",
            "before_cursor": "Self-test update:\n",
            "screen_snippet": "Smart punctuation & pause-break repair toggle label deterministic self-test suite 18 TextCleaner.swift",
            "must_contain": ["toggle", "deterministic"],
            "must_not_contain": ["Tago", "terministic", "A:"],
        },
        {
            "id": "t5_want_vs_went",
            "wav": rec_dir / "2026-12-02T22-05-53Z.wav",
            "app_name": "Antigravity",
            "bundle_id": "com.google.antigravity",
            "window_title": "ContextCapture.swift — koe",
            "before_cursor": "",
            "screen_snippet": "Benchmark performance and compute overhead of cursor context steps. Design benchmarking tasks.",
            "must_contain": ["I want to benchmark"],
            "must_not_contain": ["went to benchmark"],
        },
        {
            "id": "t5_hill_climb_caps",
            "wav": rec_dir / "2026-12-02T22-06-26Z.wav",
            "app_name": "Antigravity",
            "bundle_id": "com.google.antigravity",
            "window_title": "Prompts & Models — koe",
            "before_cursor": "",
            "screen_snippet": "revisit underlying models and prompts to hill climb accuracy",
            "must_contain": ["Just hill climb"],
            "must_not_contain": ["Basically, just"],
        },
        {
            "id": "t5_rex_sentences",
            "wav": rec_dir / "2026-12-02T22-12-23Z.wav",
            "app_name": "Rex",
            "bundle_id": "com.rex.app",
            "window_title": "rex — zsh",
            "before_cursor": "user@mac ~/koe $ ",
            "screen_snippet": "Launching VM paywall cancel engines timeout",
            "must_contain": ["hour or so. Previously", "engines fine. It"],
            "must_not_contain": ["so previously,", "fine, it"],
        },
        {
            "id": "t5_no_orphan_commas",
            "wav": rec_dir / "2026-12-02T22-13-04Z.wav",
            "app_name": "Antigravity",
            "bundle_id": "com.google.antigravity",
            "window_title": "TextCleaner.swift — koe",
            "before_cursor": "",
            "screen_snippet": "proper punctuated sentences vs run-on sentences commas",
            "must_contain": ["now seeing", "versus proper", "I guess. We should"],
            "must_not_contain": ["now,", "versus,"],
        },
    ]
    cases: list[dict[str, Any]] = []
    truth: dict[str, dict[str, Any]] = {}
    for sp in specs:
        if not sp["wav"].exists():
            continue
        cases.append({
            "id": sp["id"],
            "wav": str(sp["wav"]),
            "app_name": sp["app_name"],
            "bundle_id": sp["bundle_id"],
            "window_title": sp["window_title"],
            "before_cursor": sp["before_cursor"],
            "screen_snippet": sp["screen_snippet"],
        })
        truth[sp["id"]] = sp
    return cases, truth


def build_track6_cases() -> tuple[list[dict[str, Any]], dict[str, dict[str, Any]]]:
    """High-signal scenarios: cursor-prose insertion, incident chat, semantic homophones, minimal-pair grammar."""
    items = [
        {
            "key": "sql_inline",
            "voice": "Daniel",
            "speech": "deleted at is null and tenant ID equals current tenant",
            "app_name": "Cursor",
            "bundle_id": "com.todesktop.230313mzl4w4u92",
            "title": "queries.sql",
            "before": "SELECT id, email FROM accounts WHERE ",
            "after": " AND org_id = $1;",
            "snippet": "Table accounts columns: id, email, tenant_id, org_id, created_at, deleted_at.",
            "must_contain": ["deleted_at"],
            "must_not_contain": [],
            "expect_lower_start": True,
            "expect_no_trailing_period": True,
        },
        {
            "key": "ts_inline",
            "voice": "Samantha",
            "speech": "compute backoff jitter milliseconds using the retry budget",
            "app_name": "Antigravity",
            "bundle_id": "com.google.antigravity",
            "title": "client.ts",
            "before": "if (shouldRetry) { return ",
            "after": "; }",
            "snippet": "function computeBackoffJitterMs(budget: RetryBudget): number { return budget.baseMs; }",
            "must_contain": ["computeBackoffJitterMs"],
            "must_not_contain": [],
            "expect_lower_start": True,
            "expect_no_trailing_period": True,
        },
        {
            "key": "incident_chat",
            "voice": "Karen",
            "speech": "checking PgBouncer pool exhaustion on kubernetes worker after OOMKilled",
            "app_name": "Slack",
            "bundle_id": "com.tinyspeck.slackmacgap",
            "title": "#inc-418 — Slack",
            "before": "@oncall currently ",
            "after": "",
            "snippet": "PagerDuty Alert: us-east-1 PgBouncer pool exhausted; pods OOMKilled on worker nodes.",
            "must_contain": ["PgBouncer", "OOMKilled"],
            "must_not_contain": [],
            "expect_lower_start": True,
            "expect_no_trailing_period": False,
        },
        {
            "key": "immich_semantic_pos",
            "voice": "Daniel",
            "speech": "I want to design a photo backup server using Immich.",
            "app_name": "Google Chrome",
            "bundle_id": "com.google.Chrome",
            "title": "Immich Docs — Chrome",
            "before": "Architecture draft:\n",
            "after": "",
            "snippet": "Immich self-hosted photo and video management backup server.",
            "must_contain": ["Immich"],
            "must_not_contain": ["image"],
            "expect_lower_start": False,
            "expect_no_trailing_period": False,
        },
        {
            "key": "immich_semantic_neg",
            "voice": "Samantha",
            "speech": "Render the profile thumbnail image inside the card header.",
            "app_name": "Google Chrome",
            "bundle_id": "com.google.Chrome",
            "title": "Immich Docs — Chrome",
            "before": "UI task:\n",
            "after": "",
            "snippet": "Immich self-hosted photo and video management backup server.",
            "must_contain": ["image"],
            "must_not_contain": ["Immich"],
            "expect_lower_start": False,
            "expect_no_trailing_period": False,
        },
        {
            "key": "want_benchmark",
            "voice": "Moira",
            "speech": "I want to benchmark the latency across every model variant.",
            "app_name": "Antigravity",
            "bundle_id": "com.google.antigravity",
            "title": "Notes.md",
            "before": "Before shipping, ",
            "after": "",
            "snippet": "Benchmark latency and accuracy across model variants.",
            "must_contain": ["I want to benchmark"],
            "must_not_contain": ["went"],
            "expect_lower_start": False,
            "expect_no_trailing_period": False,
        },
        {
            "key": "went_office",
            "voice": "Aman",
            "speech": "I went to the office early to debug the Metal kernel.",
            "app_name": "Slack",
            "bundle_id": "com.tinyspeck.slackmacgap",
            "title": "#eng-metal",
            "before": "Yesterday morning ",
            "after": "",
            "snippet": "Metal shader kernel debugging notes.",
            "must_contain": ["I went to"],
            "must_not_contain": ["want"],
            "expect_lower_start": False,
            "expect_no_trailing_period": False,
        },
    ]

    cases: list[dict[str, Any]] = []
    truth: dict[str, dict[str, Any]] = {}
    t6_dir = DATA_DIR / "track6_say"
    for idx, item in enumerate(items):
        clean_wav = synth_say(item["speech"], item["voice"], t6_dir / f"{item['key']}_clean.wav")
        noisy_wav = mix_noise(clean_wav, t6_dir / f"{item['key']}_10db.wav", 10.0, "office_10db", 900 + idx)
        for cond, wpath in [("clean", clean_wav), ("noisy_10db", noisy_wav)]:
            cid = f"t6_{item['key']}_{cond}"
            cases.append({
                "id": cid,
                "wav": str(wpath),
                "app_name": item["app_name"],
                "bundle_id": item["bundle_id"],
                "window_title": item["title"],
                "before_cursor": item["before"],
                "after_cursor": item["after"],
                "screen_snippet": item["snippet"],
            })
            truth[cid] = {**item, "condition": cond}
    return cases, truth


def score_rule_cases(cases_truth: dict[str, dict[str, Any]], res_map: dict[str, dict[str, Any]], case_sensitive: bool = False) -> dict[str, Any]:
    passed = 0
    details = []
    for cid, meta in cases_truth.items():
        out = res_map.get(cid, {})
        txt = out.get("text", "")
        ok = True
        for tok in meta.get("must_contain", []):
            hay = txt if case_sensitive else txt.lower()
            needle = tok if case_sensitive else tok.lower()
            if needle not in hay:
                ok = False
        for tok in meta.get("must_not_contain", []):
            if tok == "A:":
                if txt.startswith("A:") or " A: " in txt:
                    ok = False
            elif not tok[-1].isalnum() or " " in tok:
                if tok.lower() in txt.lower():
                    ok = False
            elif re.search(rf"\b{re.escape(tok.lower())}\b", txt.lower()):
                ok = False
        if meta.get("expect_lower_start") and txt and not txt[0].islower():
            ok = False
        if meta.get("expect_no_trailing_period") and txt.endswith("."):
            ok = False
        if ok:
            passed += 1
        details.append({
            "id": cid,
            "ok": ok,
            "text": txt,
            "base_text": out.get("base_text", ""),
            "qwen_text": out.get("qwen_text", ""),
            "route": out.get("route", ""),
            "ms": out.get("ms", 0.0),
        })
    return {"passed": passed, "total": len(cases_truth), "details": details}


def percentile(values: list[float], pct: float) -> float:
    if not values:
        return 0.0
    s = sorted(values)
    idx = min(len(s) - 1, max(0, int(round((len(s) - 1) * pct))))
    return s[idx]


def run_ablation(args: argparse.Namespace) -> int:
    print("\n=== Preparing Combined Ablation Suite (Tracks 1 Clean+15dB, 2, 3, 4, 5, 6) ===", flush=True)
    real_rows = fetch_real_swe_dataset()
    t1_all_cases, t1_all_truth = build_track1_cases(real_rows)
    t1_cases = [c for c in t1_all_cases if t1_all_truth[c["id"]]["condition"] in ("clean", "noisy_15db")]
    t1_truth = {c["id"]: t1_all_truth[c["id"]] for c in t1_cases}

    t2_cases, t2_truth = build_track2_cases()
    t3_cases, t3_truth = build_track3_cases()
    t4_cases, t4_truth = build_track4_cases()
    t5_cases, t5_truth = build_track5_cases()
    t6_cases, t6_truth = build_track6_cases()

    combined = t1_cases + t2_cases + t3_cases + t4_cases + t5_cases + t6_cases

    stages = [
        ("S0_baseline", ["--mode", "hybrid", "--qwen-asr", "0.6b-4bit", "--fuser", "qwen3-1.7b", "--context-mode", "off", "--post", "off"]),
        ("S1_cleanup", ["--mode", "hybrid", "--qwen-asr", "0.6b-4bit", "--fuser", "qwen3-1.7b", "--context-mode", "off", "--post", "auto"]),
        ("S2_terms", ["--mode", "hybrid", "--qwen-asr", "0.6b-4bit", "--fuser", "qwen3-1.7b", "--context-mode", "terms", "--post", "auto"]),
        ("S3_full_cursor", ["--mode", "hybrid", "--qwen-asr", "0.6b-4bit", "--fuser", "qwen3-1.7b", "--context-mode", "full", "--post", "auto"]),
        ("S4_qwen_asr_8bit", ["--mode", "hybrid", "--qwen-asr", "0.6b-8bit", "--fuser", "qwen3-1.7b", "--context-mode", "full", "--post", "auto"]),
        ("S4b_terms_8bit", ["--mode", "hybrid", "--qwen-asr", "0.6b-8bit", "--fuser", "qwen3-1.7b", "--context-mode", "terms", "--post", "auto"]),
        ("S5_fuser_0.8b", ["--mode", "hybrid", "--qwen-asr", "0.6b-4bit", "--fuser", "qwen3.5-0.8b", "--context-mode", "full", "--post", "auto"]),
        ("S6_fuser_0.6b", ["--mode", "hybrid", "--qwen-asr", "0.6b-4bit", "--fuser", "qwen3-0.6b", "--context-mode", "full", "--post", "auto"]),
        ("S7_no_context", ["--mode", "hybrid", "--qwen-asr", "1.7b-8bit", "--fuser", "qwen3-4b", "--no-context", "--post", "auto"]),
        ("S7_quality", ["--mode", "hybrid", "--qwen-asr", "1.7b-8bit", "--fuser", "qwen3-4b", "--context-mode", "terms", "--post", "auto"]),
    ]

    ablation: dict[str, Any] = {"case_count": len(combined), "stages": {}}
    baseline_res: dict[str, dict[str, Any]] | None = None

    for name, cli_flags in stages:
        if args.presets_only and name not in {"S2_terms", "S7_no_context", "S7_quality"}:
            continue
        tag = "presets" if args.presets_only else "ablation"
        res = run_koe_manifest(combined, cli_flags, f"{tag}_{name}")
        if baseline_res is None:
            baseline_res = res

        t1_summary = score_track1(t1_truth, baseline_res, res)
        t2_summary = score_track2(t2_truth, baseline_res, res)
        t3_summary = score_track3(t3_truth, {name: res})[name]
        t4_summary = score_track4(t4_truth, res)
        t5_summary = score_rule_cases(t5_truth, res, case_sensitive=False)
        t6_summary = score_rule_cases(t6_truth, res, case_sensitive=False)

        latencies = [float(v.get("ms", 0.0)) for v in res.values()]
        tails = [float(v["tail_ms"]) for v in res.values() if v.get("segments", 0)]
        footprints = [float(v.get("footprint_mb", 0.0)) for v in res.values()]
        mlx_mbs = [float(v.get("mlx_active_mb", 0.0)) for v in res.values()]

        stage_stats = {
            "t1_clean_wer_pct": t1_summary["clean"]["wer_on_pct"],
            "t1_15db_wer_pct": t1_summary["noisy_15db"]["wer_on_pct"],
            "t1_15db_term_recall_pct": t1_summary["noisy_15db"]["term_recall_on_pct"],
            "t2_pos": f"{t2_summary['positive_pass_on']}/{t2_summary['positive_total']}",
            "t2_neg": f"{t2_summary['negative_pass_on']}/{t2_summary['negative_total']}",
            "t3_cleanup": f"{t3_summary['passed']}/{t3_summary['total']}",
            "t4_guardrails": f"{t4_summary['passed']}/{t4_summary['total']}",
            "t5_real": f"{t5_summary['passed']}/{t5_summary['total']}",
            "t6_scenarios": f"{t6_summary['passed']}/{t6_summary['total']}",
            "median_ms": round(statistics.median(latencies), 1) if latencies else 0.0,
            "p95_ms": round(percentile(latencies, 0.95), 1),
            "tail_median_ms": statistics.median(tails) if tails else None,
            "tail_p95_ms": percentile(tails, 0.95) if tails else None,
            "peak_footprint_mb": int(max(footprints)) if footprints else 0,
            "mlx_active_mb": int(statistics.median(mlx_mbs)) if mlx_mbs else 0,
            "t5_details": t5_summary["details"],
            "t6_failures": [d for d in t6_summary["details"] if not d["ok"]],
            "t2_failures": [d for d in t2_summary["details"] if not d["ok_on"]],
            "t3_failures": [d for d in t3_summary["details"] if not d["ok"]],
            "t4_failures": [d for d in t4_summary["details"] if not d["ok"]],
        }
        ablation["stages"][name] = stage_stats
        print(
            f"[{name:16s}] T1 WER clean={stage_stats['t1_clean_wer_pct']}% 15dB={stage_stats['t1_15db_wer_pct']}% | "
            f"T2 pos={stage_stats['t2_pos']} neg={stage_stats['t2_neg']} | "
            f"T3={stage_stats['t3_cleanup']} T4={stage_stats['t4_guardrails']} "
            f"T5={stage_stats['t5_real']} T6={stage_stats['t6_scenarios']} | "
            f"med={stage_stats['median_ms']}ms p95={stage_stats['p95_ms']}ms RAM={stage_stats['peak_footprint_mb']}MB MLX={stage_stats['mlx_active_mb']}MB",
            flush=True,
        )

    out_path = RESULTS_DIR / ("presets_eval.json" if args.presets_only else "ablation_eval.json")
    out_path.write_text(json.dumps(ablation, indent=2))
    print(f"\nSaved full ablation matrix to {out_path}")
    return 0


def run_native() -> int:
    """Exercise real AX fields with the signed app. No audio or clipboard access."""
    bundle_id = "local.koe.testfixture"
    expected = {
        "caret": dict(hasCaret=True, beforeChars=8, afterChars=22, selectedChars=0, isCodeEditor=True),
        "selection": dict(hasCaret=True, beforeChars=8, afterChars=6, selectedChars=16, isCodeEditor=True),
        "oversize": dict(selectionUnavailable=True, selectedChars=0, sameTarget=False),
        "secure": dict(isSensitive=True, hasCaret=False, beforeChars=0, afterChars=0,
                       selectedChars=0, screenChars=0, termCount=0),
    }
    with tempfile.TemporaryDirectory(prefix="koe-fields-") as tmp:
        app = Path(tmp) / "KoeFocusFixture.app"
        binary = app / "Contents" / "MacOS" / "KoeFocusFixture"
        binary.parent.mkdir(parents=True)
        (app / "Contents" / "Info.plist").write_bytes(plistlib.dumps(dict(
            CFBundleName="Koe Focus Test", CFBundleExecutable=binary.name,
            CFBundleIdentifier=bundle_id, CFBundlePackageType="APPL",
        )))
        subprocess.run(["xcrun", "swiftc", str(ROOT / "bench" / "FocusFixture.swift"), "-o", str(binary)], check=True)
        subprocess.run(["codesign", "--force", "--sign", "-", str(app)], check=True)
        print("Checking four temporary text fields. Keep the test window focused until it closes.", flush=True)
        subprocess.run(["open", "-W", "-n", str(app)], check=True, timeout=30)
        for name, fields in expected.items():
            file = Path(tmp) / f"{name}.json"
            if not file.exists():
                raise RuntimeError(f"No {name} probe. Check that the test window kept focus.")
            rows = json.loads(file.read_text())
            checks = dict(trusted=True, bundleID=bundle_id, sameTarget=True, isSensitive=False,
                          selectionUnavailable=False) | fields
            if len(rows) != 3:
                raise RuntimeError(f"Incomplete {name} probe")
            for row in rows:
                failures = [key for key, value in checks.items() if row.get(key) != value]
                # The window title can also appear as an AX static label.
                if row["screenChars"] > len("Example.swift"):
                    failures.append("neighboring field exposure")
                if failures:
                    raise RuntimeError(f"Failed {name} probe on {', '.join(failures)}")
            print(f"{name}: {len(rows)} checks passed")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="Run Koe Context-Aware & Noisy SWE Benchmark Suite")
    parser.add_argument("--tracks", default="1,2,3,4", help="Comma-separated tracks to run (1..6)")
    parser.add_argument("--fuser", default="qwen3-1.7b", help="Fuser/LLM model ID (default: qwen3-1.7b)")
    parser.add_argument("--ablation", action="store_true", help="Run full incremental compute-vs-accuracy ablation matrix")
    parser.add_argument("--presets-only", action="store_true", help="Compare Balanced Hybrid with High Accuracy and test High Accuracy without context")
    parser.add_argument("--native", action="store_true", help="Briefly focus a test window and check Accessibility capture")
    args = parser.parse_args()

    if not KOE_BIN.exists():
        print(f"Missing Koe binary at {KOE_BIN}. Run ./build.sh --no-launch first.", file=sys.stderr)
        return 1

    if args.native:
        return run_native()

    RESULTS_DIR.mkdir(parents=True, exist_ok=True)
    DATA_DIR.mkdir(parents=True, exist_ok=True)

    if args.ablation or args.presets_only:
        return run_ablation(args)

    selected_tracks = {t.strip() for t in args.tracks.split(",") if t.strip()}

    report: dict[str, Any] = {"fuser": args.fuser, "tracks": {}}

    if "1" in selected_tracks:
        print("\n=== Track 1: Real Human SWE Audio (Clean / 15 dB / 8 dB) ===", flush=True)
        real_rows = fetch_real_swe_dataset()
        t1_cases, t1_truth = build_track1_cases(real_rows)
        t1_ane_off = run_koe_manifest(t1_cases, ["--mode", "ane-solo", "--no-context", "--post", "auto"], "t1_ane_off")
        t1_ane_on = run_koe_manifest(t1_cases, ["--mode", "ane-solo", "--post", "auto"], "t1_ane_on")
        t1_hyb_off = run_koe_manifest(t1_cases, ["--mode", "hybrid", "--fuser", args.fuser, "--no-context", "--post", "auto"], "t1_hyb_off")
        t1_hyb_on = run_koe_manifest(t1_cases, ["--mode", "hybrid", "--fuser", args.fuser, "--post", "auto"], "t1_hyb_on")
        report["tracks"]["track1_ane"] = score_track1(t1_truth, t1_ane_off, t1_ane_on)
        report["tracks"]["track1_hybrid"] = score_track1(t1_truth, t1_hyb_off, t1_hyb_on)
        print("Track 1 ANE:", json.dumps(report["tracks"]["track1_ane"], indent=2))
        print("Track 1 Hybrid:", json.dumps(report["tracks"]["track1_hybrid"], indent=2))

    if "2" in selected_tracks:
        print("\n=== Track 2: Ambiguous Context Homophones & Negative Controls ===", flush=True)
        t2_cases, t2_truth = build_track2_cases()
        t2_ane_off = run_koe_manifest(t2_cases, ["--mode", "ane-solo", "--no-context", "--post", "auto"], "t2_ane_off")
        t2_ane_on = run_koe_manifest(t2_cases, ["--mode", "ane-solo", "--post", "auto"], "t2_ane_on")
        t2_hyb_off = run_koe_manifest(t2_cases, ["--mode", "hybrid", "--fuser", args.fuser, "--no-context", "--post", "auto"], "t2_hyb_off")
        t2_hyb_on = run_koe_manifest(t2_cases, ["--mode", "hybrid", "--fuser", args.fuser, "--post", "auto"], "t2_hyb_on")
        report["tracks"]["track2_ane"] = score_track2(t2_truth, t2_ane_off, t2_ane_on)
        report["tracks"]["track2_hybrid"] = score_track2(t2_truth, t2_hyb_off, t2_hyb_on)
        for label, key in [("Track 2 ANE", "track2_ane"), ("Track 2 Hybrid", "track2_hybrid")]:
            st = report["tracks"][key]
            print(
                f"{label}: pos {st['positive_pass_off']}->{st['positive_pass_on']}/{st['positive_total']} "
                f"(clean {st['positive_clean_off']}->{st['positive_clean_on']}/{st['positive_clean_total']}, "
                f"10dB {st['positive_noisy_off']}->{st['positive_noisy_on']}/{st['positive_noisy_total']}), "
                f"neg {st['negative_pass_off']}->{st['negative_pass_on']}/{st['negative_total']} "
                f"(clean {st['negative_clean_off']}->{st['negative_clean_on']}/{st['negative_clean_total']}, "
                f"10dB {st['negative_noisy_off']}->{st['negative_noisy_on']}/{st['negative_noisy_total']})"
            )

    if "3" in selected_tracks:
        print("\n=== Track 3: Fillers, Self-Corrections & Cursor Context ===", flush=True)
        t3_cases, t3_truth = build_track3_cases()
        t3_off = run_koe_manifest(t3_cases, ["--mode", "hybrid", "--fuser", args.fuser, "--post", "off"], "t3_off")
        t3_auto = run_koe_manifest(t3_cases, ["--mode", "hybrid", "--fuser", args.fuser, "--post", "auto"], "t3_auto")
        t3_llm = run_koe_manifest(t3_cases, ["--mode", "hybrid", "--fuser", args.fuser, "--post", "always-llm"], "t3_always_llm")
        report["tracks"]["track3_cleanup"] = score_track3(t3_truth, {"off": t3_off, "auto": t3_auto, "always-llm": t3_llm})
        for mode_name, stats in report["tracks"]["track3_cleanup"].items():
            print(f"Track 3 [{mode_name}]: {stats['passed']}/{stats['total']} passed (median cleanup {stats['median_cleanup_ms']} ms)")

    if "4" in selected_tracks:
        print("\n=== Track 4: Selection Commands, Anti-Hallucination & Sensitive Fields ===", flush=True)
        t4_cases, t4_truth = build_track4_cases()
        t4_res = run_koe_manifest(t4_cases, ["--mode", "hybrid", "--fuser", args.fuser], "t4_guardrails")
        report["tracks"]["track4_guardrails"] = score_track4(t4_truth, t4_res)
        print(f"Track 4 Guardrails: {report['tracks']['track4_guardrails']['passed']}/{report['tracks']['track4_guardrails']['total']} passed")

    if "5" in selected_tracks:
        print("\n=== Track 5: Real User Live Recordings ===", flush=True)
        t5_cases, t5_truth = build_track5_cases()
        if t5_cases:
            t5_res = run_koe_manifest(t5_cases, ["--mode", "hybrid", "--fuser", args.fuser], "t5_real")
            report["tracks"]["track5_real"] = score_rule_cases(t5_truth, t5_res)
            print(f"Track 5 Real Recordings: {report['tracks']['track5_real']['passed']}/{report['tracks']['track5_real']['total']} passed")
        else:
            print("Track 5 skipped (no local live recordings found)")

    if "6" in selected_tracks:
        print("\n=== Track 6: Cursor-Prose & Semantic Scenarios ===", flush=True)
        t6_cases, t6_truth = build_track6_cases()
        t6_res = run_koe_manifest(t6_cases, ["--mode", "hybrid", "--fuser", args.fuser], "t6_scenarios")
        report["tracks"]["track6_scenarios"] = score_rule_cases(t6_truth, t6_res)
        print(f"Track 6 Scenarios: {report['tracks']['track6_scenarios']['passed']}/{report['tracks']['track6_scenarios']['total']} passed")

    out_path = RESULTS_DIR / "context_eval.json"
    out_path.write_text(json.dumps(report, indent=2))
    print(f"\nSaved full benchmark results to {out_path}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
