#!/usr/bin/env python3
"""Local regression checks for dictation endings, pauses and editing.

Uses the installed app, macOS voices, ffmpeg, and temporary WAVs. No
microphone, personal recordings, clipboard access, or network corpus needed.
Pass --realtime to measure latency with the recognizers actually keeping up
with speech, including any backlog at the end of the recording.
"""

from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import re
import statistics
import subprocess
import tempfile

from context_bench import (
    KOE_BIN, generate_noise_samples, normalize_words, percentile,
    read_wav_mono16k, synth_say, write_wav_mono16k,
)


def fixtures(root: Path) -> tuple[list[dict], dict[str, dict]]:
    cases, checks = [], {}
    clip = 0

    def speech(text: str, voice: str = "Samantha", rate: int = 176) -> list[int]:
        nonlocal clip
        clip += 1
        wav = root / f"voice-{clip}.wav"
        samples = read_wav_mono16k(synth_say(text, voice, wav, rate))
        # Remove the synthesizer's built-in silence. End just after the
        # final audible sound, as if the key came up on a consonant.
        audible = [i for i, v in enumerate(samples) if abs(v) > 80]
        if not audible:
            raise RuntimeError(f"{voice} produced no audio")
        return samples[max(0, audible[0] - 320):audible[-1] + 161]

    def add(name: str, source: str | list[int] | dict, *, key_up_ms: int | None = None, **expect: object) -> None:
        item = {"id": name}
        if isinstance(source, dict):
            item.update(source)
        elif isinstance(source, str):
            item["raw_input"] = source
        else:
            path = root / f"{name}.wav"
            write_wav_mono16k(path, source)
            item["wav"] = str(path)
            if key_up_ms is not None:
                item["key_up_ms"] = key_up_ms
        cases.append(item)
        checks[name] = expect

    add("question", "can you check the last line. I think the tests. Are still running.",
        exact="Can you check the last line? I think the tests are still running.")
    add("pause", "I want to. Change the name of. The second file, and then. Run the tests.",
        exact="I want to change the name of the second file and then run the tests.")
    add("false_start", "Um, I, I think, you know, we should, uh, check the server. Is it still. Running.",
        exact="I think we should check the server. Is it still running?")
    add("repair", "Let's ship the release on Wednesday. Scratch that, make it Friday afternoon.",
        exact="Let's ship the release on Friday afternoon.")
    add("literal", "What I mean is that we should keep it. Sorry, I didn't explain that very well.",
        words="What I mean is that we should keep it. Sorry, I didn't explain that very well.")
    add("negation", "Do not send the message. Save it as a draft and wait for approval.",
        words="Do not send the message. Save it as a draft and wait for approval.")
    add("identifiers", "Keep fetchUserProfile, $12.50, 20%, and v1.2.3 intact. Don't change .env.",
        keep=["fetchUserProfile", "$12.50", "20%", "v1.2.3", "Don't", ".env"])
    add("natural_repeats", "I had had enough. I know that that sounds strange.",
        words="I had had enough. I know that that sounds strange.")
    add("literal_like", "I would like to see what it looks like. Do you know, by any chance?",
        words="I would like to see what it looks like. Do you know, by any chance?")
    add("two_thoughts", "Please do that. Then stop. I meant that. Do you understand?",
        exact="Please do that. Then stop. I meant that. Do you understand?")

    # Replay both readings for missing speech and cursor cases. Only the
    # transcript and simulated app fields are sent to the pipeline.
    add("lost_end", {"base_text": "Send a copy to Sam. Do not delete the backup.",
                     "qwen_text": "Send a copy to Sam."},
        words="Send a copy to Sam. Do not delete the backup.")
    add("lost_action", {"base_text": "Keep the original file and send it to James.",
                        "qwen_text": "Keep the original file and save a second copy and send it to James."},
        words="Keep the original file and save a second copy and send it to James.")
    add("two_questions", {"base_text": "What we need is a plan. Can you help?",
                          "qwen_text": "What we need is a plan? Can you help?"},
        exact="What we need is a plan. Can you help?")
    add("hesitation_in_question", {
        "base_text": "Why don't we compare like the two options if they're still available?",
        "qwen_text": "Why don't we compare like? The two options. If they're still available."
    }, exact="Why don't we compare the two options if they're still available?")
    add("indirect_question", "Please let me know when it ships? Can you check today?",
        exact="Please let me know when it ships. Can you check today?")
    add("two_real_questions", "What would you like? The tea or the coffee?",
        exact="What would you like? The tea or the coffee?")
    add("conditional_followup", "Would that work? If not, please send a new time.",
        exact="Would that work? If not, please send a new time.")
    add("comparison", "What does it look like? The preview isn't loading.",
        exact="What does it look like? The preview isn't loading.")
    add("short_restart", "Change the, actually, do we need to edit this?",
        exact="Actually, do we need to edit this?")
    add("inline_name", {"raw_input": "Fetch user profile.", "before_cursor": "return account.",
                        "after_cursor": "()", "screen_snippet": "fetchUserProfile",
                        "bundle_id": "com.apple.dt.Xcode"}, exact="fetchUserProfile")
    add("inline_prose", {"raw_input": "Check the last file.", "before_cursor": "We should ",
                         "after_cursor": " before sending."}, exact="check the last file")
    add("comment_start", {"raw_input": "Check the last file.", "before_cursor": "    // ",
                          "bundle_id": "com.microsoft.VSCode"}, exact="Check the last file.")
    add("comment_continuation", {"raw_input": "Check the last file.", "before_cursor": "    // We should ",
                                 "bundle_id": "com.microsoft.VSCode"}, exact="check the last file.")
    add("selected_identifier", {"raw_input": "Please rename this to account ID.", "selected_text": "  user_id\n",
                                "window_title": "Example.swift"}, exact="  account_id\n", rewrite=True)
    add("spoken_rename", {"base_text": "Rename user ID to account ID.", "qwen_text": "Rename user ID to account ID.",
                          "selected_text": "  let user_id = obj.user_id", "bundle_id": "com.apple.dt.Xcode"},
        exact="  let account_id = obj.account_id")
    add("ordinary_imperative", {"raw_input": "Make it work by tomorrow.", "selected_text": "placeholder"},
        words="Make it work by tomorrow.", rewrite=False)
    add("secure", {"raw_input": "Make this uppercase.", "bundle_id": "com.apple.Passwords",
                   "selected_text": "private example", "screen_snippet": "PrivateExample"},
        words="Make this uppercase.", rewrite=False, no_terms=True)
    add("correction_time", "Call at 9 AM, no, make it 10 AM.", words="Call at 10 AM.")
    add("real_apology", "I spoke to Julia. Sorry, Sam called.", words="I spoke to Julia. Sorry, Sam called.")
    add("meaningful_know", "I think you know the answer. I just like music.",
        words="I think you know the answer. I just like music.")

    add("imperative", "Do it now.", exact="Do it now.")
    add("short_answer", "I can. Give me a minute.", exact="I can. Give me a minute.")
    add("phrasal_verb", "Turn it on. Wait for the light.", exact="Turn it on. Wait for the light.")
    add("two_commands", "Don't. Stop.", exact="Don't. Stop.")
    add("proper_name", "New York, New York is a city.", words="New York, New York is a city.")
    add("abbreviation", "It's due at 9:30 a.m. on Monday.", exact="It's due at 9:30 a.m. on Monday.")
    add("restart_correction", "Send it to Ben, wait no, send it to Mary.", exact="Send it to Mary.")

    add("silence", [0] * 32_000, exact="")
    add("room_only", [round(x * 160) for x in generate_noise_samples(64_000, "office_typing", 92)], exact="")
    add("short_reply", speech("Yes."), words="Yes")
    for voice in ("Samantha", "Daniel"):
        add(f"last_consonant_{voice}", speech("Please keep the original file and save the second draft.", voice),
            anchors=["keep the original file", "save the second draft"], end="second draft")
        add(f"spoken_question_{voice}", speech("Can you check the last sentence?", voice),
            end="last sentence", question=True)

    first = speech("Check the first report and email a copy to the design team.")
    last = speech("Do not delete the backup.")
    add("quiet_ending", first + [0] * 8100 + [int(v * 0.10) for v in last],
        anchors=["first report", "design team", "do not delete"], end="the backup")
    # The key comes up while we're still speaking. Follow the end of the
    # word and stop before the next utterance even though it's in the WAV.
    next_speech = speech("Please call me tomorrow.")
    add("early_release", last + [0] * 16_000 + next_speech, key_up_ms=len(last) // 16 - 400,
        words="Do not delete the backup.", min_capture_ms=400)
    add("quiet_release", last + [0] * 6_400 + next_speech, key_up_ms=len(last) // 16 + 100,
        words="Do not delete the backup.", max_capture_ms=220)
    first = speech("Please review the changes in the last report and make sure that we have a copy of")
    last = speech("the original document before we continue.")
    add("mid_phrase_pause", first + [0] * 37_000 + last,
        anchors=["last report", "copy of the original document"], end="before we continue")
    add("trailing_silence", first + [0] * 1_800 + last + [0] * 40_000,
        anchors=["review the changes", "original document"], end="before we continue")
    add("repeated_anchor", speech(
        "Compare the first version with the second version and the second version with the third version. "
        "Please keep all three reports."), anchors=["first version", "third version"], repeated={"second version": 2}, end="three reports")
    add("spoken_repair", speech("Let's ship the release on Wednesday. Scratch that. Make it Friday afternoon."),
        anchors=["ship the release", "Friday afternoon"], reject=["Wednesday", "scratch that"])
    paragraph = (
        "Start with the blue folder on the desk and look for the original list of names. "
        "You will need to compare it with the copy that arrived on Monday before you change anything. "
        "As soon as the morning meeting is over, please call the project manager and ask about the next delivery. "
        "Write down the address and the number of boxes, then make sure the front door is open when the driver arrives. "
        "If anything is missing from the order, keep a copy of the receipt and leave a note for the evening shift. "
        "Before closing the office, confirm the date on the form and send the shipping notice to the correct address. "
        "Pay attention to the last line of the form because the instructions changed this morning. "
        "The final package should go to the library."
    )
    add("long_form", speech(paragraph, rate=165),
        anchors=["blue folder", "Monday", "project manager", "front door", "evening shift"], end="the library")
    return cases, checks


