"""帯域ごとの大きさの時間変化の一致。発言の範囲だけで、遅れ -64〜400 ミリ秒のうち最もよく合うところの相関"""
import sys,json,os,glob,wave,collections
import numpy as np
from scipy.signal import stft
ED=[6,7,9,10,12,15,18,21,25,30,36,44,53,63,76,91,109,131,157,188,220]
def load(p):
    w=wave.open(p); return np.frombuffer(w.readframes(w.getnframes()),np.int16)/32768.
def bands(x):
    p=np.abs(stft(x,16000,nperseg=512,noverlap=256)[2])**2
    b=np.array([p[ED[i]:ED[i+1]].mean(0) for i in range(len(ED)-1)])
    fl=np.percentile(b,10,axis=1,keepdims=True)*3+1e-12
    return 10*np.log10(np.maximum(b,fl))
g=collections.defaultdict(list)
for d in sys.argv[1:]:
    m,s=bands(load(d+"/mic.wav")),bands(load(d+"/system.wav")); n=os.path.basename(d)
    for e in json.load(open(d+"/events.json"))["events"]:
        a,b=int(e.get("near_start",e["start"])*62.5),int(e.get("near_end",e["end"])*62.5); b=min(b,m.shape[1])
        M=m[:,a:b]; M=M-M.mean(1,keepdims=True); best=(-1,0)
        for k in range(-4,26):
            if a-k<0 or b-k>s.shape[1]: continue
            S=s[:,a-k:b-k]; S=S-S.mean(1,keepdims=True); c=(M*S).sum()/np.sqrt((M**2).sum()*(S**2).sum()+1e-9)
            best=max(best,(c,k))
        g[n if "ex-" not in n else "ex "+n.split("-",2)[2], e["kind"]].append(best[0])
for k,v in sorted(g.items(),key=lambda x:(x[0][1],x[0][0])): v=sorted(v); print(f"{k[0]:26s}{k[1]:5s}{len(v):3d} 最小{v[0]:6.2f} 中央{v[len(v)//2]:6.2f} 最大{v[-1]:6.2f}")
