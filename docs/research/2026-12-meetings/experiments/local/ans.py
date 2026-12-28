# Ollama / llama-server（OpenAI 互換）で答える。引数: cases ctx out url model k
import json,sys,time,urllib.request
cases=json.load(open(sys.argv[1]))["cases"]; ctx=json.load(open(sys.argv[2])); out,url,model,k=sys.argv[3],sys.argv[4],sys.argv[5],int(sys.argv[6])
RULES="""会議中の「自分」に、相手の質問への答えをカンペとして出す。
渡された資料の一節に書いてあることだけで答える。一般知識や推測で補わない。
まず、聞かれたことの答えそのものが書いてある一節を探し、その番号を source に書く。似た話題があるだけで、答えが書いていなければ source は 0 にする。
answer には、そのまま口に出せる短い答えを 1 文で書く。聞かれた数や名前を必ず入れる。source が 0 なら「資料にありません」と書く。質問の一部だけが資料にあるときは、ある部分を答え、ない部分は「〜は資料にありません」と添える。"""
def call(sys_,user,n):
    schema=dict(type="object",properties=dict(source=dict(type="integer",minimum=0,maximum=n),answer=dict(type="string")),required=["source","answer"],additionalProperties=False)
    b=dict(model=model,stream=False,temperature=0,max_tokens=200,messages=[dict(role="system",content=sys_),dict(role="user",content=user)],
      response_format=dict(type="json_schema",json_schema=dict(name="cue",strict=True,schema=schema)),reasoning_effort="none",chat_template_kwargs=dict(enable_thinking=False))
    r=json.load(urllib.request.urlopen(urllib.request.Request(url+"/v1/chat/completions",json.dumps(b).encode(),{"content-type":"application/json"}),timeout=60))
    return r["choices"][0]["message"]["content"],r.get("usage")
def talk(c):
    t="\n".join(f'{x["speaker"]}: {x["text"]}' for x in c["context"]); return (f"ここまでの会話:\n{t}\n\n" if t else "")+"相手の発言: "+c["utterance"]
R=[]; call(RULES,"準備",1)
for c in cases:
    if c["id"] not in ctx: continue
    L=ctx[c["id"]][:k]; p="\n\n".join(f'[{i+1}] {x["head"]}\n{x["text"]}' for i,x in enumerate(L)); t=time.time(); row=dict(id=c["id"],kind=c["kind"])
    try: s,row["usage"]=call(RULES,f"資料:\n{p}\n\n{talk(c)}\n\n最後の発言の質問に答える。",len(L)); row.update(json.loads(s))
    except Exception as e: row["error"]=repr(e)[:200]
    row["sec"]=round(time.time()-t,3); R.append(row); json.dump(R,open(out,"w"),ensure_ascii=False); print(row["id"],row["sec"],row.get("usage",{}).get("prompt_tokens"),row.get("source"),str(row.get("answer",row.get("error")))[:70],flush=True)
