#!/usr/bin/env python3
"""Reproducible cloud polish latency, prefix-cache, and paired provider benchmarks
(docs/design/dictation-eval-2026-12.md §8).

All API keys are read from environment variables (`DEEPSEEK_API_KEY`, `DASHSCOPE_API_KEY`, or
`BLURT_POLISH_API_KEY`) — e.g. via `op run` — and are never printed or written to disk. Output JSON
contains aggregate latency, token/cache, and quality metrics only (no dictated text or vocabulary terms).

Subcommands:
  prompt-abcd             Run interleaved 4-group (A/B/C/D) prompt & prefix-cache experiment on DeepSeek.
  paired-structure-light  Compare primary (`DEEPSEEK_API_KEY`) vs backup (`DASHSCOPE_API_KEY`) on 80 Lab cases
                          using `structure_light`.
  lab-matrix              Run official `dictation_lab.py run --no-save` across pure ASR, `hedge=off`, and
                          forced live hedging (`hedge=on,hedge_after=0.3`).
"""
from __future__ import annotations

import argparse
import json
import os
import random
import statistics
import subprocess
import sys
import time
import uuid
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCRIPTS = ROOT / "skills" / "blurt" / "scripts"
sys.path.insert(0, str(SCRIPTS))

import dictation_lab as L  # noqa: E402
import dictation_styles as styles  # noqa: E402
import dictation_vocab as vocab  # noqa: E402
import polish as P  # noqa: E402
import polish_cloud as PC  # noqa: E402

COMPACT_SYSTEM = """You turn dictated speech-recognizer output into clean, formatted text. Reply with the text only: no preface, no quotes, no notes, no Markdown headings or bold.
1. Fix misheard homophones, technical terms and names using context and Words (never invent unspoken names); join clauses broken by mid-phrase pause periods; remove pure hesitation fillers (嗯, 呃, 然后, 就是, 这个, 那个 when meaningless) and keep only the final version of self-corrections.
2. Format numbers, currencies, percentages, times, versions, slash commands, shortcuts and spelled-out letters naturally (acronyms uppercase like CLI/HTML, ordinary words normal case like Notion/draft); keep mixed Chinese and English with a space between them.
3. When the speaker enumerates points (第一…第二…, 首先…其次…最后…), format each item on its own line as "1. …", "2. …"; otherwise keep normal paragraphs."""

COMPACT_EXAMPLES = [
    PC.EXAMPLES[0],
    P.STRUCTURE_EXAMPLES[0],
]


def _make_synthetic_takes(n: int) -> list[str]:
    templates = [
        "嗯我刚才在终端里面跑了一下第{k}轮回归测试。然后发现有两个地方还要改一下，第一个是把超时调成一点二秒，第二个是把缓存命中写进统计里面",
        "那个今天下午三点半跟设计对一下第{k}版界面吧，哦不对四点整吧，主要看一下设置页的那个开关位置和提示文案",
        "先在 worktree 里面切一个新分支，然后跑一下 pytest 跟 cargo test，确认第{k}组用例没有问题之后再合并回主干",
        "我觉得第{k}个方案有两个风险，第一个是百炼偶尔会出现三秒以上的长尾延迟，第二个是没有记录命中率之前不好判断前缀缓存有没有生效",
        "帮我看一下这个接口为什么耗时到了八百毫秒，是不是连接池超过五十五秒被服务端关掉了，还是第{k}次请求没有命中缓存",
        "这个版本先保留三十秒的重听窗口不动，因为之前测过缩回十秒会让错字率上升零点四个百分点，第{k}轮只改对冲阈值",
        "终端里跑一下 slash plan，再检查一下第{k}个脚本的参数，把深寻和百炼的环境变量分开传进去，不要直接读钥匙串",
    ]
    return [templates[i % len(templates)].format(k=i + 1) for i in range(n)]


def _pct(vals: list[float], q: float) -> float | None:
    if not vals:
        return None
    s = sorted(vals)
    idx = min(len(s) - 1, max(0, round((len(s) - 1) * q)))
    return round(float(s[idx]), 2)


def _bootstrap_paired_median_ci(diffs: list[float], iters: int = 10000, seed: int = 42) -> dict:
    rng = random.Random(seed)
    n = len(diffs)
    obs = round(float(statistics.median(diffs)), 2)
    obs_mean = round(float(statistics.mean(diffs)), 2)
    meds = sorted(float(statistics.median([diffs[rng.randrange(n)] for _ in range(n)])) for _ in range(iters))
    return {
        "median_ms": obs,
        "mean_ms": obs_mean,
        "ci95_ms": [round(meds[int(0.025 * iters)], 2), round(meds[int(0.975 * iters)], 2)],
    }


