**判定は不合格です。** 指定の `dcec45f` で、受け入れを妨げる問題が2件残っています。

1. **長い答えでは「資料にないこと」が隠れます。**  
   `SnapshotCues.long` の答えを表示すると、「搬入の車を誰が出すか」という注意がスクロールしないと読めません。[日本語の画像](/private/tmp/cue-L-out/window4/ja/meeting-edge-open-long.png)と[英語の画像](/private/tmp/cue-L-out/window4/en/meeting-edge-open-long.png)で確認しました。[仕様の415行目](~/koebumi/docs/research/2026-12-meetings/edge-window.md:415)では常時表示です。`answer.missing` が本文のスクロール領域に入っています。指定コミットの `MeetingAnswerPlace.swift` 201〜208行、272〜279行が該当します。[現在の該当箇所](~/.t3/worktrees/koebumi/t3-aa439018-f1f64d3c28cd66bf/Sources/Koebumi/UI/MeetingAnswerPlace.swift:304)

2. **固定した窓でも、ポインタを戻すだけで隠した答えを失います。**  
   窓を固定し、答えAを読んでいる間に自動回答Bを待たせます。最新の1行を押して会話に戻り、ポインタを外して61秒後に戻します。「答えを見る」を押すとBが出て、Aには戻れません。窓を閉じていないのに、[ポインタが入るたびに `age()` を呼び](~/.t3/worktrees/koebumi/t3-aa439018-f1f64d3c28cd66bf/Sources/Koebumi/UI/MeetingCueLink.swift:62)、[隠したAを閉じてBに替える](~/.t3/worktrees/koebumi/t3-aa439018-f1f64d3c28cd66bf/Sources/Koebumi/Meeting/Cue/CueGlance.swift:144)ためです。コード上で確認した再現手順です。

なお、指定コミットには注意書きが本文より遅れて現れる問題もありますが、確認時の `efc87de` では修正済みでした。

録音停止の確認とメニューの保持について、ほかに重大な不具合は見つかりませんでした。依頼どおりファイル変更、ビルド、テスト実行、画面操作は行っていません。
