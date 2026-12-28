import Foundation
import Testing
@testable import Koebumi

/// 議事録では、正しい行や担当・期限が黙って消えるのが、いちばん悪い。会議とメモにあることが、そのままの値で残るかを確かめる
@Suite struct MinutesFaithfulnessTests {
    private func talk(_ texts: [String], _ speaker: Utterance.Speaker = .others) -> [Utterance] {
        texts.enumerated().map { Utterance(id: $0.offset, speaker: speaker, start: Double($0.offset) * 5, end: Double($0.offset) * 5 + 4, text: $0.element) }
    }

    private func check(_ said: [String], notes: String = "", _ draft: MinutesDraft) -> Minutes {
        MinutesCheck(MinutesPrompt(MinutesInput(kind: .online, utterances: talk(said), notes: notes))).minutes(draft, engine: "x").minutes
    }

    private func decision(_ text: String, sources: [Int] = [0], notes: [Int] = []) -> MinutesDraft {
        var draft = MinutesDraft()
        draft.decisions = [.init(text: text, sources: sources, notes: notes)]
        return draft
    }

    private func action(owner: String? = nil, due: String? = nil, sources: [Int] = [0]) -> MinutesDraft {
        var draft = MinutesDraft()
        draft.actions = [.init(text: "資料を確認する", owner: owner, due: due, sources: sources)]
        return draft
    }

    // MARK: - 数字を変えない

    @Test(arguments: [
        ("3.5%の値上げで確定", "3.5%の値上げで確定"), ("1.5倍にする", "1.5倍にする"), ("12.5万円", "12.5万円"), ("-5%の値下げ", "-5%の値下げ"),
        ("1.2.0 を配る", "1.2.0 を配る"), ("10:30 に集合", "10:30 に集合"), ("3〜5 人で行く", "3〜5 人で行く"), ("*必須* の項目", "*必須* の項目"),
        ("+3 日の余裕", "+3 日の余裕"), ("1)案で進める", "1)案で進める"), ("#12 のバグは来週直す", "#12 のバグは来週直す"),
        ("- 会場の鍵を返す", "会場の鍵を返す"), ("* 会場の鍵", "会場の鍵"), ("・会場の鍵", "会場の鍵"), ("1. 会場の鍵", "会場の鍵"), ("2) 会場の鍵", "会場の鍵"),
        ("- [ ] 会場の鍵", "会場の鍵"), ("- [x] 会場の鍵", "会場の鍵"), ("- -5%にする", "-5%にする"), ("- 1.5倍", "1.5倍"),
        ("# 見出し", nil), ("## 見出し", nil), ("---", nil),
    ] as [(String, String?)]) func aNoteKeepsItsNumbers(note: String, expected: String?) {
        #expect(MinutesPrompt.lines(ofNotes: note) == (expected.map { [$0] } ?? []))
    }

    @Test(arguments: [
        ("-5%の値下げを決定", "-5%の値下げを決定"), ("予算は [300]", "予算は [300]"), ("1.5倍にする", "1.5倍にする"), ("- 1.5倍にする", "1.5倍にする"),
        ("・10:30 に集合", "10:30 に集合"), ("10 時に集合 [0]", "10 時に集合"), ("10 時に集合 [0, 2]。", "10 時に集合。"), ("10 時に集合 [0][2]", "10 時に集合"),
        ("10 時に集合【0、2】", "10 時に集合"), ("上限は [1]", "上限は [1]"), ("配列の先頭は a[0] から読む", "配列の先頭は a[0] から読む"), ("版は [1.2.0]", "版は [1.2.0]"),
    ]) func aLineKeepsItsNumbers(written: String, expected: String) {
        let minutes = check(["はい", "ええ", "そうですね"], decision(written, sources: [0, 2]))
        #expect(minutes.decisions.first?.text == expected)
    }

    // MARK: - メモが消えない

    private func added(_ minutes: Minutes) -> [String] { minutes.topics.last?.points.map(\.text) ?? [] }

    /// 番号を書いたかどうかにかかわらず、違う内容の行があるだけでは、メモを省かない
    @Test(arguments: [
        ("予算は300万円で確定", "予算は500万円で確定"), ("公開日は3月18日に変更", "公開日は3月16日に変更"), ("A社との契約は更新しない", "A社との契約は更新する"),
        ("手数料は1.5%にする", "手数料は15%にする"), ("来週の打ち合わせは中止", "来週の打ち合わせをする"), ("開始は10:30に変更", "開始は10:00に変更"),
        ("配る版は1.2.0に決定", "配る版は1.2.1に決定"), ("売上の目標は-5%で確定", "売上の目標は5%で確定"), ("参加は3〜5人で確定", "参加は35人で確定"),
        ("新しい機能の開発はやめる", "新しい機能の開発を進める"), ("資料は田中さんが来週までに用意する", "資料は佐藤さんが来週までに用意する"),
        ("次の会議は来週の金曜に行う", "次の会議は来週の水曜に行う"), ("会場の準備は午前に行う", "会場の準備は午後に行う"), ("B社に発注する", "C社に発注する"),
    ]) func aContradictedNoteIsKept(note: String, line: String) {
        for numbers in [[], [1]] {
            #expect(added(check(["はい"], notes: note, decision(line, notes: numbers))) == [note])
        }
    }

