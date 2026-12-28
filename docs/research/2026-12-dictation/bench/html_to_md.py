import sys,re,os
from html.parser import HTMLParser
src,dst,url=sys.argv[1:4]
class P(HTMLParser):
    def __init__(s): super().__init__(); s.o=[]; s.skip=0; s.href=None
    def handle_starttag(s,t,a):
        if t in('script','style','svg','noscript'): s.skip+=1
        elif t in('h1','h2','h3','h4','h5'): s.o.append('\n\n'+'#'*int(t[1])+' ')
        elif t=='li': s.o.append('\n- ')
        elif t in('p','div','section','article','tr','br','ul','ol','time'): s.o.append('\n')
        elif t in('td','th'): s.o.append(' | ')
    def handle_endtag(s,t):
        if t in('script','style','svg','noscript'): s.skip=max(0,s.skip-1)
        elif t in('h1','h2','h3','h4','h5','p'): s.o.append('\n')
    def handle_data(s,d):
        if not s.skip: s.o.append(re.sub(r'\s+',' ',d))
p=P(); p.feed(open(src,encoding='utf-8',errors='replace').read())
t='\n'.join(l.strip() for l in ''.join(p.o).split('\n')); t=re.sub(r'\n{3,}','\n\n',t).strip()
open(dst,'w').write(f'<!-- 取得日: 2026-12-24 / 出典: {url} / HTML から文字だけを取り出した原文 -->\n\n{t}\n'); print(os.path.basename(dst),len(t))
