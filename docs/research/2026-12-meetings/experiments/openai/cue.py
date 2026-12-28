# OpenAI の Responses API で、会議のカンペを測る。
# 引数: cases out --model M --effort E [--judge model|none] [--only id,id] [--width 6] [--hide-kind]
import sys,json,time,re,os,argparse,threading,glob,http.client,ssl,urllib.parse
from concurrent.futures import ThreadPoolExecutor
S=os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
a=argparse.ArgumentParser(); a.add_argument("cases"); a.add_argument("out"); a.add_argument("--model",default="gpt-6-luna"); a.add_argument("--effort",default="none"); a.add_argument("--only"); a.add_argument("--width",type=int,default=6); a.add_argument("--tier"); a.add_argument("--tail"); a.add_argument("--rpm",type=float,default=0); a.add_argument("--rules",default="rules.txt"); A=a.parse_args()
KEY=os.environ["OPENAI_API_KEY"].strip(); BASE=urllib.parse.urlparse(os.environ.get("OPENAI_BASE_URL","https://api.openai.com/v1"))
PRICE={"gpt-6-luna":(.10,.01,.125,.50),"gpt-6.1-terra":(1,.05,1.25,5),"gpt-6.2-sol":(2,.10,2.5,10)} # 入力・キャッシュ読み・書き・出力（100 万トークン）
LIMIT=3.0; LEDGER=os.path.join(S,"openai","ledger.txt"); lock=threading.Lock()
spent=lambda: sum(float(l.split()[0]) for l in open(LEDGER)) if os.path.exists(LEDGER) else 0.0
def split(t):
    # 段落・箇条書きの項目・表の行ごと。見出しは続く段落に付ける
    B=[]; p=[]
    def flush():
        if p: B.append("\n".join(p)); p.clear()
    for l in t.split("\n"):
        s=l.strip(); h=s.startswith("#"); it=re.match(r"^([-*+・•|]|\d+[.)])\s*\S",s); lone=len(p)==1 and p[0].startswith("#")
        if not s:
            if not lone: flush()
        else:
            if h or (it and not lone): flush()
            p.append(s if h else l)
    flush(); return B
blocks=[]; doc=""
for f in sorted(glob.glob(os.path.join(S,"eval/materials/*.md"))):
    doc+=f"\n# 資料: {os.path.basename(f)}\n"
    for b in split(open(f).read()): blocks.append((os.path.basename(f),b)); doc+=f"[{len(blocks)}] {b}\n"
RULES=open(os.path.join(S,"openai",A.rules)).read()
def body(tail):
    b=dict(model=A.model,store=False,stream=True,max_output_tokens=2000,reasoning=dict(effort=A.effort),prompt_cache_options=dict(mode="explicit"),
      input=[dict(role="developer",content=[dict(type="input_text",text=RULES+"\n\n<資料>"+doc+"</資料>",prompt_cache_breakpoint=dict(mode="explicit"))]),dict(role="user",content=[dict(type="input_text",text=tail)])])
    if A.tier: b["service_tier"]=A.tier
    return json.dumps(b,ensure_ascii=False,sort_keys=True).encode()
loc=threading.local()
def conn(new=False):
    if new or not getattr(loc,"c",None): loc.c=(http.client.HTTPSConnection if BASE.scheme=="https" else http.client.HTTPConnection)(BASE.netloc,timeout=60)
    return loc.c
def call(tail):
    # 書き始める前に上限に当たったら、言われた秒数だけ待って送り直す。待った時間は秒数に入れない
    for _ in range(5):
        try: return call1(tail)
        except RuntimeError as e:
            m=re.search(r"try again in ([\d.]+)(ms|s)",str(e))
            if "Rate limit" not in str(e) or not m: raise
            time.sleep(min(20,float(m.group(1))/(1000 if m.group(2)=="ms" else 1)+1))
    raise RuntimeError("上限で送れず")
