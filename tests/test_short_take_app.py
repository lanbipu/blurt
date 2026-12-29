"""A take of a few plain Chinese characters is typed as heard, in the real app (docs/design/dictation.md, `plainShort`): the service
isn't asked, in Light or Structured. macOS only, BLURT_GUI_TESTS=1 (BLURT_GUI_APP: an app already built). Speech and the cloud model
are stand-ins (test_learn_names_app.py); the text goes into the app's own test pad, nowhere else."""
from __future__ import annotations

import http.server
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import test_gui_layout as gui  # noqa: E402
from test_warm_server_app import SERVER, UV  # noqa: E402


class Cloud(http.server.BaseHTTPRequestHandler):
    """The cloud service: counts what it is asked, and hands the words back."""
    asked: list = []

    def do_POST(self):
        last = json.loads(self.rfile.read(int(self.headers["Content-Length"])))["messages"][-1]["content"]
        Cloud.asked.append(last)
        out = json.dumps({"choices": [{"message": {"role": "assistant", "content": last.rsplit("Dictation: ", 1)[-1]},
                                       "finish_reason": "stop"}], "usage": {}}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)

    def log_message(self, *a):
        pass


@unittest.skipUnless(sys.platform == "darwin" and os.environ.get("BLURT_GUI_TESTS") == "1", "GUI test")
class ShortTake(unittest.TestCase):
    def start(self, style: str) -> None:
        Cloud.asked = []
        self.tmp = Path(tempfile.mkdtemp()).resolve()
        self.addCleanup(self.tidy)          # runs last, once the app is gone
        app = Path(os.environ["BLURT_GUI_APP"]).expanduser() if os.environ.get("BLURT_GUI_APP") else gui.build_app(self.tmp)
        srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Cloud)
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        self.addCleanup(srv.shutdown)
        self.home, ws, skill = self.tmp / "home", self.tmp / "ws", self.tmp / "skill"
        shutil.copytree(gui.ROOT / "skills" / "blurt", skill, ignore=shutil.ignore_patterns("recorder", "__pycache__"))
        (skill / "scripts" / "transcribe.py").write_text(SERVER)
        for d in (self.home / "bin", self.home / "dictation", ws):
            d.mkdir(parents=True)
        (self.home / "bin" / "uv").write_text(UV)
        (self.home / "bin" / "uv").chmod(0o755)
        (self.home / "dictation" / "vocabulary.json").write_text(json.dumps({"schema": 2, "terms": [
            {"term": "Houdini", "sounds_like": ["虎迪尼"], "source": "manual", "state": "active", "seen": 1}]}))
        (self.home / "config.json").write_text(json.dumps({
            "record": {"install_app": False, "dictation": {"cloud_hint_shown": True, "sounds": False, "style": style},
                       "cloud": {"v": 2, "services": [{"id": "custom-1", "preset": "custom-openai", "name": "Test",
                                                       "base_url": f"http://127.0.0.1:{srv.server_port}/v1"}],
                                 "jobs": {"polish": {"service": "custom-1", "model": "test"}}}},
            "skill_dir": str(skill), "app": {"onboarded": True}}))
        wav = self.tmp / "said.wav"
        subprocess.run(["say", "-o", str(wav), "--data-format=LEI16@16000", "one two three"], check=True)
        self.app = gui.App(gui.isolated_copy(app, self.tmp), self.home, ws, "zh-Hans", self.tmp / "app.log")
        self.app.extra_env = {"PATH": f"{self.home / 'bin'}:/usr/bin:/bin:/usr/sbin:/sbin:{os.environ.get('PATH', '')}",
                              "BLURT_TEST_CLOUD_KEY": "test", "BLURT_TEST_PASTEBOARD": f"dev.blurt.test.short.{os.getpid()}"}
        self.app.start()
        self.addCleanup(self.app.stop)
        for c in ("dictation testpad", f"dictation wav {wav}"):
            self.app.do(c, "shell", 0.4)

    def tidy(self) -> None:
        """The stand-in speech server outlives the app and ignores SIGTERM: end it, and leave nothing behind."""
        try:
            os.kill(json.loads((self.home / "run" / "asr-serve.json").read_text())["pid"], signal.SIGKILL)
        except (AttributeError, OSError, ValueError, KeyError):
            pass
        shutil.rmtree(self.tmp, ignore_errors=True)

    def takes(self) -> list[dict]:
        f = self.home / "dictation" / "history.jsonl"
        return [json.loads(line) for line in f.read_text().splitlines() if line.strip()] if f.exists() else []

    def say(self, heard: str) -> tuple[dict, int]:
        """→ the take's history, and how often the service was asked about it"""
        (self.home / "heard.txt").write_text(heard)
        n, asked = len(self.takes()), len(Cloud.asked)
        self.app.mark()
        self.app.do("dictation toggle", "shell", 0)
        self.app.wait("dictation_start", timeout=20)
        time.sleep(1.5)
        self.app.do("dictation toggle", "shell", 0)
        until = time.time() + 20
        while len(self.takes()) == n and time.time() < until:
            time.sleep(0.05)
        self.assertGreater(len(self.takes()), n, heard)
        return self.takes()[-1], len(Cloud.asked) - asked

    def check(self, style: str) -> None:
        self.start(style)
        polished, n = self.say("先看一下日志，然后再部署。")
        self.assertGreater(n, 0, "the service polishes")
        self.assertNotEqual(polished.get("reason"), "short")
        for heard in ("全部修复。", "可以的。"):
            take, n = self.say(heard)
            self.assertEqual((n, take["reason"], take["fell_back"], take["text"].strip()), (0, "short", False, heard.rstrip("。")), heard)
        # into the middle of a text: a few characters come without the speech model's full stop, a longer take keeps its own
        for heard, typed in (("从而验证。", "从而验证"), ("现在的进度。", "现在的进度。")):
            self.app.do("dictation testpad set 先跑一遍。▮结果对不对。", "shell", 0.4)
            take, _ = self.say(heard)
            self.assertEqual(take["text"].strip(), typed, heard)
        for heard in ("Review一遍。", "一二三。", "虎迪尼。"):
            take, n = self.say(heard)
            self.assertGreater(n, 0, heard)
            self.assertNotEqual(take.get("reason"), "short", heard)

    def test_light(self):
        self.check("light")

    def test_structured(self):
        self.check("structured")


if __name__ == "__main__":
    unittest.main()
