"""Cloud polish (scripts/polish_cloud.py, polish.cloud_polish; docs/design/dictation.md §Cloud polish): the request
shapes (OpenAI- and Anthropic-compatible), the errors, the guard's cloud allowance, and the fall-back to the local
model. A fake API on 127.0.0.1: nothing leaves the machine.

  uv run --with pytest pytest tests/test_polish_cloud.py -q
"""
from __future__ import annotations

import io
import json
import re
import sys
import threading
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "skills" / "blurt" / "scripts"))
import polish  # noqa: E402
import polish_cloud as C  # noqa: E402


class Fake:
    """A chat API: answers `reply` (or `status`), remembers what it was sent."""

    def __init__(self):
        self.reply, self.status, self.said, self.seen = "OK", 200, "", []
        fake = self

        class H(BaseHTTPRequestHandler):
            def do_POST(self):
                body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                fake.seen.append({"path": self.path, "headers": {k.lower(): v for k, v in self.headers.items()}, "body": body})
                if fake.status != 200:
                    self.send_response(fake.status); self.end_headers(); self.wfile.write(fake.said.encode()); return
                if self.path.endswith("/messages"):
                    out = {"content": [{"type": "text", "text": fake.reply}], "usage": {"input_tokens": 9, "output_tokens": 3}}
                else:
                    out = {"choices": [{"message": {"content": fake.reply}}], "usage": {"prompt_tokens": 9, "completion_tokens": 3}}
                d = json.dumps(out).encode()
                self.send_response(200); self.send_header("Content-Length", str(len(d))); self.end_headers(); self.wfile.write(d)

            def log_message(self, *a):
                pass

        self.srv = HTTPServer(("127.0.0.1", 0), H)
        self.url = f"http://127.0.0.1:{self.srv.server_port}"
        threading.Thread(target=self.srv.serve_forever, daemon=True).start()


@pytest.fixture()
def api(tmp_path, monkeypatch):
    monkeypatch.setenv("BLURT_HOME", str(tmp_path))
    f = Fake()
    yield f
    f.srv.shutdown()


def cloud(api, protocol="openai", provider="openai"):
    return {"provider": provider, "base_url": api.url + ("/v1" if protocol == "openai" else ""), "model": "m",
            "protocol": protocol, "key": "sk-test"}


def test_settings_fill_the_preset_and_need_a_key():
    s = C.settings({"provider": "deepseek", "key": "k"})
    assert (s["base_url"], s["model"], s["protocol"]) == ("https://api.deepseek.com", "deepseek-flash", "openai")
    with pytest.raises(C.CloudError) as e:
        C.settings({"provider": "deepseek"})
    assert e.value.code == "config"
    with pytest.raises(C.CloudError):
        C.settings({"provider": "openai", "key": "k"})          # no model


def test_openai_and_anthropic_requests(api):
    api.reply = "好的"
    r = C.complete(C.settings(cloud(api)), [{"role": "system", "content": "s"}, {"role": "user", "content": "u"}], 5, 50)
    assert r["text"] == "好的"
    seen = api.seen[-1]
    assert seen["path"] == "/v1/chat/completions" and seen["headers"]["authorization"] == "Bearer sk-test"
    assert seen["body"]["messages"][0]["role"] == "system"
    C.complete(C.settings(cloud(api, "anthropic", "anthropic")), [{"role": "system", "content": "s"}, {"role": "user", "content": "u"}], 5, 50)
    seen = api.seen[-1]
    assert seen["path"] == "/v1/messages" and seen["headers"]["x-api-key"] == "sk-test"
    assert seen["body"]["system"] == "s" and [m["role"] for m in seen["body"]["messages"]] == ["user"]


def test_subscription_addresses_build_the_right_url():
    # a coding plan used as a Custom Model: OpenCode Go (OpenAI-compatible) and MiniMax's Anthropic-compatible address
    def url(base, protocol):
        cfg = C.settings({"provider": "custom-" + protocol, "base_url": base, "model": "m", "protocol": protocol, "key": "k"})
        return C.request(cfg, [{"role": "user", "content": "u"}], 10)[0]
    assert url("https://opencode.ai/zen/go/v1", "openai") == "https://opencode.ai/zen/go/v1/chat/completions"
    assert url("https://api.minimax.io/anthropic", "anthropic") == "https://api.minimax.io/anthropic/v1/messages"
    assert url("https://api.minimax.io/v1", "openai") == "https://api.minimax.io/v1/chat/completions"
    assert url("https://api.anthropic.com/v1/", "anthropic") == "https://api.anthropic.com/v1/messages"


def test_errors_have_codes_and_never_the_key(api):
    api.status = 401
    r = C.check(cloud(api))
    assert r == {"ok": False, "code": "auth", "error": "HTTP 401"}
    api.status = 402                                                    # DeepSeek with no balance: the key is fine
    assert C.check(cloud(api))["code"] == "balance"
    api.status = 429
    assert C.check(cloud(api))["code"] == "rate_limited"
    r = C.check({**cloud(api), "base_url": "http://127.0.0.1:9/v1"})     # nothing listens
    assert r["code"] in ("network", "timeout") and "sk-test" not in json.dumps(r)


def test_a_custom_models_test_runs_its_own_job(api):
    # Settings → Models → Custom Model…: Save runs the job itself and saves only when its answer is there
    api.reply = "We meet at 3 pm tomorrow."
    assert C.check(cloud(api), job="translate")["ok"]
    assert C.check(cloud(api), job="polish")["ok"]
    sent = api.seen[-1]["body"]["messages"]
    assert sent[0]["role"] == "system" and C.CHECK_SPEECH in sent[-1]["content"]
    api.reply = ""                                              # thought, wrote nothing: never put on a job
    assert C.check(cloud(api), job="polish")["code"] == "empty"
    assert C.check(cloud(api))["ok"]                            # the service's own Test still takes it


def test_a_custom_models_vision_test_must_read_the_picture(api):
    api.reply = "Blurt 4721"
    assert C.check(cloud(api), job="vision")["ok"]
    part = api.seen[-1]["body"]["messages"][0]["content"][1]
    assert part["image_url"]["url"].startswith("data:image/png;base64,iVBOR")
    api.reply = "I can't see any image."
    assert C.check(cloud(api), job="vision") == {"ok": False, "code": "vision", "error": "the answer doesn't say what the picture says"}
    api.reply = "Blurt 4721"
    assert C.check(cloud(api, protocol="anthropic", provider="anthropic"), job="vision")["ok"]
    assert api.seen[-1]["body"]["messages"][0]["content"][0]["source"]["media_type"] == "image/png"
    api.status = 400                                            # a model that takes no pictures
    assert C.check(cloud(api), job="vision")["code"] == "vision"


def test_a_model_the_service_doesnt_know_says_so(api):
    api.status = 404
    assert C.check(cloud(api), job="polish")["code"] == "model"
    api.status = 400
    assert C.check(cloud(api), job="translate")["code"] == "model"
    api.status = 401
    assert C.check(cloud(api), job="translate")["code"] == "auth"


def new_api(message, code=""):
    """New API's error body (its middleware/utils.go, abortWithOpenAiMessage)."""
    return json.dumps({"error": {"message": message, "type": "new_api_error", "code": code}}, ensure_ascii=False)


@pytest.mark.parametrize("status,said,code", [
    (401, new_api("无效的令牌"), "auth"),
    (403, new_api("该令牌无权访问模型 m"), "denied"),
    (403, new_api("无权访问 vip 分组"), "denied"),
    (403, new_api("用户额度不足", "insufficient_user_quota"), "balance"),
    (403, "error code: 1010", "server"),                        # Cloudflare in front of it: not the key
    (503, new_api("当前分组 default 下对于模型 m 无可用渠道", "model_not_found"), "model"),
    (503, new_api("system disk overloaded"), "server"),
    (404, new_api("The model `m` does not exist", "model_not_found"), "model"),
    (404, json.dumps({"error": "model 'm' not found"}), "model"),                   # an error that is only a sentence
    (404, new_api("Invalid URL (POST /v1/x/chat/completions)"), "server"),
    (404, json.dumps({"detail": "Not Found"}), "server"),
    (404, "<html><title>404 Not Found</title></html>", "server"),
])
def test_a_relays_refusal_says_what_it_was(api, status, said, code):
    # issue #148: every 403 read "Invalid key", every 404 "Model ID not found"
    api.status, api.said = status, said
    r = C.check(cloud(api), job="polish")
    assert r == {"ok": False, "code": code, "error": f"HTTP {status}"}


def test_requests_dont_carry_urllibs_name(api):
    # Cloudflare's browser check answers Python-urllib/3.x with 403 "error code: 1010"
    C.check(cloud(api))
    assert api.seen[-1]["headers"]["user-agent"] == "blurt"


@pytest.mark.parametrize("tail,protocol,path", [
    ("/v1/chat/completions", "openai", "/v1/chat/completions"), ("/v1/chat/completions/", "openai", "/v1/chat/completions"),
    ("/v1/", "openai", "/v1/chat/completions"), ("/v1/messages", "anthropic", "/v1/messages")])
def test_a_whole_endpoint_pasted_as_the_address_works(api, tail, protocol, path):
    api.reply = "OK"
    assert C.check({**cloud(api, protocol=protocol), "base_url": api.url + tail}, job="polish")["ok"]
    assert api.seen[-1]["path"] == path


def test_the_curated_list_is_one_file_in_the_skill_and_on_the_site():
    # BlurtCore CloudCurated reads it (schema 1); the app fetches the site's copy at most once a day
    skill = ROOT / "skills" / "blurt" / "scripts" / "curated_models.json"
    site = ROOT / "site" / "models" / "curated.json"
    assert skill.read_bytes() == site.read_bytes()
    d = json.loads(skill.read_text(encoding="utf-8"))
    assert d["schema"] == 1 and set(d["jobs"]) == {"polish", "translate", "vision", "speech"}
    for job, opts in d["jobs"].items():
        assert 1 <= len(opts) <= 3, job
        for o in opts:
            # a speech-only service (Volcengine Speech: transcribe.py's backend) has no text preset here
            known = o["service"] in C.PRESETS or (job == "speech" and o["service"] == "volcengine-speech")
            assert known and "base_url" not in o and o["measured"] <= d["updated"], o
    # the measured best first (dictation-eval-2026-10-31.md §2.3): DeepSeek V4.1 Flash on Model Studio, then DeepSeek's own
    assert [o["model"] for o in d["jobs"]["polish"]] == ["deepseek-v4.1-flash", "deepseek-flash"]


def test_the_message_names_words_app_recent_and_continues_the_text_so_far():
    ctx = {"app": "飞书", "recent": ["这篇文章讲豆包的电脑软件。"], "dictated": "我们先把发票的部分写完，"}
    m = C.messages("然后是外卖的那个 case", ["Claude Code"], ctx, "chat")
    last = m[-1]["content"]
    assert "Words: Claude Code" in last and "App: 飞书 (a chat message" in last
    assert "Recent dictations:\n- 这篇文章讲豆包的电脑软件。" in last and last.endswith("Dictation: 然后是外卖的那个 case")
    assert m[-3]["content"] == "Dictation: 我们先把发票的部分写完，" and m[-2]["content"] == "我们先把发票的部分写完，"


def test_a_second_transcript_goes_as_also_heard_with_its_note():
    # docs/design/dictation.md §Second transcript: macOS's transcript of the same audio, right before the dictation
    m = C.messages("我们用不乐来做听写", ["Blurt"], {"app": "Slack", "second": "我们用  blurt 来做听写"}, None)
    last = m[-1]["content"]
    assert last.endswith("Also heard: 我们用 blurt 来做听写\nDictation: 我们用不乐来做听写")
    assert m[0]["content"] == C.LIGHT + C.SECOND_NOTE
    # without one: the prompt as before, no line
    m = C.messages("我们用不乐来做听写", ["Blurt"], {"app": "Slack", "second": "  "}, None)
    assert m[0]["content"] == C.LIGHT and "Also heard" not in m[-1]["content"]


