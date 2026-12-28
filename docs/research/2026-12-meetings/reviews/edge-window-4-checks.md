# 会議の窓の動作確認（2026-12-27）

## 最初の全件実行と再実行（dcec45f）
~~~
✔ Test run with 18 tests in 1 suite passed after 46.220 seconds.
✔ Test run with 119 tests in 16 suites passed after 18.079 seconds.
✘ Test laterResultsDoNotReplaceTheShownSelection() failed after 1.249 seconds with 1 issue.
✘ Test run with 489 tests in 68 suites failed after 42.489 seconds with 1 issue.
✘ Test theWholeTimeIsLimitedToo() failed after 56.575 seconds with 1 issue.
✘ Test aShorterLimitAppliesFromThatOutput() failed after 56.575 seconds with 1 issue.
✘ Test silenceStopsIt() failed after 56.575 seconds with 1 issue.
✘ Test followsUtterancesInsertedBeforeTheLast(_:) with 2 test cases failed after 86.828 seconds with 1 issue.
✘ Test oldNoticesAreDropped() failed after 17.443 seconds with 2 issues.
✘ Test run with 997 tests in 106 suites failed after 143.839 seconds with 6 issues.
✔ Test run with 16 tests in 1 suite passed after 14.296 seconds.
✔ Test run with 21 tests in 2 suites passed after 18.393 seconds.
✔ Test run with 5 tests in 1 suite passed after 2.051 seconds.
~~~

## 次の答えが届いた後で、隠した答えを開く
~~~
◇ Test run started.
↳ Testing Library Version: 2503
↳ Target Platform: arm64e-apple-macos14.0
◇ Suite MeetingWindowFaceTests started.
◇ Test ポインタが外にあっても答えを見るで隠した答えに戻る() started.
✘ Test ポインタが外にあっても答えを見るで隠した答えに戻る() recorded an issue at Reg.swift:192:9: Expectation failed: rig.headline == "1,200 円です。" && rig.answers.status == .next
↳ rig.headline == "1,200 円です。" && rig.answers.status == .next → false
↳   rig.headline == "1,200 円です。" → false
↳   rig.answers.status == .next → <not evaluated>
✘ Test ポインタが外にあっても答えを見るで隠した答えに戻る() recorded an issue at Reg.swift:194:9: Expectation failed: rig.headline == "1,200 円です。"
↳ rig.headline == "1,200 円です。" → false
↳   rig.headline → "月末までです。"
↳     some → "月末までです。"
↳     some → "1,200 円です。"
✘ Test ポインタが外にあっても答えを見るで隠した答えに戻る() failed after 0.715 seconds with 2 issues.
✘ Suite MeetingWindowFaceTests failed after 0.715 seconds with 2 issues.
↳ /// 面の切り替えを、質問に答える部品と端の窓をつないで確かめる
✘ Test run with 1 test in 1 suite failed after 0.715 seconds with 2 issues.
◇ Test run started.
↳ Testing Library Version: 2503
↳ Target Platform: arm64e-apple-macos14.0
◇ Suite MeetingWindowFaceTests started.
◇ Test ポインタが外にあっても答えを見るで隠した答えに戻る() started.
✔ Test ポインタが外にあっても答えを見るで隠した答えに戻る() passed after 0.747 seconds.
✔ Suite MeetingWindowFaceTests passed after 0.748 seconds.
✔ Test run with 1 test in 1 suite passed after 0.748 seconds.
✔ Test run with 18 tests in 3 suites passed after 10.836 seconds.
~~~

## 画面の外で操作を組み合わせた結果（b188535）

[テストコード](edge-window-4-probes.swift.txt)

