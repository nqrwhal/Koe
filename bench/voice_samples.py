#!/usr/bin/env python3
"""Replay verified Voice Samples locally. Print aggregate metrics only."""

from __future__ import annotations

import argparse
from array import array
from collections import Counter
from difflib import SequenceMatcher
import json
import math
import os
from pathlib import Path
import re
import statistics
import subprocess
import sys
import tempfile
from uuid import UUID
import wave

from context_bench import (
    KOE_BIN, convert_to_mono16k, mix_noise, normalize_words, percentile,
    read_wav_mono16k, word_error_rate, write_wav_mono16k,
)


SAMPLES = Path.home() / "Library/Application Support/Koe/VoiceSamples"
PRESETS = {
    "quality": ["--qwen-asr", "1.7b-8bit", "--fuser", "qwen3-4b"],
    "balanced": ["--qwen-asr", "0.6b-4bit", "--fuser", "qwen3-1.7b"],
    "ane-solo": ["--mode", "ane-solo"],
}


def verified(folder: Path) -> tuple[dict[str, dict], int]:
    """Uncorrected drafts and read-aloud prompts are never references."""
    samples = {}
    skipped = 0
    for path in sorted(folder.glob("*.json")):
        try:
            wav = path.with_suffix(".wav")
            if path.is_symlink() or wav.is_symlink() or not wav.is_file():
                skipped += 1
                continue
            data = json.loads(path.read_text())
            if (not isinstance(data, dict) or data.get("schemaVersion") != 1
                    or UUID(path.stem) != UUID(str(data["id"]))
                    or not all(isinstance(data.get(key), str) and re.fullmatch(r"[a-z]{1,16}", data[key])
                               for key in ("style", "environment"))
                    or not isinstance(data.get("reference"), str)
                    or not normalize_words(data["reference"])):
                skipped += 1
                continue
            with wave.open(str(wav)) as audio:
                if (audio.getnchannels(), audio.getsampwidth(), audio.getframerate()) != (1, 2, 16000) or not audio.getnframes():
                    skipped += 1
                    continue
            samples[path.stem] = data
        except (OSError, EOFError, ValueError, KeyError, wave.Error):
            skipped += 1
    return samples, skipped


def punctuation(text: str) -> tuple[list[str], dict[int, str]]:
    words, marks = [], {}
    for token in text.replace("’", "'").split():
        words.extend(normalize_words(token))
        match = re.search(r"""([.,?!:;])["')\]]*$""", token)
        if match and words:
            marks[len(words) - 1] = match[1]
    return words, marks


def metrics(reference: str, output: str) -> Counter:
    ref, wanted = punctuation(reference)
    hyp, actual = punctuation(output)
    # Match punctuation to the word it follows, so one missing word
    # doesn't shift every mark in the rest of the recording.
    same = 0
    for a, b, size in SequenceMatcher(None, ref, hyp, autojunk=False).get_matching_blocks():
        same += sum(a + i in wanted and wanted[a + i] == actual.get(b + i) for i in range(size))
    return Counter(words=len(ref), errors=round(word_error_rate(reference.replace("’", "'"), output.replace("’", "'")) * len(ref)),
                   matches=same, marks=len(wanted) + len(actual), endings=int(ref[-1:] == hyp[-1:]))


def with_background(folder: Path, ids: list[str], background: Path, snr: float, dest: Path) -> None:
    """Mix a different repeatable excerpt into each clip at full-clip RMS SNR."""
    track = dest / "background.wav"
    convert_to_mono16k(background, track)
    with wave.open(str(track)) as wav:
        noise = array("h", wav.readframes(wav.getnframes()))
    if sys.byteorder == "big":
        noise.byteswap()
    if not noise:
        raise ValueError("Empty background recording")
    for key in ids:
        speech = read_wav_mono16k(folder / (key + ".wav"))
        count = len(speech)
        start = UUID(key).int % max(1, len(noise) - count + 1)
        excerpt = noise[start:start + count]
        if count > len(excerpt):
            excerpt = (noise * math.ceil(count / len(noise)))[:count]
        noise_energy = sum(v * v for v in excerpt)
        if not noise_energy:
            raise ValueError("Silent background excerpt")
        gain = math.sqrt(sum(v * v for v in speech) / noise_energy) * 10 ** (-snr / 20)
        mix = [s + gain * n for s, n in zip(speech, excerpt)]
        scale = 31500 / max(31500, max(map(abs, mix)))
        write_wav_mono16k(dest / (key + ".wav"), [round(v * scale) for v in mix])