def _bootstrap_group_median_diff_ci(xs: list[float], ys: list[float], iters: int = 10000, seed: int = 43) -> dict:
    rng = random.Random(seed)
    n = len(xs)
    obs = round(float(statistics.median(xs) - statistics.median(ys)), 2)
    diffs = []
    for _ in range(iters):
        idxs = [rng.randrange(n) for _ in range(n)]
        diffs.append(float(statistics.median(xs[j] for j in idxs) - statistics.median(ys[j] for j in idxs)))
    diffs.sort()
    return {
        "diff_of_medians_ms": obs,
        "ci95_ms": [round(diffs[int(0.025 * iters)], 2), round(diffs[int(0.975 * iters)], 2)],
    }


def _build_messages(group: str, raw: str, all_terms: list[dict], sorted_term_strs: list[str],
                    ctx: dict, variant: str) -> list[dict]:
    base_sys = P.structure_light_system()
    words_block = ("\n\nSpeaker's word list (Words): " + ", ".join(sorted_term_strs)) if sorted_term_strs else ""

    if group == "A":
        use = vocab.ranked(all_terms, raw, P.context_all(ctx), limit=None)
        msgs = [{"role": "system", "content": base_sys}]
        for q, a in P.STRUCTURE_LIGHT_EXAMPLES:
            msgs += [{"role": "user", "content": q}, {"role": "assistant", "content": a}]
        msgs.append({"role": "user", "content": PC.user_message(raw, [t["term"] for t in use], ctx, variant)})
        return msgs
    if group == "B":
        msgs = [{"role": "system", "content": base_sys + words_block}]
        for q, a in P.STRUCTURE_LIGHT_EXAMPLES:
            msgs += [{"role": "user", "content": q}, {"role": "assistant", "content": a}]
        msgs.append({"role": "user", "content": PC.user_message(raw, [], ctx, variant)})
        return msgs
    if group == "C":
        msgs = [{"role": "system", "content": COMPACT_SYSTEM + words_block}]
        for q, a in COMPACT_EXAMPLES:
            msgs += [{"role": "user", "content": q}, {"role": "assistant", "content": a}]
        msgs.append({"role": "user", "content": PC.user_message(raw, [], ctx, variant)})
        return msgs
    if group == "D":
        use = vocab.ranked(all_terms, raw, P.context_all(ctx), limit=None)
        nonce = f"[req:{uuid.uuid4().hex[:12]}]\n"
        msgs = [{"role": "system", "content": nonce + base_sys}]
        for q, a in P.STRUCTURE_LIGHT_EXAMPLES:
            msgs += [{"role": "user", "content": q}, {"role": "assistant", "content": a}]
        msgs.append({"role": "user", "content": PC.user_message(raw, [t["term"] for t in use], ctx, variant)})
        return msgs
    raise ValueError(f"unknown group {group}")


def _call_once(cfg: dict, msgs: list[dict], max_tokens: int) -> dict:
    last_err = None
    for attempt in range(2):
        try:
            r = PC.complete(cfg, msgs, timeout=10.0, max_tokens=max_tokens)
            u = P._extract_cloud_usage(r.get("usage"))
            t = r.get("timing") or {}
            return {
                "ok": True,
                "attempt": attempt + 1,
                "total_ms": int(t.get("total_ms") or r.get("ms") or 0),
                "ttfb_ms": int(t.get("ttfb_ms") or 0),
                "body_ms": int(t.get("body_ms") or 0),
                "connect_ms": int(t.get("connect_ms") or 0),
                "reused": bool(t.get("reused")),
                "prompt_tokens": u.get("prompt_tokens"),
                "completion_tokens": u.get("completion_tokens"),
                "cached_tokens": u.get("cached_tokens"),
                "out_chars": len((r.get("text") or "").strip()),
            }
        except PC.CloudError as e:
            last_err = f"{e.code}: {e}"
            time.sleep(0.25)
    return {"ok": False, "error": last_err or "failed"}


