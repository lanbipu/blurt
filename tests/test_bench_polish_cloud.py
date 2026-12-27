"""Unit tests for tools/bench_polish_cloud.py (message construction, Bootstrap CI, and all-fail handling)."""
from __future__ import annotations

import argparse
import importlib.util
import json
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SPEC = importlib.util.spec_from_file_location("bench_polish_cloud", ROOT / "tools" / "bench_polish_cloud.py")
assert SPEC and SPEC.loader
B = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(B)


def test_build_messages_abcd_variants():
    terms = [{"term": "Ghostty", "sounds_like": [], "hits": 5, "source": "manual"},
             {"term": "Claude Code", "sounds_like": ["cloud code"], "hits": 10, "source": "default"}]
    sorted_strs = ["Claude Code", "Ghostty"]
    ctx = {"app": "Ghostty"}

    ma = B._build_messages("A", "测试 cloud code", terms, sorted_strs, ctx, "terminal")
    mb = B._build_messages("B", "测试 cloud code", terms, sorted_strs, ctx, "terminal")
    mc = B._build_messages("C", "测试 cloud code", terms, sorted_strs, ctx, "terminal")
    md1 = B._build_messages("D", "测试 cloud code", terms, sorted_strs, ctx, "terminal")
    md2 = B._build_messages("D", "测试 cloud code", terms, sorted_strs, ctx, "terminal")

    assert "Words: Claude" in ma[-1]["content"] and "Words: Claude" not in ma[0]["content"]
    assert "Speaker's word list (Words):" in mb[0]["content"] and "Words:" not in mb[-1]["content"]
    assert len(mc) < len(ma)
    assert md1[0]["content"].startswith("[req:") and md1[0]["content"] != md2[0]["content"]


def test_bootstrap_ci_and_all_rounds_failed_graceful_exit(tmp_path, monkeypatch):
    ci = B._bootstrap_paired_median_ci([10.0, 12.0, 14.0, 11.0, 13.0], iters=200, seed=1)
    assert ci["median_ms"] == 12.0 and ci["ci95_ms"][0] <= 12.0 <= ci["ci95_ms"][1]

    monkeypatch.setenv("DEEPSEEK_API_KEY", "sk-fake")
    monkeypatch.setattr(B.PC, "warm", lambda *a, **kw: {"ok": True})
    monkeypatch.setattr(B, "_call_once", lambda *a, **kw: {"ok": False, "error": "network: down"})
    out_file = tmp_path / "fail.json"
    ns = argparse.Namespace(provider="deepseek", rounds=3, warmup=1, seed=1, out=str(out_file))
    rc = B.cmd_prompt_abcd(ns)
    assert rc == 1
    saved = json.loads(out_file.read_text(encoding="utf-8"))
    assert saved["ok"] is False and saved["error"] == "all_rounds_failed"
