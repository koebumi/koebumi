import json,os,wave,array,math
p=os.path.expanduser('~/Library/Application Support/Koebumi/')
d=json.load(open(p+'history.json'))
def lv(x):
    w=wave.open(p+'Audio/'+x['audioFile']); s=array.array('h',w.readframes(w.getnframes())); fr=480
    v=sorted(math.sqrt(sum(a*a for a in s[i:i+fr])/fr)/32768 for i in range(0,len(s)-fr,fr))
    return 20*math.log10(v[-1]+1e-7) if v else None
G={'failed':[x for x in d if '認識できません' in (x.get('errorMessage') or '')],
   'ok':[x for x in d if x['status']=='success'][::4]}
for k,g in G.items():
    v=sorted(l for l in map(lv,g) if l is not None); q=lambda f:round(v[int(len(v)*f)],1)
    print(k,len(v),'peak dBFS p5/25/50/75/95',q(.05),q(.25),q(.5),q(.75),q(.95))