~~~
◇ Test run started.
↳ Testing Library Version: 2503
↳ Target Platform: arm64e-apple-macos14.0
◇ Suite ReviewProbeTests started.
◇ Test transitions(_:) started.
◇ Test case passing 1 argument seed → 1227 to transitions(_:) started.
REVIEW seed=1227 ["talk/Optional(Koebumi.CueFace.Status.thinking)": 3, "talk/nil": 111, "talk/Optional(Koebumi.CueFace.Status.preparing)": 2, "answer/Optional(Koebumi.CueFace.Status.thinking)": 14, "talk/Optional(Koebumi.CueFace.Status.answer)": 5, "answer/Optional(Koebumi.CueFace.Status.next)": 10, "answer/nil": 27, "thinking/nil": 8]
◇ Test case passing 1 argument seed → 446 to transitions(_:) started.
REVIEW seed=446 ["answer/Optional(Koebumi.CueFace.Status.thinking)": 19, "answer/nil": 25, "talk/Optional(Koebumi.CueFace.Status.preparing)": 3, "talk/nil": 65, "answer/Optional(Koebumi.CueFace.Status.next)": 41, "talk/Optional(Koebumi.CueFace.Status.answer)": 5, "talk/Optional(Koebumi.CueFace.Status.thinking)": 4, "thinking/nil": 18]
◇ Test case passing 1 argument seed → 210 to transitions(_:) started.
REVIEW seed=210 ["thinking/nil": 19, "talk/Optional(Koebumi.CueFace.Status.answer)": 5, "talk/Optional(Koebumi.CueFace.Status.missing)": 14, "answer/Optional(Koebumi.CueFace.Status.next)": 5, "talk/nil": 110, "talk/Optional(Koebumi.CueFace.Status.preparing)": 1, "answer/nil": 13, "answer/Optional(Koebumi.CueFace.Status.thinking)": 13]
◇ Test case passing 1 argument seed → 300 to transitions(_:) started.
REVIEW seed=300 ["talk/Optional(Koebumi.CueFace.Status.preparing)": 3, "answer/Optional(Koebumi.CueFace.Status.thinking)": 15, "answer/nil": 39, "talk/nil": 84, "talk/Optional(Koebumi.CueFace.Status.missing)": 2, "thinking/nil": 11, "talk/Optional(Koebumi.CueFace.Status.answer)": 12, "talk/Optional(Koebumi.CueFace.Status.thinking)": 7, "answer/Optional(Koebumi.CueFace.Status.next)": 7]
✔ Test transitions(_:) with 4 test cases passed after 22.336 seconds.
✔ Suite ReviewProbeTests passed after 22.336 seconds.
✔ Test run with 1 test in 1 suite passed after 22.336 seconds.
~~~

## 議事録の画面（--only cues）

会議機能の作業場所にあった release 版（01時35分）と今回の debug 版で、同じ 38 場面を書き出した。下は各画像の RGB・アルファの差を囲む座標と、経過時間と点滅する丸の位置を除いた比較。

~~~
38 38 []
cue-answers.png (2200, 1520) (399, 327, 589, 411) None
cue-asked.png (2200, 1520) (399, 326, 1445, 902) None
cue-budget.png (2200, 1520) (399, 326, 706, 411) None
cue-catching-up.png (2200, 1520) (401, 329, 587, 409) None
cue-deaf.png (2200, 1520) (399, 327, 589, 411) None
cue-failed.png (2200, 1520) (399, 327, 589, 411) None
cue-first-measuring.png (2200, 1520) (399, 327, 589, 411) None
cue-first-notes.png (2200, 1520) (399, 327, 589, 411) None
cue-first.png (2200, 1520) (399, 327, 589, 411) None
cue-general-only.png (2200, 1520) (399, 326, 706, 411) None
cue-no-key.png (2200, 1520) (399, 327, 589, 411) None
cue-no-materials.png (2200, 1520) (399, 327, 589, 411) None
cue-notes-stopped.png (2200, 1520) (400, 328, 588, 410) None
cue-notes.png (2200, 1520) (399, 326, 706, 411) None
cue-off.png (2200, 1520) (400, 326, 706, 410) None
cue-paused.png (2200, 1520) (399, 326, 706, 411) None
cue-room.png (2200, 1520) (399, 327, 589, 411) None
cue-thinking.png (2200, 1520) (399, 326, 1445, 874) None
cue-unchecked.png (2200, 1520) (426, 349, 587, 404) None
cue-unreadable.png (2200, 1520) (399, 327, 589, 411) None
cue-waiting.png (2200, 1520) (399, 327, 589, 411) None
~~~

