#!/usr/bin/env python3
"""OpenAI の Responses API の偽物。API キーなしで、`Koebumi --meeting-cue-eval` の通信まわりを確かめるために使う。
    python3 -I scripts/meeting-cue/fake_server.py --port 8787 --log /tmp/requests.jsonl
    OPENAI_BASE_URL=http://127.0.0.1:8787/v1 OPENAI_API_KEY=fake Koebumi --meeting-cue-eval \\
        --cases scripts/meeting-cue/fake-cases.json --materials scripts/meeting-cue/materials --concurrency 16
合格するのは、id が ng- で始まる例の外の全部。

答えは、最後の発言に含まれる語で決める（賢さは測れない）。
    相づち・進行の確認 → 質問ではない / 「資料外」→ 資料にありません / 「一部」→ 資料にないことを書く / 「言葉の意味」→ 一般的な知識の印
    「混雑」→ 最初の 2 回は 429 / 「過負荷」→ 503（1 回目だけ）/ 「切断」→ 途中で切る / 「拒否」→ refusal
    「長い制限」→ 待ち時間の長い上限超過 / 「残高」→ 残高なし（429）/ 「中の残高」→ 残高なし（ストリームの中）
    「失敗」→ response.failed（1 回目だけ）/ 「長さ」→ response.incomplete / 「出典が先」「出典が途中」「範囲外」「出典なし」→ 出典の行の違い
    「同じ行」→ 出典の行に答えが続く / 「無言」→ 何も返さない / 「黙る」→ 1 回目だけ何も返さない / 「途中で止まる」→ 書きかけで黙る
    「開いたまま」→ 終わりの知らせの後も接続を閉じない / 「多すぎ」→ 1 回の量だけで上限を超える / 「後から印」→ 答えの後に [NONE]
    キーが wrong なら、どの呼び出しも 401
"""
import argparse
import hashlib
import json
import re
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

lock = threading.Lock()
attempts = {}
cached = set()


def openai_problem(body):
    """本物の Responses API なら 400 になるところと、アプリが守ることを探す"""
    if body["model"] != "gpt-6-luna":
        return "model"
    if body.get("store") is not False or body.get("stream") is not True:
        return "store / stream"
    if body.get("prompt_cache_options") != {"mode": "explicit"}:
        return "prompt_cache_options"
    developer, user = body["input"]
    if (developer["role"], user["role"]) != ("developer", "user"):
        return "roles"
    if developer["content"][-1].get("prompt_cache_breakpoint") != {"mode": "explicit"} or "prompt_cache_breakpoint" in user["content"][-1]:
        return "prompt_cache_breakpoint"
    return None


