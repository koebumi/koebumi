import json,sys,subprocess,base64
B,model=sys.argv[1:3]
S=[("チャットジーピーティーとクロードの違いを説明してください。","ChatGPT/Claude"),("ギットハブのプルリクエストを、コエブミのリポジトリに送りました。","GitHub/Koebumi"),("スイフトユーアイの画面を直して、ドッカーで動かします。","SwiftUI/Docker"),("コエブミの辞書に、新しい単語を登録しました。","Koebumi（ChatGPTは言っていない）"),("昨日は友達と一緒に、駅前の喫茶店でお茶を飲みました。","なし（登録語を1つも言っていない）"),("明日の会議の資料を、三時までに送ってください。","なし")]
K="\n".join(["ChatGPT=チャットジーピーティー","Claude=クロード","GitHub=ギットハブ","Koebumi=コエブミ","SwiftUI=スイフトユーアイ","Docker=ドッカー"])
Kbare="\n".join(["ChatGPT","Claude","GitHub","Koebumi","SwiftUI","Docker"])
w=subprocess.Popen([f"{B}/speech/speech","worker",model],stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.DEVNULL,text=True)
def rd(i=None):
    for l in w.stdout:
        m=json.loads(l)
        if m["type"] in("ready","fatal") or m.get("id")==i and m["type"] in("end","error"): return m
rd(); n=0
for t,note in S:
    f=f"{B}/data/kw.wav"; subprocess.run(["say","-v","Kyoko","-o",f,"--data-format=LEI16@16000",t],check=True); d=open(f,"rb").read(); d=d[d.find(b"data")+8:]
    print("\n話した:",t,"|",note)
    for lab,o in (("なし",{}),("表記だけ",{"keywords":Kbare}),("読み付き",{"keywords":K}),("読み付きintended",{"keywords":K,"transcript_mode":"intended"})):
        n+=1; i=str(n)
        for m in ({"type":"chunk","id":i,"seq":0,"pcm":base64.b64encode(d).decode()},{"type":"transcribe","id":i,"sample_rate":16000,**o}): w.stdin.write(json.dumps(m)+"\n")
        w.stdin.flush(); m=rd(i); print("  ",lab.ljust(12),m.get("text") if m["type"]=="end" else m)
w.stdin.close()
