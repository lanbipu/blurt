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
- **macOS < 26 local second transcript (opt-in only — see §5.3)**: While `sensevoice-small` has the fastest standalone decode (CPU ONNX, **97 ms p50**, 0 GPU contention) and strongest theoretical oracle WER (**20.60%**), live cloud evaluation (§5.3) showed every local second-transcript candidate hurt real cloud polish WER (`10.75%–11.20%` vs `10.46%` with `second=off`). Local second transcript therefore defaults to **off** on macOS < 26 and remains opt-in via `record.dictation.second_model` (`"auto"` or an explicit model ID).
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

## 5. Live cloud-API evaluation (DeepSeek, 2026-12-01)

Run against live DeepSeek API via `polish_cloud.py` keep-alive pool and isolated `dictation_lab.py` on the same 80 personal cases and synthetic fixtures:

### 5.1 Stage 6a — Keep-alive connection pool latency (20 calls)

| Metric | Cold call (1st) | Warm pooled calls (19/19 reused, 100%) | Historical baseline (`stats`) |
|---|---:|---:|---:|
| `connect_ms` | 24 ms | **0 ms** (p50) | — |
| `ttfb_ms` | 62 ms | **74 ms** (p50) | — |
| `total_ms` | 766 ms | **630 ms** p50 / **743 ms** p90 | 1,395 ms p50 / 2,326 ms p90 |

Zero TLS 1.3 false evictions across all 19 warm calls (`19/19` reused).

### 5.2 Stages 4 & 5a/5b — Synthetic cloud fixtures

| Fixture | Pass rate | Fallbacks | Notes |
|---|---:|---:|---|
| `dictation_written_forms.jsonl` (49 cases) | **49 / 49 (100.0%)** | 0 | All currencies, percentages, clock times, dates, versions, IPs, slash commands, shortcuts, spelled letters, and negative counterexamples passed |
| `polish_overdelete.jsonl` (37 cases) | **32 / 37 (86.5%)** | 0 | 3 of 5 strict misses were valid Stage 4 written-form upgrades (`100MB`, `¥500`, `9:00`) and 1 was self-correction; only **1 / 37** genuine filler/demonstrative overdelete (`od-27`) |
| `polish_enumeration.jsonl` (6 cases) | **4 / 6 (66.7%)** | 0 | Both misses (`en-03`, `en-06`) began directly with `首先…其次…最后…` without an intro clause; `SYSTEM_STRUCTURE` rule 2 and `STRUCTURE_EXAMPLES` were subsequently updated to cover bare `首先…` lists |

### 5.3 Stage 2a — 80-case cloud polish A/B across local second-transcript candidates

| Configuration (`mode=windows,cloud=on`) | WER | CER | Term acc (60 exp) | Score | Fallbacks | Key-up p50 |
|---|---:|---:|---:|---:|---:|---:|
| **`second=off` (Qwen3-ASR 1.7B + 71-term vocab alone)** | **10.46%** | **10.92%** | **98.33% (59/60)** | **89.5** | **0** | 683 ms |
| `second=whole` (1.7B whole-take second pass) | 10.75% | 10.89% | 96.67% | 89.2 | 0 | 727 ms |
| `second=sensevoice-small` | 10.92% | 10.95% | 96.67% | 89.1 | 0 | 655 ms |
| `second=fun-asr-nano-mlx` | 11.18% | 11.11% | 98.33% | 88.8 | 0 | 718 ms |
| `second=qwen3-asr-0.6b-mlx` | 11.20% | 11.10% | 96.67% | 88.8 | 0 | 680 ms |

**Decision**: Despite `sensevoice-small` having a strong theoretical oracle WER (20.60%), **every local second-transcript candidate hurt live cloud polish WER** compared to `second=off` (`sensevoice-small` regressed 29 cases vs improved 21, injecting noisy CJK/English tokens into `Also heard` because its standalone WER is 27.37% and term accuracy is 18.33%). Meanwhile, expanded 71-term vocab + coarse frequency-tier ranking + uncapped cloud vocab already brought `second=off` to **10.46% WER and 98.33% term accuracy**. Accordingly, `DictationSpeechModels.localSecondModel()` defaults to **off** on macOS < 26 (kept opt-in via `record.dictation.second_model`).

### 5.4 Stage 5e — `Structured` vs `Organize` (80 cases + 40-case blind A/B)

| Style (`mode=windows,cloud=on,second=sensevoice-small`) | WER | CER | Term acc | Score | Fallbacks | `kept_content` fallbacks |
|---|---:|---:|---:|---:|---:|---:|
| `style=structured` | 11.15% | 11.30% | 95.00% | 88.8 | 0 | — |
| **`style=organize`** | **10.62%** | **10.98%** | 95.00% | **89.4** | **0** | **0 / 80** |

