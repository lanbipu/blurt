"""Dictation polish (docs/design/dictation.md): the content-loss guard, output clean-up, the eval scorer, the model
registry and the CLI's no-model paths. No model and no MLX: the guard is pure, and the CLI is exercised where it
doesn't load one.

  uv run --with pytest pytest tests/test_polish.py -q
"""
from __future__ import annotations

import argparse
import contextlib
import io
import json
import os
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
SCRIPTS = ROOT / "skills" / "blurt" / "scripts"
sys.path.insert(0, str(SCRIPTS))
import polish  # noqa: E402

EVAL = ROOT / "tests" / "fixtures" / "polish_eval.jsonl"


def cases() -> list[dict]:
    return [json.loads(ln) for ln in EVAL.read_text(encoding="utf-8").splitlines() if ln.strip()]


class Guard(unittest.TestCase):
    def check(self, raw, out, reason, **kw):
        g = polish.guard(raw, polish.clean_output(out), **kw)
        self.assertEqual(g["reason"], reason, f"{raw!r} → {out!r}: {g}")

    def test_a_short_take_never_collapses(self):
        """2026-12-09 (the founder, Structured on in Claude): 「是字识别成 is。」 came out as 「是」 three times: 5 of 6 units gone
        under the long-take allowance. A short take may lose at most SHORT_LOSS of what was said; a correction still can."""
        for raw in ("是字识别成 is。", "是字识别成了 is 啊。", "是字识别成了 is。"):
            self.assertEqual(polish.guard(raw, "是", mode="structured")["reason"], "shrunk", raw)
            self.assertEqual(polish.guard(raw, "是")["reason"], "shrunk", raw)
        self.assertTrue(polish.guard("颜色改成蓝色算了还是改成绿色吧", "颜色改成绿色吧。", mode="structured")["pass"])
        self.assertTrue(polish.guard("嗯那个我觉得可以", "我觉得可以", mode="structured")["pass"])

    def test_every_reference_passes(self):
        """The eval set's hand-written ideal outputs are all legitimate edits: none may trip the guard (Light's, and
        Structured's in structured mode)."""
        for c in cases():
            g = polish.guard(c["input"], c["reference"])
            self.assertTrue(g["pass"], f"{c['id']}: {g}")
            if c.get("structured"):
                g = polish.guard(c["reference"], c["structured"]["reference"], mode="structured")
                self.assertTrue(g["pass"], f"{c['id']} structured: {g}")

    def test_eval_set_shape(self):
        cs = cases()
        self.assertGreaterEqual(len(cs), 40)
        self.assertEqual(len({c["id"] for c in cs}), len(cs))
        langs = {c["lang"] for c in cs}
        self.assertEqual(langs, {"zh", "en", "mix"})
        tags = {t for c in cs for t in c["tags"]}
        for t in ("filler", "correction", "untouched", "terms", "number", "question", "instruction", "homophone"):
            self.assertIn(t, tags)
        for c in cs:
            if c.get("untouched"):
                self.assertEqual(c["input"], c["reference"], c["id"])
            if "correction" in c["tags"]:
                # Light keeps a self-correction as said; only Structured resolves it
                self.assertIn("structured", c, c["id"])
                self.assertEqual(c["drop"], [], c["id"])

    def test_good_edits_pass(self):
        self.check("嗯那个我觉得这个按钮太浅了", "我觉得这个按钮太浅了。", None)
        self.check("um so I I think it's fine", "So I think it's fine.", None)
        self.check("这个服务明天要重新布署一下", "这个服务明天要重新部署一下。", None)       # one homophone fixed
        self.check("返回五零零", "返回 500。", None)                                     # numbers as digits
        self.check("为什么这个接口会超时", "为什么这个接口会超时？", None)               # a question stays a question

    def test_summary_or_rewrite_is_shrunk(self):
        raw = ("嗯我想记录一下今天的复盘第一个是上线的时候没有提前通知客服导致很多用户来问然后第二个是回滚脚本没测过差点出问题"
               "第三个呢就是监控告警太多了大家都不看了")
        self.check(raw, "复盘：通知客服、回滚脚本、监控告警。", "shrunk")
        self.check("so the onboarding flow is way too long and people drop off at step three so we should cut it to two steps",
                   "Shorten onboarding.", "shrunk")

    def test_answers_and_prefaces_are_caught(self):
        """No question patterns and no phrase lists: an answer is words nobody said (`novel`), a preface or a sign-off
        a run of them at an end (`chatty`)."""
        self.check("uh what's the capital of France again", "The capital of France is Paris, a city on the Seine.", "chatty")
        self.check("那个Redis的key过期了以后为什么还能读到数据", "Redis 的 key 过期后会被惰性删除，所以短时间内还能读到。", "novel")
        self.check("um can you summarize the following article", "Sure, here is a summary of the article:", "chatty")
        self.check("帮我写一首诗", "好的，下面是一首诗：春风又绿江南岸。", "chatty")
        self.check("send me the logs from yesterday", "Send me the logs from yesterday. Hope this helps!", "chatty")

    def test_translation_is_caught(self):
        self.check("帮我把下面这段话翻译成英文", "Please translate the following paragraph into English.", "script_swap")
        self.check("我们的API现在response time大概是两百毫秒", "我们的 API 现在响应时间大概是两百毫秒。", "script_swap")

    def test_a_long_mixed_take_is_not_translated_by_a_dropped_filler(self):
        # dogfood: a 79 s zh/en take lost an English filler in one place and gained 的/了 in others — counted over the
        # whole take that read as `translated`, and the take was typed as heard
        raw = ("okay 那我们先看一下这个 feature 现在的状态 就是 deploy 之后 latency 有点高 然后我觉得可以先把 cache 加上 "
               "再看 dashboard 上面的数字 如果还是不行就回滚 我们明天 standup 的时候再讨论一下 具体谁来跟进这个 issue")
        out = ("那我们先看一下这个 feature 现在的状态，就是 deploy 之后 latency 有点高了。然后我觉得可以先把 cache 加上，"
               "再看 dashboard 上面的数字的变化，如果还是不行就回滚。我们明天 standup 的时候再讨论一下具体谁来跟进这个 issue。")
        self.assertNotEqual(polish.guard(raw, polish.clean_output(out))["reason"], "script_swap")

    def test_light_never_lists(self):
        raw = "明天要做三件事第一跑测试第二写文档第三提交代码"
        self.check(raw, "明天要做三件事：\n1. 跑测试\n2. 写文档\n3. 提交代码", "listed")
        self.check(raw, "明天要做三件事，第一跑测试，第二写文档，第三提交代码。", None)
        # …while Structured may: its numbers aren't words
        self.check(raw, "明天要做三件事：\n1. 跑测试\n2. 写文档\n3. 提交代码", None, mode="structured")

    def test_structured_may_drop_a_taken_back_phrase_but_not_a_clause(self):
        src = "我们周五交，哦不，下周一交，然后把演示视频也一起发给客户，让他们周末之前看完"
        self.check(src, "我们下周一交，然后把演示视频也一起发给客户，让他们周末之前看完。", None, mode="structured")
        self.check(src, "我们周五交，哦不，下周一交，然后把演示视频也一起发给客户，让他们周末之前看完。", None, mode="structured")
        self.check(src, "我们下周一交。", "shrunk", mode="structured")
        long = ("先把登录页的文案改一下，然后把注册流程里第三步那个多余的确认弹窗去掉，再把首页的加载动画换成新的，最后把帮助文档里"
                "关于导出的那一节重写，顺便检查一下所有页面在暗色模式下的对比度，还有设置页的图标")
        self.check(long, "先把登录页的文案改一下，再把首页的加载动画换成新的，最后把帮助文档里关于导出的那一节重写，顺便检查一下所有"
                         "页面在暗色模式下的对比度，还有设置页的图标。", "dropped", mode="structured")

    def test_structured_short_lists_keep_their_correction_out(self):
        """Issue #14: a short list with a correction loses its counting words and the taken-back phrase — 50–60 % of a
        31-unit sentence — and must still pass. fixtures/structured_guard.jsonl: Gemma 4 E2B's own structured outputs
        (pass) and summaries / dropped items written by hand (caught). One-word items are no added words: a run of
        them is next to each other only on the page (`_added_run` stops at a line break)."""
        self.check("帮我做三件事，第一，改登录页；第二，修那个按钮，不对，是修导航栏；第三，写测试。",
                   "帮我做三件事：\n1. 改登录页\n2. 修导航栏\n3. 写测试", None, mode="structured")
        rows = [json.loads(l) for l in open(EVAL.parent / "structured_guard.jsonl", encoding="utf-8")]
        self.assertGreaterEqual(sum(r["pass"] for r in rows), 30)
        self.assertGreaterEqual(sum(not r["pass"] for r in rows), 10)
        for r in rows:
            g = polish.guard(r["input"], r["output"], mode="structured")
            self.assertEqual(g["pass"], r["pass"], f"{r['id']}: {g}")

    def test_additions_are_caught(self):
        self.check("按钮太浅了", "按钮太浅了，建议把颜色加深到品牌主色，并且增加悬停效果和点击动画，提升整体可用性。", "grew")
        self.check("the build is broken", "The build pipeline appears broken; investigate the failing CI runner.", "chatty")

    def test_empty(self):
        self.check("嗯这个按钮有问题", "", "empty")

    def test_plural_is_not_translation(self):
        self.check("Figma里面那个design token还没同步", "Figma 里面那个 design tokens 还没同步。", None)

    def test_no_language_rules_in_the_guard(self):
        """The guard and the repair are mechanical (docs/design/dictation.md §Rules vs model): no correction-marker,
        filler, question or preface lists left in polish.py."""
        for name in ("_CORRECTION", "_CANCEL", "_FILLERS_ZH", "_FILLERS_EN", "_CHATTY", "_QUESTION_ZH", "_QUESTION_EN",
                     "_MARKERS", "_STRONG_MARKERS", "_SOFT", "_KEEP_ALWAYS", "_LEAD_IN", "CHAT_PARTICLES", "_STARTERS",
                     "CORRECTION_EXAMPLES", "cancelled", "strip_fillers"):
            self.assertFalse(hasattr(polish, name), name)
        src = (SCRIPTS / "polish.py").read_text(encoding="utf-8")
        self.assertNotIn("dictation_corrections", src)
        self.assertFalse((SCRIPTS / "dictation_corrections.py").exists())


# Self-corrections in many phrasings (zh and en, explicit and implicit): (what was said, Light's text — every word
# kept —, Structured's — the settled version —, the words Structured takes back)
CORRECTIONS = [
    ("我们周五交，哦不，下周一交", "我们周五交，哦不，下周一交。", "我们下周一交。", "周五"),
    ("把会议室订在三楼，我是说四楼的大会议室", "把会议室订在三楼，我是说四楼的大会议室。", "把会议室订在四楼的大会议室。", "三楼"),
    ("标题字号改成十四，改成十六吧", "标题字号改成十四，改成十六吧。", "标题字号改成十六吧。", "十四"),
    ("颜色用蓝色，算了还是用灰色", "颜色用蓝色，算了，还是用灰色。", "颜色用灰色。", "蓝色"),
    ("这个接口应该是 POST，呃，应该是 PUT 才对", "这个接口应该是 POST，应该是 PUT 才对。", "这个接口应该是 PUT 才对。", "POST"),
    ("发布时间是十号，错了，是十二号", "发布时间是十号，错了，是十二号。", "发布时间是十二号。", "十号"),
    ("让小陈负责前端，啊不是，让小林负责前端", "让小陈负责前端，不是，让小林负责前端。", "让小林负责前端。", "小陈"),
    ("把这个，不对，这两个拿到那一边去", "把这个，不对，这两个拿到那一边去。", "把这两个拿到那一边去。", "这个，"),
    ("Book the flight for Monday, I mean Tuesday morning", "Book the flight for Monday, I mean Tuesday morning.",
     "Book the flight for Tuesday morning.", "Monday"),
    ("Set the timeout to thirty seconds, no, make it sixty", "Set the timeout to thirty seconds, no, make it sixty.",
     "Set the timeout to sixty seconds.", "thirty"),
    ("Send the draft to Anna, or rather to Mark, by Friday", "Send the draft to Anna, or rather to Mark, by Friday.",
     "Send the draft to Mark by Friday.", "Anna"),
    ("We need five licenses, wait, six licenses for the team", "We need five licenses, wait, six licenses for the team.",
     "We need six licenses for the team.", "five"),
    ("Put it on the left, um, the right side of the page", "Put it on the left, the right side of the page.",
     "Put it on the right side of the page.", "left"),
]


