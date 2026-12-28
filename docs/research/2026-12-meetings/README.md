# 会議機能の調査（2026-12-24）

Granola のような会議の記録と、参加者の質問に答えるためのカンペを Koebumi に足すとしたら、何が必要かを調べた。製品にはまだ入れていない。モデル選びと試作の結果は、後半にまとめた。

各社の公式文書は、取得したときの文のまま `sources/` に保存した（他社の著作物なので、git には入れない）。この文書で「公式文書にない」と書いたものは、2026-12-24 に見た範囲で見つからなかったという意味。

話者の名前とスライドの保存は、[names-and-slides.md](names-and-slides.md) にまとめた（2026-12-25）。録音中の文をすぐ出す方法は、[realtime.md](realtime.md) にまとめた（2026-12-25）。会話で出た質問に答える機能の設計は、[cue-design.md](cue-design.md) にまとめた（2026-12-25）。

## 分かったこと

1. **会議中に自分で質問を打つ機能は、Granola にもある。** 会議中のチャットで「聞き逃した所」や「難しい話の説明」を聞け、資料のファイルも添付できる。フォルダには 1 GB まで資料を置ける（1 ファイル 30 MB、PDF は 100 ページまで）。
2. **相手の質問を自動で見つけて答えを出す機能は、Granola の公式文書にない。** 全文（`llms-full.txt`、約 94 万バイト）を real-time・live・proactive・cue card・battlecard・knowledge base・suggested・objection などで検索した。
3. **カンペにいちばん近いのは Fireflies の Sales Assist。** 質問を検出し、登録した資料を探し、見つかれば答えを自動で出す。見つからなければ、1 クリックで手動の問い合わせに切り替えられる。ただし「Sales Assist only works with bot meetings — it does not work with system audio recording」とあり、会議にボットを参加させる必要がある。
4. **音声入力のアプリが会議機能を足した例がある。** Wispr Flow の Notetaker（ベータ）。会議の記録中に音声入力を使うと、マイクを音声入力に譲り、終わると会議に戻す。会議の書き起こしには「Dictated」の印だけが残る。
5. **Granola は録音を残さない。** パソコン版は、音声をそのまま書き起こしの会社へ送り、保存しない。Koebumi は音声認識を Mac の中で動かせるので、音声を外へ送らずに同じことができる。

## Granola の機能と、Koebumi の今

| 機能 | Granola | Koebumi 0.5.0 |
|---|---|---|
| 相手の声（パソコンから出る音）を録る | あり。アプリごとには分けられない | なし。マイクだけ |
| 自分と相手を分けて表示 | あり（Me / Them） | なし |
| 話者名 | あり（Zoom・Meet・Teams の画面から読む） | なし |
| ライブの書き起こし | あり | あり。1 回 10 分まで |
| 開始の提案（予定の 1 分前、マイクの使用を検知） | あり | なし |
| 自動停止（会議の終了、10 分間の無音、スリープ） | あり | なし |
| 自分のメモを軸にした要約 | あり。根拠の発言へ飛べる | なし |
| 要約のテンプレート | あり | なし |
| 会議への質問（会議中・後・複数の会議） | あり | Ask anything はあるが、会議の内容は渡せない |
| よく使う質問の保存（Recipes） | あり | なし |
| 画面共有のスナップショット | あり | なし |
| 会議前のまとめ | あり（有料。社外の人との会議だけ） | なし |
| お礼・確認メールの下書き | あり（有料。Gmail だけ） | なし |
| 参加者に知らせる（チャットへの自動投稿、カメラの透かし） | あり | なし |
| 書き起こしの自動削除（1 日〜1 年） | あり | 履歴の保存期間の設定はある |
| 用語の登録 | あり（個人 30 語） | あり（辞書） |
| 共有・連携（Slack・Notion・CRM・MCP・API） | あり | なし |
| 録音ファイルの取り込み | なし（書き起こした文の取り込みはある） | あり（ファイルの書き起こし） |

## 作るときに効く事実

