import http.server, ssl, sys
d = sys.argv[1]
TILES = """<div id=tiles></div><button id="microphone-button" aria-label="マイクをオフにする">mic</button><button id="hangup-button" aria-label="通話から退出">leave</button>"""
JS = """<script>
const names=['架空 一郎','架空 二子','架空 三太','架空 四葉','架空 五月','架空 六花'];
names.forEach((n,i)=>{const t=document.createElement('div');t.className='tile';t.setAttribute('role','group');t.setAttribute('aria-label',n);
t.style='display:inline-block;width:200px;height:120px;margin:4px;border:1px solid #888';t.innerHTML='<span class=name>'+n+'</span><div class="ind" role="img" aria-label="ind"></div>';document.getElementById('tiles').append(t)});
let k=0;setInterval(()=>{k++;document.querySelectorAll('.ind').forEach((e,i)=>e.className='ind'+(k%6==i?' talkingZ':''))},1000);
</script>"""
def page(title, body): return '<!doctype html><meta charset=utf-8><title>%s</title>%s' % (title, body)
MEET = page('Meet – 週の定例', '<main><h1>会議</h1>' + TILES + '</main>' + JS)
# 12 秒後に、同じページのまま会議を出る
LEAVE = page('Meet – 週の定例', '<main id=m><h1>会議</h1>' + TILES + '</main>' + JS + """<script>setTimeout(()=>{history.pushState({},'','/landing');document.title='Google Meet';m.innerHTML='<h1>始めの画面</h1><p>LANDINGTEXT</p>'+'<p>LANDINGTEXT</p>'.repeat(20)},12000)</script>""")
# 初めはチャット、12 秒後に通話が始まる
TEAMS = page('チャット | Microsoft Teams', '<main id=m><h1>チャット</h1>' + '<p>CHATTEXT</p>' * 20 + '</main><script>setTimeout(()=>{m.innerHTML=`<h1>会議</h1>' + TILES + '`;' + JS.replace('<script>', '').replace('</script>', '') + '},12000)</script>')
BANK = page('残高照会 - 架空銀行', '<h1>残高</h1>' + '<p>GINKOTEXT 123</p>' * 20 + '<button>送金</button>')
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        host = self.headers.get('Host', '')
        body = LEAVE if self.path.startswith('/lea-vees-now') else MEET if host.startswith('meet.google.com') else TEAMS if host.startswith('teams.microsoft.com') else BANK
        body = body.encode()
        self.send_response(200); self.send_header('Content-Type', 'text/html; charset=utf-8'); self.send_header('Content-Length', str(len(body))); self.end_headers(); self.wfile.write(body)
    def log_message(self, *a): pass
s = http.server.ThreadingHTTPServer(('127.0.0.1', 8443), H)
c = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER); c.load_cert_chain(d + '/tls/cert.pem', d + '/tls/key.pem')
s.socket = c.wrap_socket(s.socket, server_side=True)
s.serve_forever()