class LightKeepsCorrections(unittest.TestCase):
    """Light never resolves a self-correction (the speaker's words stay), and nothing forces one: the guard accepts
    the corrected-away words, and the repair puts them back when the model dropped them anyway."""

    def test_the_guard_accepts_the_words_kept(self):
        for raw, light, _structured, _gone in CORRECTIONS:
            g = polish.guard(raw, light)
            self.assertTrue(g["pass"], f"{raw} → {light}: {g}")
            self.assertTrue(polish.stitch_guard(raw, light, None, [], None)["pass"], raw)

    def test_a_correction_the_model_resolved_anyway_comes_back(self):
        for raw, _light, structured, gone in CORRECTIONS:
            fixed, spans = polish.repair(raw, structured)
            self.assertTrue(spans, f"{raw} → {structured}: nothing put back")
            self.assertIn(polish._norm(gone), polish._norm(fixed), f"{raw} → {fixed}")
            self.assertTrue(polish.guard(raw, fixed)["pass"], f"{raw} → {fixed}")

    def test_structured_resolves_them(self):
        for _raw, light, structured, _gone in CORRECTIONS:
            g = polish.guard(light, structured, mode="structured")
            self.assertTrue(g["pass"], f"{light} → {structured}: {g}")

    def test_the_light_prompt_says_so(self):
        s = polish.SYSTEM
        self.assertIn("Self-corrections are not fillers", s)
        self.assertIn("keep what they said first, the words with which they corrected themselves, and the new version", s)
        self.assertIn("turn the text into a list", s)
        # its examples keep a correction, in different words in each language
        kept = [(q, a) for q, a in polish.EXAMPLES if "哦不" in q or "actually no" in q]
        self.assertEqual(len(kept), 2)
        for q, a in kept:
            for w in ("哦不", "两点", "三点") if "哦不" in q else ("left side", "actually no", "right side"):
                self.assertIn(w, a)

    def test_structured_prompt_resolves_and_lists_only_real_enumerations(self):
        s = polish.SYSTEM_STRUCTURE
        self.assertIn("keep only the version they settled on", s)
        self.assertIn("When the speech doesn't enumerate, make no list", s)
        lists = [a for _q, a in polish.STRUCTURE_EXAMPLES if polish.list_lines(a) >= 2]
        prose = [a for _q, a in polish.STRUCTURE_EXAMPLES if polish.list_lines(a) == 0]
        self.assertGreaterEqual(len(lists), 2)
        self.assertGreaterEqual(len(prose), 2)
        # every example only drops what was taken back and only adds numbers: the structured guard passes them
        for q, a in polish.STRUCTURE_EXAMPLES:
            self.assertTrue(polish.guard(q, a, mode="structured")["pass"], q)


OVERDELETE = ROOT / "tests" / "fixtures" / "polish_overdelete.jsonl"


class Repair(unittest.TestCase):
    """Polish dropping a meaningful phrase (a condition, an alternative, a number said its own way): the repair puts
    the transcript's words back instead of losing the meaning (docs/design/dictation.md §Repair). Mechanical: what
    was said twice may go, and a span no longer than DROP_MAX units (a hesitation's size); anything else comes back."""

    def overdelete(self) -> list[dict]:
        return [json.loads(ln) for ln in OVERDELETE.read_text(encoding="utf-8").splitlines() if ln.strip()]

    # references that leave out a three-unit filler in the middle of a sentence: with no filler list the repair can't
    # tell 就是说 from 或辅导, so it puts the words back (the model itself mostly keeps those fillers anyway)
    FILLER_COMES_BACK = {"zh-01": ["就是说"], "zh-02": ["呢然后"], "zh-04": ["就是那个"], "en-02": ["you know it just"]}

    def test_good_outputs_are_left_alone(self):
        """No reference output of either eval set gets anything put back (hesitations, stutters, restarts, numbers in
        digits, moved words, paragraphs are all fine) — but the three-unit fillers above."""
        for c in cases() + self.overdelete():
            fixed, spans = polish.repair(c["input"], c["reference"])
            self.assertEqual(spans, self.FILLER_COMES_BACK.get(c["id"], []), c["id"])
            if not spans:
                self.assertEqual(fixed, c["reference"], c["id"])
            self.assertTrue(polish.guard(c["input"], fixed)["pass"], c["id"])

    def test_dropped_phrases_come_back(self):
        for c in self.overdelete():
            if "filler-keep" in (c.get("tags") or []):
                # 1–2 unit filler-keep counterexamples (然后/其实/的话/对吧) are <= DROP_MAX and test model restraint, not repair()
                continue
            fixed, _spans = polish.repair(c["input"], c["bad"])
            if c["id"] == "od-09":
                # 「凌晨」, two units on their own: the size of a filler — the one loss the mechanical repair lets by
                self.assertNotIn("凌晨", fixed)
                continue
            for k in c["keep"]:
                self.assertIn(polish._norm(k), polish._norm(fixed).replace("uh", ""), f"{c['id']}: {fixed}")
            self.assertTrue(polish.guard(c["input"], fixed)["pass"], f"{c['id']}: {fixed}")

    def test_a_dropped_condition_goes_back_where_it_was_said(self):
        raw = "那我估计它会比，呃，句子短的时候比 Siri 要快，句子长的时候就，嗯，比 Siri 要慢一些。"
        fixed, spans = polish.repair(raw, "那我估计它会比 Siri 要快，句子长的时候比 Siri 要慢一些。")
        self.assertEqual(fixed, "那我估计它会比，呃，句子短的时候比 Siri 要快，句子长的时候比 Siri 要慢一些。")
        self.assertEqual(spans, ["比，呃，句子短的时候"])

    def test_numbers_stay_as_said(self):
        fixed, spans = polish.repair("预算大概是一点二万，或者再多一点", "预算大概是一万二，或者再多一点。")
        self.assertEqual(fixed, "预算大概是一点二万，或者再多一点。")
        self.assertEqual(spans, ["一万二→一点二万"])
        fixed, spans = polish.repair("我们这周新增了三千五百个用户，留存大概是百分之四十二点五。",
                                     "我们这周新增了三千五个用户，留存大概是百分之四十二。")
        self.assertEqual(fixed, "我们这周新增了三千五百个用户，留存大概是百分之四十二点五。")
        for said, wrote, same in [("三十", "30", True), ("十七点二", "17.2", True), ("五零零", "500", True),
                                  ("二点三点一", "2.3.1", True), ("三万两千", "32000", True), ("一点二万", "12000", True),
                                  ("一点二万", "一万二", False), ("两百五", "250", False), ("三千五百", "三千五", False),
                                  ("百分之六", "6%", True), ("百分之九", "9%", True), ("百分之九十", "90%", True),
                                  ("百分之四十五", "45%", True), ("百分之二点五", "2.5%", True),
                                  ("百分之九", "6%", False), ("百分之九", "9", False), ("九", "9%", False)]:
            self.assertEqual(polish.same_number(said, wrote), same, (said, wrote))

    def test_percent_in_digits_is_not_corrupted_by_repair(self):
        # Stage 1a: 百分之N → N% must stay N% (never repaired into 百分之N%); wrong percent replaces the % too
        for raw, out in [
            ("现在放大到百分之六就可以了。", "现在放大到 6% 就可以了。"),
            ("把头顶留白缩到百分之九。", "把头顶留白缩到 9%。"),
            ("覆盖率要达到百分之九十以上。", "覆盖率要达到 90% 以上。"),
            ("这个月的留存大概是百分之四十五。", "这个月的留存大概是 45%。"),
            ("手续费降到了百分之二点五。", "手续费降到了 2.5%。"),
        ]:
            fixed, spans = polish.repair(raw, out)
            self.assertEqual(fixed, out, (raw, fixed))
            self.assertEqual(spans, [], (raw, spans))
            self.assertTrue(polish.guard(raw, fixed)["pass"], raw)
        # wrong percentage value replaces the whole N% (never leaves a stray %)
        fixed, spans = polish.repair("把头顶留白缩到百分之九。", "把头顶留白缩到 6%。")
        self.assertEqual(fixed, "把头顶留白缩到百分之九。")
        self.assertNotIn("%", fixed)
        self.assertEqual(spans, ["6%→百分之九"])
        # dropped percent sign goes back
        fixed, spans = polish.repair("留存大概是百分之四十五。", "留存大概是 45。")
        self.assertEqual(fixed, "留存大概是百分之四十五。")

    def test_hesitations_and_stutters_may_go(self):
        for raw, out in [("嗯嗯那个我我我想说的是这个先放一放", "我想说的是，这个先放一放。"),
                         ("这个按钮的，这个按钮的颜色要再深一点", "这个按钮的颜色要再深一点。"),
                         ("呃我我我刚才试了一下登录然后就卡住了", "我刚才试了一下登录，然后就卡住了。"),
                         ("um so I I think it's fine", "I think it's fine."),
                         ("那个新版本在 iPhone 上没问题", "新版本在 iPhone 上没问题。"),
                         ("the the build is broken", "The build is broken.")]:
            self.assertEqual(polish.repair(raw, out)[1], [], raw)
            self.assertTrue(polish.guard(raw, polish.repair(raw, out)[0])["pass"], raw)

    def test_a_restatement_is_not_a_stutter(self):
        """A restart that says something different the second time is the speaker's words (Light keeps them); only an
        exact repetition is a stumble."""
        fixed, spans = polish.repair("标题字号改成十四改成十六吧", "标题字号改成十六吧。")
        self.assertIn("十四", fixed)
        self.assertEqual(polish.repair("我想我想说的是这个", "我想说的是这个。")[1], [])

    def test_the_marks_around_a_span_come_back_with_it(self):
        self.assertEqual(polish.repair("报价是两万，不对，是两万五，含税的。", "报价是两万五。")[0], "报价是两万，不对，是两万五，含税的。")
        self.assertEqual(polish.repair("the build passed, but the deploy failed twice", "The build passed.")[0],
                         "The build passed, but the deploy failed twice.")

    def test_copying_the_context_is_caught(self):
        """A streamed piece gets the polished text so far as context; continuing it isn't polishing."""
        from dictation_vocab import allowed_units
        raw = "智能客服项目的数据接口还没联调，明天上午再看。"
        ctx = "数据看板项目下个月要上线，前端还差两个页面。"
        allowed = allowed_units([], ctx)
        g = polish.guard(raw, raw + "要上线，前端还差两个页面。", allowed, [], ctx)
        self.assertEqual(g["reason"], "copied")
        self.assertTrue(polish.guard(raw, "智能客服项目的数据接口还没联调，明天上午再看。", allowed, [], ctx)["pass"])
        # the same words said again (in the dictation itself) aren't a copy
        self.assertTrue(polish.guard("前端还差两个页面我们再看", "前端还差两个页面，我们再看。", allowed, [], ctx)["pass"])

    def test_too_much_put_back_is_a_bad_polish(self):
        raw = "嗯如果明天下雨的话我们就改成线上开会不下雨就还是去公司然后周五之前把方案发给我"
        fixed, spans = polish.repair(raw, "周五前发方案。")
        self.assertGreater(polish.repaired_share(raw, spans), polish.REPAIR_MAX)

    def test_spelled_out_words_do_not_trigger_repair_unspoken_or_kept_content_rollbacks(self):
        # Stage 3: _join_spelled aligns spelled-out letters when the joined word appears on the other side
        fixed, spans = polish.repair("那个 S Q U I R R E L 的架构设计一个方案", "Squirrel 的架构设计一个方案。")
        self.assertEqual(fixed, "Squirrel 的架构设计一个方案。")
        self.assertEqual(spans, [])

        fixed2, spans2 = polish.repair("跨 A P P 的调用", "跨 App 的调用。")
        self.assertEqual(fixed2, "跨 App 的调用。")
        self.assertEqual(spans2, [])

        # Separate single letters that do NOT form a word on the other side stay separate
        fixed3, spans3 = polish.repair("选 A B 两个方案", "选 A、B 两个方案。")
        self.assertEqual(fixed3, "选 A、B 两个方案。")
        self.assertEqual(spans3, [])

        # unspoken_terms accepts short spelled-out vocab terms (e.g. A P P -> App)
        u_out, u_rev = polish.unspoken_terms("用 A P P 写一个", "用 App 写一个。", [{"term": "App"}])
        self.assertEqual((u_out, u_rev), ("用 App 写一个。", []))

        # kept_content aligns spelled-out words cleanly too
        kc = polish.kept_content("参考 S Q U I R R E L 的架构设计一个方案", "参考 Squirrel 的架构设计一个方案。")
        self.assertTrue(kc["pass"], kc)

    def test_adaptive_idle(self):
        from _common import adaptive_idle
        now = 10_000.0
        self.assertEqual(adaptive_idle(180, [], "pro", now=now), 180)
        self.assertEqual(adaptive_idle(180, [now - 60] * 3, "pro", now=now), 360)
        self.assertEqual(adaptive_idle(100, [now - 60] * 8, "standard", now=now), 500)
        self.assertEqual(adaptive_idle(180, [now - 60] * 8, "standard", now=now), 600)     # capped: 10 min (IDLE_CAP)
        self.assertEqual(adaptive_idle(600, [now - 60] * 9, "pro", now=now), 600)
        self.assertEqual(adaptive_idle(180, [now - 4000] * 9, "pro", now=now), 180)       # long ago doesn't count
        self.assertEqual(adaptive_idle(180, [now - 60] * 9, "light", now=now), 180)       # small Macs: memory first

    def test_a_warm_server_ends_instead_of_unloading(self):
        # arch091 / dict026: an unloaded MLX model left ~1.8 GB resident, so idle means the process ends; so does
        # the app that started it going away, and a server with no model waits for --exit-after
        from _common import serve_exit_reason
        self.assertIsNone(serve_exit_reason(True, 30, 30, [], "pro", 600, 1800))
        self.assertEqual(serve_exit_reason(True, 601, 601, [], "pro", 600, 1800), "idle")
        self.assertEqual(serve_exit_reason(True, 601, 601, [], "light", 600, 1800), "idle")
        self.assertIsNone(serve_exit_reason(False, 9999, 1000, [], "pro", 600, 1800))
        self.assertEqual(serve_exit_reason(False, 9999, 1800, [], "pro", 600, 1800), "unused")
        self.assertIsNone(serve_exit_reason(True, 1, 1, [], "pro", 600, 1800, parent=os.getpid()))
        gone = subprocess.Popen([sys.executable, "-c", "pass"])
        gone.wait()
        self.assertEqual(serve_exit_reason(True, 1, 1, [], "pro", 600, 1800, parent=gone.pid), "parent_gone")


