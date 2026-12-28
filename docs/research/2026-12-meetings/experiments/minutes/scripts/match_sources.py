"""文と発言の言葉の重なりから根拠を選び直す方法を、Apple のモデルの 1・2 回目の結果で試す。
行の先頭は、1 つ目と 2 つ目の発言の重なり。was の後ろがモデルの選んだ番号（ok・ng は正解と 1 つでも合うか）、その後ろが選び直した結果（OK・NG）。"""
import json,glob,re,math,unicodedata,collections,sys
import pathlib; R=str(pathlib.Path(__file__).parent.parent)+'/'
K=str.maketrans('〇一二三四五六七八九','0123456789')
def norm(s): return ''.join(c for c in unicodedata.normalize('NFKC',s).lower() if c.isalnum())
def bi(s): s=norm(s); return {s[i:i+2] for i in range(len(s)-1)}
def lines(m):
    for k in('decisions','actions','openQuestions','summary'):
        for l in m[k]: yield k,l.get('text') or l.get('task'),l['sources']
    for t in m['topics']:
        for l in t['points']: yield 'topic',l['text'],l['sources']
for f in sorted(glob.glob(R+'results/apple-tune-[12]/**/*-1.json',recursive=True)):
    d=json.load(open(f)); m=d.get('minutes')
    if not m: print(f,list(d)); continue
    name=f.split('/')[-1][:-7]; c=json.load(open(R+name+'.json')); U=c['utterances']
    ub=[bi(u['text']) for u in U]; df=collections.Counter(b for s in ub for b in s); N=len(U)
    w=lambda b: math.log((N+1)/(df[b]+0.5)) if df[b] else math.log(N+1)
    print('=====',f.split('results/')[1])
    seen=set()
    for k,t,src in lines(m):
        if (k,t) in seen: continue
        seen.add((k,t))
        L=bi(t); tot=sum(map(w,L)) or 1
        sc=sorted(((sum(w(b) for b in L&s)/tot,i) for i,s in enumerate(ub)),key=lambda x:(-x[0],x[1]))
        best=sc[0]; rest=L-ub[best[1]]
        s2=max(((sum(w(b) for b in rest&s)/tot,-i) for i,s in enumerate(ub)))
        gold=[g['sources'] for kk in('decisions','actions','openQuestions','summary') if kk==k or 1 for g in c['gold'][kk] if g.get('sources') and all(any(a in norm(t) or norm(a) in norm(t) for a in alts) for alts in g['match'])]
        i=best[1]; ids=[U[i]['id']]+([U[-s2[1]]['id']] if s2[0]>=.15 else [])
        ok='' if not gold else ('OK' if any(set(ids)&set(g) for g in gold) else 'NG %s'%gold[:2])
        was='' if not gold else ('ok' if any(set(src)&set(g) for g in gold) else 'ng')
        print(f'{best[0]:.2f}+{s2[0]:.2f} {ids} was{src}{was} {ok} | {t[:44]} | {U[i]["text"][:40]}')