A 40-case randomized blind A/B HTML page (`40/40` differing outputs) was generated for founder voting (promotion gate: ≥ 70% win rate and 0 dropped-content votes). Stage 2d (`qwen3-asr-flash` cloud ASR vs local 1.7B) remains optional when run with `--dashscope-key`.

## 6. Cloud slow-request tail latency & pre-warm idle close (2026-12-01)

Forensic inspection of an outlier 7.7 s take (`d-20261201-114236-f0c2`: Ghostty, 7.78 s audio, 37 chars; total 7,703 ms = ASR 407 ms + Structured 7,274 ms + ~22 ms) against kernel TCP connection logs (`api.deepseek.com` direct via Surge, RTT 3.8 ms, 0 retransmits, 0 out-of-order packets, 6,458 / 19,261 bytes identical to normal 708–1,101 ms calls) isolated the delay to occasional upstream server queuing/inference tail latency rather than network or reconnect overhead.

Across 204 historical cloud Structured takes:
- Latency distribution: p50 **673 ms**, p90 **1,129 ms**, p95 **1,452 ms**, p99 **3,629 ms**, max **7,274 ms** (5 takes > 2 s, 1 take > 5 s).
- Kernel logs also showed DeepSeek closing pre-warmed connections that have not sent a request after **~15 s** (12:13:50 → 12:14:05, 12:16:30 → 12:16:45), invalidating key-down pre-warm on takes > 15 s (~50 ms reconnect cost).

Mitigations implemented:
- **Stage 5a (observability)**: per-call `cloud` timings (`service`, `prep_ms`, `connect_ms`, `ttfb_ms`, `body_ms`, `total_ms`, `reused`, `wait_ms`, `hedged`, `won`, `fallback_from`) persisted to `history.jsonl` (single object for one call, array for multi-call takes like Auto), `dictation_cloud_slow` (including dictation `id`) logged to `CaptureLog` when `total_ms > 2000`, and `dictation_lab.py stats` aggregates cloud `ttfb_ms` / `body_ms` / `total_ms` p50/p95/p99 and `reused` / `hedged` rates. Measured on DeepSeek: response headers arrive early (`ttfb_ms` ~78 ms vs `body_ms` ~302 ms on normal takes), so slow-request diagnosis must inspect `body_ms` and `total_ms` rather than `ttfb_ms` alone.
- **Stage 5c (pre-warm TTL & key-up refresh)**: unused pooled sockets use a **12 s** TTL while used sockets keep **55 s** (`_warm_one` uses `max_age_frac=0.6` — 7.2 s unused / 33 s used — on key-down, and `max_age_frac=1.0` on key-up so still-usable 7.2–12 s sockets are reused rather than closed and reconnected), and `DictationStream.finish()` fires a non-blocking `cloud_warm` at key-up in parallel with last-piece ASR.
- **Stage 5b (parallel backup hedging + wall-clock deadline)**: implemented in `polish.cloud_polish()` (`record.dictation.cloud_hedge`; initially `CLOUD_HEDGE_DEFAULT = False` on 2026-12-01, promoted to `CLOUD_HEDGE_DEFAULT = True` with `HEDGE_AFTER = 1.2 s` on 2026-12-06 after live backup & hedged Lab verification in §8). Local fake-server tests verify 7 s primary delay completes `≤ 2.5 s` via backup, guard-refusal fallback, byte-by-byte trickle wall-clock enforcement, clean keep-alive pool isolation, and 6 concurrent `structure` calls without deadlock.

## 7. Mixed-English, spelled-out words, and evaluation harness (2026-12-01)

### 7.1 Stage 1 — Case-sensitive scoring, cloud eval CLI, and DeepSeek baselines
- `polish.score()` now supports optional case-sensitive whole-word `case_keep` / `case_drop` (ASCII word boundaries, CJK-adjacent safe) merged into `kept` / `dropped_ok` / `missing` / `leaked`, separating `Squirrel`, `SQUIRREL`, and `S Q U I R R E L` without altering legacy `keep` / `drop`.
- `polish.py eval` adds `--cloud` (reusing `dictation_lab.cloud_settings()`, reading only `BLURT_POLISH_API_KEY`, skipping MLX load and making `--model` optional), `--mode light|structure_light`, and `--repeat N` with per-case pass counts.
- `tests/fixtures/dictation_written_forms.jsonl` adds 9 held-out cases (`wf-spell-03..09`, `wf-neg-09`, `wf-near-01`; `wf-spell-09` and `wf-near-01` observation-only), none of whose words appear in any prompt.
- **Pre-change cloud baselines** (`deepseek:deepseek-flash`, `--repeat 3` on `dictation_written_forms.jsonl`):

  | Mode | Total runs | Original 49 | `wf-spell-03` | `wf-spell-04` | `wf-spell-05` | `wf-spell-06` | `wf-spell-07` | `wf-spell-08` | `wf-neg-09` | Obs `09`/`near-01` | Fallback |
  |---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
  | `light` | 160 / 174 (92.0%) | 49 / 49 | 0/3 (`SQUIRREL`) | 1/3 (`PASTE`×2) | 3/3 | 0/3 (`ANTI`) | 3/3 | 3/3 | 0/3 (`/`) | 3/3 · 0/3 | 0.0% |
  | `structure_light` | 162 / 174 (93.1%) | 48 / 49 (`wf-neg-03` 0/3) | 3/3 | 3/3 | 3/3 | 0/3 (`ANTI`) | 3/3 | 3/3 | 0/3 (`/`) | 3/3 · 0/3 | 0.0% |

  Pre-change guardrails: `polish_overdelete.jsonl` (`light`): **34/37** (`--repeat 1`; `--repeat 3`: **33/37** cases / **101/111** runs, 1 `cloud_timeout` on `od-13`, 0/37 genuine overdeletions); `polish_enumeration.jsonl` (`structure_light`, `--repeat 1`): **6/6 (100.0%)**, `listed = 6`.