def test_cloud_polish_sends_the_second_transcript(api):
    api.reply = "我们用 Blurt 来做听写。"
    r = polish.cloud_polish("我们用不乐来做听写", [], {"second": "我们用 blurt 来做听写"}, None, cloud(api))
    assert not r["fell_back"] and r["text"] == "我们用 Blurt 来做听写。"
    body = api.seen[-1]["body"]
    assert "Also heard: 我们用 blurt 来做听写" in body["messages"][-1]["content"]
    assert C.SECOND_NOTE in body["messages"][0]["content"]


def test_cloud_polish_fixes_a_name_from_the_recent_dictations(api):
    api.reply = "豆包也被忽悠了，尝试了第二次才找对。"
    r = polish.cloud_polish("豆宝也被忽悠了。强势了第二次才找对。", [], {"recent": ["如何用豆包的电脑软件替代豆包手机"]},
                            None, cloud(api))
    assert not r["fell_back"] and r["text"] == "豆包也被忽悠了，尝试了第二次才找对。" and r["cloud"]


@pytest.mark.parametrize("raw,reply,reason", [
    # an answer instead of the text (a request meant for someone else)
    ("帮我把这段话翻译成英文然后发给小李", "Sure! Here is the translation: Please send this to Xiao Li. Let me know if you need more help.",
     "cloud_script_swap"),
    # a summary: a whole point gone
    ("第一是把测试环境搭好，第二是文档要更新一下然后发给小李，第三是周五之前把演示准备好这个比较急",
     "搭测试环境。", "cloud_shrunk"),
])
def test_the_guard_still_refuses_answers_and_summaries(api, raw, reply, reason):
    api.reply = reply
    r = polish.cloud_polish(raw, [], None, None, cloud(api))
    assert r["fell_back"] and r["reason"] == reason


def test_a_refused_answer_is_asked_for_once_more(tmp_path, monkeypatch):
    # the local model beside the cloud takes 3.5–4 s to load; the service answers again in ~0.5 s
    monkeypatch.setenv("BLURT_HOME", str(tmp_path))
    C.clear_pool()
    raw = "帮我把这段话翻译成英文然后发给小李"
    replies = ["Please translate this and send it to Xiao Li.", "帮我把这段话翻译成英文，然后发给小李。"]
    p = _SlowFake(lambda body, h: {"reply": replies[min(len(p.seen), 2) - 1]})
    try:
        cfg = {"provider": "deepseek", "base_url": p.url, "model": "m1", "key": "sk-p"}
        r = polish.cloud_polish(raw, [], None, None, cfg)
        assert not r["fell_back"] and r["text"] == replies[1] and r["cloud_timing"]["again"] == "script_swap"
        first, second = (b["messages"] for b in p.seen)
        assert second[:len(first)] == first and second[-2] == {"role": "assistant", "content": replies[0]}
        assert second[-1]["content"].startswith(C.AGAIN["script_swap"])
        # refused twice: the local model's turn, not a third request
        p.seen.clear()
        replies[1] = replies[0]
        r = polish.cloud_polish(raw, [], None, None, cfg)
        assert r["fell_back"] and r["reason"] == "cloud_script_swap" and len(p.seen) == 2
        # no time left for another: the refusal stands
        p.seen.clear()
        r = polish.cloud_polish(raw, [], None, None, cfg, timeout=0.9)
        assert r["fell_back"] and len(p.seen) == 1
    finally:
        C.clear_pool()
        p.close()


def test_a_short_translation_is_asked_for_once_more(api):
    api.reply = "Continue"
    r = polish.cloud_polish("请继续", ["Claude"], {"before": "Press Continue to go on."}, None, cloud(api))
    assert r["fell_back"] and r["reason"] == "cloud_script_swap" and r["cloud_timing"]["again"] == "script_swap"
    api.reply = "Claude"
    r = polish.cloud_polish("克劳德", ["Claude"], None, None, cloud(api))
    assert not r["fell_back"] and r["text"] == "Claude"


def test_what_was_corrected_before_goes_beside_the_dictation(api):
    api.reply = "用 Houdini 做一个烟雾。"
    terms = [{"term": "Houdini", "sounds_like": ["胡迪尼", "虎迪尼"]}, {"term": "Linear", "sounds_like": ["利尼尔"]}]
    r = polish.cloud_polish("用虎迪尼做一个烟雾", terms, None, None, cloud(api))
    assert not r["fell_back"]
    last = api.seen[-1]["body"]["messages"][-1]["content"]
    assert "Corrected before: 虎迪尼 → Houdini\n" in last and "利尼尔" not in last
    polish.cloud_polish("用别的做一个烟雾", terms, None, None, cloud(api))
    assert "Corrected before" not in api.seen[-1]["body"]["messages"][-1]["content"]


def test_the_cloud_guard_allows_a_misheard_word_in_the_other_script():
    raw = "比如请问二十七 B 的模型，可以用 Open Router 的 Key 去试一下"
    out = "比如 Qwen 27B 的模型，可以用 OpenRouter 的 Key 去试一下。"
    assert polish.guard(raw, out)["reason"] == "script_swap"           # the local model's rule
    assert polish.guard(raw, out, cloud=True)["pass"]


def test_what_the_second_recognizer_heard_was_said_too(api):
    api.reply = "用 Zustand 做状态管理，再通过 persist middleware 持久化。"
    raw = "用 Zustand 做状态管理，再通过 persist middleware 实时优化。"
    ctx = {"second": "用 Zustand 做状态管理再通过 persist middleware 持久化"}
    assert polish.cloud_polish(raw, [], ctx, None, cloud(api), "auto")["text"] == api.reply
    assert polish.cloud_polish(raw, [], {}, None, cloud(api), "auto")["reason"] == "cloud_chatty"


def test_auto_asks_for_the_layout_and_the_chat_gets_no_list(api):
    api.reply = "第一段。\n\n第二段。"
    r = polish.cloud_polish("第一段 第二段", [], {"app": "Notes"}, None, cloud(api), "auto")
    assert (r["text"], r["list"]) == (api.reply, False)
    system = api.seen[-1]["body"]["messages"][0]["content"]
    assert C.AUTO_LAYOUT in system and C.AUTO_CHAT not in system
    polish.cloud_polish("第一段 第二段", [], {}, "chat", cloud(api), "auto")
    assert C.AUTO_CHAT in api.seen[-1]["body"]["messages"][0]["content"]


def test_a_short_terminal_command_is_written_as_one(api):
    api.reply = "git status"
    r = polish.cloud_polish("Git status.", [], {"title": "app — -zsh", "before": "% "}, "terminal", cloud(api))
    assert r["text"] == "git status" and "Window: app" in api.seen[-1]["body"]["messages"][-1]["content"]
    api.reply = "git status --short"                                # an option nobody said
    assert polish.cloud_polish("Git status.", [], {}, "terminal", cloud(api))["fell_back"]


def test_a_failed_cloud_call_falls_back_to_the_local_model(api, monkeypatch):
    api.status = 500
    eng = polish.Engine()
    monkeypatch.setattr(eng, "_light", lambda *a, **k: {"ok": True, "text": "本机的", "fell_back": False, "ms": 5})
    monkeypatch.setattr(eng, "cased", lambda res, *a: res)
    r = eng.polish("我们明天下午开会讨论一下方案", terms=[], cloud=cloud(api))
    assert r["text"] == "本机的" and r["cloud_error"] == "cloud_server"


def test_a_failed_cloud_call_without_local_model_preserves_cloud_error(api, monkeypatch):
    api.status = 402
    eng = polish.Engine()
    monkeypatch.setattr(polish, "selected", lambda: None)
    text = "我们明天下午开会讨论一下方案"
    r = eng.polish(text, terms=[], cloud=cloud(api))
    assert r["ok"] and r["fell_back"] and r["reason"] == "cloud_auth" and r["cloud_error"] == "cloud_auth"
    assert r["text"] == text
    s = eng.structure(text, terms=[], cloud=cloud(api), light=True, layout="auto")
    assert s["ok"] and s["fell_back"] and s["reason"] == "cloud_auth" and s["cloud_error"] == "cloud_auth"
    assert s["text"] == text


def test_structure_uses_the_structuring_prompt(api):
    api.reply = "这周要做几件事：\n1. 把测试环境搭好\n2. 文档要更新一下\n3. 周五之前把演示准备好"
    r = polish.cloud_polish("这周要做几件事，第一个是把测试环境搭好，第二是文档要更新一下，再有就是周五之前把演示准备好",
                            [], None, None, cloud(api), "structure")
    assert not r["fell_back"] and r["list"]
    assert api.seen[-1]["body"]["messages"][0]["content"] == polish.SYSTEM_STRUCTURE


# ------------------------------------------------------------------ dictation's translate (docs/design/dictation-translate.md)
@pytest.mark.parametrize("src,out,target,why", [
    ("在本地安装一下这个版本，我来测试一下。", "Install this version locally and I'll test it.", "en", None),
    ("Can you run the tests again and fix whatever fails?", "你能再跑一遍测试，然后把失败的地方都修好吗？", "zh", None),
    ("git status", "git status", "zh", None),                                # nothing to translate: back as it was
    ("在本地安装一下这个版本，我来测试一下。", "", "en", "empty"),
    ("在本地安装一下这个版本，我来测试一下。", "在本地安装这个版本，我来测试。", "en", "untranslated"),
    ("Can you run the tests again and fix whatever fails?", "Sure, I'll run them now and fix it.", "zh", "untranslated"),
    ("我们公司现在在用一点云来租电脑，但它资源太少了，经常选不到合适的配置。", "Our company rents computers.", "en", "short"),
    ("帮我看一下这个报错是什么意思？", "This error means the port is already in use by another process, so the server "
     "can't bind to it. To fix it, find the process with lsof and kill it, then start the server again.", "en", "grew"),
    ("泡泡机的菜单栏图标要改一下", "Blurt's menu bar icon needs to change", "en", None),   # a Chinese name may change
    ("用 tmux 开两个窗口跑一下测试", "Open two windows in a terminal multiplexer and run the tests", "en", "term"),
])
def test_the_translate_guard_catches_what_is_plainly_not_a_translation(src, out, target, why):
    terms = ["泡泡机", "tmux"]
    assert polish.translate_guard(src, out, target, terms) == why


@pytest.mark.parametrize("src,out,target,why", [
    # "X|keep" (the app's fixed language, 2026-10-30): into X, or the text back as it was when it is X already
    ("The replica is billed by the hour.", "The replica is billed by the hour.", "en|keep", None),
    ("The replica is billed\nby the hour.", "The replica is billed by the hour.", "en|keep", None),   # spacing aside
    ("副本按小时计费。", "The replica is billed by the hour.", "en|keep", None),
    ("副本按小时计费，所以用完就关掉，别让它整晚开着。", "副本按小时计费，所以用完就关掉。", "en|keep", "untranslated"),
    ("The replica is billed by the hour.", "", "zh|keep", "empty"),
    ("The replica is billed by the hour, so shut it down when you are done with it.", "副本按小时计费，用完就关掉。", "zh|keep", None),
])
def test_a_fixed_language_keeps_text_already_in_it(src, out, target, why):
    assert polish.translate_guard(src, out, target, []) == why