class CleanOutput(unittest.TestCase):
    def test_strips_wrappers(self):
        c = polish.clean_output
        self.assertEqual(c("<think>\nhmm\n</think>\n\n你好。"), "你好。")
        self.assertEqual(c("<think></think>Hello."), "Hello.")
        self.assertEqual(c("Output: Hello."), "Hello.")
        self.assertEqual(c("Dictation (a chat message: keep its tone words and sentence-final particles): 好的吧"), "好的吧")
        self.assertEqual(c("“你好。”"), "你好。")
        self.assertEqual(c("```\nHello.\n```"), "Hello.")
        self.assertEqual(c('She said "hi" to me.'), 'She said "hi" to me.')       # inner quotes stay

    def test_structured_output(self):
        self.assertEqual(polish.clean_structured("**明天要做三件事：**\n\n1. 跑测试\n2. 写文档\n"), "明天要做三件事：\n1. 跑测试\n2. 写文档")
        self.assertEqual(polish.clean_structured("## Steps\n1. Run it"), "Steps\n1. Run it")
        self.assertEqual(polish.clean_structured("一。\n\n\n二：\n\n- 甲\n\n- 乙\n\n三。"), "一。\n\n二：\n- 甲\n- 乙\n\n三。")
        self.assertEqual(polish.list_lines("intro:\n1. a\n2. b\n- c"), 3)
        self.assertEqual(polish.without_list_marks("1. a\n2、b"), "a\nb")

    def test_units(self):
        self.assertEqual(polish.units("我们的API v2"), ["我", "们", "的", "api", "v", "2"])
        self.assertEqual(polish.units("They're here."), ["they're", "here"])
        self.assertEqual(polish.units(polish.collapse_repeats("嗯嗯那个我我我觉得")), ["嗯", "那", "个", "我", "觉", "得"])
        self.assertEqual(polish.units(polish.collapse_repeats("the the button")), ["the", "button"])
        # Stage 3: spelled-out runs of >= 3 letters keep doubled letters intact while 2-letter stutters still collapse
        self.assertEqual(polish.collapse_repeats("参考 S Q U I R R E L 的架构"), "参考 squirrel 的架构")
        self.assertEqual(polish.collapse_repeats("跨 A P P 调用"), "跨 app 调用")
        self.assertEqual(polish.collapse_repeats("用 G O O G L E 搜索"), "用 google 搜索")
        self.assertEqual(polish.collapse_repeats("装 S S L 证书"), "装 ssl 证书")
        self.assertEqual(polish.collapse_repeats("I I think"), "i think")
        self.assertEqual(polish.collapse_repeats("the the button"), "the button")
        # unit_spans global behavior stays unchanged
        self.assertEqual([u for u, _, _ in polish.unit_spans("选 A B 两个方案")], ["选", "a", "b", "两", "个", "方", "案"])
        self.assertEqual([u for u, _, _ in polish.unit_spans("跨 A P P")], ["跨", "a", "p", "p"])


class Score(unittest.TestCase):
    def test_scores_a_case(self):
        c = {"input": "嗯我觉得按钮太浅了", "reference": "我觉得按钮太浅了。", "keep": ["我觉得", "按钮"], "drop": ["嗯"]}
        s = polish.score(c, "我觉得按钮太浅了。")
        self.assertTrue(s["kept"] and s["dropped_ok"])
        self.assertEqual(s["sim"], 1.0)
        s = polish.score(c, "嗯按钮太浅了")
        self.assertEqual(s["missing"], ["我觉得"])
        self.assertEqual(s["leaked"], ["嗯"])
        u = {"input": "Run npm install.", "reference": "Run npm install.", "untouched": True}
        self.assertTrue(polish.score(u, "Run npm install")["untouched_ok"])       # punctuation doesn't count
        self.assertFalse(polish.score(u, "Run `npm i`.")["untouched_ok"])

    def test_case_keep_and_case_drop_distinguish_casing_and_spaced_spelling(self):
        c = {
            "input": "参考 S Q U I R R E L 的架构设计一个方案",
            "reference": "参考 Squirrel 的架构设计一个方案。",
            "case_keep": ["Squirrel"],
            "case_drop": ["SQUIRREL"],
            "drop": ["S Q U I R R E L"],
        }
        s_ok = polish.score(c, "参考 Squirrel 的架构设计一个方案。")
        self.assertTrue(s_ok["kept"] and s_ok["dropped_ok"])
        self.assertEqual(s_ok["missing"], [])
        self.assertEqual(s_ok["leaked"], [])

        s_caps = polish.score(c, "参考 SQUIRREL 的架构设计一个方案。")
        self.assertFalse(s_caps["kept"])
        self.assertFalse(s_caps["dropped_ok"])
        self.assertEqual(s_caps["missing"], ["Squirrel"])
        self.assertEqual(s_caps["leaked"], ["SQUIRREL"])

        s_spaced = polish.score(c, "参考 S Q U I R R E L 的架构设计一个方案。")
        self.assertFalse(s_spaced["kept"])
        self.assertFalse(s_spaced["dropped_ok"])
        self.assertEqual(s_spaced["missing"], ["Squirrel"])
        self.assertEqual(s_spaced["leaked"], ["S Q U I R R E L"])

        s_lower = polish.score(c, "参考 squirrel 的架构设计一个方案。")
        self.assertFalse(s_lower["kept"])
        self.assertTrue(s_lower["dropped_ok"])
        self.assertEqual(s_lower["missing"], ["Squirrel"])

        # Whole-word boundary works when adjacent to CJK, without matching substrings inside longer ASCII words
        self.assertTrue(polish.score(c, "参考Squirrel的架构")["kept"])
        anti_c = {"input": "我只打了 A N T I 就会自动补全", "reference": "我只打了 anti 就会自动补全。",
                  "case_keep": ["anti"], "case_drop": ["ANTI"]}
        self.assertTrue(polish.score(anti_c, "我只打了anti就会自动补全")["kept"])
        self.assertFalse(polish.score(anti_c, "我只打了 antigravity 就会自动补全")["kept"])
        ab_c = {"input": "A B 两个方案选一个", "reference": "A、B 两个方案选一个。",
                "keep": ["A", "B"], "case_drop": ["AB"]}
        self.assertTrue(polish.score(ab_c, "A、B 两个方案选一个。")["dropped_ok"])
        self.assertTrue(polish.score(ab_c, "ABC 两个方案选一个。")["dropped_ok"])
        self.assertFalse(polish.score(ab_c, "AB 两个方案选一个。")["dropped_ok"])


class Registry(unittest.TestCase):
    def test_models(self):
        reg = polish.registry()
        ids = [m["id"] for m in reg["models"]]
        self.assertEqual(len(ids), len(set(ids)))
        for m in reg["models"]:
            self.assertIn(m["family"], ("qwen", "gemma"))                         # no Llama, by request
            self.assertNotIn("llama", m["repo"].lower())
            self.assertTrue(m["repo"].startswith("mlx-community/"), m)
            self.assertLess(m["size_mb"], 5200, m)
        for tier in ("pro", "standard"):
            self.assertIn(reg["defaults"][tier], ids)
        # 8 GB and under: no local polish by default (dictation-eval-2026-10-31 §6.2)
        self.assertEqual((reg["defaults"]["light"], reg["defaults"]["minimal"]), (None, None))
        self.assertIsNone(polish.recommended("light"))
        self.assertEqual(polish.recommended("standard"), "gemma4-e2b")
        for m in reg["models"]:                                              # measured on the reference Mac
            self.assertTrue(m["ram_mb"] > 0 and m["warm_ms"] > 0 and 0 <= m["fallback"] <= 1, m["id"])
        # the default for each tier fits that tier's polish memory cap (25 % of 8 / 16 / 32 GB; minimal ≈ 8 GB too)
        cap = {"pro": 8192, "standard": 4096, "light": 2200, "minimal": 2048}
        for tier, mid in reg["defaults"].items():
            if mid:
                self.assertLessEqual(polish.entry(mid)["ram_mb"], cap[tier], tier)

    def test_lighter_tiers_get_smaller_models(self):
        reg = polish.registry()
        size = {m["id"]: m["size_mb"] for m in reg["models"]}
        d = reg["defaults"]
        size[None] = 0                                  # none at all
        self.assertLessEqual(size[d["light"]], size[d["standard"]])
        self.assertLessEqual(size[d["minimal"]], size[d["light"]])

    def test_prompt_disables_nothing_but_keeps_examples_out_of_the_eval(self):
        inputs = {c["input"] for c in cases()}
        for q, _a in polish.EXAMPLES:
            self.assertNotIn(q, inputs)
        m = polish.messages("你好")
        self.assertEqual(m[0]["role"], "system")
        self.assertEqual(m[-1], {"role": "user", "content": "你好"})

    def test_prompt_says_a_pause_is_not_a_sentence_end(self):
        # a streamed dictation is polished in windows cut at pauses (docs/design/dictation.md §Punctuation at seams)
        self.assertIn("fix punctuation across what are just pauses in speech; don't end a sentence at a pause unless "
                      "the sentence is complete", polish.SYSTEM)


