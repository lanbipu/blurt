# Dictation eval, 2026-12: quality, hallucinations, written forms, and latency

Follow-up measurement study to [dictation-eval-2026-10-31.md](dictation-eval-2026-10-31.md) covering the M1–M5 dictation quality & latency campaign on macOS 15 (Apple Silicon, local Qwen3-ASR 1.7B + Gemma 4 E2B + cloud polish) and the subsequent holistic review. All metrics below are aggregate counts/rates computed from local history statistics (`dictation_lab.py stats`), an 80-case personal Lab regression set (`dictation_lab.py run`, kept strictly outside git in `$BLURT_HOME/dictation/lab`), and synthetic fixtures in `tests/fixtures/`.

## 1. Baseline snapshot (`dictation_lab.py stats`)

History snapshot prior to the campaign (816 entries total: 772 spoken takes, 192.3 minutes of speech, 44 cancelled takes):

| Metric | Baseline | Notes |
|---|---:|---|
| Post-key-up latency (total) | p50 **1,141 ms**, p90 **2,119 ms** | 48 takes > 2,500 ms (6.2%) |
| Cloud polish takes | p50 **1,395 ms**, p90 **2,326 ms** | — |
| Auto style takes | p50 **1,603 ms**, p90 **2,447 ms** | Sequential Light → Structure |
| Structured style takes | p50 **1,164 ms** | — |
| Core fillers (`然后`/`就是`/`这个`) | 2.93 → **2.41** / 100 chars | Modest Light cleanup |
| Enumeration → list rate | **5 / 26** (19.2%) | Long enumerations collapsed by LIGHT rule 6 |
| Paragraphing on takes ≥ 150 chars | **11 / 44** (25.0%) | — |
| Mid-clause pause-period artifacts | **77 / 772** (10.0%) | ASR full stop after short breath |
| Second transcript coverage (`windows[].second`) | **0 / 884** (0.0%) | macOS 15 lacks macOS 26 `SpeechAnalyzer` |
| Unspoken-term hallucinations (history audit) | **27 / 810** takes (3.3%) | App/vocab names invented out of context |

## 2. Local end-to-end Lab regression (80 cases, `mode=windows,cloud=off`)

Same 80-case personal dataset scored by `dictation_lab.py run` (local Qwen3-ASR 1.7B MLX + local Gemma 4 E2B, `rehear=on`, `vocab=on`):

| Run | Vocab terms | WER | CER | Term accuracy | Score | Fallbacks | Light made a list |
|---|---:|---:|---:|---:|---:|---:|---:|
| Baseline (pre-campaign) | 31 | 19.26% | 18.79% | 87.50% (40 exp) | 80.7 | 3 | 0 |
| M1 (echo fix + TUI sanitizer + unspoken guard) | 31 | 16.42% | 15.96% | 85.00% (40 exp) | 83.6 | 2 | 0 |
| M2–M5 naive expansion (40 zero-hit manual terms added) | 71 | 17.83% | 17.11% | 76.67% (60 exp) | 82.2 | 0 | 0 |
| **Final (+ coarse frequency tiers in `dictation_vocab.ranked`)** | **71** | **16.15%** | **16.43%** | **88.33% (60 exp)** | **83.9** | **0** | **0** |

### Root cause found (Stage 2e): why expanding vocabulary regressed `Claude` → `Cloud`

Expanding active vocabulary from 31 to 71 terms initially dropped term accuracy from 85.00% to 76.67% and raised WER from 16.42% to 17.83%. Inspecting `dictation_vocab.ranked()` revealed that `source="manual"` (`src=2`) ranked strictly ahead of `source="default"` (`src=0`) regardless of hit count. Adding 40 zero-hit manual terms pushed `Claude` (53 historical hits, `source="default"`) down to position #52 of Qwen3-ASR's 64-term prompt, where biasing attention decays.

Sorting by coarse frequency tiers (`hits >= 5` → tier 2, `hits >= 1` → tier 1, `0` → tier 0) ahead of `source` restored proven high-hit terms to the front of Qwen3-ASR's prompt, raising 80-case term accuracy to **88.33%** (on 60 expected terms) and reaching a new best **WER 16.15% / Score 83.9 / 0 fallbacks**.

## 3. Local ASR comparison & macOS < 26 second transcript (Stages 2a, 2d, 2f)

All 5 local ASR paths evaluated on the same 80-case set with `polish=off,vocab=on`:

| Model / Mode | WER | CER | Term acc | Last-piece p50 | Last-piece p90 | Complementary oracle WER vs 1.7B win | Missed terms rescued (/16) |
|---|---:|---:|---:|---:|---:|---:|---:|
| `qwen3-asr-1.7b-mlx` (windows) | **25.05%** | **22.39%** | **73.33%** | 470 ms | 852 ms | — | — |
| `qwen3-asr-1.7b-mlx` (whole) | 25.22% | 22.56% | 71.67% | 737 ms | 1,862 ms | 24.83% | 2 / 16 |
| `qwen3-asr-0.6b-mlx` (windows) | 28.51% | 24.10% | 60.00% | 288 ms | 526 ms | 22.66% | **5 / 16** |
| `fun-asr-nano-mlx` (windows) | 27.36% | 26.95% | 53.33% | 355 ms | 827 ms | 21.77% | 3 / 16 |
| **`sensevoice-small` (windows, CPU ONNX)** | 27.37% | 25.68% | 18.33% | **97 ms** | **215 ms** | **20.60%** | 2 / 16 |