~~~python
from pathlib import Path
from PIL import Image
import numpy as np
diffs=0
n=0
for name in sorted(Path('old-cues').glob('*.png')):
 old,new=[np.asarray(Image.open(Path(d)/name.name).convert('RGBA')) for d in ('old-cues','new-cues')]
 diff=(old!=new).any(axis=2)
 n+=1
 diffs+=int(diff.any())
 diff[326:357,559:706]=False
 diff[381:411,399:429]=False
 for y in {'cue-asked':[632,756,872], 'cue-thinking':[632,844]}.get(name.stem,[]):
  diff[y:y+30,1415:1445]=False
 assert not diff.any(),name
print(n,'pairs,',diffs,'differ, 0 differences outside elapsed time and pulsing dots')
~~~

~~~
38 pairs, 21 differ, 0 differences outside elapsed time and pulsing dots
~~~

## 修正途中の全件実行

Swift Testing の各組の結果と、失敗した組。下の画像テストは高さ 210 pt の修正途中のもの。

~~~
b188535cf2936b7742ae500f032fa63bce6db309
8d7925a0bb94e7b98fd7bb89cc039fcdf1b58395  -
304597f338043ac58ed796296549ecc8888cd445  Tests/KoebumiTests/MeetingLowWindowTests.swift
✔ Test run with 18 tests in 1 suite passed after 46.090 seconds.
✔ Test run with 119 tests in 16 suites passed after 18.090 seconds.
✘ Suite CommandPaletteTests failed after 32.280 seconds with 1 issue.
✘ Test run with 489 tests in 68 suites failed after 48.317 seconds with 1 issue.
✘ Suite SilenceTests failed after 66.981 seconds with 3 issues.
✘ Suite MeetingCueSecondReviewTests failed after 76.434 seconds with 1 issue.
✘ Suite MeetingCueReviewTests failed after 80.632 seconds with 1 issue.
✘ Suite MeetingAnswerInkTests failed after 91.693 seconds with 14 issues.
✘ Suite StyleTrialTests failed after 107.247 seconds with 2 issues.
✘ Suite MeetingScreenTests failed after 115.308 seconds with 1 issue.
✘ Suite MeetingWindowTests failed after 161.859 seconds with 2 issues.
✘ Test run with 1002 tests in 107 suites failed after 161.860 seconds with 24 issues.
~~~

コマンド検索の該当テストだけの再実行

~~~
/private/tmp/claude-501/-Users-NAME-koebumi/da3e9b08-2553-4067-9a3f-74408a1644d7/scratchpad/it.2soj
group 0 exit 0
✔ Test run with 1 test in 1 suite passed after 1.392 seconds.
written:
~~~

## efc87de の全件実行と再実行

作業中の差分と新規テストのハッシュは、コミット後のものと一致した。最初の 3 つの抽出条件は 0 件だったので集計から除いた。残りの 3 組のテストスイートを前回の全件と照合した。

~~~
b188535cf2936b7742ae500f032fa63bce6db309
## meeting/simple-window
 M Sources/Koebumi/App/Snapshot.swift
 M Sources/Koebumi/UI/EdgeReveal.swift
 M Sources/Koebumi/UI/EdgeViews.swift
 M Sources/Koebumi/UI/MeetingAnswerPlace.swift
 M Sources/Koebumi/UI/MeetingIndicator.swift
 M Tests/KoebumiTests/EdgeDockTests.swift
 M Tests/KoebumiTests/EdgeMotionTests.swift
