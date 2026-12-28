import json,sys,unicodedata
E=sys.argv[1]
def L(s): return "".join(c for c in unicodedata.normalize("NFKC",s) if unicodedata.category(c)[0] in "LN" or c=="ー")
for c in ("clock-fix","level-06"):
    d=json.load(open(f"{E}/{c}.json")); ev=json.load(open(f"{E}/../test/{c}.events.json"))["events"]
    me=[u for u in d["utterances"] if u["speaker"]=="me"]; ot=[u for u in d["utterances"] if u["speaker"]=="others"]
    far=[e for e in ev if e["kind"]=="far"]; near=[e for e in ev if e["kind"]!="far"]
    leak=[u for u in me if not any(min(u["end"],e["end"]+.6)-max(u["start"],e["start"]-.1)>0 for e in near)]
    lost=[e for e in near if not any(min(u["end"],e["near_end"])-max(u["start"],e["near_start"])>0.3 for u in me)]
    print(c,"me",len(me),"others",len(ot),"far events",len(far),"near",len(near),"| leaked",len(leak),sum(len(L(u["text"])) for u in leak),"| lost",len(lost),"missed",d["missed"],d.get("problem"))
    for u in leak: print("  leak",round(u["start"],1),u["text"][:40])
    ids=[u["id"] for u in d["utterances"]]; print("  dropped ids:",sorted(set(range(max(ids)+1))-set(ids)))