class CLI(unittest.TestCase):
    def run_cli(self, *args, home: str, stdin: str | None = None) -> tuple[int, dict]:
        env = {**os.environ, "BLURT_HOME": home, "BLURT_POLISH_REEXEC": "1", "HF_HUB_CACHE": os.path.join(home, "hf")}
        p = subprocess.run([sys.executable, str(SCRIPTS / "polish.py"), *args], capture_output=True, text=True,
                           encoding="utf-8", env=env, input=stdin, timeout=120)
        return p.returncode, json.loads(p.stdout.strip().splitlines()[-1])

    def test_models_guard_and_missing_model(self):
        with tempfile.TemporaryDirectory() as home:
            code, o = self.run_cli("models", home=home)
            self.assertEqual(code, 0)
            self.assertTrue(o["ok"])
            self.assertIsNone(o["selected"])                              # nothing installed in a fresh home
            self.assertEqual(o["polish"], "light")
            self.assertEqual(o["timeout_ms"], 3000)
            self.assertTrue(all(not m["installed"] for m in o["models"]))
            code, o = self.run_cli("guard", "嗯我觉得按钮太浅了", "我觉得按钮太浅了。", home=home)
            self.assertTrue(o["pass"])
            code, o = self.run_cli("guard", "what's the capital of France", "Paris.", home=home)
            self.assertEqual(o["reason"], "shrunk")      # an answer: most of what was said is gone (SHORT_LOSS), before "novel"
            code, o = self.run_cli("run", "--no-server", "--stdin", home=home, stdin="嗯那个按钮太浅了")
            self.assertEqual(code, 1)
            self.assertEqual(o["code"], "model_missing")
            code, o = self.run_cli("run", "--no-server", "--text", "好的", home=home)      # too short to polish
            self.assertEqual((code, o["reason"], o["text"]), (0, "short", "好的"))

    def test_installed_copy_is_found(self):
        with tempfile.TemporaryDirectory() as home:
            d = Path(home) / "models" / "polish" / "Qwen3.5-0.8B-MLX-4bit"
            d.mkdir(parents=True)
            (d / "config.json").write_text("{}")
            (d / "model.safetensors").write_bytes(b"x")
            (Path(home) / "config.json").write_text(json.dumps({"record": {"dictation": {"polish_model": "qwen3.5-0.8b",
                                                                                          "polish_timeout_ms": 1500}}}))
            code, o = self.run_cli("models", home=home)
            self.assertEqual(o["selected"], "qwen3.5-0.8b")
            self.assertEqual(o["timeout_ms"], 1500)
            self.assertTrue(next(m for m in o["models"] if m["id"] == "qwen3.5-0.8b")["installed"])
            (d / "model.safetensors.part").write_bytes(b"x")              # a download in progress isn't installed
            code, o = self.run_cli("models", home=home)
            self.assertIsNone(o["selected"])


def test_no_space_between_two_cjk_characters():
    assert polish.clean_output("二 是改一下合同里的付款条款，三 是约设计师。") == "二是改一下合同里的付款条款，三是约设计师。"
    assert polish.clean_output("用 Claude Code 写一个 PR") == "用 Claude Code 写一个 PR"


class FakeEngine(polish.Engine):
    """Engine.polish / structure with a scripted model: what it was asked (and in which mode), and what it answers."""

    def __init__(self, reply):
        super().__init__()
        self.reply, self.asked = reply, []

    def load(self, model_id=None):
        self.model, self.model_id = object(), model_id or "fake"
        return self

    def generate(self, text, deadline, terms=None, context=None, mode="light", variant=None):
        self.asked.append((text, polish.messages(text, terms, context, mode, variant), mode))
        r = self.reply.get(mode) if isinstance(self.reply, dict) else self.reply
        return (r(text) if callable(r) else r), False


class EngineLight(unittest.TestCase):
    def test_no_local_fallback_keeps_the_clouds_reason(self):
        """Windows has no local polish model: a cloud failure is the answer (offline), not "model_missing"."""
        from unittest import mock
        e = FakeEngine("不该用到")
        failed = {"ok": True, "text": "今天开会", "fell_back": True, "reason": "cloud_network", "ms": 5}
        with mock.patch.object(polish, "cloud_polish", return_value=failed):
            r = e.polish("今天开会", None, 3, [], None, None, {"provider": "deepseek"}, local_fallback=False)
        self.assertEqual((r["fell_back"], r["reason"], r["cloud_error"], e.asked), (True, "cloud_network", "cloud_network", []))
        with mock.patch.object(polish, "cloud_polish", return_value=failed):
            r = e.polish("今天开会", None, 3, [], None, None, {"provider": "deepseek"})
        self.assertEqual(r["cloud_error"], "cloud_network")     # the Mac: the local model then, the cloud's code kept
        self.assertEqual(len(e.asked), 1)

    def test_the_model_gets_the_words_as_said(self):
        """No pass in front of the model rewrites what was said: a self-correction reaches it as heard."""
        e = FakeEngine(lambda t: t + "。")
        r = e.polish("把这个，不对，这两个拿到那一边去", "fake", 3, [], None)
        self.assertEqual(e.asked[0][0], "把这个，不对，这两个拿到那一边去")
        self.assertEqual((r["text"], r["fell_back"]), ("把这个，不对，这两个拿到那一边去。", False))
        self.assertNotIn("corrections", r)

    def test_a_model_that_resolves_a_correction_anyway_gets_its_words_put_back(self):
        e = FakeEngine("我们下周一交，然后把演示视频发给客户。")
        r = e.polish("我们周五交，哦不，下周一交，然后把演示视频发给客户", "fake", 3, [], None)
        self.assertFalse(r["fell_back"])
        self.assertEqual(r["text"], "我们周五交，哦不，下周一交，然后把演示视频发给客户。")
        # most of a short take put back: the transcript is typed (every word, as heard)
        r = FakeEngine("我们下周一交。").polish("我们周五交，哦不，下周一交", "fake", 3, [], None)
        self.assertEqual((r["fell_back"], r["reason"], r["text"]), (True, "dropped", "我们周五交，哦不，下周一交"))
        e = FakeEngine("Book the flight for Tuesday morning.")
        r = e.polish("book the flight for Monday, I mean Tuesday morning", "fake", 3, [], None)
        self.assertIn("Monday, I mean", r["text"])

    def test_a_list_from_light_falls_back(self):
        e = FakeEngine("明天要做三件事：\n1. 跑测试\n2. 写文档")
        r = e.polish("明天要做三件事第一跑测试第二写文档", "fake", 3, [], None)
        self.assertEqual((r["fell_back"], r["reason"]), (True, "listed"))
        self.assertEqual(r["text"], "明天要做三件事第一跑测试第二写文档")

    def test_chat_says_so_in_the_request_and_keeps_the_prefix(self):
        e = FakeEngine(lambda t: t)
        e.polish("那我们晚上见吧", "fake", 3, [], None, variant="chat")
        e.polish("那我们晚上见吧", "fake", 3, [], None)
        chat, plain = e.asked[0][1], e.asked[1][1]
        self.assertIn("chat message", chat[-1]["content"])
        self.assertTrue(chat[-1]["content"].endswith("那我们晚上见吧"))
        self.assertEqual(plain[-1]["content"], "那我们晚上见吧")
        n = 1 + 2 * len(polish.EXAMPLES)
        self.assertEqual([m["content"] for m in chat[:n]], [m["content"] for m in plain[:n]])


class EngineStructure(unittest.TestCase):
    """Structured: one pass of the same model over the whole take, its own prompt (cached separately), the guard in
    structured mode; a refusal leaves the text before the pass."""

    def test_a_list_and_a_resolved_correction(self):
        e = FakeEngine({"structure": "明天要做三件事：\n1. 把测试跑完\n2. 更新文档\n3. 发给小李"})
        src = "明天要做三件事，第一，把测试跑完，第二，更新文档，第三，发给小王，哦不是，发给小李。"
        r = e.structure(src, "fake", 10, [])
        self.assertEqual(e.asked[0][2], "structure")
        self.assertEqual(e.asked[0][1][0]["content"], polish.SYSTEM_STRUCTURE)
        self.assertEqual(e.asked[0][1][-1]["content"], src)
        self.assertEqual((r["fell_back"], r["list"]), (False, True))
        self.assertEqual(r["text"], "明天要做三件事：\n1. 把测试跑完\n2. 更新文档\n3. 发给小李")

    def test_prose_stays_prose(self):
        e = FakeEngine({"structure": "我们下周一交，然后把视频发给客户。"})
        r = e.structure("我们周五交，哦不，下周一交，然后把视频发给客户。", "fake", 10, [])
        self.assertEqual((r["fell_back"], r["list"], r["text"]), (False, False, "我们下周一交，然后把视频发给客户。"))

    def test_an_unresolved_correction_is_fine(self):
        src = "我们周五交，哦不，下周一交。"
        r = FakeEngine({"structure": src}).structure(src, "fake", 10, [])
        self.assertEqual((r["fell_back"], r["text"]), (False, src))

    def test_a_summary_or_an_answer_falls_back_to_the_text(self):
        src = "先把登录页的文案改一下，然后把注册流程里第三步那个多余的确认弹窗去掉，再把首页的加载动画换成新的，最后把帮助文档重写一下"
        for reply, why in [("改文案、去弹窗、换动画、重写文档。", "shrunk"), ("好的，我来帮你安排：" + src, "chatty")]:
            r = FakeEngine({"structure": reply}).structure(src, "fake", 10, [])
            self.assertEqual((r["fell_back"], r["reason"], r["text"]), (True, why, src), reply)

    def test_short_text_is_left_alone(self):
        e = FakeEngine({"structure": "x"})
        self.assertEqual(e.structure("好的", "fake", 10, [])["reason"], "short")
        self.assertEqual(e.asked, [])

    def test_two_cached_prefixes(self):
        light = polish.messages("你好")
        struct = polish.messages("你好", mode="structure")
        self.assertNotEqual(light[0]["content"], struct[0]["content"])
        self.assertEqual(len(struct), 2 + 2 * len(polish.STRUCTURE_EXAMPLES))
        self.assertEqual(polish.Engine.MODES, ("light", "structure"))


class Echo(unittest.TestCase):
    """A sliding window's polish repeated the text so far in front of the new piece (the guard's `copied`, the
    transcript typed with no marks at the pauses): the repetition goes before the guard."""

    def test_strip(self):
        before = "明天要做三件事，第一，把测试全部跑完，"
        self.assertEqual(polish.strip_echo("明天要做三件事，第一，把测试全部跑完，第二，把文档更新一下。", before, "第二把文档更新一下"),
                         ("第二，把文档更新一下。", 16))
        # near-exact: re-punctuated
        self.assertEqual(polish.strip_echo("明天要做三件事：第一，把测试全部跑完；第二，把文档更新一下。", before, "第二把文档更新一下")[0],
                         "第二，把文档更新一下。")
        self.assertEqual(polish.strip_echo("For the release, we need three things. First, run all the tests. Second, update the docs.",
                                           "For the release, we need three things. First, run all the tests,",
                                           "second update the docs")[0], "Second, update the docs.")
        # only the tail it repeated: an echo of the context ends where the context ends
        self.assertEqual(polish.strip_echo("明天要做三件事，第一把测试全部跑完。", "明天要做三件事，", "第一把测试全部跑完"),
                         ("第一把测试全部跑完。", 7))

    def test_words_said_again_stay(self):
        # the speaker did say them again
        self.assertEqual(polish.strip_echo("第一，把测试全部跑完。", "第一，", "第一把测试全部跑完"), ("第一，把测试全部跑完。", 0))
        self.assertEqual(polish.strip_echo("我们明天去公园。", "我们明天", "我们明天去公园"), ("我们明天去公园。", 0))
        self.assertEqual(polish.strip_echo("第二，把文档更新一下。", "", "第二把文档更新一下"), ("第二，把文档更新一下。", 0))
        # a single unit is never an echo
        self.assertEqual(polish.strip_echo("好，走吧。", "我说好", "好走吧"), ("好，走吧。", 0))

    def test_engine_strips_it_before_the_guard(self):
        e = FakeEngine("明天要做三件事，第一，把测试全部跑完，第二，把文档更新一下。")
        r = e.polish("第二把文档更新一下", "fake", 3, [], {"dictated": "明天要做三件事，第一，把测试全部跑完，"})
        self.assertEqual((r["text"], r["fell_back"], r["echo"]), ("第二，把文档更新一下。", False, 16))

    def test_the_text_so_far_is_the_turn_before(self):
        m = polish.messages("第二把文档更新一下", None, {"dictated": "明天要做三件事，第一，把测试全部跑完，", "title": "Notes"})
        self.assertEqual([x["role"] for x in m[-3:]], ["assistant", "assistant", "user"][:0] + ["user", "assistant", "user"])
        self.assertEqual(m[-3]["content"], "明天要做三件事，第一，把测试全部跑完，")
        self.assertEqual(m[-2]["content"], "明天要做三件事，第一，把测试全部跑完，")
        self.assertEqual(m[-1]["content"], "第二把文档更新一下")       # a title alone is no "Near the cursor" line
        # only its end, from a clause start
        long = "，".join(f"第{i}件事做完了" for i in range(40))
        tail = polish.dictated_tail(long)
        self.assertLessEqual(len(tail), polish.DICTATED_CHARS)
        self.assertTrue(long.endswith(tail) and tail.startswith("第"))
        # the guard still accepts its words and refuses a copy of them (`copied`)
        self.assertIn("跑完", polish.context_all({"dictated": "把测试全部跑完"}))

    def test_stitch_guard_types_a_fall_back_as_said(self):
        g = polish.stitch_guard("把这个，不对，这两个拿到那一边去", "当然可以！", None, [], None, "把这个，不对，这两个拿到那一边去")
        self.assertFalse(g["pass"])
        self.assertEqual(g["fallback_text"], "把这个，不对，这两个拿到那一边去")


