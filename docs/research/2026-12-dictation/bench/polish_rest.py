import json,os,subprocess,random,time,difflib,re,unicodedata
from concurrent.futures import ThreadPoolExecutor
p=os.path.expanduser('~/Library/Application Support/Koebumi/')
B=os.path.expanduser('~/koebumi/build/Koebumi.app/Contents/MacOS/Koebumi')
d=[x for x in json.load(open(p+'history.json')) if x['mode']=='dictate' and x['status']=='success' and x['language']=='ja-JP' and x['duration']>=1]
random.seed(7); S=random.sample(d,36)[11:]
def run(*a):
    r=subprocess.run([B,*a,'--json'],capture_output=True,text=True,timeout=45)
    return json.loads(r.stdout)
def one(x):
    try:
        r=run('--transcribe',p+'Audio/'+x['audioFile'],'--stt','local','--stt-model','haas-ja-v1.5','--llm','none')
        if not r.get('raw'): return {'raw':'','why':r.get('error','empty')}
        q=run('--polish',r['raw'],'--llm','appleOnDevice','--category',x['category'])
        return {'raw':r['raw'],'plain':r['out'],'ai':q.get('out'),'warn':q.get('warning') or q.get('error')}
    except Exception as e: return {'raw':'','why':type(e).__name__}
t=time.time()
with ThreadPoolExecutor(3) as e: R=list(e.map(one,S))
A=json.load(open('polish.json'))+R
json.dump(A,open('polish_all.json','w'),ensure_ascii=False)
def cls(c):
    n=unicodedata.name(c,'')
    return '漢' if 'CJK UNIFIED' in n else 'あ' if 'HIRAGANA' in n else 'ア' if 'KATAKANA' in n else 'a' if c.isascii() and c.isalpha() else '0' if c.isdigit() else c
M=lambda s:''.join(map(cls,s))
N=lambda s:re.sub(r'[\s、。,.，．?？!！]','',s or '')
ok=[x for x in A if x['raw']]
print('sec',round(time.time()-t),'ok',len(ok),'not recognized',[x.get('why') or x.get('err') for x in A if not x['raw']],'warn',sum(bool(x['warn']) for x in ok))
for nm,g in (('<=20',[x for x in ok if len(x['raw'])<=20]),('>20',[x for x in ok if len(x['raw'])>20])):
    ch=[x for x in g if N(x['plain'])!=N(x['ai'])]
    print(nm,'n',len(g),'same',sum(x['plain']==x['ai'] for x in g),'punct/space only',len(g)-len(ch)-sum(x['plain']==x['ai'] for x in g),'words changed',len(ch))
    for x in ch:
        a,b=N(x['plain']),N(x['ai'])
        print('   len',len(a),'->',len(b),[(o,M(a[i:j]),M(b[k:l])) for o,i,j,k,l in difflib.SequenceMatcher(None,a,b).get_opcodes() if o!='equal'][:5])