def replay(binary: Path, folder: Path, samples: dict[str, dict], preset: str, realtime: bool,
           release_before_end_ms: int | None = None) -> dict[str, dict]:
    with tempfile.TemporaryDirectory(prefix="koe-voice-") as tmp:
        manifest = Path(tmp) / "clips.jsonl"
        # Do not pass the reference, draft or prompt to the recognizer.
        with manifest.open("w") as output:
            for key in samples:
                path = folder / (key + ".wav")
                case = {"id": key, "wav": str(path)}
                if release_before_end_ms is not None:
                    with wave.open(str(path)) as wav:
                        duration = wav.getnframes() * 1000 // wav.getframerate()
                    case["key_up_ms"] = max(0, duration - release_before_end_ms)
                print(json.dumps(case), file=output)
        command = [str(binary), "--eval-manifest", str(manifest), "--no-context", *PRESETS[preset]]
        if realtime:
            command.append("--realtime")
        output = subprocess.run(command, check=True, stdout=subprocess.PIPE, text=True,
                                env={**os.environ, "HF_HUB_OFFLINE": "1"})
    rows = {r["id"]: r for line in output.stdout.splitlines() if line.startswith("{") for r in [json.loads(line)]}
    if rows.keys() != samples.keys():
        raise RuntimeError("Koe did not return a result for every verified sample")
    return rows


def report(samples: dict[str, dict], rows: dict[str, dict]) -> None:
    def summarize(label: str, ids: list[str]) -> None:
        scores = Counter()
        for key in ids:
            scores.update(metrics(samples[key]["reference"], rows[key]["text"]))
        f1 = f'{200 * scores["matches"] / scores["marks"]:.1f}%' if scores["marks"] else "—"
        waits = [rows[key]["tail_ms"] for key in ids if "tail_ms" in rows[key]]
        times = f"{statistics.median(waits):.0f}/{percentile(waits, .95):.0f}" if waits else "—"
        print(f'{label:<16} {len(ids):>6} {scores["words"]:>7} {100 * scores["errors"] / scores["words"]:>7.2f}%'
              f' {f1:>10} {scores["endings"]:>5}/{len(ids):<5} {times:>12}')

    print("Group             Clips   Words      WER   Punct F1   End words    p50/p95 ms")
    summarize("All", list(samples))
    for field in ("style", "environment"):
        groups = sorted({sample[field] for sample in samples.values()})
        if len(groups) > 1:
            for group in groups:
                summarize(group, [key for key, item in samples.items() if item[field] == group])
    releases = [row["release_to_text_ms"] for row in rows.values() if "release_to_text_ms" in row]
    if releases:
        print(f"Simulated key release to text, median {statistics.median(releases):.0f} ms, "
              f"p95 {percentile(releases, .95):.0f} ms")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, default=KOE_BIN)
    parser.add_argument("--folder", type=Path, default=SAMPLES)
    parser.add_argument("--preset", choices=PRESETS, default="quality")
    parser.add_argument("--compare", choices=PRESETS)
    parser.add_argument("--realtime", action="store_true", help="Deliver 10 ms buffers at speaking speed")
    parser.add_argument("--stress", action="store_true",
                        help="Also test early key release, simulated typing and café noise")
    parser.add_argument("--background", type=Path, action="append", default=[], metavar="WAV",
                        help="Mix in a local recording of the environment. Can be repeated.")
    parser.add_argument("--snr", type=float, default=10.0, help="Full-clip SNR in dB for --background")
    args = parser.parse_args()
    if not -60 <= args.snr <= 60:
        parser.error("--snr must be between -60 and 60 dB")
    if any(not path.is_file() for path in args.background):
        parser.error("Background files must be readable local audio files")
    folder = args.folder.expanduser().resolve()
    samples, skipped = verified(folder)
    print(f"{len(samples)} verified, {skipped} unconfirmed or unreadable")
    if not samples:
        print("Record or import audio in Koe → Voice Samples, then confirm a reference transcript.")
        return 0
    print(("Real-time" if args.realtime else "Accelerated") + " replay. Table timings start at the end of capture.")
    def evaluate(label: str, audio_dir: Path, release_before_end_ms: int | None = None) -> None:
        for preset in dict.fromkeys([args.preset, args.compare]):
            if preset:
                print(f"\n{label} · {preset}", flush=True)
                report(samples, replay(args.binary.resolve(), audio_dir, samples, preset, args.realtime,
                                       release_before_end_ms))

    evaluate("As recorded", folder)
    if args.stress:
        # Release 400 ms before the usual 220 ms grace period. Let Koe
        # decide how much of the remaining audio to keep, just as on mic.
        evaluate("Key release 620 ms before the end of each file", folder, release_before_end_ms=620)
        for profile, snr in [("office_typing", 15), ("cafe_babble", 10)]:
            with tempfile.TemporaryDirectory(prefix="koe-noise-") as tmp:
                for key in samples:
                    mix_noise(folder / f"{key}.wav", Path(tmp) / f"{key}.wav", snr, profile, seed=UUID(key).int)
                evaluate(f"Simulated {profile.replace('_', ' ')} at {snr} dB relative to active speech", Path(tmp))
    for index, source in enumerate(args.background, 1):
        with tempfile.TemporaryDirectory(prefix="koe-background-") as tmp:
            with_background(folder, list(samples), source.resolve(), args.snr, Path(tmp))
            evaluate(f"Background {index} at {args.snr:g} dB full-clip SNR", Path(tmp))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
