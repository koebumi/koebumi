import sys,os,json; sys.path.insert(0,os.path.join(os.path.dirname(os.path.abspath(__file__)),"../.."))
import numpy as np
from examples import say,PAIRS
from simulate import *
WORK=sys.argv[1]; os.makedirs(WORK+"/say",exist_ok=True)
for v,(mine,other) in enumerate([("Reed","Kyoko"),("Kyoko","Eddy"),("Sandy","Flo")]):
    for db in (-12,-6,0,6):
        rng=np.random.default_rng(v*100+db+50); near=np.zeros(SR*90); far=near.copy(); ev=[]; p=SR
        for i,(_,o) in enumerate(PAIRS):
            y=say(WORK+"/say",other,o); x=say(WORK+"/say",mine,["はい。","いえ。"][i%2]); at=p+len(y)//3
            far[p:p+len(y)]+=y; near[at:at+len(x)]+=x; ev.append(dict(kind="both",near="",start=p/SR,end=(p+len(y))/SR,near_start=p/SR,near_end=(p+len(y))/SR,word=len(x)/SR)); p+=len(y)+int(2.5*SR)
        far=far[:p]; clean=fftconvolve(near[:p],room(rng,.25,8))[:p]*10**(-26/20)+rng.standard_normal(p)*10**(-62/20); s=far*10**(-24/20)
        e=np.concatenate([np.zeros(960),fftconvolve(speaker(s,.15),room(rng,.3,3))])[:p]; m=clean+e/active_rms(e)*10**((-26+db)/20)
        d=f"{WORK}/short/s-{mine}{db:+d}"; os.makedirs(d,exist_ok=True); save(d+"/mic.wav",m); save(d+"/system.wav",s); json.dump(dict(events=ev),open(d+"/events.json","w"))
print("一言の長さ",sorted({round(e["word"],2) for e in ev}))