?? Tests/KoebumiTests/MeetingLowWindowTests.swift
d1e221c5a3ef42b7317a00b86f1cf3a080a5f595  -
e3648a20e541d673755cd3fcd54b35097f62a06a  Tests/KoebumiTests/MeetingLowWindowTests.swift
efc87de4c04047859c6b8d831b1cefafa56350ba
d1e221c5a3ef42b7317a00b86f1cf3a080a5f595  -
e3648a20e541d673755cd3fcd54b35097f62a06a  ~/.t3/worktrees/koebumi/t3-aa439018-f1f64d3c28cd66bf/Tests/KoebumiTests/MeetingLowWindowTests.swift
Build complete! (17.97秒)
Identical set of suites
✘ Test laterResultsDoNotReplaceTheShownSelection() failed after 4.509 seconds with 1 issue.
✘ Test anotherActionTakesTheTextBack() failed after 0.263 seconds with 1 issue.
✘ Suite CommandPaletteTests failed after 59.159 seconds with 1 issue.
✘ Suite AskConversationFlowTests failed after 70.889 seconds with 1 issue.
✘ Test run with 608 tests in 84 suites failed after 86.771 seconds with 2 issues.
✘ Test 書き換えと移動と削除に付いていく() failed after 58.925 seconds with 2 issues.
✘ Suite MeetingCueMaterialTests failed after 58.938 seconds with 2 issues.
✔ Test 低い画面で警告が出ても答えの1行目が切れない(kind:) with 3 test cases passed after 63.232 seconds.
✘ Test 上の端で読んでいる答えも決めた秒数は動かさない() failed after 70.124 seconds with 1 issue.
✘ Test 読み込みを取り消したら子プロセスも止め同時に4つより多く動かさない() failed after 28.541 seconds with 1 issue.
✘ Suite MeetingCueProcessTests failed after 71.585 seconds with 1 issue.
✔ Test 注意の文は答えの動きを待たない(time:) with 3 test cases passed after 10.026 seconds.
✘ Test 送り直しの待ちの間に外した資料を送らない() failed after 82.893 seconds with 1 issue.
✘ Suite MeetingCueReviewTests failed after 82.898 seconds with 2 issues.
✔ Test pressingStopTwiceInTheSamePlaceNeverStops(_:_:) with 2 test cases passed after 64.271 seconds.
✔ Test theHeaderButtonIgnoresTheSecondPress() passed after 3.974 seconds.
✘ Test run with 465 tests in 33 suites failed after 150.337 seconds with 5 issues.
✘ Test aRecordingStopsTheTrialAndItContinuesAfterwards() failed after 90.460 seconds with 2 issues.
✘ Suite StyleTrialTests failed after 90.464 seconds with 2 issues.
✘ Test run with 555 tests in 75 suites failed after 108.812 seconds with 2 issues.
~~~

失敗した 6 組を分けて再実行

~~~
✔ Suite MeetingCueMaterialTests passed after 2.083 seconds.
✔ Suite CommandPaletteTests passed after 2.091 seconds.
✔ Suite AskConversationFlowTests passed after 7.512 seconds.
/private/tmp/claude-501/-Users-NAME-koebumi/da3e9b08-2553-4067-9a3f-74408a1644d7/scratchpad/it.4PS4
group 0 exit 0
✔ Test run with 53 tests in 3 suites passed after 7.513 seconds.
written:
✔ Suite StyleTrialTests passed after 1.510 seconds.
✔ Suite MeetingCueProcessTests passed after 3.080 seconds.
✔ Suite MeetingCueReviewTests passed after 6.053 seconds.
/private/tmp/claude-501/-Users-NAME-koebumi/da3e9b08-2553-4067-9a3f-74408a1644d7/scratchpad/it.nZMf
group 0 exit 0
✔ Test run with 36 tests in 3 suites passed after 6.053 seconds.
written:
~~~

## 固定した窓に 61 秒後にポインタを戻す

修正前

~~~
/private/tmp/claude-501/-Users-NAME-koebumi/da3e9b08-2553-4067-9a3f-74408a1644d7/scratchpad/it.4JcM
group 0 exit 1
✘ Test run with 1 test in 1 suite failed after 1.572 seconds with 2 issues.
✘ Test 固定中は答えを見るで隠した答えに戻る(returnsAfterMinute:) recorded an issue with 1 argument returnsAfterMinute → true at CueFaceTests.swift:198:9: Expectation failed: rig.headline == "1,200 円です。" && rig.answers.status == .next
✘ Test 固定中は答えを見るで隠した答えに戻る(returnsAfterMinute:) recorded an issue with 1 argument returnsAfterMinute → true at CueFaceTests.swift:200:9: Expectation failed: rig.headline == "1,200 円です。"
✘ Test 固定中は答えを見るで隠した答えに戻る(returnsAfterMinute:) with 2 test cases failed after 1.572 seconds with 2 issues.
✘ Suite MeetingWindowFaceTests failed after 1.572 seconds with 2 issues.
✘ Test run with 1 test in 1 suite failed after 1.572 seconds with 2 issues.
written:
~~~