def test_a_fixed_language_asks_for_the_text_as_it_is_never_another_language():
    keep = polish.translate_system("en|keep")
    assert "Translate it into English; if it is already in English, reply with it exactly as it is." in keep
    assert "Chinese" not in keep                     # v1.0.6's "X|home" sent English text into the user's Chinese
    # v1.0.6's form is still understood
    assert "translate it into Simplified Chinese" in polish.translate_system("en|zh")
    assert polish.translate_system("ja|keep").startswith("You translate") and "into Japanese" in polish.translate_system("ja|keep")


def test_auto_names_the_users_pair_global_first():
    # "auto:H|O" (2026-10-30): text in the user's own language into the other one, anything else into theirs
    ja = polish.translate_system("auto:ja|en")
    assert "If the text is mostly Japanese, translate it into English; otherwise translate it into Japanese." in ja
    assert "Chinese" not in ja
    en = polish.translate_system("auto:en|de")
    assert "If the text is mostly English, translate it into German; otherwise translate it into English." in en
    # the old "auto" (an app before 2026-10-30) is still Chinese ↔ English
    assert "mostly Simplified Chinese, translate it into English" in polish.translate_system("auto")
    assert polish.auto_pair("auto:ja|en") == ("ja", "en") and polish.auto_pair("auto") == ("zh", "en")
    assert polish.auto_pair("en|keep") is None and polish.auto_pair("auto:ja|") is None
    # the guard checks only the plain failures, as for "auto"
    assert polish.translate_guard("お疲れさまです。明日の会議は十時からです。", "Good work today. Tomorrow's meeting starts at ten.",
                                  "auto:ja|en") is None
    assert polish.translate_guard("お疲れさまです。", "", "auto:ja|en") == "empty"


def test_screen_translate_sends_the_fixed_language_as_asked(api):
    api.reply = "The replica is billed by the hour."
    r = polish.Engine().translate("The replica is billed by the hour.", "en|keep", cloud=cloud(api))
    assert r["text"] == "The replica is billed by the hour."
    assert "reply with it exactly as it is" in api.seen[-1]["body"]["messages"][0]["content"]


def test_dictation_sends_its_words_and_says_it_was_spoken(api):
    api.reply = "Blurt's menu bar icon needs to change"
    r = polish.Engine().translate("泡泡机的菜单栏图标要改一下", "en", cloud=cloud(api), terms=[{"term": "泡泡机"}, {"term": "tmux"}],
                                  spoken=True, check=True)
    assert r["text"] == "Blurt's menu bar icon needs to change" and not r["fell_back"]
    sys_, user = api.seen[-1]["body"]["messages"]
    assert user["content"] == "Words: 泡泡机\nText: 泡泡机的菜单栏图标要改一下"      # only the words in it
    assert "Words:" in sys_["content"] and "hesitations" in sys_["content"]
    # ⌥⇧T's prompt is untouched: no Words line, no hesitations
    assert polish.translate_messages("x", "auto") == [{"role": "system", "content": polish.translate_system("auto")},
                                                      {"role": "user", "content": "x"}]
    assert "Words:" not in polish.translate_system("auto") and "hesitations" not in polish.translate_system("auto")


def test_a_refused_cloud_translation_asks_the_local_model(api, monkeypatch):
    api.reply = "在本地安装这个版本"                                       # the same language back
    eng = polish.Engine()
    monkeypatch.setattr(eng, "_ready", lambda res, m: res.update(model="gemma"))
    monkeypatch.setattr(eng, "on_model_thread", lambda fn, *a: ("Install this version locally and I'll test it.", False))
    r = eng.translate("在本地安装一下这个版本，我来测试一下。", "en", cloud=cloud(api), spoken=True, check=True)
    assert r["text"].startswith("Install") and r["cloud_error"] == "refused_untranslated" and not r["fell_back"]


def test_no_cloud_and_no_local_model_types_the_text_as_said(api, monkeypatch):
    api.status = 401
    eng = polish.Engine()
    monkeypatch.setattr(polish, "selected", lambda: None)
    r = eng.translate("在本地安装一下这个版本，我来测试一下。", "en", cloud=cloud(api), check=True)
    assert r["fell_back"] and r["reason"] == "auth" and r["text"] == "在本地安装一下这个版本，我来测试一下。"
    r = eng.translate("在本地安装一下这个版本，我来测试一下。", "en", check=True)
    assert r["fell_back"] and r["reason"] == "model_missing"
    with pytest.raises(polish.Fail):                                       # ⌥⇧T still says what failed
        eng.translate("在本地安装一下这个版本", "en")


# Settings → Models → Cloud services (2026-10-31): every preset speaks one of the two protocols; the fields that differ
# by service, and the one retry without them when a model refuses one.

@pytest.mark.parametrize("base, field, value", [
    ("https://api.deepseek.com", "thinking", {"type": "disabled"}),
    ("https://dashscope-intl.aliyuncs.com/compatible-mode/v1", "enable_thinking", False),
    ("https://ark.cn-beijing.volces.com/api/v3", "thinking", {"type": "disabled"}),
    ("https://open.bigmodel.cn/api/paas/v4", "thinking", {"type": "disabled"}),
    ("https://api.z.ai/api/paas/v4", "thinking", {"type": "disabled"}),
    ("https://api.xiaomimimo.com/v1", "thinking", {"type": "disabled"}),
    ("https://openrouter.ai/api/v1", "reasoning", {"enabled": False}),
])
def test_thinking_is_turned_off_where_the_service_allows_it(base, field, value):
    url, body, _ = C.request({"base_url": base, "model": "m", "protocol": "openai", "key": "k"}, [], 50)
    assert url == base + "/chat/completions" and body[field] == value and body["max_tokens"] == 50


@pytest.mark.parametrize("provider, field, value", [
    ("deepseek", "thinking", {"type": "disabled"}),
    ("dashscope", "enable_thinking", False),
    ("volcengine", "thinking", {"type": "disabled"}),
    ("zhipu", "thinking", {"type": "disabled"}),
    ("xiaomi", "thinking", {"type": "disabled"}),
    ("openrouter", "reasoning", {"enabled": False}),
])
def test_thinking_is_turned_off_for_presets_on_custom_relay_urls(provider, field, value):
    cfg = {"provider": provider, "base_url": "https://relay.example.com/v1", "model": "m", "protocol": "openai", "key": "k"}
    url, body, _ = C.request(cfg, [], 50)
    assert url == "https://relay.example.com/v1/chat/completions" and body[field] == value
    # host match still takes precedence when a custom host isn't used
    _, host_body, _ = C.request({**cfg, "base_url": "https://dashscope.aliyuncs.com/compatible-mode/v1"}, [], 50)
    assert host_body["enable_thinking"] is False and ("thinking" not in host_body)
    # a preset pointed at this computer gets the local servers' fields, not the preset's as well
    _, local_body, _ = C.request({**cfg, "base_url": "http://localhost:8080/v1"}, [], 50)
    assert local_body["reasoning_effort"] == "none" and "thinking" not in local_body and "enable_thinking" not in local_body


def test_openai_and_fixed_temperature_services_get_no_temperature():
    _, body, _ = C.request({"base_url": "https://api.openai.com/v1", "model": "m", "protocol": "openai", "key": "k"}, [], 50)
    assert "temperature" not in body and body["max_completion_tokens"] == 50 and "max_tokens" not in body
    for base in ("https://api.moonshot.ai/v1", "https://api.minimax.io/v1"):
        _, body, _ = C.request({"base_url": base, "model": "m", "protocol": "openai", "key": "k"}, [], 50)
        assert "temperature" not in body
    _, body, h = C.request({"base_url": "https://api.anthropic.com", "model": "m", "protocol": "anthropic", "key": "k"}, [], 50)
    assert "temperature" not in body and h["x-api-key"] == "k"


@pytest.mark.parametrize("code", [400, 422])
def test_a_refused_field_is_dropped_once_and_remembered(api, code):
    calls = []
    orig = C._send

    def send(url, body, headers, timeout):
        calls.append(dict(body))
        if "temperature" in body:
            raise C.urllib.error.HTTPError(url, code, "bad", {}, None)
        return orig(url, body, headers, timeout)
    C._send = send
    try:
        cfg = C.settings(cloud(api))
        assert C.complete(cfg, [{"role": "user", "content": "u"}], 5, 50)["text"] == "OK"
        assert "temperature" in calls[0] and "temperature" not in calls[1]
        C.complete(cfg, [{"role": "user", "content": "u"}], 5, 50)
        assert len(calls) == 3 and "temperature" not in calls[2]          # remembered: one request
    finally:
        C._send = orig
        C._bare.clear()


def test_a_relay_that_refuses_the_thinking_field_with_422_still_answers(monkeypatch):
    calls = []

    def send(url, body, headers, timeout):
        calls.append(dict(body))
        if "thinking" in body or "response_format" in body:
            raise C.urllib.error.HTTPError(url, 422, "extra fields not permitted", {}, None)
        return {"choices": [{"message": {"content": "OK"}}]}
    monkeypatch.setattr(C, "_send", send)
    monkeypatch.setattr(C, "_bare", set())
    monkeypatch.setattr(C, "_no_json", set())
    cfg = {"provider": "deepseek", "base_url": "https://relay.example.com/v1", "model": "m", "protocol": "openai", "key": "k"}
    assert C.complete(cfg, [{"role": "user", "content": "u"}], 5, 50, json_object=True)["text"] == "OK"
    # JSON mode is given up first, then the optional fields; the last one has neither
    assert [("response_format" in b, "thinking" in b) for b in calls] == [(True, True), (False, True), (False, False)]


def test_a_second_refusal_says_what_was_wrong_and_drops_nothing_for_good(monkeypatch):
    def send(url, body, headers, timeout):
        first = "temperature" in body
        raise C.urllib.error.HTTPError(url, 422 if first else 401, "refused", {}, io.BytesIO(b"{}"))
    monkeypatch.setattr(C, "_send", send)
    monkeypatch.setattr(C, "_bare", set())
    cfg = {"provider": "deepseek", "base_url": "https://relay.example.com/v1", "model": "m", "protocol": "openai", "key": "k"}
    with pytest.raises(C.CloudError) as e:
        C.complete(cfg, [{"role": "user", "content": "u"}], 5, 50)
    assert e.value.code == "auth"           # the second answer's, not the first one's
    assert not C._bare                      # the fields weren't what was wrong: the next request has them


def test_check_counts_an_answer_that_only_thought(api):
    api.reply = ""
    assert C.check(cloud(api))["ok"] is True
    with pytest.raises(C.CloudError):
        C.complete(C.settings(cloud(api)), [{"role": "user", "content": "u"}], 5, 50)


def test_a_key_no_header_can_carry_is_an_auth_failure_that_never_shows_the_key(api):
    # the founder's key ended in two "ç" as ⌥C types them: c + U+0327, which no header can carry
    r = C.check({**cloud(api), "key": "sk-test" + "c\u0327" * 2})
    assert r["ok"] is False and r["code"] == "auth" and "sk-test" not in json.dumps(r)


def test_tui_chrome_is_stripped_from_cloud_context():
    ctx = {"app": "⠋ Ghostty", "before": "────────────────────── ❯ ", "after": "────────",
           "recent": ["\x1b[32m上一句测试\x1b[0m", "────────"]}
    msg = C.user_message("帮我跑一下测试", ["Claude"], ctx, "terminal")
    assert "Near the cursor:" not in msg
    assert "App: Ghostty (a terminal:" in msg
    assert "─" not in msg and "⠋" not in msg and "\x1b" not in msg
    assert "- 上一句测试" in msg


