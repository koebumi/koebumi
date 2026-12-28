import http.server, ssl, sys
d = sys.argv[1]
MEET = """<!doctype html><meta charset=utf-8><title>Meet – 週の定例</title><main><h1>会議</h1><div id=tiles></div>
<button aria-label="マイクをオフにする">mic</button><button aria-label="通話から退出">leave</button></main>
<script>
const names=['架空 一郎','架空 二子','架空 三太','架空 四葉','架空 五月','架空 六花'];
names.forEach((n,i)=>{const t=document.createElement('div');t.className='tile';t.setAttribute('role','group');t.setAttribute('aria-label',n);
t.style='display:inline-block;width:200px;height:120px;margin:4px;border:1px solid #888';t.innerHTML='<span class=name>'+n+'</span><div class="ind" role="img" aria-label="ind"></div>';tiles.append(t)});
let k=0;setInterval(()=>{k++;document.querySelectorAll('.ind').forEach((e,i)=>e.className='ind'+(k%6==i?' talkingZ':''))},1000);
if(location.hash=='#spa')setTimeout(()=>history.pushState({},'','/landing'),1);
</script>"""
OTHER = """<!doctype html><meta charset=utf-8><title>残高照会 - 架空銀行</title><h1>残高</h1><p>GINKOTEXT 123</p><button>送金</button>"""
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = (MEET if self.headers.get('Host', '').startswith('meet.google.com') else OTHER).encode()
        self.send_response(200); self.send_header('Content-Type', 'text/html; charset=utf-8'); self.send_header('Content-Length', str(len(body))); self.end_headers(); self.wfile.write(body)
    def log_message(self, *a): pass
s = http.server.ThreadingHTTPServer(('127.0.0.1', 8443), H)
c = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER); c.load_cert_chain(d + '/tls/cert.pem', d + '/tls/key.pem')
s.socket = c.wrap_socket(s.socket, server_side=True)
s.serve_forever()