def cmd_prompt_abcd(args: argparse.Namespace) -> int:
    ds_key = (os.environ.get("DEEPSEEK_API_KEY") or os.environ.get("BLURT_POLISH_API_KEY") or "").strip()
    if not ds_key:
        print("ERROR: DEEPSEEK_API_KEY (or BLURT_POLISH_API_KEY) is required.", file=sys.stderr)
        return 2
    cfg = PC.settings({"provider": args.provider, "key": ds_key})
    all_terms = vocab.load()
    sorted_term_strs = sorted({t["term"] for t in all_terms if t.get("term")}, key=lambda s: (s.lower(), s))
    ctx = {"app": "Ghostty"}
    variant = "terminal"

    warmup_rounds = max(0, int(args.warmup))
    measured_rounds = max(1, int(args.rounds))
    total_rounds = warmup_rounds + measured_rounds
    takes = _make_synthetic_takes(total_rounds)

    PC.clear_pool()
    PC.warm({"provider": args.provider, "key": ds_key}, max_age_frac=1.0)
    t_start = time.perf_counter()
    rounds_data: list[dict[str, dict]] = []
    for r_idx in range(total_rounds):
        raw = takes[r_idx]
        max_tok = int(len(raw) * 2) + 200
        order = ["A", "B", "C", "D"]
        random.Random(args.seed + r_idx).shuffle(order)
        rec = {g: _call_once(cfg, _build_messages(g, raw, all_terms, sorted_term_strs, ctx, variant), max_tok) for g in order}
        rounds_data.append(rec)

    measured = rounds_data[warmup_rounds:]
    complete_pairs = [rd for rd in measured if all(rd[g].get("ok") for g in "ABCD")]
    if not complete_pairs:
        err_payload = json.dumps({
            "ok": False,
            "error": "all_rounds_failed",
            "measured_rounds": len(measured),
        }, indent=2, ensure_ascii=False)
        if args.out:
            Path(args.out).write_text(err_payload + "\n", encoding="utf-8")
        print(err_payload, file=sys.stderr)
        return 1
    groups_summary: dict[str, dict] = {}
    for g, desc in (
        ("A", "Full structure_light prompt (dynamic Words in final user turn)"),
        ("B", "Full structure_light prompt (canonically sorted Words in static system prefix)"),
        ("C", "Compact structure_light prompt (~2 examples + static Words)"),
        ("D", "Full structure_light prompt + random nonce at system byte 0 (forced cache miss)"),
    ):
        g_rows = [rd[g] for rd in complete_pairs]
        totals = [float(x["total_ms"]) for x in g_rows]
        ttfbs = [float(x["ttfb_ms"]) for x in g_rows]
        bodies = [float(x["body_ms"]) for x in g_rows]
        ptoks = [int(x["prompt_tokens"]) for x in g_rows if isinstance(x.get("prompt_tokens"), int)]
        ctoks = [int(x["completion_tokens"]) for x in g_rows if isinstance(x.get("completion_tokens"), int)]
        hits = [int(x["cached_tokens"]) for x in g_rows if isinstance(x.get("cached_tokens"), int)]
        groups_summary[g] = {
            "description": desc,
            "n": len(g_rows),
            "errors": sum(1 for rd in measured if not rd[g].get("ok")),
            "reused_rate": round(sum(1 for x in g_rows if x.get("reused")) / len(g_rows), 4) if g_rows else None,
            "prompt_tokens_p50": int(statistics.median(ptoks)) if ptoks else None,
            "completion_tokens_p50": int(statistics.median(ctoks)) if ctoks else None,
            "cached_tokens_p50": int(statistics.median(hits)) if hits else None,
            "cached_tokens_mean": round(statistics.mean(hits), 1) if hits else None,
            "cache_hit_rate": round(sum(hits) / sum(ptoks), 4) if ptoks and len(hits) == len(ptoks) else None,
            "ttfb_ms_p50": _pct(ttfbs, 0.50),
            "body_ms_p50": _pct(bodies, 0.50),
            "total_ms": {
                "mean": round(statistics.mean(totals), 2) if totals else None,
                "p50": _pct(totals, 0.50),
                "p90": _pct(totals, 0.90),
                "p95": _pct(totals, 0.95),
                "iqr": round((_pct(totals, 0.75) or 0) - (_pct(totals, 0.25) or 0), 2) if totals else None,
            },
        }

    a_ms = [float(rd["A"]["total_ms"]) for rd in complete_pairs]
    b_ms = [float(rd["B"]["total_ms"]) for rd in complete_pairs]
    c_ms = [float(rd["C"]["total_ms"]) for rd in complete_pairs]
    d_ms = [float(rd["D"]["total_ms"]) for rd in complete_pairs]

    comp_da = {**_bootstrap_paired_median_ci([d - a for d, a in zip(d_ms, a_ms)]),
               **_bootstrap_group_median_diff_ci(d_ms, a_ms)}
    comp_ab = {**_bootstrap_paired_median_ci([a - b for a, b in zip(a_ms, b_ms)]),
               **_bootstrap_group_median_diff_ci(a_ms, b_ms)}
    comp_ac = {**_bootstrap_paired_median_ci([a - c for a, c in zip(a_ms, c_ms)]),
               **_bootstrap_group_median_diff_ci(a_ms, c_ms)}

    result = {
        "timestamp": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
        "model": f"{cfg['provider']}:{cfg['model']}",
        "vocab_count": len(sorted_term_strs),
        "warmup_rounds_discarded": warmup_rounds,
        "measured_paired_rounds": len(complete_pairs),
        "elapsed_s": round(time.perf_counter() - t_start, 2),
        "groups": groups_summary,
        "comparisons": {
            "D_minus_A_cache_value": comp_da,
            "A_minus_B_static_words": comp_ab,
            "A_minus_C_compact_prompt": comp_ac,
        },
        "decision_gate": {
            "rule": "median savings >= 80 ms AND 95% Bootstrap CI lower bound > 30 ms",
            "promote_B_static_words": comp_ab["median_ms"] >= 80.0 and comp_ab["ci95_ms"][0] > 30.0,
            "promote_C_compact_prompt": comp_ac["median_ms"] >= 80.0 and comp_ac["ci95_ms"][0] > 30.0,
        },
    }
    payload = json.dumps(result, indent=2, ensure_ascii=False)
    if args.out:
        Path(args.out).write_text(payload + "\n", encoding="utf-8")
    print(payload)
    return 0