### 7.2 Stage 2 — Cloud prompt & local `SYSTEM` spelled-word updates
- Updated `polish_cloud.WRITTEN_FORMS` (standalone `slash`/「斜杠」 stays a word unless followed by a command name; spelled-out letters join with no spaces keeping only acronyms uppercase while ordinary words, word prefixes, and names — including letters someone typed or searched — use normal casing: `A P P → App, N O T I O N → Notion, D R A F T → draft, A U T O → auto`) and `LIGHT` rule 1 (`doctor compose → Docker Compose` + English near-homophone note).
- **Round 1 (rules 1–3 only, no new examples)**:
  - `light`: original 49 **49/49**, `wf-spell-03/04/05/07/08` & `wf-neg-09` all **3/3**, `wf-spell-06` (`A N T I → anti`) **0/3** (`ANTI`).
  - `structure_light`: original 49 **48/49**, `wf-spell-03/04/05/07/08` **3/3**, `wf-spell-06` **0/3**, `wf-neg-09` **2/3**.
- **Review catch & fix (sentence-pattern leakage removed)**: an initial example (`刚敲了 A U T O 就会匹配到`) mirrored `wf-spell-06`'s sentence frame (`只打了 A N T I 就会自动补全`) and was replaced with an unrelated sentence (`这篇方案先存进 N O T I O N 的 D R A F T 里，导出成 H T M L 发出去，说明里单独提到的 slash 保持原词。`) in `EXAMPLES` and cloud-only `STRUCTURE_LIGHT_EXAMPLES` (keeping local `STRUCTURE_EXAMPLES` untouched), while stating the general rule for typed/searched words & prefixes directly in `WRITTEN_FORMS`.
- **Final (non-leaking example + general rule)**:

  | Suite / Mode | Total runs | Original 49 | `wf-spell-03..08` | `wf-neg-09` | Obs `09`/`near-01` | Fallback |
  |---|---:|---:|---:|---:|---:|---:|
  | `dictation_written_forms` (`light`, ×3) | **171 / 174 (98.3%)** | **49 / 49** | **all 3/3** | **3/3** | 3/3 · 0/3 | 0.0% |
  | `dictation_written_forms` (`structure_light`, ×3) | **168 / 174 (96.6%)** | **48 / 49** (= baseline) | **all 3/3** | **3/3** | 3/3 · 0/3 | 0.0% |
  | Unseen 15-case spelled holdout (`light`, ×3) | **45 / 45 (100.0%)** | — | — | — | — | 0.0% |
  | Unseen 15-case spelled holdout (`structure_light`, ×3) | **45 / 45 (100.0%)** | — | — | — | — | 0.0% |

  (The 15-case unseen holdout tested completely unseen lowercase words/prefixes `debug`/`cache`/`proxy`/`branch`/`sync`/`temp`, products `Raycast`/`Figma`/`Cursor`/`Docker`, acronyms `SSH`/`YAML`/`JSON`/`DNS`, and 2 standalone `slash` sentences.)
