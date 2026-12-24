# 端末のエージェントの実物の画面

- 撮った日: 2026-12-24。tmux の区画の文字をそのまま保存したもの（`317ef9e` のレビュー中に取得）
- `claude/`: Claude Code 2.1.357。`w100`・`w56` はファイル作成の許可（数字は幅の桁数）、`bash50` はコマンドの許可、`plan` はプランモードを抜ける確認、`ask` は質問、`typed-*` は入力欄に文字がある状態
- `codex/`: Codex 0.179.0。`appr-*` は承認、`typed-*`・`ty-*` は入力欄に文字がある状態、`empty-*` は空の入力欄、`working-*` は動作中、`queued-*` は順番待ち。`h5`・`h6` は低い画面、`w28` などは幅の桁数
- 一時フォルダで動かしたもので、利用者の会話や設定は含まない
- 分かったこと: Claude Code の案内の行は、2.1.308 の「Esc to cancel」から「tab to amend · esc to cancel」に変わった。Codex の既定の状態行は、入力欄に文字がある間、使用量も「? for shortcuts」も出さない

- `claude/amend_*`・`p_*`（`4c82eb3` のレビュー中に取得）: 確認で Tab を押して開く欄、確認に文を貼る前と後、幅 28 桁の確認
- `claude/paste_*`（`bench/prompt_paste.py` で取得）: 確認に「1」「2」「y」「はい」と、2 行の文 2 通りを貼った後

## Claude Code と Codex のほか（2026-12-24）

- `copilot/`: GitHub Copilot CLI 1.0.32、`opencode/`: OpenCode 1.19.6、`pi/`: Pi 1.11.0、`login/`: Gemini CLI 0.65.0・Cursor CLI 2026.05.27・Antigravity CLI 1.6.4 のログインの画面（入力欄はない）
- 撮り方: 専用の tmux（`tmux -L 名前 -f /dev/null`）の中で、`env -i` に空の `HOME`・`PATH`・`TERM`・`LANG` と、更新と送信を止める変数だけを渡し、`sandbox-exec` で通信と一時フォルダの外への書き込みを止めて起動した。作業フォルダは空の git リポジトリ。ログインとメッセージの送信はしていない。文字は `tmux capture-pane -p` で取った
- `empty` は空の入力欄、`typed` は文字がある状態、`slash`・`skill` は「/」とスキルの名前を打って候補が出ている状態、`help` は「?」を打った状態。`w28` は幅、`h6` は高さで、ないものは幅 100
- 一時フォルダの名前と利用者の名前は、同じ桁数の別の文字に置き換えた
- 動作中・許可の確認・会話のある画面は、ログインが要るので撮っていない。Gemini・Cursor・Hermes・Kiro の入力欄は、`TerminalAgentTests.swift` でソースと文書の形から作った