class RequestNotes(unittest.TestCase):
    """What the request tells the model about this dictation (v0.9 dogfood: "I think The new layout is fine", and
    "Get status and then run the tests again." typed into Terminal)."""

    def test_continuing_a_sentence_is_said(self):
        self.assertTrue(polish.continues_sentence({"before": "I think "}))
        self.assertTrue(polish.continues_sentence({"before": "我觉得"}))
        self.assertFalse(polish.continues_sentence({"before": "Done. "}))
        self.assertFalse(polish.continues_sentence({"before": "他说：“好的。”"}))
        self.assertFalse(polish.continues_sentence({"before": "first line\n"}))
        self.assertFalse(polish.continues_sentence({"before": ""}))
        self.assertFalse(polish.continues_sentence(None))
        m = polish.user_message("the new layout is fine", None, {"before": "I think "})
        self.assertIn("continues the sentence before the cursor", m)
        self.assertNotIn("continues", polish.user_message("the new layout is fine", None, {"before": "Done. "}))

    def test_a_one_line_field_asks_for_a_value(self):
        m = polish.user_message("谷歌邮箱。", None, {"before": "", "field": "line"})
        self.assertIn("one-line field: a value, not a sentence", m)
        self.assertIn("one-line field", polish.user_message("鹈鹕骑自行车", None, {"field": "search"}))
        self.assertNotIn("one-line", polish.user_message("还有些问题。", None, {"before": "", "field": ""}))

    def test_a_terminal_says_a_command_stays_a_command(self):
        m = polish.user_message("get status", None, None, "terminal")
        self.assertIn("terminal", m)
        self.assertTrue(m.endswith("Dictation (typed into a terminal: when it is a shell command (git status, npm test), write the "
                                   "command, in lower case with no full stop; anything else is an ordinary sentence, tidied as "
                                   "usual): get status"))
        self.assertEqual(polish.user_message("get status", None, None), "get status")


class CasedEngine(FakeEngine):
    """A scripted model that also answers the case question: `scores` maps a word to its log-probability."""

    def __init__(self, reply, scores):
        super().__init__(reply)
        self.scores, self.scored = scores, []

    def continuation_scores(self, before, words):
        self.scored.append((before, list(words)))
        return [self.scores[w] for w in words]


class SentenceCase(unittest.TestCase):
    """v0.9 dogfood: "I think ▮" + "the new layout is fine" was typed "I think The new layout is fine." — the speech
    model capitalises every piece and the 2B polish model ignored the note. The model is asked as a language model
    which form is likelier after the text before; a name keeps its capital."""

    def test_only_a_word_written_like_a_sentence_start_is_a_candidate(self):
        self.assertEqual(polish.case_candidate("The new layout").group(1), "The")
        self.assertEqual(polish.case_candidate("Let's go").group(1), "Let's")
        for t in ("I think so", "I'm in", "iOS 18 ships", "GitHub is down", "API keys", "the new layout", "这个 feature",
                  "3 things"):
            self.assertIsNone(polish.case_candidate(t), t)

    def test_stops_mid_sentence_is_punctuation_only(self):
        self.assertTrue(polish.stops_mid_sentence("I think "))
        self.assertTrue(polish.stops_mid_sentence("so,"))
        for t in ("Done. ", "好的。", "first line\n", "", None, "他说：“好的。”"):
            self.assertFalse(polish.stops_mid_sentence(t), t)

    def test_a_sentence_capital_goes_and_the_model_was_asked(self):
        e = CasedEngine("The new layout is fine.", {"The": -11.5, "the": -2.3})
        r = e.polish("the new layout is fine", "fake", 3, [], {"before": "I think "})
        self.assertEqual(r["text"], "the new layout is fine.")
        self.assertEqual((r["case"]["word"], r["case"]["lower"], r["case"]["margin"]), ("The", True, 9.2))
        self.assertEqual(e.scored, [("I think", ["The", "the"])])
        # the speech model's own capital, which polish kept, goes the same way
        r = CasedEngine("The new layout is fine.", {"The": -11.5, "the": -2.3}).polish(
            "The new layout is fine", "fake", 3, [], {"before": "I think "})
        self.assertEqual(r["text"], "the new layout is fine.")

    def test_a_name_keeps_its_capital(self):
        e = CasedEngine("Thursday after the review.", {"Thursday": -5.4, "thursday": -14.8})
        r = e.polish("Thursday after the review", "fake", 3, [], {"before": "Let's meet on "})
        self.assertEqual((r["text"], r["case"]["lower"]), ("Thursday after the review.", False))
        # close: kept as written (a product name the model hasn't seen scores ~1.3 the other way)
        r = CasedEngine("Blurt app is great.", {"Blurt": -23.5, "blurt": -22.3}).polish(
            "Blurt app is great", "fake", 3, [], {"before": "the "})
        self.assertEqual(r["text"], "Blurt app is great.")

    def test_a_word_of_the_users_list_is_not_asked(self):
        e = CasedEngine("Linear has it.", {"Linear": -30.0, "linear": -1.0})
        r = e.polish("Linear has it", "fake", 3, [{"term": "Linear"}], {"before": "we use "})
        self.assertEqual(r["text"], "Linear has it.")
        self.assertTrue(r["case"]["listed"])
        self.assertEqual(e.scored, [])

    def test_nothing_is_asked_after_a_sentence_end_or_without_context(self):
        for ctx in ({"before": "Done. "}, {"before": ""}, None, "a window title"):
            e = CasedEngine("The new layout is fine.", {"The": -11.5, "the": -2.3})
            r = e.polish("the new layout is fine", "fake", 3, [], ctx)
            self.assertEqual(r["text"], "The new layout is fine.", ctx)
            self.assertNotIn("case", r)
            self.assertEqual(e.scored, [])

    def test_the_text_so_far_of_a_streamed_dictation_counts(self):
        e = CasedEngine("It broke again.", {"It": -19.3, "it": -16.2})
        r = e.polish("it broke again", "fake", 3, [], {"before": "", "dictated": "I opened the settings and then"})
        self.assertEqual(r["text"], "it broke again.")

    def test_a_short_reply_is_cased_only_by_a_loaded_model(self):
        e = CasedEngine("", {"Fine": -21.4, "fine": -15.0})
        res = {"text": "Fine.", "reason": "short"}
        self.assertEqual(e.cased(res, {"before": "I think "}, []), res)          # nothing loaded: as it is
        e.model = object()
        self.assertEqual(e.cased(res, {"before": "I think "}, [])["text"], "fine.")
        e.preloading = True                                                        # never behind the preload
        self.assertEqual(e.cased(res, {"before": "I think "}, [])["text"], "Fine.")

    def test_a_failed_case_check_leaves_the_text(self):
        class Broken(FakeEngine):
            def continuation_scores(self, before, words):
                raise RuntimeError("no stream")
        e = Broken("The new layout is fine.")
        with contextlib.redirect_stderr(io.StringIO()):
            r = e.polish("the new layout is fine", "fake", 3, [], {"before": "I think "})
        self.assertEqual(r["text"], "The new layout is fine.")

    def test_a_structured_list_is_left_alone(self):
        e = CasedEngine({"structure": "Two things:\n1. Tests\n2. Docs"}, {"Two": -20.0, "two": -1.0})
        r = e.structure("two things first tests second docs", "fake", 10, [], {"before": "I think "})
        self.assertTrue(r["list"])
        self.assertTrue(r["text"].startswith("Two things"))
        self.assertEqual(e.scored, [])


class ServeWhileLoading(unittest.TestCase):
    """polish.py serve loads its model beside the loop (v0.9 dogfood: after the 10-minute idle exit, a one-word take
    waited ~2 s in the listen backlog for a model load, then was answered "short" in 0 ms — counted as polish time)."""

    class Slow(polish.Engine):
        loading = 1.5
        threads: set = set()

        def _load_now(self, model_id=None):
            self.threads.add(threading.current_thread().name)
            if self.model is None:
                time.sleep(self.loading)
            self.model, self.model_id = object(), model_id or "fake"
            return self

        def _generate_now(self, text, deadline, terms=None, context=None, mode="light", variant=None):
            self.threads.add(threading.current_thread().name)
            return text + "。", False

    def call(self, req, timeout=10):
        return polish._server_call(req, timeout)

    def test_what_needs_no_model_is_answered_at_once_and_a_wait_is_load_time(self):
        # throttle() would lower the whole test runner's priority (and with it pytest's own output was lost)
        saved = (polish.Engine, polish.ensure_mlx, polish.throttle)
        polish.Engine, polish.ensure_mlx, polish.throttle = self.Slow, (lambda: None), (lambda _p=None, serve=False: {})
        args = argparse.Namespace(preload=True, model_id="fake", priority=None, idle=600, exit_after=1800, parent=None)
        th = threading.Thread(target=lambda: polish.cmd_serve(args), daemon=True)
        try:
            with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                th.start()
                deadline = time.time() + 5
                while not polish.SERVE_FILE.exists() and time.time() < deadline:
                    time.sleep(0.02)
                t0 = time.time()
                self.assertTrue(self.call({"cmd": "ping"})["ok"])
                short = self.call({"cmd": "polish", "text": "OK", "vocab": []})
                self.assertEqual((short["reason"], short["text"]), ("short", "OK"))
                self.assertTrue(self.call({"cmd": "load"})["loading"])           # the key-down's warm-up: no wait
                case = self.call({"cmd": "case", "text": "Fine.", "context": {"before": "I think "}, "vocab": []})
                self.assertEqual((case["text"], case["loaded"]), ("Fine.", False))  # the case: never behind the load
                self.assertLess(time.time() - t0, 0.8)                           # none of it waited for the model
                full = self.call({"cmd": "polish", "text": "我们下午三点开会讨论一下", "vocab": []})
                self.assertFalse(full["fell_back"])
                self.assertGreater(full["load_ms"], 400)                         # the wait for the preload is load time
                # the load and the generation on the model's one thread (MLX streams belong to the thread that made
                # them: a preload on another thread failed every request with "no Stream(gpu, 1) in current thread")
                self.assertEqual(len(self.Slow.threads), 1)
                self.assertTrue(next(iter(self.Slow.threads)).startswith(polish.Engine.THREAD))
                self.call({"cmd": "exit"})
                th.join(5)
        finally:
            polish.Engine, polish.ensure_mlx, polish.throttle = saved
        self.assertFalse(polish.SERVE_FILE.exists())


class Priority(unittest.TestCase):
    """The warm server is what someone waits for after key-up (2026-11-26: at utility on a Mac whose cores were busy,
    130 characters took 10–21 s to polish against 1–3 s)."""

    def level(self, config=None, **kw):
        import transcribe
        seen = []
        saved = (transcribe.apply_priority, polish.dictation_config)
        transcribe.apply_priority, polish.dictation_config = (lambda lv: seen.append(lv) or {}), (lambda: config or {})
        try:
            with mock.patch.dict(os.environ):       # throttle() sets the thread caps
                polish.throttle(**kw)
        finally:
            transcribe.apply_priority, polish.dictation_config = saved
        return seen[0]

    def test_serve_runs_at_the_speech_servers_priority(self):
        import transcribe
        self.assertEqual(self.level(serve=True), transcribe.limits()["priority"]["note"])
        self.assertEqual(self.level(serve=True), "user-initiated")

    def test_run_and_eval_stay_at_utility(self):
        self.assertEqual(self.level(), "utility")

    def test_the_setting_and_the_flag_win(self):
        self.assertEqual(self.level({"polish_priority": "utility"}, serve=True), "utility")
        self.assertEqual(self.level({"polish_priority": "utility"}, priority="default", serve=True), "default")


if __name__ == "__main__":
    unittest.main()


