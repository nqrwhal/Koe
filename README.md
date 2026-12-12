<img src="https://raw.githubusercontent.com/nqrwhal/Koe/main/Resources/AppIcon-preview.png" width="128" align="right" alt="Koe icon">

# Koe 声

Hold **Right ⌘**, speak, and release to paste into the focused app. Koe runs speech recognition and editing on Apple Silicon. Model downloads need an internet connection. Audio, cursor context, and transcripts stay on the Mac.

For the most accurate local setup, choose **Settings → Models & Memory → High Accuracy** and **Tuning & Cleanup → Auto**. The lighter **Balanced Hybrid** preset remains the default. [Install or update Koe](#install).

## How dictation works

1. Koe captures the microphone immediately, including up to 300 ms of pre-roll when the mic is warm. A separate Accessibility request has 60 ms to collect cursor context. The [Parakeet Unified](https://github.com/FluidInference/FluidAudio) recognizer runs continuously on the Neural Engine across pauses.
2. In Hybrid mode, [Qwen3-ASR](https://github.com/Blaizzy/mlx-audio-swift) takes a second reading on the GPU. Parakeet supplies candidate tokens that Qwen checks against the audio. Koe looks for quiet gaps after six seconds and starts reviewing previous phrases while you speak. A long, unbroken passage uses overlapping audio. When the second reading fails or the overlap is ambiguous, Koe can recover that region from Parakeet’s word timestamps.
3. At release the mic stays open for 220 ms by default. If speech is still active, Koe can extend capture by up to 420 ms. An early second reading can run during quiet time and is discarded when speech resumes. The final pass always checks the continuous transcript against the complete recording.
4. Koe aligns the readings, keeps words heard by only one recognizer, and asks a [local language model](https://github.com/ml-explore/mlx-swift-lm) to resolve disputed phrases. Early edits are reused only for identical inputs. Cleanup runs over the reconciled text before it is adapted to the cursor and pasted.

### Models and cleanup

| Preset | Speech recognition | Editor | Approximate peak memory |
|---|---|---|---|
| High Accuracy | Parakeet + Qwen3-ASR 1.7B, 8-bit | Qwen3 4B Instruct, 4-bit | 5 GB |
| Balanced Hybrid | Parakeet + Qwen3-ASR 0.6B, 4-bit | Qwen3 1.7B, 4-bit | 2.1 GB |
| ANE Solo | Parakeet with optional vocabulary boosting | Rule-based cleanup | No GPU weights |

High Accuracy uses about 4.7 GB of GPU model weights on disk. Other model combinations, the GPU idle timer, the microphone, and the key-release interval are configurable in Settings.

- **Auto** repairs punctuation glitches, hesitations, repeated fragments, and explicit corrections. It can rejoin a question split by a pause and distinguish “Can we start?” from “Let me know when we can start.” Hybrid scores punctuation at word boundaries in a single model pass, skipping short, finished replies. The editor can change punctuation and capitalization and remove supported hesitations, while the original words supply names, numbers, and technical identifiers.
- **Always Polish** asks the local model for a complete edit and checks its proposal against the transcript. It can take longer, especially on long passages.
- **Off** bypasses cleanup, replacements, and spoken selection commands. **Paste Last Verbatim** and **History & Inspector** let you retrieve the earlier transcript after a normal dictation.

### Cursor and app context

**Terms Only** uses nearby spelling hints that match the speech or look like distinctive technical names. Sources include the caret, selection, window title, and up to three recent dictations in the same app. Optional screen context reads nearby labels through Accessibility, skipping the values of other text fields. **Full** also provides nearby prose to the speech model. With context awareness disabled, Koe only requests target and secure-field metadata.

Koe checks the destination again before pasting. It adapts spacing, capitalization, and final punctuation to the current caret. An identifier after `object.` in a code editor stays inline, while a sentence in a comment uses normal punctuation. A selection can be replaced by ordinary dictation or an explicit edit such as “make this uppercase” or “rename this to user ID.”

If the app, focused field, or selection has changed, or a selection can't be read in full, Koe can hold the result in History. Move the cursor to the intended destination and press **⌥⇧V**. Detected secure fields and known password managers are excluded from context, History, and saved recordings. In other apps, History keeps matching terms and the original selection for a completed rewrite. Accessibility support varies by app.

## Using Koe

- Hold the shortcut to speak, double-tap to lock, or select tap-to-toggle. Press **Esc** to cancel. **⌥⇧V** pastes the last dictation.
- **Vocabulary** accepts personal terms and spoken replacements such as “dot env” → `.env`. The files live in `~/Library/Application Support/Koe/` under `vocabulary.txt` and `replacements.json`.
- **History & Inspector** shows the underlying readings, the processed text, and time from key release to the paste request. Stage times can overlap. History keeps up to 250 entries for seven days. **Save Audio & Transcripts Locally for Tuning** separately saves WAV and text files in `Recordings/` until you remove them.

## Voice Samples

Open **Voice Samples…** from the menu bar. Choose a speaking style and environment, then press **⌘R** to record and **⌘R** again to stop and save. Speak freely or choose **Read aloud** for the [28-line script](Resources/ReadAloud.md). **Import WAV…** copies one or more existing clips, including recordings saved by Koe. Imported originals stay in place.

Play a sample and enter what you want pasted, including punctuation and the intended result of any correction. **Draft with Koe** can supply a starting point. Review the wording and press **⌘Return** to confirm. This also advances the reading script. Unconfirmed drafts and suggested prompts are excluded from scoring.

Each sample is a mono 16 kHz WAV and a matching JSON file under `~/Library/Application Support/Koe/VoiceSamples/`. These are separate from history and stay until you remove them. The sample menu can change labels, mark text for review, show files in Finder, or move the copy to Trash. Confirmation creates a reference for evaluation. It does not automatically train a model or change future dictations.

## Testing on this Mac

After building Koe, run the following from the checkout.

```sh
~/Applications/Koe.app/Contents/MacOS/Koe --self-test
python3 bench/dictation_bench.py --realtime
python3 bench/context_bench.py --native
python3 bench/voice_samples.py --preset quality --compare balanced --realtime
python3 bench/voice_samples.py --stress
python3 bench/voice_samples.py --background /path/to/room.wav --snr 10
```

- `--self-test` checks stream boundaries, token verification, cleanup, placement, and sample storage.
- `dictation_bench.py` uses macOS voices and ffmpeg to test pauses, early release, quiet endings, silence, and punctuation.
- `context_bench.py --native` briefly focuses a temporary test window. It checks the installed app’s Accessibility access, cursor position after an emoji, selected text, an oversized selection, and a secure field. Keep that window focused until it closes. The test uses counts and flags only.
- `voice_samples.py` uses only confirmed text and prints word errors, punctuation F1, final-word matches, and latency by environment and speaking style. Use the same references when comparing models.

`--realtime` delivers 10 ms buffers at speaking speed, with key release simulated near the end. The tables time the work after the last audio buffer. A separate key-release measurement includes the remaining recording time. Accelerated replay drains background work before measuring the final pass. Neither includes the time an external app takes to display the paste.

`--stress` moves key release to 620 ms before the end of each recording, 400 ms earlier than the default replay. Koe decides how much audio to keep. Separate runs add synthetic typing and café noise to temporary copies. These measure noise relative to active speech samples and add echo in the café test.

Repeat `--background` to mix in different local recordings of actual room sound. This option uses ffmpeg and measures the signal-to-noise ratio over the entire clip, including pauses. Compare scores within each test because the two noise scales differ. The originals stay untouched. No reference text or reading prompt goes to the recognizer.

### How much does context help?

These are mean word error rates per clip on 30 public recordings of software dictation with Auto cleanup. The Terms Only cases put technical words from the reference and unrelated terms in a simulated editor window. This measures how well Koe uses useful spellings when they're present.

| Preset | Recognition context | Original audio | Simulated office noise at 15 dB |
|---|---|---:|---:|
| Balanced Hybrid | Terms Only | 3.49% | 4.08% |
| High Accuracy | Off | 2.75% | 3.47% |
| High Accuracy | Terms Only | 2.08% | 2.51% |

Run `python3 bench/context_bench.py --presets-only` for both conditions and the Balanced Hybrid comparison. The first run downloads the public audio from `danielrosehill/Tech-Sentences-For-ASR-Training`. The benchmark also checks similar-sounding names, punctuation, corrections, and cursor placement. Results are saved locally in `bench/results/presets_eval.json`.

<details>
<summary>Historical benchmarks for earlier releases</summary>

## Benchmarks (v0.6.0)

Measured across a 120-case incremental ablation suite (`python3 bench/context_bench.py --ablation`, full results in `bench/results/ablation_eval.json`) covering: 30 real human SWE clips from `danielrosehill/Tech-Sentences-For-ASR-Training` (Clean + 15 dB office/typing noise), 26 homophone & negative-control pairs, 8 cleanup/self-correction cases, 6 guardrails, 6 live recordings, and 14 cursor-prose & semantic scenarios:

| Stage | Configuration | Clean SWE WER | 15 dB SWE WER | Homophones (Pos / Neg) | Cleanup | Guardrails | Live Clips | Cursor Scenarios | Median Wait | Peak RAM |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `S0_baseline` | `0.6b-4bit` + `1.7B`, context off, post off | 4.69% | 4.57% | 2/20 · 6/6 | 0/8 | 2/6 | 3/6 | 6/14 | 611.5 ms | 2,106 MB |
| `S1_cleanup` | `0.6b-4bit` + `1.7B`, context off, `auto` | 4.97% | 4.78% | 2/20 · 6/6 | 3/8 | 2/6 | 4/6 | 6/14 | 633.0 ms | 2,105 MB |
| **`S2_terms` (default)** | **`0.6b-4bit` + `1.7B`, `terms`, `auto`** | **3.88%** | **4.18%** | **17/20 · 6/6** | **8/8** | **6/6** | 4/6 | **10/14** | 707.5 ms | 2,108 MB |
| `S3_full_cursor` | `0.6b-4bit` + `1.7B`, `full`, `auto` | 3.81% | 4.25% | 16/20 · 6/6 | 7/8 | 6/6 | 4/6 | 10/14 | 714.5 ms | 2,102 MB |
| **`S4b_terms_8bit`** | **`0.6b-8bit` + `1.7B`, `terms`, `auto`** | **3.40%** | **3.84%** | **18/20 · 6/6** | 6/8 | **6/6** | **5/6** | **11/14** | 788.0 ms | 2,377 MB |
| `S5_fuser_0.8b` | `0.6b-4bit` + `Qwen3.5 0.8B`, `full`, `auto` | 7.21% | 7.32% | 15/20 · 6/6 | 5/8 | 5/6 | 3/6 | 11/14 | 724.0 ms | 1,617 MB |
| `S6_fuser_0.6b` | `0.6b-4bit` + `Qwen3 0.6B`, `full`, `auto` | 7.06% | 6.80% | 16/20 · 6/6 | 6/8 | 5/6 | 5/6 | 11/14 | 795.5 ms | 1,501 MB |

## Benchmarks (v0.5)

Measured across 35 real saved recordings (`bench/eval_recordings.py`, running `Koe --eval` under `/usr/bin/time -l`), counting punctuation/casing anomalies (`intra_word`, `lower_after_period`, `dangling_period`, and `rogue_comma`):

| Stack | Peak footprint | Max RSS | Median wait | p95 wait | Segments | Anomalies |
|---|---:|---:|---:|---:|---:|---:|
| v0.4.1 (`Bark ∥ Qwen → Gemma 4 E4B`) | 8.18 GB | — | — | — | — | 15 |
| **ANE Solo** (Parakeet Unified, no CTC) ¹ | 0.06 GB | 0.10 GB | 29 ms | 47 ms | 35 | 1 |
| **ANE Solo** (Parakeet Unified + CTC) | 0.06 GB | 0.11 GB | 151 ms | 175 ms | 35 | 1 |
| **Ultra-Light Hybrid** (`Qwen3 0.6B`) | 2.19 GB | 1.22 GB | 536 ms | 1,069 ms | 41 | 1 |
| **Qwen3.5 0.8B Hybrid** | 2.24 GB | 1.49 GB | 561 ms | 1,353 ms | 41 | 1 |
| **Balanced Hybrid** (`Qwen3 1.7B`, default) | 2.39 GB | 1.81 GB | 483 ms | 999 ms | 41 | 1 |
| **Gemma 4 E2B Hybrid** ¹ | 4.25 GB | 4.28 GB | 2,461 ms | 4,863 ms | 41 | 5 |

Source: `bench/results/eval_final.json` (with ¹ from `bench/results/eval_cached.json`, captured prior to the final dangling-period rule which accounts for 4 of Gemma 4 E2B's 5 anomalies). Across all four stacks in `eval_final.json`, intra-word, lowercase-after-period, and dangling-period anomalies drop to `0` (`1` rogue comma remaining).

## Accuracy

Word error rate (WER, lower is better): the share of words a transcript gets wrong. The developer dictation and multi-dataset Open ASR Leaderboard benchmarks below were measured on the v0.4 `Bark ∥ Qwen → Gemma 4 E4B` pipeline (`bench/run.sh` reproduces the leaderboard rows).

### Dictation

Sentences full of developer and AI terms (kubectl, Supabase, Ghostty, MCP…): 40 recorded by one person on external mics, half of them with music playing, and 45 in synthetic voices. *Terms* is the share of expected terms spelled exactly, casing included.

| | Recordings: WER | Terms | Synthetic: WER | Terms | Wait after release |
|---|---|---|---|---|---|
| **Koe** | **7.0%** | **72%** | **10.8%** | **77%** | 0.32 s |
| [Hex](https://github.com/anomalyco/hex) (Parakeet Unified 0.6B) | 7.6% | 58% | 14.2% | 53% | 0.06 s |
| Qwen3-ASR 0.6B alone | 9.8% | 50% | 16.0% | 58% | |
| Bark 3.0 Clean alone | 12.4% | 36% | 35.6% | 19% | |

- The recordings were made after Koe's vocabulary was last changed. The synthetic clips were used while building Koe, so they flatter it.
- Koe ran with its built-in vocabulary plus a three-term personal list (Koe, Qwen, Wispr Flow). Hex ran with its default settings.
- The recordings aren't published; only these totals are.
- Koe's wait is the median time from releasing the key to the text, with earlier pieces transcribed while you talk. Plain sentences that both recognizers agree on take about 0.11 s. Hex's figure is its own benchmark tool's per-clip time.

### Standard test sets

These are the [Open ASR Leaderboard](https://huggingface.co/spaces/hf-audio/open_asr_leaderboard) sets that speech-model releases report, scored the leaderboard's way: Whisper's English normalizer, WER per set, plain average. Wispr Flow's Canto announcement quotes LibriSpeech, FLEURS and Common Voice, and Aqua Voice quotes its leaderboard average.

The live leaderboard (November 2026) averages 11 sets, two of them private. This table covers the 9 public ones, with the leaderboard's own rows (¹) for reference. Koe would rank about 51st of the leaderboard's 63 models on these sets: about as accurate as Bark alone, and behind Whisper large-v3.

| Model | Avg | AMI | Earnings-22 | GigaSpeech | LS clean | LS other | SPGISpeech | URGENT24 | Monsoon | VoxPopuli |
|---|---|---|---|---|---|---|---|---|---|---|
| **Koe** (Bark ∥ Qwen → Gemma) | 7.58 | 13.59 | 9.60 | 11.17 | 2.11 | 4.43 | 2.77 | 14.81 | 6.93 | 2.81 |
| Bark 3.0 Clean alone | 7.63 | 12.19 | 9.92 | 11.16 | 2.17 | 4.52 | 2.97 | 15.72 | 7.60 | 2.47 |
| Hex (Parakeet Unified 0.6B) | 5.82 | 7.66 | 7.13 | 10.12 | 1.83 | 3.17 | 1.96 | 11.94 | 4.21 | 4.38 |
| Zoom Scribe v2.1 Pro, #1 of 63 ¹ | 3.61 | 5.96 | 3.80 | 7.19 | 1.08 | 2.09 | 1.39 | 6.63 | 2.78 | 1.58 |
| Nemotron 3.5 Transcribe 30B ¹ | 4.70 | 7.78 | 5.25 | 7.18 | 1.09 | 2.62 | 1.91 | 10.94 | 3.63 | 1.89 |
| Qwen3-ASR 1.7B ¹ | 4.94 | 8.31 | 5.84 | 7.22 | 1.26 | 2.94 | 2.57 | 9.93 | 3.50 | 2.85 |
| Parakeet TDT 0.6B v2 ¹ | 5.45 | 9.09 | 6.76 | 8.15 | 1.28 | 2.73 | 1.94 | 11.42 | 3.89 | 3.78 |
| Qwen3-ASR 0.6B ¹ | 5.77 | 9.33 | 7.83 | 7.62 | 1.70 | 4.01 | 2.74 | 11.57 | 4.23 | 2.90 |
| Whisper large-v3 ¹ | 6.66 | 13.63 | 7.99 | 8.35 | 1.56 | 3.52 | 2.71 | 13.73 | 3.95 | 4.53 |

| | Common Voice | FLEURS (en) |
|---|---|---|
| **Koe** | 10.98 | 6.01 |
| Bark 3.0 Clean alone | 11.18 | 7.51 |
| Qwen3-ASR 0.6B alone | 11.64 | 6.52 |
| Hex (Parakeet Unified 0.6B) | 8.48 | 5.66 |

- AMI, Earnings-22, GigaSpeech and VoxPopuli are the leaderboard's re-transcribed ("cleaned") versions. URGENT24 is read and spoken audio with added noise and room reverberation; Monsoon is Indian-English conversation.
- These sets favor models trained on their own corpora. Parakeet, the base of Bark, lists the training splits of LibriSpeech, Common Voice and AMI (v2 also VoxPopuli) among its human-transcribed data. Speech that sounds like those corpora is easy for it; new jargon isn't, which is why the dictation results above matter more for Koe.
- Koe writes clean text, so it drops stutters and filler phrases ("I think I think", "you know"). These transcripts keep them, and the leaderboard's normalizer only removes sounds like "uh", "um" and "mm", so the rest counts as errors. That explains much of Koe's gap on AMI and Monsoon.
- Koe runs Qwen3-ASR 0.6B in 4 bits, which costs it about half a point to a point on LibriSpeech against the leaderboard's full-precision row. Run alone, it looped on 3 of URGENT24's 1,000 noisy clips (one came back 7,021 words long), so its own row isn't shown; Koe caps Qwen's output for exactly this reason.
- Koe's, Bark's and Hex's rows were run here on the same audio: 500 random clips per set, and every clip of VoxPopuli, URGENT24, Earnings-22 and FLEURS. That leaves up to ±1 point of sampling noise on the harder sets. Earnings-22 comes in chunks, which are joined per call and scored against the call's transcript, as the leaderboard does.
- `bench/run.sh` reproduces Koe's rows. It downloads the test audio (about 8.5 GB) into `bench/data`.

<details>
<summary>On the original transcripts, as most model cards quote them</summary>

Before 2026 the leaderboard used the original transcripts of AMI, Earnings-22, GigaSpeech and VoxPopuli, and every model scores higher on those. Rows marked ¹ are published full-set results.

| Model | Avg | AMI | Earnings-22 | GigaSpeech | LS clean | LS other | SPGISpeech | VoxPopuli |
|---|---|---|---|---|---|---|---|---|
| **Koe** | 8.02 | 15.52 | 12.23 | 11.76 | 2.11 | 4.43 | 2.77 | 7.32 |
| Bark 3.0 Clean alone | 7.82 | 13.62 | 12.37 | 11.76 | 2.17 | 4.52 | 2.97 | 7.30 |
| Qwen3-ASR 0.6B (4-bit) alone | 7.55 | 12.31 | 12.46 | 9.44 | 2.23 | 5.04 | 3.10 | 8.23 |
| Hex (Parakeet Unified 0.6B) | 6.17 | 9.80 | 10.58 | 10.22 | 1.83 | 3.17 | 1.96 | 5.60 |
| Parakeet TDT 0.6B v2 ¹ | 6.44 | 11.16 | 11.15 | 9.74 | 1.69 | 3.19 | 2.17 | 5.95 |
| Qwen3-ASR 0.6B ¹ | 7.24 | 13.77 | 11.03 | 9.16 | 2.12 | 4.47 | 3.04 | 7.09 |
| Whisper large-v3 turbo ¹ | 8.44 | 16.13 | 11.63 | 10.14 | 2.10 | 4.24 | 2.97 | 11.87 |

</details>

</details>

## Install

```sh
curl -fsSL https://raw.githubusercontent.com/nqrwhal/Koe/main/install.sh | sh
```

Run the same command to install or update. Koe checks the ZIP against the release’s SHA-256 checksum and validates the new app before replacing the existing copy in `/Applications` or `~/Applications`. The installer removes quarantine and opens Koe. Updates keep your selected models, shortcuts, vocabulary, history, and voice samples.

A fresh install downloads about **2.4 GB** of Balanced Hybrid models from Hugging Face and FluidAudio. To install or switch to **High Accuracy** (about **5.4 GB** including shared models), use this command.

```sh
curl -fsSL https://raw.githubusercontent.com/nqrwhal/Koe/main/install.sh | KOE_PRESET=quality sh
```

Allow **Accessibility** for the shortcut and paste, and **Microphone** for recording. If a shortcut stops responding after updating, toggle Koe off and on in **System Settings → Privacy & Security → Accessibility**.

Installer environment variables:

- `KOE_VERSION` — pin a release such as `0.7.0` or `v0.7.0`. Versions through 0.6 lack checksum files.
- `KOE_INSTALL_DIR` — install somewhere other than `/Applications` or `~/Applications` (does not launch)
- `KOE_PRESET` — choose `quality`, `balanced`, or `ane-solo`. Explicit model options override the preset.
- `KOE_ANE_ONLY=1` — download only Neural Engine models (~715 MB) and start in **ANE Solo** mode
- `KOE_QWEN_ASR` — choose the second recognizer (`0.6b-4bit` by default, `0.6b-8bit` or `1.7b-8bit`)
- `KOE_SKIP_MODELS=1` — skip model downloads during install (Koe downloads active models on first launch)
- `KOE_FUSER` — choose the local editor (`qwen3-0.6b`, `qwen3.5-0.8b`, `qwen3-1.7b`, `qwen3-4b`, `gemma4-e2b`, `gemma4-e4b`)

Requires an Apple Silicon Mac with macOS 15 or later: **8 GB+ RAM** for ANE Solo or Ultra-Light Hybrid, **16 GB+ RAM** recommended for Balanced Hybrid.

<details>
<summary>Or install from the DMG</summary>

Download `Koe-<version>.dmg` from [Releases](https://github.com/nqrwhal/Koe/releases), open it and drag **Koe** to Applications. Koe isn't notarized, so the first time **right-click Koe → Open** (or run `xattr -dr com.apple.quarantine /Applications/Koe.app`). The install script avoids this because `curl` doesn't quarantine downloads.
</details>

## Build from source

Requires Xcode with the Metal Toolchain (`xcodebuild -downloadComponent MetalToolchain`).

```sh
./build.sh        # builds, installs to ~/Applications/Koe.app and launches it (--no-launch to skip open)
./package.sh      # creates Koe.zip, Koe-<version>.dmg and SHA256SUMS under dist/
sh bench/test_install.sh  # checks the installer in an isolated folder using the packaged ZIP
```

CLI tools on the built binary (`~/Applications/Koe.app/Contents/MacOS/Koe`):

```sh
Koe --self-test      # deterministic regression and storage checks
Koe --bench-ax       # inspect frontmost app, Accessibility timing and counts (add --include-text for content)
Koe --eval [--mode ane-solo|hybrid] [--base unified-stream|unified-batch|bark] \
    [--fuser qwen3-0.6b|qwen3.5-0.8b|qwen3-1.7b|qwen3-4b|gemma4-e2b|gemma4-e4b] \
    [--qwen-asr 0.6b-4bit|0.6b-8bit|1.7b-8bit] [--context-mode off|terms|full] \
    [--realtime] [--no-ctc] [--whole] [--no-context] [--no-clean] [--post off|auto|always-llm] file.wav …
Koe --eval-manifest manifest.jsonl [same flags]   # batch evaluation with cursor/screen context & text-only cleanup
```

`Koe --eval` prints one JSON line per file. `ms` measures time after capture. The manifest form reports this as `tail_ms` and also measures the entire file replay in `ms`. Both include transcripts and stage timings. Keep results from private recordings out of version control.

Each manifest line is a JSON object with a string `id`. Provide `wav` for audio, `base_text` and `qwen_text` to replay two recognizer outputs, or `raw_input` to isolate cleanup. Optional context fields include `bundle_id`, `window_title`, `before_cursor`, `after_cursor`, `selected_text`, and `screen_snippet`.

For audio cases, `key_up_ms` sets the release time in milliseconds from the start of the WAV. Koe applies the same tail detector as live dictation and reports `capture_after_release_ms`. Without that field, the entire file is used. With `--realtime`, `release_to_text_ms` measures from the simulated shortcut release through cleanup, before paste.