Key takeaways:
- **Primary local recognizer**: `qwen3-asr-1.7b-mlx` (windows) remains the clear local winner on both WER (25.05%) and term accuracy (73.33%).
- **macOS < 26 second transcript default (`sensevoice-small`)**: Runs on CPU ONNX (~250 MB RAM, **97 ms p50**, **0 Metal GPU contention** with Qwen3-ASR 1.7B), achieves the strongest complementary oracle WER (**20.60%**) alongside 1.7B, and adds 0 ms to key-up wait. MLX second-model fallbacks (`fun-asr-nano-mlx`, `qwen3-asr-0.6b-mlx`) are only auto-selected on ≥ 24 GB Macs when `sensevoice-small` is absent, and `opt.second` is gated on `asr-second-serve` already being warm and loaded so cold starts never suppress streaming polish.
- **`language=zh` vs `language=auto` (Stage 2f)**: On 80 cases (`polish=off`), `language=auto` scored WER 25.02% / CER 22.40% / term acc 73.33% with **2 fragile language tags**, vs `language=zh` at WER 25.05% / CER 22.39% / term acc 73.33% with **0 fragile language tags** (only 4/80 cases differed). Recommendation: keep `asr.language = "zh"` for Mandarin-primary bilingual dictation.

## 4. Guard, echo, and stall measurements (Stages 1, 2g, 3, 4, 5)

### Long-pause echo & post-key-up stalls
- **Long-pause echo fix (`transcribe.py`)**: On the canonical long-pause echo case (`2569`), retrying without context when a pure-echo retry dumps or parrots the word list reduced WER from **1.97 → 0.13**.
- **History failure & stall audit (Stage 2g)**:
  - All 44 `asr_failed:cancelled` entries in history were deliberate Esc cancels with `keep_audio` enabled (`DictationHistory.cancelledReason`), not ASR failures.
  - All 25 slow rehear windows (2.0–13.3 s) occurred on 13–46 s windows without pauses. Post-key-up rehear is now bounded (`max(2.5, min(5.0, audio_s * 0.25 + 1.5))` s via server-side `max_s`, never falling through to a 120 s cold CLI), and final windows > 25 s bypass full rehear and decode only any covered tail piece with hard-cut overlap removal.

### Mechanical guards replayed across 772 real takes
- **Unspoken-terms guard (`polish.unspoken_terms`)**:
  - 31-case fixture (`tests/fixtures/polish_unspoken_terms.jsonl`): **31 / 31 pass**.
  - 810-entry offline history replay (31-term baseline vocab): **27 / 27 real hallucinations reverted, 0 false reverts**.
  - 772-take replay after 71-term vocab expansion & review fixes (alphanumeric `GPT-4` / `BA-12` / `Qwen3.5` / `K8s`, spaced compound `anti gravity` → `antigravity`, single-char CJK acronym guard): **30 real hallucinated substitutions reverted**.
- **Cloud numeric guard (`repair(..., numbers_only=True)`)**:
  - Replayed across all 772 real takes: caught **2 / 2** real numeric drifts (`V 三十 → V3`, `幺九九点九九 → 99.99`) with **0 / 772** false reverts (preserving dates `2026-12-03`, ranges `10-20` / `3:00-5:00`, ratios `1:2` / `1/3`, codec names `H.264` / `H.265`, and colloquial `一万二` / `三点一刻`).

### Local Gemma 4 E2B `polish.py eval` fixtures

| Fixture | Cases | Metric | Baseline | After M1–M5 |
|---|---:|---|---:|---:|
| `polish_eval.jsonl` | 46 | fallback / kept / drop / sim | 0.022 / 0.957 / 0.891 / 0.983 | **0.022 / 0.957 / 0.891 / 0.983** (0 regression) |
| `polish_overdelete.jsonl` | 22 → 37 (+15 `filler-keep`) | fallback / kept / drop / sim | 0.000 / 1.000 / 1.000 / 0.982 | **0.000 / 0.973 / 1.000 / 0.988** |
| `dictation_written_forms.jsonl` | 49 (incl. counterexamples) | fallback / kept / drop | 0.082 / 0.408 / 0.531 | **0.041 / 0.490 / 0.592** |

## 5. Pending cloud-API measurements (user-run with API key)

Because production cloud API keys are stored in macOS Keychain (`"Blurt Cloud Polish"`, ACL-bound to `Blurt.app`), live cloud benchmarks are run interactively by the founder with `BLURT_POLISH_API_KEY` (and optionally `DASHSCOPE_API_KEY` / Volcengine credentials for Stage 2d) to complete:

1. **Stage 6a**: `polish_cloud.py` keep-alive pool timing breakdown (`connect_ms`, `ttfb_ms`, `total_ms`, `reused`) on live DeepSeek / DashScope endpoints.
2. **Stages 4 & 5**: Cloud `dictation_written_forms.jsonl` (49 cases), `polish_enumeration.jsonl` (6 cases), `polish_overdelete.jsonl` (37 cases), and 80-case `cloud=on` Lab regression comparing `second=off` vs `second=sensevoice-small` vs `second=fun-asr-nano-mlx`.
3. **Stage 5e**: Blind randomized A/B voting (`dictation_lab.py blind-ab`) comparing `style=structured` vs Lab-only `style=organize` (promotion threshold: founder win rate ≥ 70% and 0 dropped-content votes).
4. **Stage 2d**: Cloud ASR comparison (`qwen3-asr-flash` / `volcengine-seed-asr`) vs local `qwen3-asr-1.7b-mlx` on the 80-case set.