class FormattingAndContext(unittest.TestCase):
    """v1.0.2, from the user's real takes: numbers and spelled-out letters written as a writer would (same value),
    and the text before the cursor shown as the turn before — inline, the model rewrote it instead of the dictation."""

    def test_spelled_letters_count_as_the_word(self):
        self.assertEqual(polish.units("直接用 C L I"), ["直", "接", "用", "cli"])
        self.assertIsNone(polish.guard("直接用 C L I。", "直接用 CLI。")["reason"])
        self.assertIsNone(polish.guard("我到 H T M L 里面去 review", "我到 HTML 里面去 review。")["reason"])

    def test_digits_with_the_same_value_stay_and_another_value_goes_back(self):
        for raw, out in [("预算大概是一点二万，或者再多一点", "预算大概是 1.2 万，或者再多一点。"),
                         ("过去四十八小时的服务", "过去 48 小时的服务。"), ("非拟物三D的版本", "非拟物 3D 的版本。"),
                         ("开源神器五点六K Star", "开源神器 5.6K Star。"), ("有一万多的阅读", "有 1 万多的阅读。")]:
            self.assertEqual(polish.repair(raw, out), (out, []), raw)
        self.assertEqual(polish.repair("预算大概是一点二万", "预算大概是 1.5 万。")[0], "预算大概是一点二万。")
        self.assertTrue(polish.same_number("一点二万", "1.2万"))
        self.assertFalse(polish.same_number("一点二万", "1.3万"))

    def test_the_eval_counts_a_number_kept_in_digits(self):
        self.assertEqual(polish.in_digits("一点二万，1.2 万，百分之四十五，二点三点一，一万二"), "12000,12000,45%,2.3.1,一万二")
        c = {"input": "x", "reference": "x", "keep": ["一点二万", "两百毫秒"]}
        self.assertTrue(polish.score(c, "大概 1.2 万，200 毫秒")["kept"])
        self.assertFalse(polish.score(c, "大概一万二，200 毫秒")["kept"])

    def test_the_prompt_asks_for_digits_and_joined_letters(self):
        self.assertIn("48 小时", polish.SYSTEM)
        self.assertIn("C L I → CLI", polish.SYSTEM)
        self.assertNotIn("三十 stays 三十", polish.SYSTEM)

    def test_the_text_before_the_cursor_is_the_turn_before(self):
        ctx = {"before": "我们下午开会讨论一下这个方案。", "after": "", "app": "Lark"}
        m = polish.messages("空中云汇", [], ctx)
        self.assertEqual(m[-3:-1], [{"role": "user", "content": "我们下午开会讨论一下这个方案。"},
                                    {"role": "assistant", "content": "我们下午开会讨论一下这个方案。"}])
        self.assertEqual(m[-1]["content"], "空中云汇")               # no inline context line
        m = polish.messages("空中云汇", [], {**ctx, "after": "谢谢。"})
        self.assertIn("Near the cursor: ▮ 谢谢。", m[-1]["content"])
        self.assertNotIn("开会", m[-1]["content"])
        both = polish.messages("新的一句", [], {**ctx, "dictated": "刚才说的"})
        self.assertEqual(both[-3]["content"], "我们下午开会讨论一下这个方案。 刚才说的")

    def test_a_polish_that_followed_the_context_is_tried_once_without_it(self):
        def reply(_text):
            reply.n += 1
            return "会议改到明天下午三点，大家记得参加。" if reply.n == 1 else "空中云汇。"   # it wrote on from the context
        reply.n = 0
        e = FakeEngine(reply)
        r = e.polish("空中云汇", "fake", 3, [], {"before": "我们下午开会讨论一下这个方案。"})
        self.assertEqual((r["text"], r["fell_back"], r.get("retried")), ("空中云汇。", False, "grew"))
        self.assertEqual(len(e.asked), 2)
        self.assertEqual(e.asked[1][1][-1]["content"], "空中云汇")


class Names(unittest.TestCase):
    """`names`: which of the user's fixes put a name right, and the whole name (dictation.md §Auto-learn). Asked of the cloud
    model only; its answer is held against the sentence, so the list never gets a word the user didn't write."""

    def name(self, before, fixed, after, heard, answer):
        import polish_cloud
        return polish_cloud.whole_name({"before": before, "fixed": fixed, "after": after, "heard": heard}, answer)

    def test_the_name_is_taken_whole_from_the_sentence(self):
        self.assertEqual(self.name("接入", "云帆支", "付，先看", "云翻支", "云帆支付"), {"heard": "云翻支付", "fixed": "云帆支付"})
        self.assertEqual(self.name("直接", "叫小禾", "处理", "叫小何", "小禾"), {"heard": "小何", "fixed": "小禾"})
        self.assertEqual(self.name("去", "找沈亦", "舟要数据", "找沈一", "沈亦舟"), {"heard": "沈一舟", "fixed": "沈亦舟"})
        self.assertEqual(self.name("传到 ", "Grafana", " 上", "格拉法纳", "“Grafana”。"), {"heard": "格拉法纳", "fixed": "Grafana"})
        self.assertEqual(self.name("就像 ", "Yann lecun", " 说的", "杨乐坤", "Yann LeCun")["fixed"], "Yann LeCun")

    def test_nothing_the_user_did_not_write_there(self):
        self.assertIsNone(self.name("你", "派子", "个任务", "派几", "none"))
        self.assertIsNone(self.name("你", "派子", "个任务", "派几", ""))
        self.assertIsNone(self.name("改", "成乐昆", "说得对", "成乐坤", "杨立昆"))            # not in the text
        self.assertIsNone(self.name("GitLab 上的", "以便", "查", "一边", "GitLab"))            # in it, but not what was fixed
        self.assertIsNone(self.name("", "以便", "后面查", "一边", "The fix is an ordinary word, so none."))
        self.assertIsNone(self.name("给", "她", "看", "他", "她"))                             # one character is no name

    def test_one_question_a_fix_and_only_to_the_cloud(self):
        import polish_cloud
        with self.assertRaises(polish.Fail):
            polish.Engine.names([{"fixed": "Qoder"}])
        asked = []

        def answer(_cfg, msgs, *_a, **_k):
            asked.append(msgs[-1]["content"])
            return {"text": "Qoder" if "Qoder" in msgs[-1]["content"] else "none"}
        items = [{"heard": "Coder", "fixed": "Qoder", "before": "用 ", "after": " 写"}, {"heard": "派几", "fixed": "派子", "before": "", "after": "个"}]
        with mock.patch.object(polish_cloud, "settings", return_value={}), mock.patch.object(polish_cloud, "complete", side_effect=answer):
            r = polish.ask(polish.Engine(), {"cmd": "names", "items": items, "cloud": {"provider": "x"}})
        self.assertEqual(r["names"], [{"heard": "Coder", "fixed": "Qoder"}, None])
        self.assertIn("before: Coder\n用 【Qoder】 写", asked)
        self.assertIn("names", polish.ASKS)

    def test_the_examples_follow_the_rules_they_teach(self):
        import re
        import polish_cloud
        for q, a in polish_cloud.NAME_EXAMPLES:
            heard, b, f, t = re.fullmatch(r"before: (.*)\n(.*)【(.*)】(.*)", q).groups()
            self.assertEqual((self.name(b, f, t, heard, a) or {}).get("fixed"), None if a == "none" else a)


class Translate(unittest.TestCase):
    """The one translate prompt (⌥⇧T and dictation's translate mode): the new parameters are opt-in, and without them
    the prompt and the message are what ⌥⇧T has always sent."""

    def test_the_prompt_without_options_is_unchanged(self):
        base = polish.translate_system("auto")
        self.assertIn("If the text is mostly Simplified Chinese, translate it into English", base)
        self.assertNotIn("hesitations", base)            # a 嗯嗯 in a screenshot of a chat is content
        self.assertNotIn("Words:", base)
        self.assertEqual(polish.translate_system("auto"), polish.translate_system("auto", terms=False, spoken=False))
        self.assertEqual(polish.translate_messages("你好", "auto"),
                         [{"role": "system", "content": base}, {"role": "user", "content": "你好"}])

    def test_speech_drops_fillers_only_when_asked(self):
        self.assertIn("hesitations", polish.translate_system("en", spoken=True))
        self.assertIn("Translate it into English.", polish.translate_system("en", spoken=True))
        self.assertIn("Translate it into Simplified Chinese (简体中文). Write the whole answer in Simplified Chinese", polish.translate_system("zh"))
        self.assertIn("Translate it into Japanese (日本語).", polish.translate_system("ja"))

    def test_words_go_in_a_line_of_their_own(self):
        m = polish.translate_messages("用 tmux 跑一下", "en", ["tmux"])
        self.assertIn('"Words:"', m[0]["content"])
        self.assertEqual(m[1]["content"], "Words: tmux\nText: 用 tmux 跑一下")
        self.assertEqual(polish.translate_messages("用 tmux 跑一下", "en", [])[1]["content"], "用 tmux 跑一下")

    def test_the_engine_sends_only_the_words_in_the_text(self):
        e = polish.Engine()
        seen = []
        e._ready = lambda res, m: res.update(model="fake")
        e.on_model_thread = lambda fn, text, target, deadline, terms, spoken: (seen.append((target, terms, spoken)) or
                                                                               ("Run it in tmux", False))
        r = e.translate("用 tmux 跑一下", "en", terms=[{"term": "tmux"}, {"term": "Claude Code"}], spoken=True, check=True)
        self.assertEqual(seen, [("en", ["tmux"], True)])
        self.assertEqual((r["text"], r["fell_back"]), ("Run it in tmux", False))
        # auto stays auto (⌥⇧T), unchecked: the model's answer as it is
        r = e.translate("你好", "auto")
        self.assertEqual(seen[-1], ("auto", [], False))
        self.assertNotIn("fell_back", r)

    def test_a_refused_local_answer_types_the_text_as_said(self):
        e = polish.Engine()
        e._ready = lambda res, m: res.update(model="fake")
        e.on_model_thread = lambda *a: ("在本地安装这个版本", False)       # the same language back
        r = e.translate("在本地安装一下这个版本，我来测试一下。", "en", check=True)
        self.assertEqual((r["fell_back"], r["reason"], r["text"]), (True, "untranslated", "在本地安装一下这个版本，我来测试一下。"))
        self.assertEqual(r["translated"], "在本地安装这个版本")


class WrittenFormsFixture(unittest.TestCase):
    """Stage 0a fixture integrity + symbol-aware polish.score()."""

    FIXTURE = ROOT / "tests" / "fixtures" / "dictation_written_forms.jsonl"

    def test_fixture_schema_and_references_pass_score(self):
        rows = [json.loads(ln) for ln in self.FIXTURE.read_text(encoding="utf-8").splitlines() if ln.strip()]
        self.assertGreaterEqual(len(rows), 45)
        ids = set()
        neg = 0
        for c in rows:
            self.assertNotIn(c["id"], ids)
            ids.add(c["id"])
            s = polish.score(c, c["reference"])
            self.assertTrue(s["kept"], f"{c['id']}: reference missed keep {s['missing']}")
            self.assertTrue(s["dropped_ok"], f"{c['id']}: reference leaked drop {s['leaked']}")
            if "counterexample" in c["tags"]:
                neg += 1
            if c.get("untouched"):
                self.assertTrue(s["untouched_ok"], c["id"])
        self.assertGreaterEqual(neg, 6)

    def test_fixture_eval_words_do_not_appear_in_any_prompt(self):
        import polish_cloud
        prompts = "\n".join([
            polish.SYSTEM, polish.SYSTEM_STRUCTURE, polish.SYSTEM_ORGANIZE,
            str(polish.EXAMPLES), str(polish.STRUCTURE_EXAMPLES), str(polish.ORGANIZE_EXAMPLES),
            polish_cloud.WRITTEN_FORMS, polish_cloud.LIGHT, str(polish_cloud.EXAMPLES),
        ]).lower()
        for word in ("squirrel", "paste", "redis", "anti", "https", "vps", "ssl", "spotlight", "superlight"):
            self.assertNotIn(word, prompts, f"fixture word {word!r} leaked into prompt")

    def test_symbol_aware_score_catches_unformatted_and_false_conversions(self):
        cmd_case = {"input": "先执行一下 slash ask", "reference": "先执行一下 /ask。",
                    "keep": ["/ask"], "drop": ["slash"]}
        self.assertFalse(polish.score(cmd_case, "先执行一下 slash ask。")["kept"])
        self.assertTrue(polish.score(cmd_case, "先执行一下 /ask。")["kept"])
        neg_case = {"input": "文档里这个斜杠是什么意思？", "reference": "文档里这个斜杠是什么意思？",
                    "keep": ["斜杠"], "drop": ["/"], "untouched": True}
        self.assertFalse(polish.score(neg_case, "文档里这个 / 是什么意思？")["dropped_ok"])
        self.assertTrue(polish.score(neg_case, "文档里这个斜杠是什么意思？")["dropped_ok"])