def cmd_paired_structure_light(args: argparse.Namespace) -> int:
    ds_key = (os.environ.get("DEEPSEEK_API_KEY") or "").strip()
    ali_key = (os.environ.get("DASHSCOPE_API_KEY") or "").strip()
    if not ds_key or not ali_key:
        print("ERROR: Both DEEPSEEK_API_KEY and DASHSCOPE_API_KEY are required.", file=sys.stderr)
        return 2
    valid_cases = [c for c in L.all_cases() if L.audio_of(c) and L.truth(c)]
    vt = L.vocab_terms()
    asr_cfg = L.parse_spec("mode=windows,polish=off")
    reg_asr = L.regression(asr_cfg, L.Servers(), ids=[c["id"] for c in valid_cases], save=False)
    cases_by_id = {c["id"]: c for c in valid_cases}

    ds_cfg = {"provider": "deepseek", "key": ds_key, "hedge": False}
    ali_cfg = {"provider": "dashscope", "key": ali_key, "hedge": False}
    PC.warm(ds_cfg, max_age_frac=1.0)
    PC.warm(ali_cfg, max_age_frac=1.0)

    ds_rows, ali_rows = [], []
    for br in reg_asr["rows"]:
        c = cases_by_id[br["id"]]
        raw = (br.get("raw") or "").strip()
        ref = L.truth(c)
        exp = c.get("expected_terms") or (L.expected_terms(ref, vt) if ref else [])
        cat = styles.category((c.get("app") or {}).get("bundle"))
        variant = "chat" if cat == "chat" else ("terminal" if styles.is_terminal((c.get("app") or {}).get("bundle")) else None)
        ctx = L.context_payload(c)

        for cfg_one, bucket in ((ds_cfg, ds_rows), (ali_cfg, ali_rows)):
            r_pol = P.cloud_polish(raw, None, ctx, variant, cfg_one, mode="structure_light")
            hyp = r_pol.get("text") or raw
            bucket.append({
                "id": br["id"],
                "after": L.score(ref, hyp, exp or None) if ref is not None else {},
                "change": "new",
                "fell_back": bool(r_pol.get("fell_back")),
                "listed": P.list_lines(hyp) >= 2,
                "fragile_tag": False,
                "cloud": [r_pol["cloud_timing"]] if isinstance(r_pol.get("cloud_timing"), dict) else [],
            })

    ov_ds, ov_ali = L.overall(ds_rows), L.overall(ali_rows)
    result = {
        "timestamp": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
        "cases": len(valid_cases),
        "deepseek": ov_ds,
        "dashscope": ov_ali,
        "dashscope_minus_deepseek_wer_pp": round((float(ov_ali["wer"]) - float(ov_ds["wer"])) * 100, 2),
    }
    payload = json.dumps(result, indent=2, ensure_ascii=False)
    if args.out:
        Path(args.out).write_text(payload + "\n", encoding="utf-8")
    print(payload)
    return 0