def test_cloud_structure_light_includes_second_note_and_full_vocab(api):
    api.reply = "我用 Blender 做了一个模型。"
    terms = [f"Term{i:02d}" for i in range(55)] + ["Blender"]
    r = polish.cloud_polish("我用布兰德做了一个模型", terms, {"second": "我用 Blender 做了一个模型"}, None, cloud(api),
                            mode="structure_light")
    assert not r["fell_back"] and r["text"] == "我用 Blender 做了一个模型。"
    body = api.seen[-1]["body"]
    assert C.SECOND_NOTE in body["messages"][0]["content"]
    assert "Also heard: 我用 Blender 做了一个模型" in body["messages"][-1]["content"]
    # All 56 terms passed to cloud polish without 40-word cap (including Blender despite CJK homophone raw)
    assert "Blender" in body["messages"][-1]["content"] and "Term54" in body["messages"][-1]["content"]


def test_cloud_polish_reverts_hallucinated_vocab_or_app_name(api):
    api.reply = "能登录了，已经改好了 Claude 的请求上限。"
    r = polish.cloud_polish("能登录了，已经改好了付费的请求上限。", ["Claude"], {"app": "Claude"}, None, cloud(api))
    assert not r["fell_back"]
    assert r["unspoken"] == ["Claude"]
    assert "付费" in r["text"] and "Claude" not in r["text"]
    assert "Claude" not in r["terms"]


def test_cloud_polish_allows_unspoken_term_when_second_transcript_heard_it(api):
    api.reply = "检查一下 Shadowrocket 的配置。"
    r = polish.cloud_polish("检查一下奇怪词的配置。", ["Shadowrocket"],
                            {"app": "Ghostty", "second": "检查一下 Shadowrocket 的配置"}, None, cloud(api))
    assert not r["fell_back"]
    assert not r.get("unspoken")
    assert r["text"] == "检查一下 Shadowrocket 的配置。"


def test_cloud_polish_repairs_drifted_number_via_numbers_only(api):
    api.reply = "订阅费是 $99.99。"
    r = polish.cloud_polish("订阅费是幺九九点九九美元", [], None, None, cloud(api))
    assert not r["fell_back"]
    assert r.get("repaired") and "幺九九点九九" in r["text"]
    # Self-corrected number is NOT reverted
    api.reply = "预算大概是 8 万块左右。"
    r2 = polish.cloud_polish("预算大概是五万，不对，八万块左右", [], None, None, cloud(api))
    assert not r2["fell_back"] and not r2.get("repaired") and r2["text"] == "预算大概是 8 万块左右。"


def test_cloud_polish_falls_back_to_secondary_provider_on_transient_failure(api):
    # Primary fails with 503 (server error), secondary provider succeeds before dropping to local Gemma (Stage 5d)
    calls = []
    orig = C._send

    def send(url, body, headers, timeout):
        calls.append(url)
        if "primary.invalid" in url:
            raise C.urllib.error.HTTPError(url, 503, "busy", {}, None)
        return orig(url, body, headers, timeout)

    C._send = send
    api.reply = "我们先装依赖，然后跑测试。"
    try:
        primary = {"provider": "deepseek", "base_url": "http://primary.invalid/v1", "model": "m1", "protocol": "openai",
                   "key": "k1", "fallbacks": [cloud(api)]}
        r = polish.cloud_polish("我们先装依赖然后跑测试", [], None, None, primary)
        assert not r["fell_back"]
        assert r["text"] == "我们先装依赖，然后跑测试。"
        assert r.get("cloud_fallback_from") == "cloud_server"
        assert len(calls) == 2
    finally:
        C._send = orig


def test_structure_light_prompt_drops_conflicting_paragraph_rule():
    sys_p = polish.structure_light_system()
    assert "6. In a long dictation" not in sys_p
    assert "2. Lists:" in sys_p and "3. Paragraphs:" in sys_p


def test_keep_alive_pool_reuses_connection_warms_and_recovers_on_drop():
    from http.server import ThreadingHTTPServer
    import time

    accepted = []
    sockets = []
    posts = []
    delay = [0.0]

    class KeepAliveServer(ThreadingHTTPServer):
        def get_request(self):
            conn, addr = super().get_request()
            accepted.append(addr)
            sockets.append(conn)
            return conn, addr

    class H(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def do_POST(self):
            length = int(self.headers.get("Content-Length") or 0)
            _ = self.rfile.read(length)
            posts.append(self.path)
            if delay[0] > 0:
                time.sleep(delay[0])
            d = json.dumps({"choices": [{"message": {"content": "好的。"}}], "usage": {"prompt_tokens": 5}}).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(d)))
            self.send_header("Connection", "keep-alive")
            self.end_headers()
            self.wfile.write(d)

        def log_message(self, *a):
            pass

    C.clear_pool()
    srv = KeepAliveServer(("127.0.0.1", 0), H)
    th = threading.Thread(target=srv.serve_forever, daemon=True)
    th.start()
    try:
        cfg_raw = {"provider": "openai", "base_url": f"http://127.0.0.1:{srv.server_port}/v1", "model": "m", "key": "sk-test"}
        cfg = C.settings(cfg_raw)
        msgs = [{"role": "user", "content": "hi"}]

        # Stage 6c: warm() opens TCP connection with 0 HTTP requests spent; next complete() reuses it
        w = C.warm(cfg_raw)
        assert w["ok"] and not w["reused"]
        deadline = time.time() + 1.0
        while not accepted and time.time() < deadline:
            time.sleep(0.01)
        assert len(posts) == 0 and len(accepted) == 1

        r1 = C.complete(cfg, msgs, 5, 50)
        r2 = C.complete(cfg, msgs, 5, 50)
        r3 = C.complete(cfg, msgs, 5, 50)
        assert r1["text"] == "好的。" and r2["text"] == "好的。" and r3["text"] == "好的。"
        assert r1["timing"]["reused"] is True and r1["timing"]["connect_ms"] == 0
        assert r2["timing"]["reused"] is True and r3["timing"]["reused"] is True
        assert len(accepted) == 1, f"expected 1 reused TCP connection, got {len(accepted)}"
        assert len(posts) == 3

        # Simulate upstream closing idle keep-alive socket: _conn_alive detects EOF and reconnects transparently
        for sock in list(sockets):
            try:
                sock.shutdown(2)
            except OSError:
                pass
            sock.close()
        time.sleep(0.05)
        r4 = C.complete(cfg, msgs, 5, 50)
        assert r4["text"] == "好的。"
        assert r4["timing"]["reused"] is False
        assert len(accepted) == 2

        # warm() must not extend the age of an already-aging socket; an old socket (>60% TTL) gets refreshed
        with C._pool_lock:
            for k, bucket in C._pool.items():
                C._pool[k] = [(c, time.monotonic() - C._POOL_TTL * 0.8, time.time() - C._POOL_TTL * 0.8, u) for c, _, _, u in bucket]
        w_refresh = C.warm(cfg_raw)
        assert w_refresh["ok"] and w_refresh["reused"] is False
        deadline = time.time() + 1.0
        while len(accepted) < 3 and time.time() < deadline:
            time.sleep(0.01)
        assert len(accepted) == 3

        # Mac lid sleep simulation: monotonic barely moved, but wall-clock jumped > TTL -> socket must be evicted
        with C._pool_lock:
            for k, bucket in C._pool.items():
                C._pool[k] = [(c, time.monotonic(), time.time() - C._POOL_TTL - 10, u) for c, _, _, u in bucket]
        r5 = C.complete(cfg, msgs, 5, 50)
        assert r5["text"] == "好的。" and r5["timing"]["reused"] is False
        assert len(accepted) == 4

        # Concurrent requests run in parallel over separate pooled sockets (no global serialization)
        delay[0] = 0.25
        out = []
        t0 = time.perf_counter()
        t1 = threading.Thread(target=lambda: out.append(C.complete(cfg, msgs, 5, 50)))
        t2 = threading.Thread(target=lambda: out.append(C.complete(cfg, msgs, 5, 50)))
        t1.start(); t2.start(); t1.join(); t2.join()
        elapsed = time.perf_counter() - t0
        assert len(out) == 2 and elapsed < 0.45, f"expected parallel completion (<0.45s), took {elapsed:.3f}s"
    finally:
        C.clear_pool()
        srv.shutdown()
        srv.server_close()


def test_conn_alive_handles_tls_new_session_ticket_and_ssl_eof_in_retry_exc():
    import os
    import ssl
    assert ssl.SSLEOFError in C._RETRY_EXC
    assert ssl.SSLZeroReturnError in C._RETRY_EXC
    assert ConnectionAbortedError in C._RETRY_EXC
    # An SSLSocket with readable buffered handshake bytes (TLS 1.3 NewSessionTicket) must NOT be treated as EOF
    class FakeSSLSock(ssl.SSLSocket):
        def __init__(self, fd):
            self._fd = fd
        def fileno(self):
            return self._fd

    r_fd, w_fd = os.pipe()
    try:
        os.write(w_fd, b"ticket")
        fake_conn = type("Conn", (), {"sock": FakeSSLSock(r_fd)})()
        assert C._conn_alive(fake_conn) is True
        # Closing the writer triggers POLLHUP -> evicted as dead
        os.close(w_fd)
        w_fd = -1
        assert C._conn_alive(fake_conn) is False
    finally:
        os.close(r_fd)
        if w_fd >= 0:
            os.close(w_fd)


def test_cloud_timing_records_body_ms_prep_ms_and_service_on_success_and_failure(monkeypatch):
    from http.server import ThreadingHTTPServer
    import time

    mode = {"status": 200, "body_delay": 0.04, "reply": "测试一下这个方案。"}

    class H(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def do_POST(self):
            _ = self.rfile.read(int(self.headers.get("Content-Length") or 0))
            if mode["status"] != 200:
                self.send_response(mode["status"])
                self.send_header("Content-Length", "0")
                self.send_header("Connection", "close")
                self.end_headers()
                return
            d = json.dumps({"choices": [{"message": {"content": mode["reply"]}}], "usage": {"prompt_tokens": 5}}).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(d)))
            self.send_header("Connection", "keep-alive")
            self.end_headers()
            self.wfile.flush()
            if mode["body_delay"] > 0:
                time.sleep(mode["body_delay"])
            self.wfile.write(d)
            self.wfile.flush()

        def log_message(self, *a):
            pass

    C.clear_pool()
    srv = ThreadingHTTPServer(("127.0.0.1", 0), H)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    try:
        cfg_raw = {"provider": "deepseek", "base_url": f"http://127.0.0.1:{srv.server_port}/v1", "model": "m", "key": "sk-secret"}
        # Success: body_ms, prep_ms, service are populated
        r = polish.cloud_polish("嗯测试一下这个方案", [], None, None, cfg_raw)
        assert not r["fell_back"]
        ct = r["cloud_timing"]
        assert ct["service"] == "deepseek"
        assert isinstance(ct["prep_ms"], int) and ct["prep_ms"] >= 0
        assert isinstance(ct["body_ms"], int) and ct["body_ms"] >= 20
        assert isinstance(ct["ttfb_ms"], int) and isinstance(ct["total_ms"], int)
        assert "sk-secret" not in json.dumps(ct)

        # _send_urllib also records body_ms
        C._tls.timing = None
        data = C._send_urllib(f"http://127.0.0.1:{srv.server_port}/v1/chat/completions", {"x": 1}, {"Content-Type": "application/json"}, 5.0)
        assert "choices" in data
        assert isinstance(C._tls.timing["body_ms"], int) and C._tls.timing["body_ms"] >= 20

        # HTTP failure: _cloud_polish_one still returns cloud_timing with service & prep_ms
        mode["status"] = 500
        mode["body_delay"] = 0.0
        rf = polish.cloud_polish("嗯测试一下这个方案", [], None, None, cfg_raw)
        assert rf["fell_back"] and rf["reason"] == "cloud_server"
        ctf = rf["cloud_timing"]
        assert ctf["service"] == "deepseek" and isinstance(ctf["prep_ms"], int) and isinstance(ctf["total_ms"], int)

        # Engine.polish preserves cloud_timing when falling back to local
        eng = polish.Engine()
        monkeypatch.setattr(eng, "_light", lambda *a, **k: {"ok": True, "text": "本机的", "fell_back": False, "ms": 5})
        monkeypatch.setattr(eng, "cased", lambda res, *a: res)
        rl = eng.polish("嗯测试一下这个方案", terms=[], cloud=cfg_raw)
        assert rl["cloud_error"] == "cloud_server" and rl["cloud_timing"]["service"] == "deepseek"

        # Sequential fallback to secondary provider records fallback_from = primary service name
        mode["status"] = 200
        fb = {"provider": "dashscope", "base_url": f"http://127.0.0.1:{srv.server_port}/v1", "model": "m2", "key": "sk-fb"}
        primary_bad = {"provider": "deepseek", "base_url": "http://127.0.0.1:9/v1", "model": "m1", "key": "sk-p", "fallbacks": [fb]}
        rfb = polish.cloud_polish("嗯测试一下这个方案", [], None, None, primary_bad)
        assert not rfb["fell_back"]
        assert rfb["cloud_timing"]["service"] == "dashscope"
        assert rfb["cloud_timing"]["fallback_from"] == "deepseek"
        assert rfb["cloud_timing"]["prompt_tokens"] == 5
        assert "cached_tokens" not in rfb["cloud_timing"]
        assert "sk-p" not in json.dumps(rfb["cloud_timing"]) and "sk-fb" not in json.dumps(rfb["cloud_timing"])
    finally:
        C.clear_pool()
        srv.shutdown()
        srv.server_close()