修正後

~~~
✔ Suite ProbeTreeReaderTests passed after 11.923 seconds.
✔ Suite MeetingWindowRulesTests passed after 12.618 seconds.
✔ Suite ProbeBorderTests passed after 15.523 seconds.
◇ Test 固定中は答えを見るで隠した答えに戻る(returnsAfterMinute:) started.
◇ Test case passing 1 argument returnsAfterMinute → false to 固定中は答えを見るで隠した答えに戻る(returnsAfterMinute:) started.
◇ Test case passing 1 argument returnsAfterMinute → true to 固定中は答えを見るで隠した答えに戻る(returnsAfterMinute:) started.
✔ Test 固定中は答えを見るで隠した答えに戻る(returnsAfterMinute:) with 2 test cases passed after 1.493 seconds.
◇ Test 前に見た答えは60秒で会話に戻す(seconds:stays:) started.
◇ Test case passing 2 arguments seconds → 58.0, stays → true to 前に見た答えは60秒で会話に戻す(seconds:stays:) started.
✔ Suite MeetingWindowProbeTests passed after 23.163 seconds.
◇ Test case passing 2 arguments seconds → 61.0, stays → false to 前に見た答えは60秒で会話に戻す(seconds:stays:) started.
✔ Test 前に見た答えは60秒で会話に戻す(seconds:stays:) with 2 test cases passed after 2.088 seconds.
✔ Suite MeetingWindowFaceTests passed after 27.735 seconds.
✔ Suite ProbeReportTests passed after 36.912 seconds.
✔ Test run with 95 tests in 6 suites passed after 36.912 seconds.
~~~

## 長い答えと複数のお知らせ（c2620ef から ef6830b）

初回の全件実行と、失敗した組の再実行

~~~
Build complete! (9.90秒)
3 exit 0 ✔ Test run with 82 tests in 6 suites passed after 22.341 seconds.
2 exit 0 ✔ Test run with 88 tests in 6 suites passed after 47.045 seconds.
1 exit 0 ✔ Test run with 26 tests in 1 suite passed after 75.514 seconds.
4 exit 1 ✘ Test run with 573 tests in 82 suites failed after 78.883 seconds with 1 issue.
✘ Suite CommandLineToolTests failed after 7.782 seconds with 1 issue.
6 exit 1 ✘ Test run with 502 tests in 71 suites failed after 82.521 seconds with 1 issue.
✘ Suite TranscriptSearchTests failed after 68.932 seconds with 1 issue.
5 exit 1 ✘ Test run with 359 tests in 26 suites failed after 170.050 seconds with 6 issues.
✘ Suite MeetingTrackTests failed after 54.954 seconds with 1 issue.
✘ Suite MeetingCuesTests failed after 170.049 seconds with 5 issues.
Identical set of suites
✔ Suite CommandLineToolTests passed after 0.311 seconds.
✔ Suite MeetingTrackTests passed after 0.415 seconds.
✔ Suite TranscriptSearchTests passed after 6.604 seconds.
/private/tmp/claude-501/-Users-NAME-koebumi/da3e9b08-2553-4067-9a3f-74408a1644d7/scratchpad/it.6FAw
group 0 exit 0
✔ Test run with 15 tests in 3 suites passed after 6.605 seconds.
written:
✔ Suite MeetingCuesTests passed after 5.023 seconds.
/private/tmp/claude-501/-Users-NAME-koebumi/da3e9b08-2553-4067-9a3f-74408a1644d7/scratchpad/it.FndO
group 0 exit 0
✔ Test run with 31 tests in 1 suite passed after 5.023 seconds.
written:
~~~