class UnspokenTermsGuard(unittest.TestCase):
    """Stage 3: mechanical unspoken-terms guard blocks hallucinated vocab/app/title names while keeping real fixes."""

    def test_unspoken_terms_fixture(self):
        path = Path(__file__).parent / "fixtures" / "polish_unspoken_terms.jsonl"
        cases = [json.loads(ln) for ln in path.read_text(encoding="utf-8").splitlines() if ln.strip()]
        self.assertGreaterEqual(len(cases), 30)
        for c in cases:
            with self.subTest(id=c["id"]):
                terms = polish.vocab.normalize(c.get("terms") or [])
                fixed, rev = polish.unspoken_terms(c["raw"], c["out"], terms, c.get("context"), c.get("second"))
                self.assertEqual(sorted(rev), sorted(c["expect_reverted"]), f"{c['id']}: {fixed!r}")
                if c.get("expect_contains"):
                    self.assertIn(c["expect_contains"], fixed, f"{c['id']}: {fixed!r}")
                for bad in c.get("expect_absent") or []:
                    self.assertNotIn(bad, fixed, f"{c['id']}: {fixed!r}")

    def test_repair_does_not_blindly_allow_unspoken_vocab_replacement(self):
        # Replacing a 5-unit spoken phrase with an unrelated allowed vocab term ("Claude") is no longer blindly kept
        raw = "我在这台机器里面查了一下记录"
        out = "我在 Claude 里面查了一下记录"
        fixed, spans = polish.repair(raw, out, allowed={"claude"})
        self.assertTrue(spans)
        self.assertNotIn("Claude", fixed)
        # Replacing a phonetically matching CJK transliteration ("迪普西克" -> "DeepSeek") IS kept
        fixed2, spans2 = polish.repair("我用迪普西克跑了测试", "我用 DeepSeek 跑了测试", allowed={"deepseek"})
        self.assertEqual(spans2, [])
        self.assertEqual(fixed2, "我用 DeepSeek 跑了测试")

    def test_false_corrections_fixture_produces_zero_unspoken_reverts_when_kept_as_said(self):
        path = Path(__file__).parent / "fixtures" / "dictation_false_corrections.jsonl"
        rows = [json.loads(ln) for ln in path.read_text(encoding="utf-8").splitlines() if ln.strip()]
        terms = polish.vocab.normalize(["Claude", "Claude Code", "Cursor", "Gemini", "DeepSeek", "Codex", "worktree", "blurt", "OpenAI"])
        for r in rows:
            fixed, rev = polish.unspoken_terms(r["text"], r["text"], terms)
            self.assertEqual(rev, [])
            self.assertEqual(fixed, r["text"])


class Stage4WrittenFormsAndCloudNumbers(unittest.TestCase):
    def test_same_number_written_forms(self):
        for a, b in [
            ("幺九九点九九", "199.99"),
            ("幺九九点九九", "$199.99"),
            ("一百三十三", "¥133"),
            ("五十", "€50"),
            ("两百", "£200"),
            ("十七点二点一", "17.2.1"),
            ("幺九二点幺六八点幺点幺", "192.168.1.1"),
            ("三点二十", "3:20"),
            ("九点半", "9:30"),
            ("八点整", "8:00"),
            ("七点零五", "7:05"),
            ("百分之六十", "60%"),
        ]:
            self.assertTrue(polish.same_number(a, b), f"{a} vs {b}")
        for a, b in [
            ("幺九九点九九", "99.99"),
            ("幺九九点九九", "$99.99"),
            ("三十", "3"),
            ("三点二十", "15:20"),     # no 12h -> 24h conversion
            ("九点半", "9:20"),
            ("四十二点零五", "42.5"),
        ]:
            self.assertFalse(polish.same_number(a, b), f"{a} vs {b}")

    def test_numbers_only_repair_catches_drift_and_allows_self_correction_and_lists(self):
        # Catches 幺九九点九九 -> 99.99 and V 三十 -> V3
        fixed, spans = polish.repair("订阅费是幺九九点九九美元", "订阅费是 $99.99。", numbers_only=True)
        self.assertTrue(spans and "幺九九点九九" in fixed)
        fixed2, spans2 = polish.repair("把模型切到 V 三十试试", "把模型切到 V3 试试。", numbers_only=True)
        self.assertTrue(spans2 and "三十" in fixed2)
        # Allows valid conversion + self-correction + list numbering + filler removal
        for raw, out in [
            ("嗯那个预算大概是五万，我是说八万块左右", "预算大概是 8 万块左右。"),
            ("订阅费是幺九九点九九美元", "订阅费是 $199.99。"),
            ("我们下午三点二十开会，九点半集合", "我们下午 3:20 开会，9:30 集合。"),
            ("首先做测试，其次写文档", "1. 做测试\n2. 写文档"),
        ]:
            f_, sp_ = polish.repair(raw, out, numbers_only=True)
            self.assertEqual(sp_, [], f"{raw} -> {out} wrongly repaired to {f_}")

    def test_enumeration_fixture_passes_structured_cloud_guard(self):
        path = Path(__file__).parent / "fixtures" / "polish_enumeration.jsonl"
        rows = [json.loads(ln) for ln in path.read_text(encoding="utf-8").splitlines() if ln.strip()]
        self.assertGreaterEqual(len(rows), 6)
        for r in rows:
            g = polish.guard(r["input"], r["reference"], mode="structured", cloud=True)
            self.assertTrue(g["pass"], f"{r['id']}: {g}")
            self.assertGreaterEqual(polish.list_lines(r["reference"]), r["min_list_lines"], r["id"])


class StructureLightPrompt(unittest.TestCase):
    def test_its_end_does_not_take_back_what_light_asks_for(self):
        # "every number as it was said", structure's own closing for a text already tidied, kept 二十集 as 二十集
        p = polish.structure_light_system()
        self.assertNotIn("as it was said", p)
        self.assertNotIn("Everything else stays exactly as said", p)
        self.assertEqual(p.count("Then format it:"), 1)
        for field in ('"Words:"', '"Recent dictations:"', '"Near the cursor:"', '"Corrected before:"'):
            self.assertEqual(p.count(field), 1, field)


class Stage5eOrganizeAndKeptContent(unittest.TestCase):
    def test_organize_examples_and_good_edits_pass_kept_content(self):
        # All 3 few-shot examples in ORGANIZE_EXAMPLES (strip prompt header) pass kept_content
        for q, a in polish.ORGANIZE_EXAMPLES:
            raw = q.split("Dictation: ", 1)[-1]
            kc = polish.kept_content(raw, a, [{"term": "Blender"}, {"term": "OpenRV"}, {"term": "UE"}])
            self.assertTrue(kc["pass"], f"example failed kept_content: {kc}\nraw={raw}\nout={a}")
        # Written forms notation bijection (slash -> /, dot -> ., Command Shift -> ⌘⇧)
        kc_wf = polish.kept_content(
            "终端里跑一下 slash ask，看一下 agents 点 md，按 Command Shift 加 E 导出",
            "终端里跑一下 /ask，看一下 agents.md，按 ⌘⇧E 导出。",
        )
        self.assertTrue(kc_wf["pass"], kc_wf)
        # Phonetic homophone fix (cloud -> Claude) and self-correction on number (两点哦不三点 -> 3:00)
        kc_fix = polish.kept_content(
            "我用 cloud code 测试了一下，下午两点哦不三点开会，预算五万，不对，八万块。",
            "我用 Claude Code 测试了一下，下午 3:00 开会，预算 8 万块。",
            [{"term": "Claude Code"}],
        )
        self.assertTrue(kc_fix["pass"], kc_fix)

    def test_kept_content_rejects_dropped_numbers_terms_and_summaries(self):
        # Dropped number
        r1 = polish.kept_content(
            "明天下午三点开会，另外需要准备五万块预算和两台测试机。",
            "明天下午 3:00 开会，另外需要准备两台测试机。",
        )
        self.assertFalse(r1["pass"])
        self.assertEqual(r1["reason"], "number_lost")
        # Dropped English word in mixed take
        r2 = polish.kept_content(
            "先把 Blender 的模型导出，再放到 OpenRV 里面看序列帧。",
            "先把 Blender 的模型导出，再看序列帧。",
            [{"term": "Blender"}, {"term": "OpenRV"}],
        )
        self.assertFalse(r2["pass"])
        self.assertEqual(r2["reason"], "term_lost")
        # Summarized / dropped prose clauses (no numbers dropped -> caught by bigram_low or shrunk)
        raw_long = (
            "我们这周要把登录流程重新梳理，前端需要支持扫码和手机号登录方式，"
            "后端要把风控限流规则加上去，测试同学负责补全异常断网和弱网环境下的回归用例，"
            "最后周五下午四点前把灰度发布方案发到群里大家评审。"
        )
        summary = "这周梳理登录流程，周五下午 4:00 前发灰度方案评审。"
        r3 = polish.kept_content(raw_long, summary)
        self.assertFalse(r3["pass"])
        self.assertIn(r3["reason"], ("bigram_low", "shrunk"))

    def test_engine_organize_falls_back_to_structured_when_kept_content_fails(self):
        import polish_cloud
        raw = "明天下午三点开会，需要准备五万块预算和两台测试机，记得同步给研发。"
        calls = []

        def fake_complete(cfg, msgs, timeout, max_tokens, allow_empty=False):
            calls.append(msgs[0]["content"][:40])
            if len(calls) == 1:
                # Organize response drops "五万块" -> kept_content rejects -> falls back to cloud structure
                return {"text": "明天下午 3:00 开会，准备两台测试机，记得同步给研发。", "usage": {}, "ms": 50}
            return {"text": "明天下午 3:00 开会，需要准备 5 万块预算和 2 台测试机，记得同步给研发。", "usage": {}, "ms": 40}

        with mock.patch.object(polish_cloud, "complete", side_effect=fake_complete):
            res = polish.Engine().organize(
                raw, cloud={"provider": "deepseek", "key": "test-key"}, local_fallback=False,
            )
        self.assertEqual(len(calls), 2)
        self.assertEqual(res.get("organize_fallback"), "cloud_organize_number_lost")
        self.assertFalse(res.get("fell_back"))
        self.assertIn("5 万", res["text"])


class Stage6ServeConcurrency(unittest.TestCase):
    def test_serve_runs_cloud_requests_in_parallel_and_handles_cloud_warm(self):
        import polish_cloud
        saved = (polish.ensure_mlx, polish.throttle, polish.supported)
        polish.ensure_mlx = lambda: None
        polish.throttle = lambda _p=None, serve=False: {}
        polish.supported = lambda: False

        def slow_complete(cfg, msgs, timeout, max_tokens, allow_empty=False):
            time.sleep(0.3)
            return {"text": "好的，收到。", "usage": {}, "ms": 300,
                    "timing": {"connect_ms": 0, "ttfb_ms": 295, "total_ms": 300, "reused": True}}

        args = argparse.Namespace(preload=False, model_id=None, priority=None, idle=600, exit_after=1800, parent=None)
        th = threading.Thread(target=lambda: polish.cmd_serve(args), daemon=True)
        try:
            with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()), \
                 mock.patch.object(polish_cloud, "complete", side_effect=slow_complete), \
                 mock.patch.object(polish_cloud, "warm", return_value={"ok": True, "reused": False, "ms": 12}):
                th.start()
                deadline = time.time() + 5
                while not polish.SERVE_FILE.exists() and time.time() < deadline:
                    time.sleep(0.02)
                warm_r = polish._server_call({"cmd": "cloud_warm", "cloud": {"provider": "deepseek", "key": "k"}}, 5)
                self.assertTrue(warm_r and warm_r.get("ok"))
                cloud_cfg = {"provider": "deepseek", "key": "k"}
                results = []
                t0 = time.perf_counter()
                t1 = threading.Thread(target=lambda: results.append(
                    polish._server_call({"cmd": "polish", "text": "嗯好的收到", "vocab": [], "cloud": cloud_cfg,
                                         "local_fallback": False}, 5)))
                t2 = threading.Thread(target=lambda: results.append(
                    polish._server_call({"cmd": "structure", "text": "嗯好的收到", "vocab": [], "cloud": cloud_cfg,
                                         "local_fallback": False, "light": True}, 5)))
                t1.start(); t2.start(); t1.join(); t2.join()
                elapsed = time.perf_counter() - t0
                self.assertEqual(len(results), 2)
                self.assertTrue(all(r and r.get("ok") and not r.get("fell_back") for r in results), results)
                self.assertLess(elapsed, 0.52, f"cloud polish + structure serialized ({elapsed:.3f}s)")
                polish._server_call({"cmd": "exit"}, 5)
                th.join(5)
        finally:
            polish.ensure_mlx, polish.throttle, polish.supported = saved
        self.assertFalse(polish.SERVE_FILE.exists())