def test_extract_cloud_usage_handles_deepseek_openai_anthropic_zero_and_rejects_bools():
    # DeepSeek top-level prompt_cache_hit_tokens
    u_ds = polish._extract_cloud_usage({"prompt_tokens": 2150, "completion_tokens": 38, "prompt_cache_hit_tokens": 1920})
    assert u_ds == {"prompt_tokens": 2150, "completion_tokens": 38, "cached_tokens": 1920}

    # OpenAI / DashScope nested prompt_tokens_details.cached_tokens (including 0 = explicit miss)
    u_oa = polish._extract_cloud_usage({"prompt_tokens": 2400, "completion_tokens": 41, "prompt_tokens_details": {"cached_tokens": 0}})
    assert u_oa == {"prompt_tokens": 2400, "completion_tokens": 41, "cached_tokens": 0}

    # Anthropic input_tokens + cache_read_input_tokens + cache_creation_input_tokens
    u_an = polish._extract_cloud_usage({"input_tokens": 300, "cache_read_input_tokens": 1800, "cache_creation_input_tokens": 64, "output_tokens": 29})
    assert u_an == {"prompt_tokens": 2164, "completion_tokens": 29, "cached_tokens": 1800}

    # Booleans must NOT be treated as ints/floats
    u_bool = polish._extract_cloud_usage({"prompt_tokens": True, "completion_tokens": False, "prompt_cache_hit_tokens": True,
                                          "prompt_tokens_details": {"cached_tokens": False}})
    assert u_bool == {}


def test_unused_pool_connection_expires_at_12s_while_used_lasts_55s(monkeypatch):
    from http.server import ThreadingHTTPServer

    accepted = []

    class TrackServer(ThreadingHTTPServer):
        def get_request(self):
            conn, addr = super().get_request()
            accepted.append(addr)
            return conn, addr

    class H(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def do_POST(self):
            _ = self.rfile.read(int(self.headers.get("Content-Length") or 0))
            d = json.dumps({"choices": [{"message": {"content": "好的。"}}], "usage": {}}).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(d)))
            self.send_header("Connection", "keep-alive")
            self.end_headers()
            self.wfile.write(d)

        def log_message(self, *a):
            pass

    clock = {"mono": 1000.0, "wall": 1_700_000_000.0}
    monkeypatch.setattr(C.time, "monotonic", lambda: clock["mono"])
    monkeypatch.setattr(C.time, "time", lambda: clock["wall"])

    C.clear_pool()
    srv = TrackServer(("127.0.0.1", 0), H)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    try:
        cfg_raw = {"provider": "deepseek", "base_url": f"http://127.0.0.1:{srv.server_port}/v1", "model": "m", "key": "sk-test"}
        cfg = C.settings(cfg_raw)
        msgs = [{"role": "user", "content": "hi"}]

        # Warm creates an unused socket (TTL 12 s, 60% = 7.2 s)
        w1 = C.warm(cfg_raw)
        assert w1["ok"] and w1["reused"] is False

        # At +6 s (< 7.2 s): key-down warm reuses the unused socket without opening a new one
        clock["mono"] += 6.0
        clock["wall"] += 6.0
        w2 = C.warm(cfg_raw)
        assert w2["ok"] and w2["reused"] is True

        # At +8.5 s (between 7.2 s and 12 s unused TTL): key-up warm (max_age_frac=1.0) KEEPS the still-usable
        # connection without closing & reconnecting it
        clock["mono"] += 2.5
        clock["wall"] += 2.5
        w_up = C.warm(cfg_raw, max_age_frac=1.0)
        assert w_up["ok"] and w_up["reused"] is True

        # At +13 s total (> 12 s): unused socket is evicted; key-up warm rebuilds a fresh socket, and complete() reuses it
        clock["mono"] += 4.5
        clock["wall"] += 4.5
        r1 = C.complete(cfg, msgs, 5, 50)
        assert r1["timing"]["reused"] is False

        # Verify key-up warm rebuilds an expired (> 12 s) unused socket and complete() reuses that rebuilt socket
        C.clear_pool()
        assert C.warm(cfg_raw)["reused"] is False
        clock["mono"] += 13.0
        clock["wall"] += 13.0
        assert C.warm(cfg_raw, max_age_frac=1.0)["reused"] is False
        r1b = C.complete(cfg, msgs, 5, 50)
        assert r1b["timing"]["reused"] is True

        # Now the returned socket is marked used (TTL 55 s, 60% = 33 s)
        # At +30 s (< 33 s): warm reuses it
        clock["mono"] += 30.0
        clock["wall"] += 30.0
        w3 = C.warm(cfg_raw)
        assert w3["ok"] and w3["reused"] is True

        # At +50 s total (< 55 s): complete() STILL reuses the used socket
        clock["mono"] += 20.0
        clock["wall"] += 20.0
        r2 = C.complete(cfg, msgs, 5, 50)
        assert r2["timing"]["reused"] is True

        # At +56 s (> 55 s): used socket expires too
        clock["mono"] += 56.0
        clock["wall"] += 56.0
        r3 = C.complete(cfg, msgs, 5, 50)
        assert r3["timing"]["reused"] is False
    finally:
        C.clear_pool()
        srv.shutdown()
        srv.server_close()


def test_eval_cloud_mode_and_repeat_without_mlx(api, tmp_path, monkeypatch, capsys):
    # Stage 1: polish.py eval --cloud uses dictation_lab.cloud_settings() (BLURT_POLISH_API_KEY only),
    # never loads MLX, makes --model optional, supports --mode light|structure_light and --repeat N.
    monkeypatch.setenv("BLURT_POLISH_API_KEY", "sk-eval-test")
    monkeypatch.setenv("BLURT_POLISH_PROVIDER", "openai")
    monkeypatch.setenv("BLURT_POLISH_BASE_URL", api.url + "/v1")
    monkeypatch.setenv("BLURT_POLISH_MODEL", "fake-cloud-m")
    monkeypatch.setattr(polish, "ensure_mlx", lambda *a, **k: (_ for _ in ()).throw(AssertionError("MLX must not load")))

    fixture = tmp_path / "cases.jsonl"
    cases = [
        {"id": "c-1", "lang": "mix", "tags": ["spelled"], "input": "参考 S Q U I R R E L 的架构",
         "reference": "参考 Squirrel 的架构。", "case_keep": ["Squirrel"], "case_drop": ["SQUIRREL"]},
        {"id": "c-2", "lang": "zh", "tags": ["enum"], "input": "两件事，第一写测试，第二发版",
         "reference": "两件事：\n1. 写测试\n2. 发版", "min_list_lines": 2},
    ]
    fixture.write_text("\n".join(json.dumps(c, ensure_ascii=False) for c in cases) + "\n", encoding="utf-8")

    # Mode: structure_light, repeat 2; first run of c-1 fails casing, second passes; both runs of c-2 pass
    replies = iter(["参考 SQUIRREL 的架构。", "参考 Squirrel 的架构。", "两件事：\n1. 写测试\n2. 发版", "两件事：\n1. 写测试\n2. 发版"])
    orig_send = C._send

    def scripted_send(url, body, headers, timeout):
        api.reply = next(replies)
        return orig_send(url, body, headers, timeout)

    monkeypatch.setattr(C, "_send", scripted_send)
    out_file = tmp_path / "out.json"
    monkeypatch.setattr(sys, "argv", ["polish.py", "eval", "--cloud", "--mode", "structure_light",
                                      "--repeat", "2", "--set", str(fixture), "--out", str(out_file)])
    polish.main()
    stdout_doc = json.loads(capsys.readouterr().out)
    assert stdout_doc["ok"] is True
    s = stdout_doc["summary"]
    assert s["cloud"] is True and s["mode"] == "structure_light" and s["repeat"] == 2
    assert s["cases"] == 2 and s["runs"] == 4
    assert s["model"] == "openai:fake-cloud-m"
    assert s["per_case"] == [
        {"id": "c-1", "passed": 1, "repeat": 2},
        {"id": "c-2", "passed": 2, "repeat": 2},
    ]
    saved = json.loads(out_file.read_text(encoding="utf-8"))
    assert len(saved["rows"]) == 4
    # Verify structure_light prompt was actually sent to the fake server
    assert "Then format it:" in api.seen[0]["body"]["messages"][0]["content"]

    # Mode: light works too and sends LIGHT prompt
    api.seen.clear()
    replies2 = iter(["参考 Squirrel 的架构。", "两件事，第一写测试，第二发版。"])
    monkeypatch.setattr(C, "_send", lambda url, body, headers, timeout: (setattr(api, "reply", next(replies2)) or orig_send(url, body, headers, timeout)))
    monkeypatch.setattr(sys, "argv", ["polish.py", "eval", "--cloud", "--mode", "light", "--set", str(fixture)])
    polish.main()
    s2 = json.loads(capsys.readouterr().out)["summary"]
    assert s2["mode"] == "light" and s2["repeat"] == 1
    assert s2["per_case"] == [
        {"id": "c-1", "passed": 1, "repeat": 1},
        {"id": "c-2", "passed": 0, "repeat": 1},
    ]
    assert api.seen[0]["body"]["messages"][0]["content"] == C.LIGHT


# ------------------------------------------------------------------ Stage 5b: parallel hedge + wall-clock timeout
class _SlowFake:
    """Threading HTTP/1.1 keep-alive fake API with configurable delay, status, reply fn, or byte-by-byte trickle."""

    def __init__(self, handler_fn):
        from http.server import ThreadingHTTPServer

        self.seen = []
        self.lock = threading.Lock()
        self.stop = threading.Event()
        self.handler_fn = handler_fn
        parent = self

        class H(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def do_POST(self):
                raw = self.rfile.read(int(self.headers.get("Content-Length") or 0))
                body = json.loads(raw)
                with parent.lock:
                    parent.seen.append(body)
                action = parent.handler_fn(body, self)
                if action is None:
                    return
                status = action.get("status", 200)
                if status != 200:
                    self.send_response(status)
                    self.send_header("Content-Length", "0")
                    self.send_header("Connection", "close")
                    self.end_headers()
                    return
                d = json.dumps({
                    "choices": [{"message": {"content": action["reply"]}}],
                    "usage": {"prompt_tokens": 5, "completion_tokens": 5},
                }).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(d)))
                self.send_header("Connection", "keep-alive")
                self.end_headers()
                if action.get("trickle"):
                    step = float(action["trickle"])
                    self.wfile.flush()
                    for i in range(len(d)):
                        if parent.stop.is_set():
                            return
                        try:
                            self.wfile.write(d[i:i + 1])
                            self.wfile.flush()
                        except OSError:
                            return
                        parent.stop.wait(step)
                else:
                    self.wfile.write(d)
                    self.wfile.flush()

            def log_message(self, *a):
                pass

        self.srv = ThreadingHTTPServer(("127.0.0.1", 0), H)
        self.url = f"http://127.0.0.1:{self.srv.server_port}/v1"
        threading.Thread(target=self.srv.serve_forever, daemon=True).start()

    def close(self):
        self.stop.set()
        self.srv.shutdown()
        self.srv.server_close()