OPENAI_TEXTS = [
    ("資料外", "資料にありません"),
    ("一部", "月額は 1,200 円です。\n資料にないこと: 解約したときの返金\n出典: 1"),
    ("出典が先", "出典: 1, 2\n音声は、この Mac の中で文字にします。\n- モデルは設定で選べます"),
    ("出典が途中", "月額は 1,200 円です。\n出典: 1\n資料にないこと: 解約したときの返金"),
    ("範囲外", "音声は、この Mac の中で文字にします。\n出典: 1, 9999"),
    ("出典なし", "音声は、この Mac の中で文字にします。"),
    ("同じ行", "出典: 1 月額は 1,200 円です。\n- 年払いもあります"),
    ("インターネット", "つながっていなくても使えます。\n出典: 1"),
    ("おすすめ", "日本語では Haas ja v1.5 が一番正確です。\n出典: 1"),
    ("登録", "単語は、設定の辞書に登録します。\n出典: 1"),
    ("言葉の意味", "消費税の控除に、登録番号の入った請求書が要る制度です。\n出典: 一般知識"),
    ("後から印", "音声は、この Mac の中で文字にします。\n[NONE]"),
]


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def reply(self, status, obj, headers=()):
        data = json.dumps(obj, ensure_ascii=False).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        for k, v in headers:
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(data)

    def event(self, obj):
        data = f"event: {obj['type']}\ndata: {json.dumps(obj, ensure_ascii=False)}\n\n".encode()
        self.wfile.write(f"{len(data):x}\r\n".encode() + data + b"\r\n")
        self.wfile.flush()

    def openai(self, raw):
        body = json.loads(raw)
        # 実際の応答と同じく、キーの一部を返す。画面やログに出してはいけない
        if self.headers.get("Authorization") == "Bearer wrong":
            return self.reply(401, {"error": {"message": "Incorrect API key provided: sk-wrong-KEYPART.", "type": "invalid_request_error", "param": None, "code": "invalid_api_key"}})
        # 送られてきたバイト列の、資料の終わりまで
        head = raw[:raw.index('"role":"developer"}'.encode())]
        tail = body["input"][1]["content"][0]["text"]
        found = re.search(r"<発言 話者=\"相手\">\n(.*?)\n</発言>", tail, re.S)
        said = found.group(1) if found else ""
        prefix = (head, body["model"], body["reasoning"]["effort"])
        with lock:
            hit = prefix in cached
            attempts[(body["model"], tail)] = attempt = attempts.get((body["model"], tail), 0) + 1
            if args.log:
                with open(args.log, "a") as f:
                    f.write(json.dumps({"model": body["model"], "effort": body["reasoning"]["effort"], "keys": sorted(body), "at": round(time.time(), 2),
                                        "prefix_sha256": hashlib.sha256(head).hexdigest(), "cache_hit": hit, "attempt": attempt, "tail": tail}, ensure_ascii=False) + "\n")
        wrong = openai_problem(body)
        if wrong:
            return self.reply(400, {"error": {"message": wrong, "type": "invalid_request_error", "param": None, "code": None}})
        balance = {"message": "You have no credits remaining.", "type": "insufficient_quota", "param": None, "code": "credit_balance_exhausted"}
        if "残高" in said and "中の残高" not in said:
            return self.reply(429, {"error": balance})
        if "過負荷" in said and attempt == 1:
            return self.reply(503, {"error": {"message": "Overloaded", "type": "service_unavailable_error", "param": None, "code": "server_is_overloaded"}}, [("retry-after-ms", "200")])

        if re.search("なるほど|見えて|聞こえ|了解|^はい[。、]?$", said):
            text = "[NONE]"
        else:
            text = next((t for word, t in OPENAI_TEXTS if word in said),
                        "音声は、この Mac の中で文字にします。\n- 外に送るのは、クラウドの認識を選んだときだけです\n- モデルは設定で選べます\n出典: 1, 2")
        # 指示文に合わせて、Luna は出典の行を先に書く
        lines = text.split("\n")
        if lines[-1].startswith("出典"):
            text = "\n".join([lines[-1]] + lines[:-1])
        size, asked = len(head.decode()), len(tail)
        think = 20
        usage = {"input_tokens": size + asked, "output_tokens": len(text) + think, "output_tokens_details": {"reasoning_tokens": think},
                 "input_tokens_details": {"cached_tokens": size if hit else 0, "cache_write_tokens": 0 if hit else size}}
        response = {"id": "resp_fake", "object": "response", "model": body["model"], "status": "in_progress", "service_tier": "auto", "error": None, "incomplete_details": None, "usage": None}
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Transfer-Encoding", "chunked")
        self.end_headers()

        def fail(message, code, kind):
            # 本物で届いた形（文書の例と違い、code と message は error の中に入る）
            self.event({"type": "error", "sequence_number": 2, "error": {"message": message, "type": kind, "code": code, "param": None}})
            self.wfile.write(b"0\r\n\r\n")

        def finish(kind, **changes):
            self.event({"type": kind, "response": {**response, "service_tier": "default", **changes}})
            self.wfile.write(b"0\r\n\r\n")

        try:
            self.event({"type": "response.created", "response": response})
            limit = "Rate limit reached for %s in organization org-FAKE on tokens per min (TPM): Limit 60000, Used 52459, Requested 27729. Please try again in %s."
            if "混雑" in said and attempt <= 2:
                return fail(limit % (body["model"], "250ms"), "rate_limit_exceeded", "tokens")
            if "多すぎ" in said:
                return fail(limit.replace("27729", "69,210") % (body["model"], "250ms"), "rate_limit_exceeded", "tokens")
            if "無言" in said or ("黙る" in said and attempt == 1):
                return time.sleep(40)
            if "長い制限" in said:
                return fail(limit % (body["model"], "78h10m10.499s"), "rate_limit_exceeded", "tokens")
            if "中の残高" in said:
                return fail(balance["message"], balance["code"], balance["type"])
            if "失敗" in said and attempt == 1:
                return finish("response.failed", status="failed", error={"code": "server_error", "message": "The model failed to generate a response."})
            time.sleep(args.answer_delay)
            with lock:
                cached.add(prefix)
            for n, start in enumerate(range(0, len(text), args.piece)):
                self.event({"type": "response.output_text.delta", "output_index": 0, "content_index": 0, "delta": text[start:start + args.piece]})
                time.sleep(args.token_delay)
                if start >= 24 and "切断" in said:
                    self.close_connection = True
                    return self.connection.close()
                if start >= 24 and "途中で止まる" in said:
                    return time.sleep(40)
                if start >= 24 and "長さ" in said:
                    return finish("response.incomplete", status="incomplete", incomplete_details={"reason": "max_output_tokens"}, usage=usage)
                if n == 1 and "拒否" in said:
                    self.event({"type": "response.refusal.delta", "delta": "I can't help with that."})
                    break
            if "開いたまま" in said:
                self.event({"type": "response.completed", "response": {**response, "service_tier": "default", "status": "completed", "usage": usage}})
                return time.sleep(40)
            finish("response.completed", status="completed", usage=usage)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def do_POST(self):
        raw = self.rfile.read(int(self.headers["Content-Length"]))
        if self.path == "/v1/responses":
            return self.openai(raw)
        self.reply(404, {"error": {"message": "not found"}})


parser = argparse.ArgumentParser()
parser.add_argument("--port", type=int, default=8787)
parser.add_argument("--log")
parser.add_argument("--answer-delay", type=float, default=0.6)
parser.add_argument("--token-delay", type=float, default=0.03)
parser.add_argument("--piece", type=int, default=2, help="OpenAI の答えを、何文字ずつ届けるか")
args = parser.parse_args()
ThreadingHTTPServer.request_queue_size = 64
ThreadingHTTPServer(("127.0.0.1", args.port), Handler).serve_forever()