高さ 210 pt で録音の警告と送信の案内を重ねた場合もテストする。下は修正前の出力。

~~~
/private/tmp/claude-501/-Users-NAME-koebumi/da3e9b08-2553-4067-9a3f-74408a1644d7/scratchpad/it.M4m0
group 0 exit 1
✘ Test run with 1 test in 1 suite failed after 12.326 seconds with 1 issue.
✘ Test 資料にないことが長くても答えの1行目と注意は欠けない(room:notes:) recorded an issue with 2 arguments room → 210, notes → 2 at MeetingLowWindowTests.swift:150:9: Expectation failed: low.body != other.body
✘ Test 資料にないことが長くても答えの1行目と注意は欠けない(room:notes:) with 6 test cases failed after 12.326 seconds with 1 issue.
✘ Suite MeetingAnswerInkTests failed after 12.326 seconds with 1 issue.
✘ Test run with 1 test in 1 suite failed after 12.326 seconds with 1 issue.
written:
~~~

余白を詰めると次の行が一部見える場合があるため、お知らせの直後に答えが来ることを行の位置で確認した。

~~~
/private/tmp/claude-501/-Users-NAME-koebumi/da3e9b08-2553-4067-9a3f-74408a1644d7/scratchpad/it.cfdX
group 0 exit 1
✘ Test run with 6 tests in 1 suite failed after 19.158 seconds with 1 issue.
✘ Test 低い画面でも足りなければ質問の行だけを省く() recorded an issue at MeetingLowWindowTests.swift:101:9: Expectation failed: both.headline == whole.headline && both.rows.count == 7 && both.rows.filter(\.warns).count == 3
✘ Test 低い画面でも足りなければ質問の行だけを省く() failed after 1.048 seconds with 1 issue.
✘ Suite MeetingAnswerInkTests failed after 19.157 seconds with 1 issue.
✘ Test run with 6 tests in 1 suite failed after 19.158 seconds with 1 issue.
written:
✔ Test 低い画面で警告が出ても答えの1行目が切れない(kind:) with 3 test cases passed after 2.167 seconds.
✔ Test 低い画面でも足りなければ質問の行だけを省く() passed after 1.038 seconds.
✔ Test ふだんの高さでは余白を詰めない() passed after 0.003 seconds.
✔ Test 注意の文は答えの動きを待たない(time:) with 3 test cases passed after 4.064 seconds.
✔ Test 資料にないことはスクロールしなくても初めから見える(time:) with 2 test cases passed after 1.404 seconds.
◇ Test case passing 2 arguments room → 300, notes → 0 to 資料にないことが長くても答えの1行目と注意は欠けない(room:notes:) started.
◇ Test case passing 2 arguments room → 300, notes → 1 to 資料にないことが長くても答えの1行目と注意は欠けない(room:notes:) started.
◇ Test case passing 2 arguments room → 300, notes → 2 to 資料にないことが長くても答えの1行目と注意は欠けない(room:notes:) started.
◇ Test case passing 2 arguments room → 210, notes → 0 to 資料にないことが長くても答えの1行目と注意は欠けない(room:notes:) started.
◇ Test case passing 2 arguments room → 210, notes → 1 to 資料にないことが長くても答えの1行目と注意は欠けない(room:notes:) started.
◇ Test case passing 2 arguments room → 210, notes → 2 to 資料にないことが長くても答えの1行目と注意は欠けない(room:notes:) started.
✔ Test 資料にないことが長くても答えの1行目と注意は欠けない(room:notes:) with 6 test cases passed after 10.575 seconds.
✔ Test run with 6 tests in 1 suite passed after 19.253 seconds.
~~~

[通常の長い答え](../screens/edge-window-4/ja/meeting-edge-open-long.png)・[警告と案内が出た場合](../screens/edge-window-4/ja/meeting-edge-open-low-crowded.png)・[英語](../screens/edge-window-4/en/meeting-edge-open-low-crowded.png)・[ダーク](../screens/edge-window-4/dark/meeting-edge-open-low-crowded.png)