- **相手の声の取り方**：Core Audio の process tap（macOS 14.2 以降）を使う。`Info.plist` に `NSAudioCaptureUsageDescription` が要り、最初に録るときに macOS が許可を求める。録るプロセスを選べるので、会議アプリの音だけを録れる見込み。ブラウザの会議では、同じブラウザで鳴るほかの音も入る可能性がある（未確認）。
- **スピーカーの回り込み**：スピーカーで聞くと、相手の声が自分のマイクにも入る。Wispr はライブの書き起こしから回り込みを除き、イヤホンを勧めている。speech-swift に、エコーを除く部品（`LocalVQEAECFrontend`）と話者を分ける部品（`SpeechVAD`）がある（どちらも未確認）。
- **認識の速さ**：手元の測定で、Haas ja v1.5 は 16 分の音声を 14 秒で書き起こした（M3）。計算上は、1 時間・2 系統でも約 105 秒分の処理で済む。会議アプリと同時に動かしたときの重さは未測定。
- **画面共有への映り込み**：macOS 15 以降は、`NSWindow.sharingType = .none` にしても ScreenCaptureKit の画面共有に映るという報告が Apple の開発者フォーラムにある（検索結果の抜粋で見た。原文は開けず未確認）。「共有しても映らない」とは約束できない。

## カンペに使うモデル

実測して決めた。**`gpt-6-luna`（`reasoning.effort: low`）に資料を丸ごと渡し、1 回だけ呼ぶ。** 測り方と全部の結果は [experiments/README.md](experiments/README.md)。

調整に使っていない 80 問での成績:

| | Luna low | Sol low |
|---|---|---|
| 資料に答えがある質問 | 32/32 | 32/32 |
| 一部だけ答えがある質問 | 6/6 | 6/6 |
| 資料に答えがない質問 | 15/16 | 16/16 |
| 答えを求めていない発言 | 26/26 | 25/26 |
| 答えの 1 行目が出るまで（中央値） | 0.81 秒 | 1.02 秒 |
| 1 件の費用 | 約 0.034 セント | 約 0.31 セント |
| 1 時間の会議の見積もり（相手の発言 300 回） | 約 0.11 ドル | 約 1.0 ドル |

- Luna の外れ 1 件は、「資料にないこと」と断ったうえで近い話を添えた答え。
- 単価（2026-12-24、100 万トークンあたりの入力 / 出力）は Luna $0.10 / $0.50、Sol $2 / $10。資料はキャッシュから読むので、2 件目からの入力はその 10 分の 1（Luna）と 20 分の 1（Sol）で済む。
- 送った内容は、自分で許可しないかぎり学習に使われない。不正利用を監視するための記録は、最長 30 日残る。
- Mac の中のモデル（Apple のオンデバイスモデル、qwen3:4b）では、作り話か「資料にありません」が多く、答えを書かせる用途には使えなかった。
- Claude の API は、キーがなく測っていない。

## 試作で確かめること

| 確かめること | いまの状態 |
|---|---|
| 会議アプリの音だけを録れるか | 自分で鳴らした音では、指定したアプリの音だけを録れた。Zoom などの会議アプリでは未確認 |
| 話し終わりからカンペが出るまでの秒数 | 2 回測って、中央値 1.47 秒と 1.50 秒、p90 1.95 秒と 1.81 秒、最大 8.03 秒と 2.33 秒（読み上げの声の質問 33 件。本物の API で通して測った） |
| 資料にある質問に答え、ない質問に「ない」と言えるか | 上の表のとおり。音声から通した 42 発言でも、2 回とも答えは資料と合い、余計なカンペは出なかった。ほかの資料と実際の会議の声では未確認 |

## 出典

- Granola: https://docs.granola.ai/llms.txt 、 https://www.granola.ai/pricing 、 https://www.granola.ai/updates
- Fireflies: https://guide.fireflies.ai/articles/2679406774-live-assist-sales-assist-fireflies-desktop-app-real-time-notes-answers-suggestions 、 https://guide.fireflies.ai/articles/9542340703-setting-up-your-knowledge-base-for-live-suggestions
- Wispr Flow: https://docs.wisprflow.ai/articles/8175153619-dictating-during-a-meeting-with-notetaker-beta 、 https://docs.wisprflow.ai/articles/3089221553-troubleshooting-notetaker-recording-and-audio-beta
- Apple: https://developer.apple.com/documentation/coreaudio/capturing-system-audio-with-core-audio-taps 、 https://developer.apple.com/forums/thread/792152 （原文は未確認）
- OpenAI: https://developers.openai.com/api/docs/pricing 、 https://developers.openai.com/api/docs/guides/prompt-caching 、 https://developers.openai.com/api/docs/guides/rate-limits 、 https://developers.openai.com/api/docs/guides/your-data