- **Additional Stage 2 checks**:
  - `polish_enumeration.jsonl` (`structure_light`, `--repeat 1`): **6/6 (100.0%)**, `listed = 6`, `fallback = 0` (= baseline).
  - `polish_overdelete.jsonl` (`light`, `--repeat 3`): **0/37 genuine overdeletions** (`od-34` 3/3, all filler-keep & condition cases 3/3); strict run counts fluctuated solely on `od-17` (`a hundred megabytes` ↔ `100MB`, a valid `WRITTEN_FORMS` upgrade): baseline **101/111 (91.0%)** (33/37 cases, 1 `cloud_timeout` on `od-13`, `od-17` 3/3) vs post-fix **100/111 (90.1%)** on clean sequential run (`od-17` 1/3, `fallback = 0`) and **102/111 (91.9%)** on prior v3/v4 runs (`od-17` 3/3). Strict threshold on `od-17` left unmodified pending founder decision on whether `od-17` should accept `100MB`.
  - **80-case isolated cloud Lab** (`mode=windows,cloud=on,second=off`): **WER 10.19%** (gate ≤ 10.96%, baseline 10.46%), **CER 10.37%** (baseline 10.92%), **Score 89.8** (baseline 89.5), **Terms 58/60 (96.67%)** (gate ≥ 58/60), **fallbacks 0/80** (gate = 0), `listed = 0`.
  - **Historical spelled-out takes** re-polished from `raw` (`0` fallbacks, manual diff audit): an earlier pass (63 takes) still left `d-20261124-000431-4581` as `PASTE`; after updating the general rule (64 takes incl. one new take), `d-20261124-000431-4581` became `Paste`, `d-20261130-221635-91be` became `ant`/`anti`, `T I N A` became `Tina`, `11:31` `S Q U I R R E L → Squirrel`, `11:27` `S Q U I R R E L → squirrel` + standalone `slash` preserved, and all acronyms (`VPS`, `SSL`, `CLI`, `MCP`, `API`, `TLS`, `UE`, `SOP`, `OPC`, `UI`, `PC`, `GB`, `CG`, `AI`, `VP`, `SUP`, `SRT`, `BBC`, `QYSC`, `AIDC`, `GPD`) remained uppercase.
  - **Local `SYSTEM` (`polish.py`)** updated with the spelled-word sentence (`gemma4-e2b` on `polish_eval.jsonl`): **fallback 0.022 / kept 0.957 / drop 0.891** (exact match to baseline, 0 regression); local `dictation_written_forms.jsonl` passed `wf-spell-01/02/04/05/07/08` and `wf-neg-09`.

### 7.3 Stage 3 — Mechanical guard spelled-word fixes & 800-take offline replay
- `collapse_repeats()` joins ≥ 3-letter single-space spelled-out runs before repeat collapse (`S Q U I R R E L → squirrel`, `A P P → app`, `G O O G L E → google`, `S S L → ssl`), while preserving 2-letter stutter collapse (`I I think → i think`).
- `unit_spans()` global behavior is unchanged; `_join_spelled(spans, text, other)` merges ≥ 2 single-letter runs separated by a single space only when the joined lower-case word appears in the opposite side's units, applied before alignment in `repair()`, `unspoken_terms()`, and `kept_content()`.
- **Offline replay across 800 real spoken takes** in `history.jsonl` (339 with `polished`, 461 `text`-only) comparing before vs after on `guard` (local & cloud), `repair` (full & `numbers_only`), and `unspoken_terms`:
  - `guard` (local & cloud): **0 / 800** changes.
  - `repair(numbers_only=True)`: **0 / 800** changes.
  - `unspoken_terms`: **0 / 800** changes (`polish_unspoken_terms.jsonl` 31/31 pass).
  - `repair()` (full local): **14 / 800** changes — all 14 contained spelled-out letter sequences (`M D`, `A N T I`, `U E`, `A P P`/`P A S T E`, `P T`, `O K`, `S U R G E`, `G B`, `C G`, `A G Y`, `V P`, `U I`, `N I K I`, `A I`), eliminating false spelled-word rollbacks (`UE`, `APP`, `Paste`, `PT`, `OK`, `Surge`, `479GB`, `AGY`, `VP`, `UI`, `NIKI`); **0 / 786** non-spelled takes changed.

### 7.4 Rehear 30 s hard cap (not adopted) & Ghostty terminal-tail context (Stage 4a)

#### 30 s rehear hard cap — evaluated and rejected
`transcribe.py`'s `group_chunks(max_len=30, max_gap=1.0)` already splits rehear windows along VAD pauses before calling `mlx-qwen3-asr`, so `MAX_CHUNK_SECONDS` does not trigger. Across all 32 labeled Lab cases > 30 s (Qwen3-ASR 1.7B pure ASR, 1 run each; 31/32 windowings changed):

| Configuration | WER | WER (excl. 1 echo outlier) | CER | Terms | Better / worse vs baseline |
|---|---:|---:|---:|---:|---:|
| Shipped baseline | **30.76%** | **23.39%** | 28.96% | 22 / 38 | — |
| 30 s hard cap | 30.98% | 24.12% | 28.81% | 24 / 38 | 9 / 14 |
| Baseline + `max_gap=3` | 30.95% | 23.59% | 29.21% | 20 / 38 | 2 / 4 |
| 30 s hard cap + `max_gap=3` | 31.06% | 24.19% | 28.89% | 23 / 38 | 9 / 15 |

