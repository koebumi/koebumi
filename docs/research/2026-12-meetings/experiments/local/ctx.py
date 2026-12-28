# 各質問に渡す一節（単語の一致と埋め込みを合わせた上位 k）を書き出す
import json,sys
from retr import *
V=json.load(open("vecs.json")); k=int(sys.argv[3]); out={}
for c in json.load(open(sys.argv[1]))["cases"]:
    if c["kind"]=="not_question": continue
    q=query(c); v=emb([INS+q])[0]; f=fuse(rank(bm(q)),rank([sum(x*y for x,y in zip(v,w)) for w in V]))[:k]
    out[c["id"]]=[dict(head=C[i]["head"],text=C[i]["text"]) for i in f]
json.dump(out,open(sys.argv[2],"w"),ensure_ascii=False)
