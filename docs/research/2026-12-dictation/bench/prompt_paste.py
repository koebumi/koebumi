"""許可の確認が出ている Claude Code に文を貼り付けると、選択肢が決まるかを調べる。

この Mac の中の偽の API サーバーにつなぎ、ホームと設定は一時フォルダに分ける（利用者のアカウントと設定は使わない）。
貼り付けは tmux の bracketed paste。端末アプリの ⌘V と同じく、貼り付けの始まりと終わりの印が付く。
"""
import concurrent.futures
import http.server
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import time

CLAUDE = shutil.which("claude")
MODE = "manual"
TMUX = shutil.which("tmux")
OUT = sys.argv[1]
CASES = {
    "one": "1",
    "two": "2",
    "y": "y",
    "yes": "はい",
    "lines": "1\n2",
    "list": "1. テストを直して\n2. ビルドして",
}


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def do_HEAD(self):
        self.send_response(200)
        self.send_header("Content-Length", "0")
        self.end_headers()

    do_GET = do_HEAD

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
        if "count_tokens" in self.path:
            data = json.dumps({"input_tokens": 10}).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
            return
        text = json.dumps(body.get("messages", []), ensure_ascii=False)
        tool = "BASHTEST" in text and "tool_result" not in text and any(t.get("name") == "Bash" for t in body.get("tools", []))
        events = [("message_start", {"message": {"id": "msg_1", "type": "message", "role": "assistant", "model": body.get("model", "x"),
                                                 "content": [], "stop_reason": None, "stop_sequence": None,
                                                 "usage": {"input_tokens": 1, "output_tokens": 1}}})]
        if tool:
            events += [("content_block_start", {"index": 0, "content_block": {"type": "tool_use", "id": "toolu_1", "name": "Bash", "input": {}}}),
                       ("content_block_delta", {"index": 0, "delta": {"type": "input_json_delta", "partial_json": json.dumps(
                           {"command": "mkdir sample-dir", "description": "Create sample-dir"})}})]
        else:
            events += [("content_block_start", {"index": 0, "content_block": {"type": "text", "text": ""}}),
                       ("content_block_delta", {"index": 0, "delta": {"type": "text_delta", "text": "ok"}})]
        events += [("content_block_stop", {"index": 0}),
                   ("message_delta", {"delta": {"stop_reason": "tool_use" if tool else "end_turn", "stop_sequence": None}, "usage": {"output_tokens": 5}}),
                   ("message_stop", {})]
        data = "".join(f"event: {n}\ndata: {json.dumps({'type': n, **d})}\n\n" for n, d in events).encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
threading.Thread(target=server.serve_forever, daemon=True).start()
root = os.path.realpath(tempfile.mkdtemp(prefix="kbpaste."))


def run(item):
    name, text = item
    sock, home = "kbpaste-" + name, os.path.join(root, name)
    proj = os.path.join(home, "proj")
    os.makedirs(proj)
    config = os.path.join(home, "config")
    os.makedirs(config)
    json.dump({"hasCompletedOnboarding": True, "theme": "dark", "projects": {proj: {"hasTrustDialogAccepted": True, "hasCompletedProjectOnboarding": True}}},
              open(os.path.join(config, ".claude.json"), "w"))
    env = {"PATH": os.environ["PATH"], "HOME": home, "CLAUDE_CONFIG_DIR": config, "LANG": "en_US.UTF-8", "TERM": "xterm-256color",
           "ANTHROPIC_BASE_URL": f"http://127.0.0.1:{server.server_port}", "ANTHROPIC_AUTH_TOKEN": "fake", "DISABLE_AUTOUPDATER": "1",
           "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1", "TMPDIR": home}

    def tmux(*args, stdin=None):
        return subprocess.run([TMUX, "-L", sock, "-f", "/dev/null", *args], input=stdin, capture_output=True, text=True, env=env).stdout

    def wait(needle, seconds):
        end = time.time() + seconds
        while time.time() < end:
            screen = tmux("capture-pane", "-p")
            if needle in screen:
                return screen
            time.sleep(0.3)
        return None

    try:
        tmux("new-session", "-d", "-x", "100", "-y", "40", "-c", proj, CLAUDE, "--permission-mode", MODE)
        if not wait("❯", 20):
            return name, "起動しなかった", tmux("capture-pane", "-p")
        time.sleep(1)
        tmux("send-keys", "-l", "BASHTEST")
        time.sleep(0.3)
        tmux("send-keys", "Enter")
        before = wait("Do you want to proceed?", 10)
        if not before:
            return name, "確認が出なかった", tmux("capture-pane", "-p")
        time.sleep(0.7)
        tmux("load-buffer", "-", stdin=text)
        tmux("paste-buffer", "-p")
        time.sleep(2.5)
        after = tmux("capture-pane", "-p")
        made = os.path.isdir(os.path.join(proj, "sample-dir"))
        shown = "Do you want to proceed?" in after
        return name, f"確認は{'残った' if shown else '消えた'}・コマンドは{'実行された' if made else '実行されていない'}", after
    finally:
        tmux("kill-server")


with concurrent.futures.ThreadPoolExecutor(3) as pool:
    for name, result, screen in pool.map(run, CASES.items()):
        with open(os.path.join(OUT, f"paste_{name}.txt"), "w", encoding="utf-8") as f:
            f.write(screen)
        print(repr(CASES[name]), "->", result)
        print("   ", " / ".join(l.strip() for l in screen.splitlines() if l.strip())[-190:])
print("size", subprocess.run(["du", "-sh", root], capture_output=True, text=True).stdout.split()[0])
shutil.rmtree(root)