    /// 根拠のメモの番号を並べただけの行は、無関係なメモを消さない
    @Test func numbersAloneDoNotCoverNotes() {
        let notes = ["会場の鍵を返す", "予算は300万円", "名札を作る"]
        #expect(added(check(["はい"], notes: notes.joined(separator: "\n"), decision("資料を確認する", notes: [1, 2, 3]))) == notes)
    }

    /// 言い換えて使ったメモは、二重に足さない
    @Test(arguments: [
        ("10/10 で確定", "リリースは 10 月 10 日"), ("電源のことを会場に聞く", "電源の数を会場に確かめる"), ("会場の鍵を返さないといけない", "会場の鍵を返す"),
        ("予算は三百万円で確定", "予算は 300 万円で確定した"), ("出張の精算を忘れずに", "出張の精算をする"),
    ]) func aParaphrasedNoteIsNotRepeated(note: String, line: String) {
        let minutes = check(["はい"], notes: note, decision(line, notes: [1]))
        #expect(added(minutes).isEmpty && minutes.decisions.first?.fromNotes == true)
    }

    // MARK: - 行をまとめすぎない

    private func actions(_ rows: [(String, String?, String?)]) -> [Minutes.Action] {
        var draft = MinutesDraft()
        draft.actions = rows.enumerated().map { .init(text: $0.element.0, owner: $0.element.1, due: $0.element.2, sources: [$0.offset]) }
        return check(["田中さんと佐藤さん、金曜と月曜でお願いします。", "田中です。", "佐藤です。"], draft).actions
    }

    @Test func theSameTaskForTwoPeopleStaysTwoLines() {
        let two = actions([("資料を確認する", "田中さん", "金曜"), ("資料を確認する", "佐藤さん", "月曜")])
        #expect(two.map(\.owner) == ["田中さん", "佐藤さん"] && two.map(\.due) == ["金曜", "月曜"])
        #expect(actions([("資料を確認する", "田中さん", "金曜"), ("資料を確認する", "田中さん", "月曜")]).count == 2)
    }

    @Test func aSecondLineFillsWhatTheFirstLeftOpen() {
        let one = actions([("資料を確認する", "未定", nil), ("資料を確認する。", "田中さん", "金曜")])
        #expect(one == [.init(task: "資料を確認する", owner: "田中さん", due: "金曜", sources: [0, 1])])
        #expect(actions([("資料を確認する", "田中", "金曜"), ("資料を確認する", "田中さん", "金曜")]).count == 1)
    }

    @Test(arguments: [("手数料は1.5%にする", "手数料は15%にする"), ("値上げは5%", "値上げは-5%"), ("集合は10:30", "集合は1030"), ("版は1.2.0", "版は12.0"), ("人数は3〜5人", "人数は35人")])
    func differentNumbersStayDifferentLines(a: String, b: String) {
        var draft = decision(a)
        draft.decisions += decision(b).decisions
        #expect(check(["はい"], draft).decisions.count == 2)
    }

    // MARK: - 期限

    @Test(arguments: [
        ("来月三日にお願いします", "来月三日"), ("今月二十日です", "今月二十日"), ("三月末までに", "三月末"), ("三月末までに", "3月末"), ("来月三日に", "来月3日まで"),
        ("今週の金曜までに", "今週の金曜"), ("今週の金曜までに", "今週の金曜（1/12）"), ("来週の金曜日までに", "来週金曜"), ("明日の17時までに", "明日の17時"),
        ("午後五時までに", "午後5時"), ("五時までに", "17時"), ("10時半に", "10:30"), ("1月12日の金曜に", "1/12（金曜）"), ("一週間以内に", "1週間以内"),
        ("三日から五日の間に", "3〜5日"), ("リリース前に", "リリース前"), ("次回の定例までに", "次回の定例まで"), ("年内には", "年内"), ("来週の頭に", "来週頭"),
        ("今月中に", "今月中"), ("あさってには", "明後日"), ("来週の定例の後に、検索の話をしましょう。それまでに", "来週の定例後の検索相談まで"),
    ]) func aSpokenDueIsKept(said: String, due: String) {
        let kept = check([said], action(due: due)).actions.first?.due
        #expect(kept == due.replacing("（1/12）", with: "") && check([said], action(due: due)).actions.first?.isDueUnconfirmed == false)
    }

    /// 週は変えて、曜日だけを言い直した
    @Test func aDueCorrectedInTheNextRemarkIsKept() {
        #expect(check(["来週の水曜でどうですか", "金曜にしてください", "では、それで"], action(due: "来週の金曜", sources: [2])).actions.first?.due == "来週の金曜")
        #expect(check(["リリースは十月三日で", "やっぱり十日に"], action(due: "10月10日", sources: [1])).actions.first?.due == "10月10日")
    }

