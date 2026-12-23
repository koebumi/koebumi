import json,sys,urllib.request,urllib.parse,os,subprocess,concurrent.futures as cf
B=sys.argv[1]; out=[]
def rows(cfg,off,n):
    q=urllib.parse.urlencode(dict(dataset=cfg,config="default",split="test",offset=off,length=n))
    r=urllib.request.Request("https://datasets-server.huggingface.co/rows?"+q)
    return json.load(urllib.request.urlopen(r,timeout=60))
jobs=[]
for cfg,off,n in (("japanese-asr/ja_asr.jsut_basic5000",1000,100),):
    try: d=rows(cfg,off,n)
    except Exception as e: print("FAIL",cfg,off,e); continue
    if not jobs: print(list(d["rows"][0]["row"].keys()))
    for r in d["rows"]:
        row=r["row"]; ref=row.get("text") or row.get("transcription") or row.get("sentence") or row.get("reference")
        jobs.append((f"{cfg.split('.')[-1]}-{r['row_idx']}",row["audio"][0]["src"],ref))
def get(j):
    n,u,ref=j; raw=f"{B}/data/{n}.src"; wav=f"{B}/data/{n}.wav"
    urllib.request.urlretrieve(u,raw)
    subprocess.run(["afconvert","-f","WAVE","-d","LEI16@16000","-c","1",raw,wav],check=True,capture_output=True); os.remove(raw)
    return dict(id=n,wav=wav,ref=ref,sec=(os.path.getsize(wav)-44)/32000)
with cf.ThreadPoolExecutor(6) as ex:
    for f in [ex.submit(get,j) for j in jobs]:
        try: out.append(f.result())
        except Exception as e: print("ERR",e)
json.dump(out,open(f"{B}/data/manifest-jsut.json","w"),ensure_ascii=False,indent=1)
print(len(out),sum(o["sec"] for o in out)); print(out[0])