def cmd_lab_matrix(args: argparse.Namespace) -> int:
    ds_key = (os.environ.get("DEEPSEEK_API_KEY") or "").strip()
    ali_key = (os.environ.get("DASHSCOPE_API_KEY") or "").strip()
    if not ds_key or not ali_key:
        print("ERROR: Both DEEPSEEK_API_KEY and DASHSCOPE_API_KEY are required.", file=sys.stderr)
        return 2
    dl = str(SCRIPTS / "dictation_lab.py")

    def run_one(spec: str, extra_env: dict[str, str]) -> dict:
        t0 = time.perf_counter()
        env = {**os.environ, **extra_env}
        proc = subprocess.run([sys.executable, dl, "run", "--config", spec, "--no-save", "--json"],
                              capture_output=True, text=True, env=env, check=True)
        line = [ln for ln in proc.stdout.strip().splitlines() if ln.strip().startswith("{")][-1]
        d = json.loads(line)
        rows = d.get("rows") or []
        calls = [c for r in rows for c in (r["cloud"] if isinstance(r.get("cloud"), list)
                                           else ([r["cloud"]] if isinstance(r.get("cloud"), dict) else []))
                 if isinstance(c, dict)]
        totals = sorted(int(c["total_ms"]) for c in calls if isinstance(c.get("total_ms"), (int, float)))
        return {
            "spec": d["config"]["key"],
            "elapsed_s": round(time.perf_counter() - t0, 2),
            "overall": d["overall"],
            "cloud_calls_detail": {
                "n": len(calls),
                "p50": totals[len(totals) // 2] if totals else None,
                "p95": totals[min(len(totals) - 1, round((len(totals) - 1) * 0.95))] if totals else None,
                "max": totals[-1] if totals else None,
                "hedged": sum(1 for c in calls if c.get("hedged") is True),
                "won_primary": sum(1 for c in calls if c.get("won") == "primary"),
                "won_fallback": sum(1 for c in calls if c.get("won") == "fallback"),
            },
        }

    result = {
        "timestamp": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
        "pure_asr_windows": run_one("mode=windows,polish=off", {}),
        "official_deepseek_hedge_off": run_one("mode=windows,cloud=on,second=off,hedge=off", {
            "BLURT_POLISH_PROVIDER": "deepseek",
            "BLURT_POLISH_API_KEY": ds_key,
        }),
        "official_hedged": run_one(f"mode=windows,cloud=on,second=off,hedge=on,hedge_after={args.hedge_after:g}", {
            "BLURT_POLISH_PROVIDER": "deepseek",
            "BLURT_POLISH_API_KEY": ds_key,
            "BLURT_POLISH_BACKUP_PROVIDER": "dashscope",
            "BLURT_POLISH_BACKUP_API_KEY": ali_key,
        }),
    }
    payload = json.dumps(result, indent=2, ensure_ascii=False)
    if args.out:
        Path(args.out).write_text(payload + "\n", encoding="utf-8")
    print(payload)
    return 0


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)

    p1 = sub.add_parser("prompt-abcd", help="Interleaved A/B/C/D prompt & prefix-cache benchmark")
    p1.add_argument("--provider", default="deepseek")
    p1.add_argument("--rounds", type=int, default=60)
    p1.add_argument("--warmup", type=int, default=3)
    p1.add_argument("--seed", type=int, default=20261206)
    p1.add_argument("--out", default="")
    p1.set_defaults(func=cmd_prompt_abcd)

    p2 = sub.add_parser("paired-structure-light", help="Paired DeepSeek vs DashScope structure_light on 80 Lab cases")
    p2.add_argument("--out", default="")
    p2.set_defaults(func=cmd_paired_structure_light)

    p3 = sub.add_parser("lab-matrix", help="Official dictation_lab.py run matrix (pure ASR, hedge=off, hedge_after=0.3)")
    p3.add_argument("--hedge-after", type=float, default=0.3)
    p3.add_argument("--out", default="")
    p3.set_defaults(func=cmd_lab_matrix)

    ns = ap.parse_args()
    return int(ns.func(ns))


if __name__ == "__main__":
    raise SystemExit(main())