Window count rose 201 → 254 (mean length 27.9 → 22.1 s, un-reheard single-piece windows 27 → 35), and capping inside `finish()` would create an extra non-`last` window at key-up outside `skipGiantKeyUp` / `keyUpCap` protection. Decision: **not adopted**.

#### Real Ghostty tail context probe & Stage 4a (record-only)
Re-testing real Ghostty bottom-tail text (not hand-written answer sentences) on the two reference mixed-English takes showed partial help on ordinary English words (`Spotlight`, `Squirrel` with extracted Latin words) while spelled-out letter sequences still require polish:

| `before` context | W0 `Squirrel` | W0 `行首` | W1 `Spotlight` | 11:31 `Squirrel` |
|---|---|---|---|---|
| None | ✗ | ✗ Hangul | ✗ | ✗ |
| Neutral sentence (no target words) | ✗ | ✗ Hangul | ✓ | not run |
| Real Ghostty 300-char tail (contains `Squirrel.app`) | ✗ | ✗ `行楼` | ✓ | ✗ |
| Latin word list extracted from real tail | ✗ | ✗ `行楼` | ✓ | ✓ |

Stage 4a ships `BlurtCore/DictationTerminalTail.swift` (`usesTail`, `tail`, `words`) and persists `screen` to `history.jsonl` (only with `keep_audio`, always stripped by `feedback.py` regardless of the context checkbox, carried into `dictation_lab.py` `case_from_history` without changing `context.included`) while clearing top-of-scrollback `before`/`after`/`selection` on Ghostty. `screen` is **not** passed to ASR or polish yet; Stage 4b offline A/B waits for ≥ 30 real takes with `screen`.

## 8. Provider latency audit, hedged backup promotion, and prefix-cache A/B/C/D study (2026-12-06)

### 8.1 Production history audit (`deepseek` vs `dashscope`, 1,294 entries) & Windows `total_ms` fix

Flattening both single-object and multi-call `cloud` arrays across 1,294 local history takes isolated why post-key-up cloud polish felt ~230 ms slower and had 4–5 s stalls after switching primary polish from `deepseek` (`deepseek-flash`) to `dashscope` (`deepseek-v4.1-flash`) on 2026-12-04:

| Service (`stream: false`, warm pool) | Calls | Reuse rate | Single-call p50 | All-call p50 / p90 / p95 | Max | `> 1.2 s` | `> 2.0 s` | `> 3.0 s` |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| **`deepseek` (`deepseek-flash`)** | 377 | 96.3% | **571 ms** | **603 / 1,061 / 1,310 ms** | 2,024 ms | 23 (6.1%) | **1 (0.3%)** | **0 (0.0%)** |
| **`dashscope` (`deepseek-v4.1-flash`)** | 215 | 96.7% | **797 ms** | **810 / 1,294 / 2,137 ms** | 5,278 ms | 24 (11.2%) | **13 (6.0%)** | **5 (2.3%)** |

Key findings and observability/accounting fixes:
- **Sequential fallback tail stalls**: 3 historical takes hit a ~3 s DashScope timeout followed by a sequential fallback to DeepSeek (`4,162–5,208 ms` total). Switching primary back to DeepSeek immediately returned live polish latency to `319–452 ms`.
- **`ttfb_ms` under `stream: false`**: `polish_cloud.py` sends `"stream": False`, so `ttfb_ms` measures HTTP response header arrival rather than model first-token latency (DeepSeek flushes headers at ~72–82 ms before ~388–471 ms body; DashScope buffers headers until generation completes so `body_ms = 0`).
- **Token & prefix-cache observability (`Stage 1A`)**: `polish.py`, `DictationHistory.swift`, and `dictation_lab.py stats` now persist and aggregate `prompt_tokens`, `completion_tokens`, and `cached_tokens` (normalizing DeepSeek `prompt_cache_hit_tokens`, OpenAI/DashScope `prompt_tokens_details.cached_tokens`, and Anthropic `cache_read_input_tokens`), plus `cloud.by_service` and `cloud.cache`.
- **Windows `total_ms` clock fix (`Stage 1B`, `apps/desktop/src-tauri/src/dictation/engine.rs`)**: Windows `total_ms` previously read `d.stopped_at.elapsed()` *after* `paste_and_land()`'s 0.15 s / 1.5 s clipboard-restore sleep (+232 ms on 12 takes, +1,565 ms on 9 takes). `paste_and_land()` now returns the `Instant::now()` captured immediately after `ins::paste_keys()` (`Ctrl+V`) (`Hold` / `Copy` / `remote` branches unchanged). Note a small ~30–45 ms convention difference vs macOS (`DictationTakes.swift:537` records `total_ms` right *before* `DictationInsert.insert`, whereas Windows includes clipboard write + 30 ms pre-paste settle). Verified live on `lanPC` post-deploy (`d-20261206-005717-daa6`: `asr_ms = 711`, `polish_ms = 722`, `total_ms = 1,477` → `+44 ms` paste overhead vs `+1,567 ms` pre-fix, with `prompt_tokens = 2,526`, `cached_tokens = 2,304`; note that on `lanPC`, cloud ASR `qwen3-asr-flash` at `709–2,576 ms` now dominates post-key-up latency rather than DeepSeek polish at `275–722 ms`).