def test_hedge_switch_default_on_and_opt_out_preserves_legacy_behavior(tmp_path, monkeypatch):
    import json
    import time
    monkeypatch.setenv("BLURT_HOME", str(tmp_path))
    assert polish.CLOUD_HEDGE_DEFAULT is True
    assert polish.cloud_hedge_enabled() is True
    assert polish.HEDGE_AFTER == 1.2
    assert polish.STRUCTURE_TIMEOUT == 10.0
    assert polish.CLOUD_STRUCTURE_TIMEOUT == 6.0

    # Explicit opt-out in config.json (`record.dictation.cloud_hedge: false`) disables parallel backup while primary is slow
    (tmp_path / "config.json").write_text(json.dumps({"record": {"dictation": {"cloud_hedge": False}}}), encoding="utf-8")
    assert polish.cloud_hedge_enabled() is False
    monkeypatch.setattr(polish, "HEDGE_AFTER", 0.05)
    C.clear_pool()
    p = _SlowFake(lambda b, h: (time.sleep(0.18), {"reply": "主服务慢慢返回了。"})[1])
    b = _SlowFake(lambda b, h: {"reply": "备用服务快速返回。"})
    try:
        cfg = {"provider": "deepseek", "base_url": p.url, "model": "m1", "key": "sk-p",
               "fallbacks": [{"provider": "dashscope", "base_url": b.url, "model": "m2", "key": "sk-b"}]}
        r = polish.cloud_polish("主服务慢慢返回了", [], None, None, cfg)
        assert not r["fell_back"] and r["text"] == "主服务慢慢返回了。"
        assert len(b.seen) == 0
        assert r["cloud_timing"]["hedged"] is False
    finally:
        C.clear_pool()
        p.close(); b.close()


def test_hedge_primary_slow_backup_fast_primary_fast_no_backup_and_error_immediate(tmp_path, monkeypatch):
    import time
    monkeypatch.setenv("BLURT_HOME", str(tmp_path))
    C.clear_pool()

    p_mode = {"delay": 0.45, "status": 200, "reply": "我们先装依赖然后跑测试。"}
    b_mode = {"delay": 0.02, "status": 200, "reply": "我们先装依赖，然后跑测试。"}

    def p_fn(body, h):
        if p_mode["delay"] > 0:
            time.sleep(p_mode["delay"])
        return {"status": p_mode["status"], "reply": p_mode["reply"]}

    def b_fn(body, h):
        if b_mode["delay"] > 0:
            time.sleep(b_mode["delay"])
        return {"status": b_mode["status"], "reply": b_mode["reply"]}

    p = _SlowFake(p_fn)
    b = _SlowFake(b_fn)
    try:
        cfg = {"provider": "deepseek", "base_url": p.url, "model": "m1", "key": "sk-p", "hedge": True,
               "fallbacks": [{"provider": "dashscope", "base_url": b.url, "model": "m2", "key": "sk-b"}]}

        # 1) Primary slow, backup fast -> backup wins
        monkeypatch.setattr(polish, "HEDGE_AFTER", 0.08)
        t0 = time.perf_counter()
        r1 = polish.cloud_polish("我们先装依赖然后跑测试", [], None, None, cfg)
        dt1 = time.perf_counter() - t0
        assert not r1["fell_back"] and r1["text"] == "我们先装依赖，然后跑测试。"
        assert dt1 < 0.35
        assert r1["cloud_timing"]["hedged"] is True
        assert r1["cloud_timing"]["won"] == "fallback"
        assert r1["cloud_timing"]["service"] == "dashscope"
        assert r1["cloud_timing"]["fallback_from"] == "deepseek"
        time.sleep(0.45)  # let loser finish cleanly

        # 2) Primary fast (< HEDGE_AFTER) -> backup is NOT called
        p.seen.clear(); b.seen.clear()
        p_mode["delay"] = 0.01
        monkeypatch.setattr(polish, "HEDGE_AFTER", 0.5)
        r2 = polish.cloud_polish("我们先装依赖然后跑测试", [], None, None, cfg)
        assert not r2["fell_back"] and r2["text"] == "我们先装依赖然后跑测试。"
        assert len(p.seen) == 1 and len(b.seen) == 0
        assert r2["cloud_timing"]["hedged"] is False

        # 3) Primary immediately errors (503) -> backup launches immediately without waiting HEDGE_AFTER (2.0 s)
        p.seen.clear(); b.seen.clear()
        p_mode.update(delay=0.0, status=503)
        monkeypatch.setattr(polish, "HEDGE_AFTER", 2.0)
        t0 = time.perf_counter()
        r3 = polish.cloud_polish("我们先装依赖然后跑测试", [], None, None, cfg)
        dt3 = time.perf_counter() - t0
        assert not r3["fell_back"] and r3["text"] == "我们先装依赖，然后跑测试。"
        assert dt3 < 0.5
        assert len(p.seen) == 1 and len(b.seen) == 1
        assert r3["cloud_timing"]["fallback_from"] == "deepseek"

        # 4) Explicit cloud["hedge_after"] overrides module HEDGE_AFTER without monkeypatching
        p.seen.clear(); b.seen.clear()
        p_mode.update(delay=0.35, status=200, reply="我们先装依赖然后跑测试。")
        monkeypatch.setattr(polish, "HEDGE_AFTER", 5.0)
        r4 = polish.cloud_polish("我们先装依赖然后跑测试", [], None, None, {**cfg, "hedge_after": 0.05})
        assert not r4["fell_back"]
        assert r4["cloud_timing"]["hedged"] is True and r4["cloud_timing"]["won"] == "fallback"
        assert len(b.seen) == 1
        time.sleep(0.35)
    finally:
        C.clear_pool()
        p.close(); b.close()


def test_hedge_7s_primary_delay_finishes_under_2_5s(tmp_path, monkeypatch):
    """Injecting 7 s delay on primary returns end-to-end <= 2.5 s via backup with real 1.2 s HEDGE_AFTER."""
    import time
    monkeypatch.setenv("BLURT_HOME", str(tmp_path))
    assert polish.HEDGE_AFTER == 1.2
    C.clear_pool()
    stop_slow = threading.Event()

    def p_fn(body, h):
        stop_slow.wait(7.0)
        return {"reply": "主服务很慢才返回。"}

    p = _SlowFake(p_fn)
    b = _SlowFake(lambda body, h: (time.sleep(0.05), {"reply": "备用服务准时返回了结果。"})[1])
    try:
        cfg = {"provider": "deepseek", "base_url": p.url, "model": "m1", "key": "sk-p", "hedge": True,
               "fallbacks": [{"provider": "dashscope", "base_url": b.url, "model": "m2", "key": "sk-b"}]}
        t0 = time.perf_counter()
        r = polish.cloud_polish("备用服务准时返回了结果", [], None, None, cfg, mode="structure_light")
        elapsed = time.perf_counter() - t0
        assert not r["fell_back"] and r["text"] == "备用服务准时返回了结果。"
        assert elapsed <= 2.5, f"expected <= 2.5 s, took {elapsed:.2f} s"
        assert r["cloud_timing"]["hedged"] is True and r["cloud_timing"]["won"] == "fallback"
    finally:
        stop_slow.set()
        C.clear_pool()
        p.close(); b.close()


def test_hedge_guard_refusal_waits_for_valid_result_and_both_slow_falls_back_to_local(tmp_path, monkeypatch):
    import time
    monkeypatch.setenv("BLURT_HOME", str(tmp_path))
    C.clear_pool()
    monkeypatch.setattr(polish, "HEDGE_AFTER", 0.05)

    raw = "第一是把测试环境搭好，第二是文档要更新一下然后发给小李，第三是周五之前把演示准备好这个比较急"
    good_reply = "第一是把测试环境搭好，第二是文档要更新一下然后发给小李，第三是周五之前把演示准备好，这个比较急。"
    bad_reply = "搭测试环境。"  # fails guard (cloud_shrunk)

    # Backup arrives first with guard-failing summary; primary arrives later with valid output -> primary wins
    p = _SlowFake(lambda body, h: (time.sleep(0.25), {"reply": good_reply})[1])
    b = _SlowFake(lambda body, h: (time.sleep(0.01), {"reply": bad_reply})[1])
    try:
        cfg = {"provider": "deepseek", "base_url": p.url, "model": "m1", "key": "sk-p", "hedge": True,
               "fallbacks": [{"provider": "dashscope", "base_url": b.url, "model": "m2", "key": "sk-b"}]}
        r = polish.cloud_polish(raw, [], None, None, cfg)
        assert not r["fell_back"] and r["text"] == good_reply
        ct = r["cloud_timing"]
        assert ct["hedged"] is True and ct["won"] == "primary"
        assert ct["backup_service"] == "dashscope"
        assert ct["backup_state"] == "cloud_shrunk"
        assert isinstance(ct["hedge_delay_ms"], int) and ct["hedge_delay_ms"] >= 0
        assert isinstance(ct["backup_ms"], int) and ct["backup_ms"] >= 0
        assert isinstance(ct["backup_connect_ms"], int) and ct["backup_connect_ms"] >= 0
        assert isinstance(ct["backup_reused"], bool)
    finally:
        C.clear_pool()
        p.close(); b.close()

    # Primary wins while backup is still in-flight -> records backup_state="in_flight" and elapsed backup_ms
    stop_in_flight = threading.Event()
    p_slow = _SlowFake(lambda body, h: (time.sleep(0.24), {"reply": good_reply})[1])
    b_slower = _SlowFake(lambda body, h: (stop_in_flight.wait(3.0), {"reply": good_reply})[1])
    try:
        cfg_if = {"provider": "deepseek", "base_url": p_slow.url, "model": "m1", "key": "sk-p", "hedge": True,
                  "fallbacks": [{"provider": "dashscope", "base_url": b_slower.url, "model": "m2", "key": "sk-b"}]}
        rif = polish.cloud_polish(raw, [], None, None, cfg_if)
        assert not rif["fell_back"] and rif["text"] == good_reply
        ct_if = rif["cloud_timing"]
        assert ct_if["hedged"] is True and ct_if["won"] == "primary"
        assert ct_if["backup_service"] == "dashscope"
        assert ct_if["backup_state"] == "in_flight"
        assert isinstance(ct_if["hedge_delay_ms"], int) and ct_if["hedge_delay_ms"] >= 40
        assert isinstance(ct_if["backup_ms"], int) and ct_if["backup_ms"] >= 20
        assert "backup_connect_ms" not in ct_if and "backup_reused" not in ct_if
    finally:
        stop_in_flight.set()
        C.clear_pool()
        p_slow.close(); b_slower.close()

    # Both arrive and BOTH fail guard -> returns primary's failure result
    p_bad = _SlowFake(lambda body, h: (time.sleep(0.25), {"reply": bad_reply})[1])
    b_bad = _SlowFake(lambda body, h: (time.sleep(0.01), {"reply": "Sure! Here is a totally different English answer for you."})[1])
    try:
        cfg_bad = {"provider": "deepseek", "base_url": p_bad.url, "model": "m1", "key": "sk-p", "hedge": True,
                   "fallbacks": [{"provider": "dashscope", "base_url": b_bad.url, "model": "m2", "key": "sk-b"}]}
        rb = polish.cloud_polish(raw, [], None, None, cfg_bad)
        assert rb["fell_back"] and rb["reason"] == "cloud_shrunk"
        assert rb["cloud_timing"]["service"] == "deepseek" and rb["cloud_timing"]["hedged"] is True
        assert rb["cloud_timing"]["backup_service"] == "dashscope"
        assert rb["cloud_timing"]["backup_state"].startswith("cloud_")
    finally:
        C.clear_pool()
        p_bad.close(); b_bad.close()

    # Primary errors early (503) and sequential backup also errors (502) -> primary timing records backup failure
    p_err = _SlowFake(lambda body, h: {"status": 503, "reply": ""})
    b_err = _SlowFake(lambda body, h: {"status": 502, "reply": ""})
    try:
        cfg_err = {"provider": "deepseek", "base_url": p_err.url, "model": "m1", "key": "sk-p", "hedge": True,
                   "fallbacks": [{"provider": "dashscope", "base_url": b_err.url, "model": "m2", "key": "sk-b"}]}
        re = polish.cloud_polish(raw, [], None, None, cfg_err)
        assert re["fell_back"] and re["reason"] == "cloud_server"
        assert re["cloud_timing"]["backup_service"] == "dashscope"
        assert re["cloud_timing"]["backup_state"] == "cloud_server"
        assert isinstance(re["cloud_timing"]["backup_ms"], int)
        assert "sk-p" not in json.dumps(re["cloud_timing"]) and "sk-b" not in json.dumps(re["cloud_timing"])
    finally:
        C.clear_pool()
        p_err.close(); b_err.close()

    # Both slow -> wall-clock cloud_timeout, then Engine falls back to local model
    stop_both = threading.Event()
    p2 = _SlowFake(lambda body, h: (stop_both.wait(5.0), {"reply": good_reply})[1])
    b2 = _SlowFake(lambda body, h: (stop_both.wait(5.0), {"reply": good_reply})[1])
    try:
        cfg2 = {"provider": "deepseek", "base_url": p2.url, "model": "m1", "key": "sk-p", "hedge": True,
                "fallbacks": [{"provider": "dashscope", "base_url": b2.url, "model": "m2", "key": "sk-b"}]}
        eng = polish.Engine()
        monkeypatch.setattr(eng, "_light", lambda *a, **k: {"ok": True, "text": "本地兜底结果。", "fell_back": False, "ms": 5})
        monkeypatch.setattr(eng, "cased", lambda res, *a: res)
        t0 = time.perf_counter()
        rl = eng.polish(raw, terms=[], timeout=0.35, cloud=cfg2)
        elapsed = time.perf_counter() - t0
        assert not rl["fell_back"] and rl["text"] == "本地兜底结果。"
        assert rl["cloud_error"] == "cloud_timeout"
        assert rl["cloud_timing"]["backup_service"] == "dashscope"
        assert rl["cloud_timing"]["backup_state"] == "timeout"
        assert elapsed < 0.9
    finally:
        stop_both.set()
        C.clear_pool()
        p2.close(); b2.close()


