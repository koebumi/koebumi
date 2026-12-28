"""録音中の文の速さを測る音声。人が読んだ短い文をつなぎ、2 系統にする。使い方: make.py <bench/data> <出力>
others: JSUT（1 人）を 0.35 秒の間で続ける。区切りにくい、話し続ける人。me: Common Voice（録音ごとに別の人とマイク）を、ところどころ間を空けて置く"""
import json, random, sys, wave
from pathlib import Path
import numpy as np
R=16000; D,O=Path(sys.argv[1]),Path(sys.argv[2]); O.mkdir(parents=True,exist_ok=True); L=float(sys.argv[3]) if len(sys.argv)>3 else 60
def read(p):
    w=wave.open(str(D/Path(p).name)); x=np.frombuffer(w.readframes(w.getnframes()),np.int16).astype(np.float32)/32768
    on=np.flatnonzero(np.abs(x)>.01); x=x[on[0]:on[-1]+1]; return x*(.06/float(np.sqrt(np.mean(x[np.abs(x)>.004]**2))))
def track(name,items,gaps,start,seed):
    x=np.random.default_rng(seed).normal(0,.0006,int(L*R)).astype(np.float32); at=start; truth=[]
    for i,m in enumerate(items):
        p=read(m["wav"]); 
        if at+len(p)/R>L-1.5: break
        k=int(at*R); x[k:k+len(p)]+=p; truth.append(dict(start=round(at,3),end=round(at+len(p)/R,3),text=m["ref"])); at+=len(p)/R+gaps[i%len(gaps)]
    w=wave.open(str(O/f"{name}.wav"),"wb"); w.setnchannels(1); w.setsampwidth(2); w.setframerate(R); w.writeframes((np.clip(x,-1,1)*32767).astype(np.int16).tobytes()); w.close()
    (O/f"{name}.json").write_text(json.dumps(truth,ensure_ascii=False)); print(name,len(truth),"文",round(sum(t["end"]-t["start"] for t in truth)),"秒の声")
r=random.Random(3); j=json.load(open(D/"manifest-jsut.json")); c=[m for m in json.load(open(D/"manifest.json")) if "common_voice" in m["id"]]
r.shuffle(j); r.shuffle(c)
if len(sys.argv)>4:
    z=[m for m in json.load(open(D/"manifest.json")) if "reazon" in m["id"]]; r.shuffle(z)
    track("others",z,[.35,.35,.35,.35,2.2],.8,3); track("me",c[14:],[2.5,.6,4.0],2.0,4)
else: track("others",j,[.35,.35,.35,.35,2.2],.8,1); track("me",c,[2.5,.6,4.0],2.0,2)