### 8.2 Stage 2 — Backup provider (`dashscope`) quality, baseline drift check, and live `cloud_hedge` verification

Reproducible via `dictation_lab.py run --config ... --no-save` (`hedge=on|off`, `hedge_after=<sec>`), `polish.py eval --cloud --mode structure_light`, and `tools/bench_polish_cloud.py` (`paired-structure-light`, `lab-matrix`):

| Evaluation | Configuration | WER | CER | Term acc | End-to-end fallbacks | Cloud `total_ms` p50 / p95 / max | Cache hit rate | Comparison |
|---|---|---:|---:|---:|---:|---:|---:|---|
| Custom in-process runner (`local_fallback` bypassed) | `deepseek` + `dashscope` (`hedge=on`, `1.2 s`) | 11.36% | 10.49% | 91.67% (55/60) | 1 (cloud guard) | 462 / 746 / 864 ms (`0/104` hedged) | 81.10% | `+1.17 pp` vs 12-01 `10.19%` (preset gate `≤ +0.5 pp`: **missed**) |
| Custom in-process runner (`local_fallback` bypassed) | `dashscope` standalone (`hedge=off`) | 12.21% | 11.43% | 90.00% (54/60) | 1 (cloud guard) | 784 / 1,176 / 1,433 ms | 86.04% | `+2.02 pp` vs 12-01 `10.19%` (**missed**); **`+0.85 pp`** vs same-run DeepSeek |
| 80-case paired `structure_light` (`tools/bench_polish_cloud.py`) | `deepseek:deepseek-flash` | **11.20%** | **10.23%** | **92.21%** | **0** | **493 / 879 / 1,217 ms** | 87.13% | Same-day reference |
| 80-case paired `structure_light` (`tools/bench_polish_cloud.py`) | `dashscope:deepseek-v4.1-flash` | 11.87% | 11.11% | **92.21%** | 2 (`cloud_timeout`) | 772 / 1,323 / **10,524 ms** (`9 > 1.2 s`) | 90.26% | **`+0.67 pp`** WER (`≤ 2.0 pp`), 2 upstream timeouts (missed `0`-fallback preset) |
| **Official CLI** (`mode=windows,polish=off`) | Pure local `qwen3-asr-1.7b-mlx` (`vocab75`) | **24.91%** | **22.17%** | **73.33% (44/60)** | 0 | — | — | `−0.14 pp` vs 12-01 §3 (`25.05%` / `73.33%`) |
| **Official CLI** (`mode=windows,cloud=on,second=off,hedge=off`) | **`deepseek` (`polish-serve`, `local_fallback=True`)** | **11.57%** | **10.71%** | **91.67% (55/60)** | 0 (local Gemma masks cloud guard) | **584 / 996 / 1,430 ms** (`0/104` hedged) | — | Same-day official CLI reference (`+1.38 pp` vs 12-01 `10.19%`) |
| **Official CLI** (`mode=windows,cloud=on,second=off,hedge=on,hedge_after=0.3`) | **`deepseek` + `dashscope` (forced live hedging)** | **11.56%** | **10.78%** | **91.67% (55/60)** | 0 | **627 / 1,022 / 1,102 ms** (**`92/104` hedged**, `91` primary / `1` backup win) | — | **`−0.01 pp`** WER vs same-day `hedge=off` (dual-send path verified live without quality loss) |
| `dictation_written_forms` (`structure_light`, ×1) | `dashscope:deepseek-v4.1-flash` | — | — | — | 1 (`cloud_timeout`) | 558 ms p50 / 916 ms p90 | — | **55/58 (94.8%)**, orig **48/49** (= DeepSeek) |
| `polish_enumeration` (`structure_light`, ×1) | `dashscope:deepseek-v4.1-flash` | — | — | — | **0** | 957 ms p50 (`listed = 6/6`) | — | **6/6 (100.0%)** (= DeepSeek) |

#### 2×2 factorial root-cause isolation of the 12-01 (`10.19%`, `58/60`) → 12-06 (`11.57%`, `55/60`) baseline shift