def call1(tail):
    if spent()>LIMIT: raise SystemExit("上限の 3 ドルに達しました")
    data=body(tail); r=None
    for n in range(4):
        t=time.time()
        try:
            c=conn(n>0); c.request("POST",BASE.path+"/responses",data,{"content-type":"application/json","authorization":"Bearer "+KEY}); r=c.getresponse()
        except (OSError,http.client.HTTPException): time.sleep(1); continue
        if r.status==200: break
        e=r.read().decode()[:400]
        if r.status in(429,500,502,503) and "insufficient_quota" not in e: time.sleep(2**n); continue
        raise RuntimeError(f"{r.status} {e}")
    else: raise RuntimeError("送り直しても失敗")
    text=""; first=line=None; u={}; st=None
    for raw in r:
        l=raw.decode().strip()
        if not l.startswith("data:") or l=="data: [DONE]": continue
        e=json.loads(l[5:]); k=e.get("type","")
        if k=="response.output_text.delta":
            text+=e["delta"]; first=first or time.time()-t
            if line is None and "\n" in re.sub(r"^\s*(出典[:：][^\n]*(\n|$))?","",text): line=time.time()-t
        elif k in("response.completed","response.incomplete","response.failed"): u=e["response"].get("usage") or {}; st=k.split(".")[1]
        elif k=="error": raise RuntimeError(re.sub(r"org-\w+","org",str(e))[:400])
    d=time.time()-t; p=PRICE[A.model]; i=u.get("input_tokens_details",{}); cr=i.get("cached_tokens",0); cw=i.get("cache_write_tokens",0); inp=u.get("input_tokens",0)
    usd=((inp-cr-cw)*p[0]+cr*p[1]+cw*p[2]+u.get("output_tokens",0)*p[3])/1e6*(2 if A.tier=="fast" else 1)
    with lock: open(LEDGER,"a").write(f"{usd:.6f} {A.model} {A.effort}\n")
    return dict(text=text,first=first,line=line or d,done=d,status=st,tries=n+1,usd=usd,input=inp,cached=cr,written=cw,output=u.get("output_tokens",0),think=u.get("output_tokens_details",{}).get("reasoning_tokens",0))
esc=lambda s:s.replace("<","＜").replace(">","＞")
def tail(c):
    x="\n".join(f'{esc(v["speaker"])}: {esc(v["text"])}' for v in c["context"]) or "（なし）"
    return f'<直近の会話>\n{x}\n</直近の会話>\n<発言 話者="相手">\n{esc(c["utterance"])}\n</発言>\n\n最後の <発言> について、決めた形で出してください。'+(open(os.path.join(S,"openai",A.tail)).read() if A.tail else "")
slot=[time.time()]
def one(c):
    row=dict(id=c["id"],kind=c["kind"])
    if A.rpm:
        with lock: slot[0]=max(slot[0]+60/A.rpm,time.time()); w=slot[0]-time.time()
        time.sleep(max(0,w))
    try: row.update(call(tail(c)))
    except Exception as e: row.update(error=repr(e)[:400],text="")
    t=row["text"].strip(); m=re.search(r"(?m)^出典[:：]\s*([\d,、 \[\]]*)\s*$",t); 
    row["answer"]=((t[:m.start()]+t[m.end():]) if m else t).strip(); row["none"]="[NONE]" in t; row["missing"]=not row["none"] and row["answer"].startswith("資料にありません"); row["sources"]=[int(n) for n in re.findall(r"\d+",m.group(1))] if m else []
    row["quotes"]=[blocks[n-1] for n in row["sources"] if 0<n<=len(blocks)]
    return row
cs=[c for c in json.load(open(A.cases))["cases"] if not A.only or c["id"] in A.only.split(",")]
if __name__=="__main__":
    t0=time.time(); w=call("（準備）「はい」とだけ書いてください。"); print("温め",{k:w[k] for k in("input","cached","written","done")},"$%.4f"%w["usd"])
    with ThreadPoolExecutor(A.width) as ex: R=list(ex.map(one,cs))
    json.dump(dict(options=vars(A),warm=w,results=R),open(A.out,"w"),ensure_ascii=False,indent=1); print("%.0f秒 今回 $%.4f 合計 $%.4f"%(time.time()-t0,w["usd"]+sum(r.get("usd",0) for r in R),spent()))