def issues(text: str, check: dict) -> list[str]:
    normalized = " ".join(normalize_words(text))
    errors = []
    if "exact" in check and text != check["exact"]:
        errors.append("punctuation or wording")
    if "words" in check and normalize_words(check["words"]) != normalize_words(text):
        errors.append("word changes")
    if check.get("question") and not text.endswith("?"):
        errors.append("question mark")
    if "end" in check and not normalized.endswith(check["end"]):
        errors.append("ending")
    for anchor in check.get("anchors", []):
        if normalized.count(anchor.lower()) != 1:
            errors.append(f"missing or repeated {anchor!r}")
    for phrase, count in check.get("repeated", {}).items():
        if normalized.count(phrase) != count:
            errors.append(f"expected {phrase!r} {count} times")
    for token in check.get("keep", []):
        if token not in text:
            errors.append(f"changed {token!r}")
    for token in check.get("reject", []):
        if token.lower() in normalized:
            errors.append(f"retained {token!r}")
    if re.search(r"\w[,.;!?]{2,}\s", text):
        errors.append("duplicate punctuation")
    return errors


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, default=KOE_BIN)
    parser.add_argument("--qwen-asr", default="1.7b-8bit")
    parser.add_argument("--fuser", default="qwen3-4b")
    parser.add_argument("--realtime", action="store_true")
    parser.add_argument("--whole", action="store_true")
    parser.add_argument("--json", type=Path, help="Save the synthetic transcripts and timings")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="koe-dictation-") as tmp:
        root = Path(tmp)
        cases, checks = fixtures(root)
        manifest = root / "cases.jsonl"
        manifest.write_text("".join(json.dumps(case) + "\n" for case in cases))
        cmd = [str(args.binary.resolve()), "--eval-manifest", str(manifest),
               "--qwen-asr", args.qwen_asr, "--fuser", args.fuser]
        if args.realtime:
            cmd.append("--realtime")
        if args.whole:
            cmd.append("--whole")
        result = subprocess.run(cmd, stdout=subprocess.PIPE, text=True, check=True,
                                env={**os.environ, "HF_HUB_OFFLINE": "1"})
        rows = [json.loads(line) for line in result.stdout.splitlines() if line.startswith("{")]
    if [r["id"] for r in rows] != list(checks):
        raise RuntimeError("Missing or out-of-order results")
    failures = 0
    for row in rows:
        check = checks[row["id"]]
        errors = issues(row["text"], check)
        if "rewrite" in check and row["was_rewrite"] != check["rewrite"]:
            errors.append("unexpected selection edit")
        if check.get("no_terms") and row["extracted_terms"]:
            errors.append("terms from a sensitive field")
        if "min_capture_ms" in check and row.get("capture_after_release_ms", 0) < check["min_capture_ms"]:
            errors.append("stopped before the final syllable")
        if "max_capture_ms" in check and row.get("capture_after_release_ms", 1000) > check["max_capture_ms"]:
            errors.append("extended through silence")
        if errors:
            failures += 1
            print(f'{row["id"]} ({", ".join(errors)})\n  {row["text"]!r}')
    if args.json:
        args.json.write_text(json.dumps(rows, indent=2, ensure_ascii=False) + "\n")
    print(f"{len(rows) - failures}/{len(rows)} checks passed")
    times = [r["tail_ms"] for r in rows if r.get("segments", 0)]
    if times:
        mode = "real-time" if args.realtime else "accelerated"
        print(f"{mode} replay after capture, median {statistics.median(times):.0f} ms, "
              f"p95 {percentile(times, .95):.0f} ms")
    releases = [r["release_to_text_ms"] for r in rows if "release_to_text_ms" in r]
    if releases:
        print(f"simulated key release to text, median {statistics.median(releases):.0f} ms, "
              f"p95 {percentile(releases, .95):.0f} ms")
    return int(failures > 0)


if __name__ == "__main__":
    raise SystemExit(main())