    @Test(arguments: ["来週中", "今週の金曜", "来週の水曜", "10月3日", "明日", "1.5週間後", "今月末"])
    func aDueNobodySaidIsMarked(due: String) {
        #expect(check(["今週中に確認します。来週の金曜は休みです"], action(due: due)).actions == [.init(task: "資料を確認する", due: due, sources: [0], isDueUnconfirmed: true)])
    }

    /// 日付ではない語も、会議にまったく出てこなければ印を付ける。日付は、言い換えた語と一緒でも印を付ける
    @Test(arguments: ["契約更新まで", "リリース前", "来週の水曜の定例後"]) func aDueAboutSomethingElseIsMarked(due: String) {
        #expect(check(["来週の金曜の定例の後に話しましょう"], action(due: due)).actions == [.init(task: "資料を確認する", due: due, sources: [0], isDueUnconfirmed: true)])
    }

    // MARK: - 担当

    @Test(arguments: [
        ("田中さん、お願いします", "田中さん", "田中さん"), ("田中さん、お願いします", "田中部長", "田中"), ("田中部長、お願いします", "田中部長", "田中部長"),
        ("田中さん、お願いします", "田中さん（営業）", "田中さん"), ("営業の田中さん、お願いします", "田中さん（営業）", "田中さん（営業）"),
        ("営業の田中さんと開発の田中さん", "開発の田中さん", "開発の田中さん"), ("田中さん、お願いします", "営業の田中さん", "田中さん"),
        ("そう思います、佐藤さん", "いとうさん", "いとうさん"), ("そう思います、佐藤さん", "かとうさん", "かとうさん"), ("そう思います、佐藤さん", "ごとうさん", "ごとうさん"),
        ("いとうさん、お願いします", "いとうさん", "いとうさん"), ("田中さんと佐藤さんで", "田中さんと佐藤さん", "田中さんと佐藤さん"),
        ("田中さん、それから佐藤さん", "田中さんと佐藤さん", "田中さん、佐藤さん"), ("はしもとさん、さとうさん", "はしもととさとう", "はしもと、さとう"),
        ("林さん、森さん", "林・森", "林、森"), ("三浦さん、お願いします", "三浦さん", "三浦さん"), ("田中さん、お願いします", "鈴木部長", "鈴木部長"),
    ] as [(String, String, String?)]) func ownersAreKeptAsSpoken(said: String, written: String, expected: String?) {
        let kept = check([said], action(owner: written)).actions.first
        #expect(kept?.owner == expected && kept?.isOwnerUnconfirmed == (said.contains("佐藤さん") && written.hasSuffix("とうさん") || written == "鈴木部長"))
    }

    // MARK: - 「特になし」

    @Test(arguments: ["特になし", "特に決まったことはありません", "決定事項なし", "該当なし", "なし。", "特にありません", "決まったことはなかった", "未決事項はありません", "No decisions were made.", "None"])
    func aLineThatSaysNothingIsRemoved(line: String) { #expect(check(["はい"], decision(line)).decisions.isEmpty) }

    @Test(arguments: ["追加の費用はなし", "来週の定例はなし", "問題はありませんでした", "駐車場はありません", "懇親会はなしにする", "合意なしで進めない", "値上げはしない"])
    func aRealDecisionThatEndsInNothingIsKept(line: String) { #expect(check(["はい"], decision(line)).decisions.map(\.text) == [line]) }

    // MARK: - 速さ

    /// 「と」で分ける方法は、「と」の数で倍々に増える。同じところを 2 度調べない
    @Test(.timeLimit(.minutes(1)), arguments: [12, 20, 21, 2_000]) func ownersWithManyJoinersAreReadQuickly(count: Int) {
        for owner in [String(repeating: "山田と", count: count) + "川村", String(repeating: "田中と", count: count) + "川村", String(repeating: "と", count: count)] {
            #expect(ContinuousClock().measure { _ = check(["田中です", "はい"], action(owner: owner)) } < .seconds(2))
        }
    }

    /// 4 倍の長さなら、1 回で読めば約 4 倍、読み直しを繰り返せば約 16 倍かかる。
    /// 混んだ Mac では秒数が何倍にもなるので、秒数の上限ではなく、計算に使った時間の比で見る
    @Test func longLinesAreReadInOnePass() {
        for (name, text) in [
            ("番号の列と文", { String(repeating: "[12]", count: $0 / 4) + "x" }), ("空白", { "決定" + String(repeating: " ", count: $0) + "x" }),
            ("番号の列", { String(repeating: "[12]", count: $0 / 4) }), ("漢数字", { String(repeating: "一", count: $0) }),
        ] as [(String, (Int) -> String)] {
            let short = text(1_000), long = text(4_000)
            let a = cpuTime { _ = check(["はい"], decision(short)) }, b = cpuTime { _ = check(["はい"], decision(long)) }
            #expect(b < a * 9, "\(name): \(a) → \(b)")
        }
    }
}