## ef6830b での全件実行

各組の結果と、失敗したテストを含む 2 組の再実行。

~~~
ef6830b9c6fca46c2368ad9b5ca00af541d9deb9
## meeting/simple-window
c7dc1c314662fd66fd2c022b9d81e4c0e30d36d8  -
9ba5462fed54fab38ab7f6e014605d445f09dbbb  Tests/KoebumiTests/MeetingLowWindowTests.swift
warning: missing creator for mutated node: ('~/.t3/worktrees/koebumi/t3-0807bc53-8d3819fe49d9b588/.build/out/Products/Debug/mlx-swift_Cmlx.bundle/Contents/MacOS')
Build complete! (1.35秒)
3 exit 0 ✔ Test run with 117 tests in 8 suites passed after 22.324 seconds.
2 exit 0 ✔ Test run with 99 tests in 8 suites passed after 47.383 seconds.
1 exit 0 ✔ Test run with 26 tests in 1 suite passed after 73.350 seconds.
4 exit 0 ✔ Test run with 569 tests in 81 suites passed after 83.564 seconds.
6 exit 0 ✔ Test run with 495 tests in 70 suites passed after 85.785 seconds.
5 exit 1 ✘ Test run with 324 tests in 24 suites failed after 128.418 seconds with 5 issues.
✘ Suite MeetingCueEndpointTests failed after 48.689 seconds with 1 issue.
✘ Suite MeetingCueOpenAITests failed after 70.553 seconds with 4 issues.
Identical set of suites
✔ Test pressingStopTwiceInTheSamePlaceNeverStops(_:_:) with 2 test cases passed after 26.337 seconds.
✔ Test 資料にないことはスクロールしなくても初めから見える(time:) with 2 test cases passed after 1.295 seconds.
✔ Test 資料にないことが長くても答えの1行目と注意は欠けない(room:notes:) with 6 test cases passed after 9.934 seconds.
✘ Test モデルが使えなければ音量で決め待たせない() recorded an issue at MeetingCuesTests.swift:769:9: Expectation failed: gate is LevelGate && start.elapsed < 2
✘ Test 別の接続先への転送に従わない(status:) recorded an issue with 1 argument status → 302 at MeetingCueOpenAITests.swift:65:9: Expectation failed: server.requests.count == 1
✘ Test 別の接続先への転送に従わない(status:) recorded an issue with 1 argument status → 307 at MeetingCueOpenAITests.swift:65:9: Expectation failed: server.requests.count == 1
✘ Test 別の接続先への転送に従わない(status:) recorded an issue with 1 argument status → 301 at MeetingCueOpenAITests.swift:65:9: Expectation failed: server.requests.count == 1
✘ Test 別の接続先への転送に従わない(status:) recorded an issue with 1 argument status → 308 at MeetingCueOpenAITests.swift:65:9: Expectation failed: server.requests.count == 1
✔ Test 固定中は答えを見るで隠した答えに戻る(returnsAfterMinute:) with 2 test cases passed after 4.427 seconds.
✔ Test 前に見た答えは60秒で会話に戻す(seconds:stays:) with 2 test cases passed after 4.332 seconds.
✔ Test モデルが使えなければ音量で決め待たせない() passed after 0.107 seconds.
✔ Suite MeetingCueEndpointTests passed after 0.107 seconds.
/private/tmp/claude-501/-Users-NAME-koebumi/da3e9b08-2553-4067-9a3f-74408a1644d7/scratchpad/it.8Zo2
group 0 exit 0
✔ Test run with 5 tests in 1 suite passed after 0.107 seconds.
written:
✔ Test 別の接続先への転送に従わない(status:) with 4 test cases passed after 0.032 seconds.
✔ Suite MeetingCueOpenAITests passed after 1.217 seconds.
/private/tmp/claude-501/-Users-NAME-koebumi/da3e9b08-2553-4067-9a3f-74408a1644d7/scratchpad/it.XAKo
group 0 exit 0
✔ Test run with 21 tests in 1 suite passed after 1.217 seconds.
written:
~~~