def test_hedge_late_loser_does_not_pollute_next_pooled_request(tmp_path, monkeypatch):
    import time
    monkeypatch.setenv("BLURT_HOME", str(tmp_path))
    C.clear_pool()
    monkeypatch.setattr(polish, "HEDGE_AFTER", 0.05)

    def extract_text(body):
        return body["messages"][-1]["content"].split("Dictation: ", 1)[-1]

    def p_fn(body, h):
        txt = extract_text(body)
        if "第一句" in txt:
            time.sleep(0.30)
            return {"reply": "这是第一句测试内容！"}
        return {"reply": txt + "。"}

    def b_fn(body, h):
        txt = extract_text(body)
        if "第一句" in txt:
            time.sleep(0.01)
            return {"reply": "这是第一句测试内容。"}
        time.sleep(0.05)
        return {"reply": txt + "！"}

    p = _SlowFake(p_fn)
    b = _SlowFake(b_fn)
    try:
        cfg = {"provider": "deepseek", "base_url": p.url, "model": "m1", "key": "sk-p", "hedge": True,
               "fallbacks": [{"provider": "dashscope", "base_url": b.url, "model": "m2", "key": "sk-b"}]}
        # Request 1: backup wins while primary is still reading in background
        r1 = polish.cloud_polish("这是第一句测试内容", [], None, None, cfg)
        assert not r1["fell_back"] and r1["text"] == "这是第一句测试内容。"
        assert r1["cloud_timing"]["won"] == "fallback"

        # Request 2 immediately (while Request 1's primary is still in flight)
        r2 = polish.cloud_polish("这是第二句测试内容", [], None, None, cfg)
        assert not r2["fell_back"] and r2["text"] == "这是第二句测试内容。"

        # Wait for Request 1's losing primary to finish & return its keep-alive socket to pool, then send Request 3
        time.sleep(0.35)
        r3 = polish.cloud_polish("这是第三句测试内容", [], None, None, cfg)
        assert not r3["fell_back"] and r3["text"] == "这是第三句测试内容。"
        assert r3["cloud_timing"]["reused"] is True
    finally:
        C.clear_pool()
        p.close(); b.close()


def test_hedge_no_backup_or_same_endpoint_sends_only_once(tmp_path, monkeypatch):
    import time
    monkeypatch.setenv("BLURT_HOME", str(tmp_path))
    C.clear_pool()
    monkeypatch.setattr(polish, "HEDGE_AFTER", 0.04)

    p = _SlowFake(lambda body, h: (time.sleep(0.15), {"reply": "只有一个服务处理。"})[1])
    try:
        # No fallbacks
        cfg_none = {"provider": "deepseek", "base_url": p.url, "model": "m1", "key": "sk-p", "hedge": True}
        r1 = polish.cloud_polish("只有一个服务处理", [], None, None, cfg_none)
        assert not r1["fell_back"] and len(p.seen) == 1 and r1["cloud_timing"]["hedged"] is False

        # Fallback pointing to the SAME endpoint -> still only 1 request
        p.seen.clear()
        cfg_same = {**cfg_none, "fallbacks": [{"provider": "deepseek", "base_url": p.url, "model": "m1", "key": "sk-p"}]}
        r2 = polish.cloud_polish("只有一个服务处理", [], None, None, cfg_same)
        assert not r2["fell_back"] and len(p.seen) == 1 and r2["cloud_timing"]["hedged"] is False
    finally:
        C.clear_pool()
        p.close()


def test_a_request_that_never_answers_is_asked_again_on_a_new_connection(tmp_path, monkeypatch):
    # 2026-12-22 / 26: three takes waited 6 s for one stuck request and were typed as heard
    import time
    monkeypatch.setenv("BLURT_HOME", str(tmp_path))
    C.clear_pool()
    monkeypatch.setattr(polish, "AGAIN_AFTER", 0.1)
    ports, stuck = [], [False]

    def answer(body, h):
        ports.append(h.client_address[1])
        if stuck[0]:
            stuck[0] = False
            p.stop.wait(3)
            return None
        return {"reply": "我们先装依赖，然后跑测试。"}
    p = _SlowFake(answer)
    try:
        cfg = {"provider": "deepseek", "base_url": p.url, "model": "m1", "key": "sk-p", "hedge": True}
        assert not polish.cloud_polish("我们先装依赖然后跑测试", [], None, None, cfg)["fell_back"] and len(ports) == 1
        stuck[0] = True
        t0 = time.perf_counter()
        r = polish.cloud_polish("我们先装依赖然后跑测试", [], None, None, cfg)
        assert not r["fell_back"] and r["text"] == "我们先装依赖，然后跑测试。" and time.perf_counter() - t0 < 1.5
        assert r["cloud_timing"]["hedged"] is True and r["cloud_timing"]["won"] == "fallback"
        assert len(ports) == 3 and ports[1] == ports[0] != ports[2]        # the stuck one was the kept connection
        # a refused key is refused again: not asked twice
        p.handler_fn = lambda body, h: {"status": 401}
        p.seen.clear()
        r = polish.cloud_polish("我们先装依赖然后跑测试", [], None, None, cfg)
        assert r["fell_back"] and r["reason"] == "cloud_auth" and len(p.seen) == 1
    finally:
        C.clear_pool()
        p.close()


def test_hedge_wall_clock_enforced_on_byte_by_byte_trickle(tmp_path, monkeypatch):
    import time
    monkeypatch.setenv("BLURT_HOME", str(tmp_path))
    C.clear_pool()
    # Headers return immediately; body trickles 1 byte every 30 ms (~3 s total), never triggering per-recv socket timeout
    p = _SlowFake(lambda body, h: {"reply": "这段正文会一个字节一个字节慢慢发出来，用来验证墙钟总时限。", "trickle": 0.03})
    try:
        cfg = {"provider": "deepseek", "base_url": p.url, "model": "m1", "key": "sk-p", "hedge": True}
        t0 = time.perf_counter()
        r = polish.cloud_polish("这段正文会慢慢发出来", [], None, None, cfg, mode="structure_light", timeout=0.35)
        elapsed = time.perf_counter() - t0
        assert r["fell_back"] and r["reason"] == "cloud_timeout"
        assert elapsed < 0.75, f"wall-clock timeout not enforced: {elapsed:.2f} s"
    finally:
        C.clear_pool()
        p.close()


def test_hedge_six_concurrent_structure_requests_on_serve_no_deadlock(tmp_path, monkeypatch):
    import time
    from concurrent.futures import ThreadPoolExecutor

    monkeypatch.setenv("BLURT_HOME", str(tmp_path))
    monkeypatch.setattr(polish, "RUN_DIR", tmp_path / "run")
    monkeypatch.setattr(polish, "SERVE_FILE", tmp_path / "run" / "polish-serve.json")
    monkeypatch.setattr(polish, "supported", lambda: False)
    monkeypatch.setattr(polish, "HEDGE_AFTER", 0.05)
    C.clear_pool()

    stop_slow = threading.Event()
    p = _SlowFake(lambda body, h: (stop_slow.wait(4.0), {"reply": "主服务超时。"})[1])
    b = _SlowFake(lambda body, h: (time.sleep(0.02), {"reply": "并发结构化请求成功。"})[1])

    orig_emit = polish.emit
    monkeypatch.setattr(polish, "emit", lambda o: None)
    monkeypatch.setattr(polish, "server_exit", lambda code=0: None)
    srv_args = type("A", (), {"preload": False, "model_id": None, "idle": 60, "exit_after": 60, "parent": None, "priority": None})()
    srv_th = threading.Thread(target=polish.cmd_serve, args=(srv_args,), daemon=True)
    srv_th.start()
    try:
        deadline = time.time() + 3.0
        while not polish.SERVE_FILE.exists() and time.time() < deadline:
            time.sleep(0.02)
        assert polish.SERVE_FILE.exists()
        cfg = {"provider": "deepseek", "base_url": p.url, "model": "m1", "key": "sk-p", "hedge": True,
               "fallbacks": [{"provider": "dashscope", "base_url": b.url, "model": "m2", "key": "sk-b"}]}

        def call_one(i):
            return polish._server_call({
                "cmd": "structure", "text": "嗯并发结构化请求成功", "light": True,
                "cloud": cfg, "local_fallback": False, "timeout": 3.0,
            }, timeout=5.0)

        t0 = time.perf_counter()
        with ThreadPoolExecutor(max_workers=6) as ex:
            results = list(ex.map(call_one, range(6)))
        elapsed = time.perf_counter() - t0
        assert all(r and r.get("ok") and not r.get("fell_back") and r.get("text") == "并发结构化请求成功。" for r in results), results
        assert all(r.get("cloud_timing", {}).get("hedged") is True and r["cloud_timing"]["won"] == "fallback" for r in results)
        assert elapsed < 2.0, f"6 concurrent hedged structure requests took too long ({elapsed:.2f} s)"
    finally:
        stop_slow.set()
        polish._server_call({"cmd": "exit"}, timeout=2.0)
        srv_th.join(timeout=3.0)
        monkeypatch.setattr(polish, "emit", orig_emit)
        C.clear_pool()
        p.close(); b.close()