class SavedInfoAnswers(unittest.TestCase):
    """polish.py `saved`: who is asked, and how long it takes (the app waits 2 s)."""
    ITEMS = [{"before": "寄到", "name": "公司地址", "after": "，电话留手机号"}, {"before": "寄到公司地址，电话留", "name": "手机号", "after": ""}]
    CLOUD = {"provider": "deepseek", "key": "k"}

    def ask(self, complete, model=None, cloud=CLOUD):
        import polish_cloud
        eng = polish.Engine()
        eng.model = model
        with mock.patch.object(polish, "selected", return_value="local"), mock.patch.object(eng, "load") as load, \
             mock.patch.object(eng, "_insert_margin", return_value=1.0), mock.patch.object(polish_cloud, "complete", side_effect=complete):
            return eng.saved(self.ITEMS, cloud), load

    def test_a_service_is_asked_rather_than_a_model_that_would_have_to_load(self):
        insert = lambda *a, **k: {"text": "insert"}  # noqa: E731
        res, load = self.ask(insert)
        self.assertEqual((res["insert"], res.get("cloud")), ([True, True], True))
        load.assert_not_called()
        for kw in ({"model": object()}, {"cloud": None}):      # in memory, or nobody else to ask
            res, load = self.ask(insert, **kw)
            self.assertEqual((res["insert"], res.get("cloud")), ([True, True], None))
            load.assert_called_once()

    def test_every_name_at_once_and_one_without_an_answer_stays(self):
        import polish_cloud
        both = threading.Barrier(2, timeout=5)      # broken when they are asked one after the other

        def one_fails(cfg, msgs, *a, **k):
            both.wait()
            if msgs[-1]["content"] == polish.saved_message(self.ITEMS[0]):
                raise polish_cloud.CloudError("slow", "timeout")
            return {"text": "insert"}
        self.assertEqual(self.ask(one_fails)[0]["insert"], [False, True])
        with self.assertRaises(polish_cloud.CloudError):
            self.ask(mock.Mock(side_effect=polish_cloud.CloudError("no", "auth")))


class ReviewFixesRegression(unittest.TestCase):
    """Regression coverage for all P0/P1/P2 findings from the holistic code review."""

    def test_p0_2_numbers_only_repair_preserves_dates_ranges_ratios_and_colloquial_numbers(self):
        # All valid written forms must pass repair(numbers_only=True) untouched (0 false reverts)
        valid_pairs = [
            ("日期是二零二六年十二月三号", "日期是 2026-12-03。"),
            ("大概十到二十个人", "大概 10-20 个人。"),
            ("下午三点到五点开会", "下午 3:00-5:00 开会。"),
            ("早上九点半到十点半", "早上 9:30-10:30。"),
            ("端口是八零八零和八零八一", "端口是 8080/8081。"),
            ("完成了三分之一", "完成了 1/3。"),
            ("预算大概五千到八千元", "预算大概 ¥5000-8000。"),
            ("比例是一比二", "比例是 1:2。"),
            ("耗时两分十八秒", "耗时 2:18。"),
            ("预算大概一万二", "预算大概 12000。"),
            ("大概两千五百块", "大概 2500 块。"),
            ("下午三点一刻开会", "下午 3:15 开会。"),
            ("下午三点三刻集合", "下午 3:45 集合。"),
            ("支持 H 点二六四和 H 点二六五编码", "支持 H.264 和 H.265 编码。"),
        ]
        for raw, out in valid_pairs:
            fixed, spans = polish.repair(raw, out, numbers_only=True)
            self.assertEqual(spans, [], f"{raw} -> {out} wrongly repaired to {fixed!r}")
            self.assertEqual(fixed, out)
        # Real drift on currency must NOT leave a stray "$" behind
        fixed, spans = polish.repair("订阅费是幺九九点九九美元", "订阅费是 $99.99。", numbers_only=True)
        self.assertTrue(spans)
        self.assertNotIn("$", fixed)
        self.assertIn("幺九九点九九", fixed)

    def test_p0_3_unspoken_terms_handles_alphanumeric_terms_and_blocks_single_char_acronym_false_neg(self):
        # Alphanumeric terms whose Chinese digits match spoken form must NOT be falsely reverted
        alnum_cases = [
            ("用 GPT 四跑一下", "用 GPT-4 跑一下。", ["GPT-4"]),
            ("任务编号 B A 十二", "任务编号 BA-12。", ["BA-12"]),
            ("部署到 K 八 S 上", "部署到 K8s 上。", ["K8s"]),
            ("换成 Qwen 三模型", "换成 Qwen3 模型。", ["Qwen3"]),
            ("试试 Qwen 三点五", "试试 Qwen3.5。", ["Qwen3.5"]),
            ("切到 V 三十版本", "切到 V30 版本。", ["V30"]),
            ("这台 M 四 Max 很快", "这台 M4 Max 很快。", ["M4 Max"]),
            ("升级到 iOS 十八", "升级到 iOS 18。", ["iOS 18"]),
        ]
        for raw, out, ts in alnum_cases:
            fixed, rev = polish.unspoken_terms(raw, out, polish.vocab.normalize(ts))
            self.assertEqual(rev, [], f"{raw} -> {out} falsely reverted {rev} -> {fixed!r}")
        # Single CJK char "又" must NOT phonetically match English acronym "UE"
        fixed, rev = polish.unspoken_terms("我又去买了个电脑", "我 UE 去买了个电脑", polish.vocab.normalize(["UE"]))
        self.assertEqual(rev, ["UE"])
        self.assertNotIn("UE", fixed)
        # Spaced multi-word form spoken earlier ("anti gravity") allows joined "antigravity" anywhere in take
        fixed_ag, rev_ag = polish.unspoken_terms(
            "我打 anti gravity 的时候，可以把第一个列为 anti 吗？",
            "我打 antigravity 的时候，可以把第一个列为 antigravity 吗？",
            polish.vocab.normalize(["Antigravity"]),
        )
        self.assertEqual(rev_ag, [], fixed_ag)

    def test_p0_5_cloud_fallback_retries_auth_and_honors_light_timeout(self):
        import polish_cloud
        seen_timeouts = []

        def fake_complete(cfg, msgs, timeout, max_tokens, allow_empty=False):
            seen_timeouts.append((cfg["provider"], round(timeout, 2)))
            if cfg["provider"] == "deepseek":
                raise polish_cloud.CloudError("bad key", "auth")
            return {"text": "好的，收到。", "usage": {}, "ms": 40}

        cloud = {
            "provider": "deepseek", "key": "bad",
            "fallbacks": [{"provider": "dashscope", "key": "good", "model": "qwen-flash"}],
        }
        with mock.patch.object(polish_cloud, "complete", side_effect=fake_complete):
            r = polish.cloud_polish("嗯好的收到", [], None, None, cloud, timeout=2.0)
        self.assertIsNotNone(r)
        self.assertEqual(r["text"], "好的，收到。")
        self.assertEqual(seen_timeouts[0][0], "deepseek")
        self.assertEqual(seen_timeouts[1][0], "dashscope")
        # Light fallback timeout must be <= remaining shared 3.5 s deadline (never 8 s!)
        self.assertLessEqual(seen_timeouts[1][1], 3.5)

    def test_p1_2_kept_content_handles_aspect_one_hesitations_and_english_self_correction(self):
        # Aspectual "一下"/"一点"/"一遍" dropped during cleanup must NOT trigger number_lost
        self.assertTrue(polish.kept_content("我去看一下这个文档，再改一点细节，检查一遍。", "我去看这个文档，改些细节，再检查。")["pass"])
        # Spoken English hesitation "um" / "uh" / "ok" dropped, while uppercase "UE" dropped IS caught
        self.assertTrue(polish.kept_content("um 这个功能明天 ok 就可以上线", "这个功能明天就可以上线。")["pass"])
        self.assertFalse(polish.kept_content("明天把 UE 的渲染结果导出来", "明天把渲染结果导出来。")["pass"])
        # English self-correction "POST 不对 PUT" -> "PUT" passes
        self.assertTrue(polish.kept_content("接口用 POST 不对 PUT 来提交数据", "接口用 PUT 提交数据。")["pass"])
        # Colloquial numbers and extra written notation ("plus", "minus", "underscore")
        self.assertTrue(polish.kept_content("预算一万二，按 Command plus K，文件名用 foo underscore bar", "预算 12000，按 ⌘+K，文件名用 foo_bar。")["pass"])

    def test_p1_7_cloud_verdict_allows_vocab_transliteration_si_units_and_filler_runs(self):
        # Transliterated vocab term ("布兰德" -> "Blender") must NOT trigger script_swap
        g1 = polish.guard("打开布兰德看模型", "打开 Blender 看模型。", allowed={"blender"}, cloud=True)
        self.assertTrue(g1["pass"], g1)
        # Spoken unit ("五兆" -> "5MB") must NOT trigger script_swap
        g2 = polish.guard("文件大小五兆左右", "文件大小 5MB 左右。", cloud=True)
        self.assertTrue(g2["pass"], g2)
        # Heavy filler deletion must NOT falsely trigger chatty
        g3 = polish.guard("然后我就是去那个看然后一下这个文档", "我去看一下这个文档。", cloud=True)
        self.assertTrue(g3["pass"], g3)

    def test_taking_a_filler_out_is_no_translation(self):
        # 2026-12-22 to 27: 24 of 380 takes. The second transcript's words were left out of the language check, so 呃 and one
        # English word were all it saw of the sentence
        raw, out = "呃，你帮我看一下这个 Cloud 的订阅什么时候到期", "你帮我看一下这个 Claude 的订阅什么时候到期？"
        said = set(polish.units("你帮我看一下这个 Claude 的订阅什么时候到期"))
        g = polish.guard(raw, out, allowed=said | {"claude"}, cloud=True)
        self.assertTrue(g["pass"], g)
        # a translation is still one, with a second transcript too, and in either direction
        for a, b in (("你帮我看一下这个订阅什么时候到期", "Please check when this subscription expires."),
                     ("please check when this subscription expires", "请看一下这个订阅什么时候到期。")):
            self.assertEqual(polish.guard(a, b, allowed=set(polish.units(a)), cloud=True)["reason"], "script_swap")

    def test_a_short_take_that_was_translated_is_refused(self):
        # one new word, or words that all stand near the cursor: nothing is left of the script that was spoken
        for raw, out, near in (("请继续", "Continue", ""), ("请继续", "Continue", "continue"), ("可以了", "Done", ""),
                               ("嗯，停", "Stop", ""), ("现在开始部署", "Deploy now", "deploy now"), ("Thanks", "谢谢", "谢谢"),
                               ("请把这个文件发给我", "Please send me this file", "please send me this file")):
            with self.subTest(raw=raw, near=near):
                self.assertEqual(polish.guard(raw, out, allowed=set(polish.units(near)), cloud=True)["reason"], "script_swap")

    def test_a_name_that_was_the_whole_take_is_no_translation(self):
        terms = polish.vocab.normalize([{"term": "Claude"}, {"term": "Claude Code"}, {"term": "Blender"},
                                        {"term": "Fable", "sounds_like": ["飞博"]}])
        for raw, out, second in (("克劳德", "Claude", ""), ("可劳德扣的", "Claude Code", ""), ("打开布兰德", "Blender", ""),
                                 ("飞博", "Fable", ""),                              # heard so before (heard_as)
                                 ("起米", "Kimi", "Kimi"),                           # as the second recognizer heard it
                                 ("呃，cloud code", "Claude Code", ""), ("呃 deploy the app", "Deploy the app.", ""),
                                 ("杠杠 help", "--help", "")):
            with self.subTest(raw=raw):
                heard = polish.heard_as(terms, raw, {"second": second})
                allowed = polish.vocab.allowed_units(terms) | set(polish.units(second))
                g = polish.guard(raw, out, allowed, [t["term"] for t in terms], cloud=True, heard=heard)
                self.assertTrue(g["pass"], g)
