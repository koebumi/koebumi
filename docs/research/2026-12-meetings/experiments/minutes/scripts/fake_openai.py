"""手元で動かす、偽の OpenAI 互換サーバー。評価の CLI が最後まで動くことを確かめるためのもの。

正解（../<名前>.json の gold）から議事録を作って返すので、成績はほぼ満点になる。
わざと混ぜる誤り: 会議ごとの最初の返事は途中で切れた JSON にする。ない番号の根拠を 1 行足す。
形の指定（response_format）の扱いは 2 種類ある。どちらも、指示の文に形が書かれていなければ、別の形で返す。
  refuse  JSON スキーマを 400 で断る
  ignore  断らずに、黙って無視する
使い方: python3 fake_openai.py 8765 refuse|ignore [要求を残すファイル]
"""
import json, pathlib, re, sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

folder = pathlib.Path(__file__).parent.parent
cases = {p.stem: json.loads(p.read_text()) for p in folder.glob("*.json")}
mode = sys.argv[2]
assert mode in ("refuse", "ignore")
log = open(sys.argv[3], "w") if len(sys.argv) > 3 else None
seen = set()
last = [None]

def answer(case):
    say = {u["id"]: u["text"] for u in case["utterances"]}
    def line(item, key="text"):
        d = {key: " ".join(g[0] for g in item["match"]), "sources": (item.get("sources") or [1])[:3]}
        if key == "task": d |= {"owner": (item.get("owner") or [""])[0], "due": (item.get("due") or [""])[0]}
        return d
    def part(name, key="text"): return [line(i, key) for i in case["gold"][name] if not i.get("optional")]
    return {"title": case.get("title", ""), "topics": [{"heading": "話題", "points": [{"text": "ない番号の行", "sources": [99999]}]}],
            "decisions": part("decisions"), "actions": part("actions", "task"), "openQuestions": part("openQuestions"), "summary": part("summary")}

class Handler(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if log: log.write(json.dumps(body, ensure_ascii=False) + "\n"); log.flush()
        if mode == "refuse" and body.get("response_format", {}).get("type") == "json_schema":
            return self.send(400, "application/json", json.dumps({"error": {"message": "response_format json_schema is not supported"}}))
        user = body["messages"][1]["content"]
        # 分けた会議の最後のまとめには発言の文が入らないので、直前に見た会議として答える
        score, name = max((sum(len(u["text"]) > 12 and u["text"] in user for u in c["utterances"]), n) for n, c in cases.items())
        if score: last[0] = name
        case = cases[last[0]]
        said = body["messages"][0]["content"]
        told = all(key in said for key in ('"decisions"', '"openQuestions"', '"sources"'))
        text = json.dumps(answer(case) if told else {"meeting_minutes": {"decided": [d["text"] for d in answer(case)["decisions"]]}}, ensure_ascii=False)
        if case["id"] not in seen:
            seen.add(case["id"]); text = text[: len(text) // 2]
        events = [{"choices": [{"delta": {"content": text[i:i + 50]}}]} for i in range(0, len(text), 50)]
        events += [{"choices": [{"delta": {}, "finish_reason": "stop"}]}, {"choices": [], "usage": {"prompt_tokens": len(user) // 2, "completion_tokens": len(text) // 2}}]
        self.send(200, "text/event-stream", "".join("data: " + json.dumps(e, ensure_ascii=False) + "\n\n" for e in events) + "data: [DONE]\n\n")
    def send(self, status, kind, text):
        data = text.encode()
        self.send_response(status); self.send_header("Content-Type", kind); self.send_header("Content-Length", str(len(data))); self.end_headers()
        self.wfile.write(data)

ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), Handler).serve_forever()