To separate whether the `58/60 → 55/60` term drop and `+1.38 pp` WER shift since §7.2 (measured at `f2e365b9`, 41 minutes before `3cd3767d` updated `WRITTEN_FORMS` and `EXAMPLES[-1]`) came from `3cd3767d`'s prompt edit or from `$BLURT_HOME/dictation/vocabulary.json` state changes over 5 days of dictation, all 4 combinations of (`Prompt: HEAD vs f2e365b9`) × (`Vocab: today's 75 active terms vs the 71 terms added ≤ 2026-12-01T14:15`) were run on the 80 cases:

| Arm (`mode=windows`, DeepSeek `hedge=off`, `Engine.polish(local_fallback=True)`) | WER | CER | Term acc (`hit/60`) | `cloud_errors` (masked by local Gemma) | Missed expected terms (`60 − hit`) |
|---|---:|---:|---:|---:|---|
| Pure ASR (`polish=off`) + `vocab75` | 24.91% | 22.17% | 73.33% (44/60) | — | 16 (incl. `Anthropic` on `36eb`, `浮层` on `2569`) |
| Pure ASR (`polish=off`) + `vocab71` | 24.99% | 22.18% | **76.67% (46/60)** | — | 14 (`Anthropic` on `36eb` and `浮层` on `2569` **both hit**) |
| `HEAD` prompt + `vocab75` | 11.53% | 10.68% | 91.67% (55/60) | 0 | `issue` (`6529`), `Anthropic` (`36eb`), `Anthropic` (`2dd7`), `浮层` (`2569`), `Claude` (`6556`) |
| `f2e365b9` (pre-`3cd3767d`) prompt + `vocab75` | 11.43% | 10.52% | 91.67% (55/60) | 0 | **Identical 5 terms** |
| `HEAD` prompt + `vocab71` | 11.51% | 10.69% | **95.00% (57/60)** | 1 (`cloud_chatty`) | **3 terms**: `issue` (`6529`), `Anthropic` (`2dd7`), `Claude` (`6556`) |
| `f2e365b9` (pre-`3cd3767d`) prompt + `vocab71` | 11.34% | 10.55% | **95.00% (57/60)** | 1 (`cloud_chatty`) | **Identical 3 terms** |

Findings from the 2×2 ablation:
1. **`3cd3767d`'s prompt change did NOT cause the term drop (`0/60` delta)**: reverting `WRITTEN_FORMS` and `EXAMPLES[-1]` to `f2e365b9` produced the exact same missed-term set on both `vocab75` (`55/60`) and `vocab71` (`57/60`), with only `0.10–0.17 pp` WER sampling noise. `3cd3767d` stays intact.
2. **Vocabulary growth (`71 → 75` terms) accounts for 2 of the 3 lost terms (`55/60 → 57/60`) via Qwen3-ASR's 64-term cap**: 4 terms added after 12-01 (`IT` hits=3, `Vectorworks` hits=1, `Doop` hits=7, `statusline` hits=0) inserted 3 `hits ≥ 1` entries ahead of zero-hit manual terms, pushing **`浮层`** from rank `#62` to **`#65`** (1 slot past `QWEN_MAX_TERMS = 64`) and shifting **`Anthropic`** from `#43` to `#46` (causing pure ASR to lose both on `2569` and `36eb`).
3. **Live `hits` accumulation over Dec 1–6 (~500 dictations) accounts for the remaining rank shift**: on 12-01 right after 40 zero-hit manual terms were added (§2), `< 31` of the 71 terms had `hits ≥ 1`; today **49 of those 71** have `hits ≥ 1`, pushing zero-hit **`issue`** to rank `#33` (1 slot past `PRIOR_TERMS = 32` on continuation windows) and shifting ASR/polish inputs enough to move baseline WER from `10.19%` to `11.34%`.
4. **Local-fallback masking (`cloud_fallbacks`)**: `polish-serve`'s `Engine.polish(local_fallback=True)` hands cloud guard refusals (such as the 1 `cloud_chatty` refusal above) to local Gemma 4 E2B, which kept `overall.fell_back = 0` in official CLI runs while hiding the cloud refusal. `dictation_lab.py` now records `cloud_errors` per case and `overall.cloud_fallbacks` so masked cloud-to-local fallbacks are always surfaced alongside `fell_back`.