def test_hedge_respects_explicit_structure_timeout_ms(tmp_path, monkeypatch):
    monkeypatch.setenv("BLURT_HOME", str(tmp_path))
    # Unset -> CLOUD_STRUCTURE_TIMEOUT = 6.0 (local STRUCTURE_TIMEOUT remains 10.0)
    assert polish._cloud_structure_timeout_s() == 6.0
    assert polish.structure_timeout_s() == 10.0
    # Explicit user structure_timeout_ms wins for both cloud and local
    (tmp_path / "config.json").write_text(json.dumps({"record": {"dictation": {"structure_timeout_ms": 8500}}}), encoding="utf-8")
    assert polish._cloud_structure_timeout_s() == 8.5
    assert polish.structure_timeout_s() == 8.5


def test_stage2_prompt_hygiene_and_structure_light_examples_isolation(api):
    # Held-out Stage 1 fixture words must never appear in any prompt or example.
    held_out = ("squirrel", "paste", "redis", "anti", "https", "vps", "ssl", "spotlight", "superlight")
    prompts = [
        C.WRITTEN_FORMS,
        C.LIGHT,
        polish.SYSTEM,
        polish.SYSTEM_STRUCTURE,
        polish.structure_light_system(),
        polish.SYSTEM_ORGANIZE,
        *[t for pair in C.EXAMPLES for t in pair],
        *[t for pair in polish.STRUCTURE_EXAMPLES for t in pair],
        *[t for pair in polish.STRUCTURE_LIGHT_EXAMPLES for t in pair],
        *[t for pair in polish.ORGANIZE_EXAMPLES for t in pair],
    ]
    joined = "\n".join(prompts).lower()
    for word in held_out:
        assert not re.search(rf"(?<![a-z]){re.escape(word)}(?![a-z])", joined), f"held-out word {word!r} found in prompt"

    # STRUCTURE_LIGHT_EXAMPLES adds cloud-only examples without altering local STRUCTURE_EXAMPLES
    assert len(polish.STRUCTURE_LIGHT_EXAMPLES) == len(polish.STRUCTURE_EXAMPLES) + 1
    assert polish.STRUCTURE_LIGHT_EXAMPLES[:-1] == polish.STRUCTURE_EXAMPLES
    extra_q, _ = polish.STRUCTURE_LIGHT_EXAMPLES[-1]
    assert all(q != extra_q for q, _ in polish.STRUCTURE_EXAMPLES)
    assert any(m["content"] == extra_q for m in polish.messages("这是一句测试的话", mode="structure")) is False

    # Cloud structure_light sends STRUCTURE_LIGHT_EXAMPLES, while cloud structure sends STRUCTURE_EXAMPLES
    cfg = {"provider": "openai", "base_url": api.url + "/v1", "model": "m", "key": "k"}
    api.reply = "这是一句测试的话。"
    polish.cloud_polish("这是一句测试的话", [], None, None, cfg, mode="structure_light")
    sl_msgs = api.seen[-1]["body"]["messages"]
    assert any(m["content"] == extra_q for m in sl_msgs)
    polish.cloud_polish("这是一句测试的话", [], None, None, cfg, mode="structure")
    st_msgs = api.seen[-1]["body"]["messages"]
    assert not any(m["content"] == extra_q for m in st_msgs)


def test_a_server_without_a_model_waits_for_the_service_beside_its_loop(api, tmp_path, monkeypatch):
    """Windows, Linux, an Intel Mac: the polish server only passes on what a service answers. While it waits, it answers the
    app's ping (a server that doesn't is taken for a stuck one) and asks for another text (a long dictation's part, then its
    end)."""
    import socket
    import time
    gate = threading.Event()
    post = api.srv.RequestHandlerClass.do_POST

    def slow(self):
        gate.wait(10)
        post(self)
    monkeypatch.setattr(api.srv.RequestHandlerClass, "do_POST", slow)
    monkeypatch.setattr(api.srv, "process_request", lambda r, a: threading.Thread(
        target=lambda: (api.srv.finish_request(r, a), api.srv.shutdown_request(r)), daemon=True).start())
    api.reply = "把登录页的按钮改成紫色。"
    monkeypatch.setattr(polish, "RUN_DIR", tmp_path / "run")
    monkeypatch.setattr(polish, "SERVE_FILE", tmp_path / "run" / "polish-serve.json")
    monkeypatch.setattr(polish, "supported", lambda: False)
    a = polish.argparse.Namespace(model_id=None, priority="normal", parent=None, preload=False, idle=600.0, exit_after=600.0)
    server = threading.Thread(target=polish.cmd_serve, args=(a,), daemon=True)
    server.start()
    until = time.time() + 10
    while not polish.SERVE_FILE.exists() and time.time() < until:
        time.sleep(0.02)
    info = json.loads(polish.SERVE_FILE.read_text())

    def send(req):
        c = socket.create_connection(("127.0.0.1", info["port"]), timeout=10)
        c.sendall((json.dumps({"token": info["token"], **req}) + "\n").encode())
        return c

    def answer(c):
        with c, c.makefile() as f:
            return json.loads(f.readline())
    req = {"cmd": "structure", "text": "嗯把登录页的那个按钮改成紫色", "light": True, "layout": "auto", "local_fallback": False,
           "cloud": cloud(api), "vocab": []}
    first, second = send(req), send({**req, "cmd": "polish"})
    t0 = time.time()
    assert answer(send({"cmd": "ping"}))["ok"] and time.time() - t0 < 2
    gate.set()
    r = answer(first)
    assert (r["text"], r["layout"], r["fell_back"]) == (api.reply, "auto", False)
    assert answer(second)["text"] == api.reply
    assert answer(send({"cmd": "exit"}))["ok"]
    server.join(5)
    assert not server.is_alive()


def test_memory_pressure_exit_keeps_a_cloud_only_polish_server(tmp_path, monkeypatch):
    """MemoryPressure asks idle servers to give back 1–4 GB of MLX weights; a server holding no local model stays up."""
    import socket
    import threading
    import time

    monkeypatch.setattr(polish, "RUN_DIR", tmp_path / "run")
    monkeypatch.setattr(polish, "SERVE_FILE", tmp_path / "run" / "polish-serve.json")
    monkeypatch.setattr(polish, "supported", lambda: False)
    a = polish.argparse.Namespace(model_id=None, priority="normal", parent=None, preload=False, idle=600.0, exit_after=600.0)
    server = threading.Thread(target=polish.cmd_serve, args=(a,), daemon=True)
    server.start()
    until = time.time() + 10
    while not polish.SERVE_FILE.exists() and time.time() < until:
        time.sleep(0.02)
    info = json.loads(polish.SERVE_FILE.read_text())

    def call(req):
        with socket.create_connection(("127.0.0.1", info["port"]), timeout=5) as c:
            c.sendall((json.dumps({"token": info["token"], **req}) + "\n").encode())
            with c.makefile() as f:
                return json.loads(f.readline())

    kept = call({"cmd": "exit", "reason": "memory_pressure"})
    assert (kept["ok"], kept.get("ended")) == (True, False)
    assert call({"cmd": "ping"})["ok"] is True

    ended = call({"cmd": "exit"})
    assert (ended["ok"], ended.get("ended")) == (True, True)
    server.join(5)
    assert not server.is_alive()


def test_frontmost_app_name_is_not_injected_into_words_on_unrelated_dictation(api):
    """App: Antigravity alone must not pull Antigravity into vocab.relevant (local polish) or let cloud polish
    overwrite unrelated nouns (e.g. 蓝卡 → Antigravity); cloud polish passes full active vocab for cross-script
    homophones and relies on the unspoken-terms guard."""
    import dictation_vocab as vocab
    terms = [{"term": "Antigravity", "sounds_like": ["反重力"]}, {"term": "Claude Code"}]
    vctx = polish.context_for_vocab({"app": "Antigravity"})
    assert vocab.relevant(vocab.normalize(terms), "蓝卡我到时候登录一下。", vctx) == []
    api.reply = "Antigravity 我到时候登录一下。"
    r = polish.cloud_polish(
        "蓝卡我到时候登录一下。", terms, {"app": "Antigravity"}, None, cloud(api), mode="auto"
    )
    assert not r["fell_back"] and "蓝卡" in r["text"] and "Antigravity" not in r["text"]
    user_msg = api.seen[-1]["body"]["messages"][-1]["content"]
    assert "App: Antigravity" in user_msg


def test_vocab_still_selected_via_alias_field_text_title_or_second_transcript(api):
    terms = [{"term": "Antigravity", "sounds_like": ["反重力"]}]
    api.reply = "看一下 Antigravity 的配置。"
    # 1. Alias in raw still selects Antigravity
    polish.cloud_polish("看一下反重力的配置。", terms, {"app": "Antigravity"}, None, cloud(api), mode="auto")
    assert "Words: Antigravity" in api.seen[-1]["body"]["messages"][-1]["content"]
    # 2. Mention in second transcript (Also heard) still selects Antigravity
    polish.cloud_polish(
        "看一下配置。", terms, {"app": "Antigravity", "second": "看一下 Antigravity 配置"}, None, cloud(api), mode="auto"
    )
    assert "Words: Antigravity" in api.seen[-1]["body"]["messages"][-1]["content"]
    # 3. Mention in field text before cursor still selects Antigravity
    n = len(api.seen)
    polish.cloud_polish(
        "再看下配置。", terms, {"app": "Antigravity", "before": "打开 Antigravity "}, None, cloud(api), mode="auto"
    )
    assert "Words: Antigravity" in api.seen[n]["body"]["messages"][-1]["content"]

def test_the_time_limit_set_in_settings_holds_for_the_cloud(monkeypatch):
    # #181: whatever Settings said, a cloud answer had 4 s, and 2.6 s with a local model beside it
    import polish as P
    conf = {}
    monkeypatch.setattr(P, "dictation_config", lambda: conf)
    given = []

    def complete(cfg, msgs, limit, max_tokens=0):
        given.append(limit)
        raise C.CloudError("timeout", "slow")
    monkeypatch.setattr(C, "complete", complete)
    text = "我们明天下午三点开会讨论一下这个方案"
    ask = {"provider": "deepseek", "key": "k"}

    def limits():
        P.cloud_polish(text, [], None, None, ask)
        return given[-1], P.cloud_patience(text)[1]
    light, beside = limits()
    assert 4 <= light < 5 and beside < 3                    # not set: as before
    conf["polish_timeout_ms"] = 30000
    light, beside = limits()
    assert 30 <= light < 31 and beside == 30
    conf["polish_timeout_ms"] = 1000                        # a short one never makes the cloud's shorter
    light, beside = limits()
    assert 4 <= light < 5 and beside < 3
    # Server ask() without explicit timeout (how Dictation.swift / engine.rs call cloud Light) honors CLOUD_TIMEOUT / polish_timeout_ms
    given.clear()
    eng = P.Engine()
    eng.polish(text, None, None, [], None, None, ask, local_fallback=False)
    assert 4 <= given[-1] < 5
    conf["polish_timeout_ms"] = 30000
    eng.polish(text, None, None, [], None, None, ask, local_fallback=False)
    assert 30 <= given[-1] < 31