**Gate reconciliation & documented side effects**:
- Same-day controlled comparisons govern provider parity: DashScope is within **`+0.67 pp`** (`structure_light`) and **`+0.85 pp`** (`mode=windows`) of DeepSeek (inside the `≤ 2.0 pp` quality bar), while DashScope's `2` `structure_light` fallbacks were 10.5 s upstream `cloud_timeout`s — the exact failure mode `cloud_hedge` mitigates.
- At `hedge_after = 0.3 s`, **92 / 104** calls dual-sent in parallel (`91` primary wins, `1` backup win; P50 `584 → 627 ms`, P95 `996 → 1,022 ms`, max `1,430 → 1,102 ms` across two separate runs), demonstrating that concurrent dual-send preserves quality (`11.56%` vs `11.57%` WER) and keeps the connection pool healthy (note: comparing single-run maxima across two runs with only 1 backup win does not establish tail-latency reduction on normal sub-1.5 s DeepSeek calls; tail protection applies when primary stalls past `1.2 s`, verified deterministically in fake-server tests and historically on 4–5 s DashScope timeouts).
- `CLOUD_HEDGE_DEFAULT` is promoted to **`True`** with **`HEDGE_AFTER = 1.2 s`** (`+ 1.5 ms/char`).
- **Side effect 1 (wall-clock cap without backup)**: Enabling `cloud_hedge` switches cloud Structured's base wall-clock timeout from `10.0 s` (`STRUCTURE_TIMEOUT`, kept for local MLX) to **`6.0 s` (`CLOUD_STRUCTURE_TIMEOUT + 6 ms/char`)** for *all* cloud users — even when no secondary backup service is configured — bounding single-provider stalls before local fallback.
- **Side effect 2 (dual-send rate by primary)**: At `HEDGE_AFTER = 1.2 s`, DeepSeek-primary users dual-send on ~1–6% of requests (`6.1%` historical, `0%` in normal Lab), whereas DashScope-primary users dual-send to DeepSeek on ~11–12% of requests (`11.2%` historical, `12.0%` in `structure_light` Lab), trading ~11% extra backup tokens to cut 4–10.5 s stalls down to ~1.7–2.0 s.

### 8.3 Stage 3 — DeepSeek prompt & prefix-cache A/B/C/D controlled experiment (`n = 60` paired rounds × 4 = 240 warm calls)

Reproducible via `tools/bench_polish_cloud.py prompt-abcd`. 63 interleaved rounds (first 3 rounds discarded for prefix-cache warm-up, 60 paired rounds analyzed; deterministically shuffled per-round order; 100% socket reuse; 0 errors) on `deepseek:deepseek-flash` (`structure_light`, 75-term vocabulary, unique synthetic dictation per round; note all 252 calls ran within a single ~2-minute non-peak window around 17:20 local, so peak-hour contention could shift tail behavior):

| Group | Prompt design | `prompt_tokens` p50 | `cached_tokens` p50 | Cache hit rate | `ttfb_ms` p50 | `body_ms` p50 | `total_ms` p50 / mean / p90 |
|---|---|---:|---:|---:|---:|---:|---:|
| **A** | Current production (`system` + 13 examples + dynamic `Words:` in final `user` turn) | 2,722 | **2,560** | **93.73%** | 72 ms | 388 ms | **465 / 497.8 / 720 ms** |
| **B** | Canonically sorted 75-term `Words:` moved into static `system` prefix | 2,726 | **2,560** | **93.90%** | 74 ms | 376 ms | **454 / 491.5 / 668 ms** |
| **C** | Compact rules + static `Words:` + 2 examples (~77% fewer prompt tokens) | 620 | **384** | **61.92%** | 65 ms | 363 ms | **449 / 468.8 / 615 ms** |
| **D** | Identical to **A** + `[req:<nonce>]` at byte 0 of `system` (forced cache miss) | 2,734 | **0** | **0.00%** | 70 ms | 319 ms | **396 / 414.8 / 574 ms** |

Paired differences (10,000-sample Bootstrap 95% CIs across the 60 rounds):
- **`D − A` (prefix-cache latency effect)**: paired median **`−81.5 ms`** (`95% CI [−127.5, −28.5] ms`, diff of medians `−67.0 ms`). Current production prompts already hit **93.73%** prefix cache (`2,560 / 2,722` tokens); in this window, forced cache misses completed ~67–82 ms faster than cache hits while forfeiting prefix-cache input billing discounts (one plausible external hypothesis is prefix-affinity routing or distributed KV-cache load overhead exceeding raw prefill on ~2.7k tokens, though upstream internals are unobservable).
- **`A − B` (static `Words:` in prefix)**: paired median **`+12.0 ms`** (`95% CI [−61.0, +76.5] ms`, diff of medians `+9.5 ms`). Fails promotion gate (`≥ 80 ms` and CI lower bound `> 30 ms`).
- **`A − C` (shrinking prompt `2,722 → 620` tokens)**: paired median **`+4.5 ms`** (`95% CI [−40.0, +101.0] ms`, diff of medians `+18.5 ms`, mean `+29.0 ms`). While the upper confidence bound reaches `+101 ms`, the paired median is near zero and the interval spans zero, falling well short of the promotion gate (`median ≥ 80 ms` and `CI lower > 30 ms`).
- **Decision**: Keep `LIGHT`, `SYSTEM_STRUCTURE`, `WRITTEN_FORMS`, and all battle-tested examples **untouched**. Reaching the ~0.2 s tier requires on-device 4B MLX models (`qwen3.5-4b` / `gemma4-e4b`), tracked separately as an offline model study.
