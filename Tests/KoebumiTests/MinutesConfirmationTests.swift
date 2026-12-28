import Foundation
import Testing
@testable import Koebumi

private func talk(_ texts: [String], _ speaker: Utterance.Speaker = .others) -> [Utterance] {
    texts.enumerated().map { Utterance(id: $0.offset, speaker: speaker, start: Double($0.offset) * 5, end: Double($0.offset) * 5 + 4, text: $0.element) }
}

private func check(_ said: [String], notes: String = "", dictionary: [DictionaryTerm] = [], _ draft: MinutesDraft) -> Minutes {
    MinutesCheck(MinutesPrompt(MinutesInput(kind: .online, utterances: talk(said), notes: notes, dictionary: dictionary))).minutes(draft, engine: "x").minutes
}

private func action(_ task: String = "資料を確認する", owner: String? = nil, due: String? = nil, sources: [Int] = [0]) -> MinutesDraft {
    var draft = MinutesDraft()
    draft.actions = [.init(text: task, owner: owner, due: due, sources: sources)]
    return draft
}

private func decisions(_ texts: [String], notes: [Int] = []) -> MinutesDraft {
    var draft = MinutesDraft()
    draft.decisions = texts.map { .init(text: $0, sources: [0], notes: notes) }
    return draft
}

/// 担当と期限は、確かめられなくても残して印を付ける。正しいものに印が付くと、印の意味がなくなる
@Suite struct MinutesConfirmationTests {
    // MARK: - 期限

    @Test(arguments: [
        ("Let's do it Friday", "by Friday"), ("at 3 PM tomorrow", "tomorrow at 3 PM"), ("in two weeks", "in 2 weeks"), ("by March third", "March 3"), ("by the end of the week", "end of week"),
        ("Can you finish it by the third of March?", "March 3rd"), ("Let's say March 3rd.", "3 March"), ("We need it on June 21st, 2027", "June 21"), ("Due on the 15th.", "by the 15th"),
        ("Send it tomorrow at three pm.", "tomorrow, 3:00 p.m."), ("How about 3:30 p.m. on Friday?", "Friday 3:30 PM"), ("Ten o'clock on Monday works.", "Monday at 10"), ("By noon tomorrow", "tomorrow noon"),
        ("Let's do it next week, on Friday", "next Friday"), ("before the end of next month", "end of next month"), ("by the end of the day", "EOD"), ("early next week is fine", "early next week"),
        ("within a week", "within one week"), ("two weeks from now", "in two weeks"), ("Let's ship it in May.", "May"), ("until March", "by March"), ("by mid-June", "mid June"), ("the day after tomorrow", "day after tomorrow"),
        ("before the product launch", "before the launch"), ("It has to be ready for the board meeting.", "by the board meeting"), ("Tuesday morning is good", "Tue morning"), ("I'll do it tonight.", "tonight"), ("in Q3", "Q3"),
        ("twenty-first of June", "June 21"), ("By this Friday, please", "Friday"),
    ]) func anEnglishDueSaidInOtherWordsIsConfirmed(said: String, due: String) {
        let kept = check([said], action(due: due)).actions.first
        #expect(kept?.due == due && kept?.isDueUnconfirmed == false)
    }

    @Test(arguments: [
        ("this may work", "May"), ("We march on", "March"), ("You may, 3 of us can't", "May 3"), ("Let's do it Friday", "Monday"), ("at 3 PM tomorrow", "4 PM tomorrow"), ("at 3 PM tomorrow", "3 AM tomorrow"),
        ("in two weeks", "in 3 weeks"), ("by March third", "March 13"), ("by the end of the week", "end of month"), ("Friday is a holiday. Let's talk next week.", "next Monday"),
        ("before the launch", "before the audit"), ("Let's do it Friday", "Friday at 5 PM"), ("We sat down in the sun", "Sat"), ("That was the second time", "2 weeks"),
    ]) func anEnglishDueNobodySaidIsMarked(said: String, due: String) {
        let kept = check([said], action(due: due)).actions.first
        #expect(kept?.due == due && kept?.isDueUnconfirmed == true)
    }

    @Test(arguments: [
        ("三か月後に見直します", "3ヶ月後"), ("3カ月後に見直します", "3か月後"), ("今年中に終わらせます", "年内"), ("年内に", "今年中"), ("正午までに", "12時"), ("12時までに", "正午まで"),
        ("十五日締め切りで", "15日締切"), ("締切は十五日です", "15日締め切り"), ("二三日で返します", "2、3日"), ("二、三日で返します", "2〜3日"), ("明日の3時に launch meeting", "明日の3時"),
        ("はい、このあとすぐ送ります", "この後すぐに"), ("あとで入れ直します", "あとで"),
    ]) func aJapaneseDueWrittenDifferentlyIsConfirmed(said: String, due: String) {
        let kept = check([said], action(due: due)).actions.first
        #expect(kept?.due == due && kept?.isDueUnconfirmed == false)
    }

    @Test(arguments: [("三か月後に", "4ヶ月後"), ("三月末に", "3ヶ月後"), ("二三日で", "4、5日"), ("来週の金曜は休みです", "今週の金曜"), ("来週の金曜は休みです", "来週の金曜（1/12）まで13時"), ("はい、送ります", "このあとすぐ")])
    func aJapaneseDueNobodySaidIsMarked(said: String, due: String) {
        let kept = check([said], action(due: due)).actions.first
        #expect(kept?.due == due && kept?.isDueUnconfirmed == true)
    }

    /// 「まで・前」と「以降・後」が、会議と逆になっている
    @Test(arguments: [
        ("Send it by Friday", "after Friday"), ("Let's not do it before Friday", "after the 3rd"), ("Not before Friday", "by Friday"), ("Don't send it until Friday", "by Friday"), ("no later than Friday", "after Friday"), ("MTG前に送ります", "MTG後"), ("launchの前に送ります", "after the launch"), ("before the launch", "after the launch"), ("金曜以降に送ります", "金曜まで"), ("金曜までに送ります", "金曜以降"),
        ("リリースの前に確認します。後で連絡します", "リリース後"), ("上半期にやります", "下半期"), ("今年度中にやります", "来年度中"), ("年末までにやります。来週また話します", "来年末"), ("来年度末までに", "今年度末"),
    ]) func aDueInTheOtherDirectionIsMarked(said: String, due: String) {
        let kept = check([said], action(due: due)).actions.first
        #expect(kept?.due == due && kept?.isDueUnconfirmed == true)
    }

    /// 向きが片方にしかないときや、書き方だけが違うときは、印を付けない
    @Test(arguments: [
        ("Send it by Friday", "Friday"), ("Let's do it Friday", "by Friday"), ("before the product launch", "until the launch"), ("After the launch, we review it", "after launch"), ("金曜に送ります", "金曜まで"), ("金曜以降に送ります", "金曜"),
        ("リリースの前に確認します。リリースの後も見ます", "リリース後"), ("リリースの話です", "リリース前"), ("上期にやります", "上半期中"), ("今年度中にやります", "今年度中"), ("年末までに", "今年末"), ("月末までに", "今月末まで"),
        ("来週の定例の後に話しましょう。それまでに、見ておいてください", "来週の定例まで"), ("金曜以降に話しましょう。それまでに見ます", "金曜まで"), ("リリースの後に見ます。それまでに直します", "リリースまで"), ("それまでに直します。リリースは金曜です", "金曜以降"),
        ("15時に集まります", "午後3時"), ("午後3時に集まります", "15時"), ("MTGは2、3日で返します", "2、3日"), ("Send it by Dec. 28", "December 28"), ("December 28 is fine", "by Dec. 28"),
        ("Let's meet at half past five", "5:30"), ("Send it ASAP", "as soon as possible"), ("as soon as possible, please", "ASAP"), ("なるべく早く送ります", "できるだけ早く"), ("年末頃です", "年末"), ("年末です", "年末頃"),
    ]) func aDueInTheSameDirectionIsConfirmed(said: String, due: String) {
        let kept = check([said], action(due: due)).actions.first
        #expect(kept?.due == due && kept?.isDueUnconfirmed == false)
    }

    /// 根拠の番号があれば、その前後だけを見る。遠くの別の話の日付では、確かめたことにならない
    @Test func aDateFarFromTheSourceDoesNotConfirmADue() {
        let said = ["資料は田中さんが来週の金曜までに出します"] + Array(repeating: "はい", count: 60) + ["12月3日は祝日です"]
        #expect(check(said, action(due: "12月3日")).actions.first?.isDueUnconfirmed == true)
        #expect(check(said, action(due: "来週の金曜")).actions.first?.isDueUnconfirmed == false)
        #expect(check(said, action(due: "12月3日", sources: [57])).actions.first?.isDueUnconfirmed == false)
        #expect(check(said, action(due: "12月3日", sources: [])).actions.first?.isDueUnconfirmed == false)
        #expect(check(said, notes: "資料は12月3日まで", action(due: "12月3日")).actions.first?.isDueUnconfirmed == false)
        // 名前は、始めに一度だけ出ることが多い
        #expect(check(said, action(owner: "田中さん", sources: [60])).actions.first?.isOwnerUnconfirmed == false)
    }

    @Test(arguments: ["未定", "なし", "TBD", "Not specified", "undecided", ""]) func aPlaceholderIsStillEmpty(written: String) {
        #expect(check(["はい"], action(owner: written, due: written)).actions == [.init(task: "資料を確認する", sources: [0])])
    }

    // MARK: - 担当

    @Test(arguments: [
        ("That's the right time", "Tim"), ("the same as before", "Sam"), ("the market is slow", "Mark"), ("planning the event", "Ann"), ("planning the event", "Eve"),
        ("小林さん、お願いします", "林さん"), ("大森さんが来ます", "森"), ("田中さん、お願いします", "鈴木さん"), ("はい、木島です", "木島、相手側の担当者"), ("Ask Tim", "Tim and Ann"), ("田中さんで", "田中さんと鈴木さん"),
        ("We will do it", "Will"), ("Will you do it?", "Will"), ("Let me mark this", "Mark"), ("It may rain", "May"), ("リンクを送ります", "リンさん"), ("アンケートを作ります", "アンさん"), ("そのつもりです", "もりさん"), ("小野寺さんがやります", "小野さん"),
    ]) func anOwnerNobodyMentionedIsKeptAndMarked(said: String, owner: String) {
        let kept = check([said], action(owner: owner)).actions.first
        #expect(kept?.owner == owner && kept?.isOwnerUnconfirmed == true)
    }

    @Test(arguments: [
        ("Ask Tim about it", "Tim"), ("That's Tim's job", "Tim"), ("Tim, can you do it?", "Tim"), ("Thanks. Tim is on it.", "Tim"), ("The build is Mark's job", "Mark"), ("Will, can you do it?", "Will"), ("Ann and Tim will do it", "Tim and Ann"), ("Mary Ann will do it", "Mary Ann"), ("the design team takes it", "Design team"),
        ("everyone should read it", "Everyone"), ("timさん、お願いします", "Tim"), ("Timさん、お願いします", "Tim"), ("林さん、お願いします", "林さん"), ("では林さん、お願いします", "林"), ("小林さんと林さんで", "林さん"),
        ("来週林さんが作ります", "林さん"), ("じゃあ林がやります", "林"), ("リンさん、お願いします", "リンさん"), ("アンケートはアンが見ます", "アン"), ("もりさんがやります", "もりさん"), ("では、もり、お願い", "もり"),
        ("小野さんと小野寺さんで", "小野さん"), ("田中部長が決めます", "田中さん"), ("田中明日来ます", "田中"), ("田中 太郎です", "田中太郎"), ("ジョン・スミスです", "ジョン スミス"),
    ]) func aMentionedOwnerIsConfirmed(said: String, owner: String) {
        let kept = check([said], action(owner: owner)).actions.first
        #expect(kept?.owner?.isEmpty == false && kept?.isOwnerUnconfirmed == false)
    }

    @Test func theMarksSurviveSavingAndOldMinutesHaveNone() throws {
        let kept = check(["はい"], action(owner: "鈴木さん", due: "来週の金曜")).actions
        #expect(try JSONDecoder().decode([Minutes.Action].self, from: JSONEncoder().encode(kept)) == kept)
        let old = try JSONDecoder().decode(Minutes.Action.self, from: Data(#"{"task": "a", "owner": "b", "due": "c"}"#.utf8))
        #expect(!old.isOwnerUnconfirmed && !old.isDueUnconfirmed)
    }

    // MARK: - メモ

    /// 意味が逆か、入れ替わっている行は、AI が番号を付けていても、メモの代わりにならない
    @Test(arguments: [
        ("予算は確定", "予算は未確定"), ("予算は未確定", "予算は確定"), ("B社の見積もりを採用", "B社の見積もりは不採用"), ("移行は完了", "移行は未完了"), ("A案ではなくB案にする", "B案ではなくA案にする"),
        ("価格は値上げ", "価格は値下げ"), ("この案に賛成", "この案に反対"), ("300万円から500万円に増やす", "500万円から300万円に増やす"), ("人を増やす", "人を減らす"), ("記事は公開", "記事は非公開"), ("参加は可能", "参加は不可能"),
        ("予算は $100", "予算は ¥100"), ("C++ で書く", "C# で書く"), ("在庫 >5 個で発注", "在庫 <5 個で発注"), ("田中社長に送る", "田中部長に送る"),
        ("Raise the price", "Lower the price"), ("Ask Alice to book the room", "Ask Bob to book the room"), ("Ship on Friday", "Ship on Monday"),
        ("サーバーをAWSからGCPに移す", "サーバーをGCPからAWSに移す"), ("担当を田中さんから佐藤さんに変更", "担当を佐藤さんから田中さんに変更"), ("Move from AWS to GCP", "Move from GCP to AWS"), ("通知をオンにする", "通知をオフにする"),
        ("100個以上で注文", "100個以下で注文"), ("有料で提供", "無料で提供"), ("公開を早める", "公開を遅らせる"), ("リリース前に確認", "リリース後に確認"), ("Turn on the alerts", "Turn off the alerts"), ("Hire two engineers", "Hire three engineers"),
    ]) func aReversedNoteIsKept(note: String, line: String) {
        for numbers in [[], [1]] {
            #expect(check(["はい"], notes: note, decisions([line], notes: numbers)).topics.last?.points.map(\.text) == [note])
        }
    }

    @Test(arguments: [
        ("Ask venue about power outlets", "Check with the venue about the power outlets"), ("Book the big room for Monday", "The big room will be booked for Monday"), ("Send invoices to finance", "Finance will be sent the invoices"),
        ("予算は未確定", "予算はまだ未確定のまま"), ("300万円から500万円に増やす", "予算を 300 万円から 500 万円へ増やした"), ("不具合を直す", "ログインの不具合を直す"), ("予算は300万", "予算は300万円で確定"), ("Xcode を更新する", "Xcode の更新を行う"),
        ("サーバーをAWSからGCPに移す", "AWSからGCPへサーバーを移すと決めた"), ("Move from AWS to GCP", "The team will move to GCP from AWS"), ("Hire two engineers", "2 engineers will be hired"), ("リリース前に確認", "リリースの前に確認する"),
    ]) func aRewordedNoteIsNotRepeated(note: String, line: String) {
        #expect(check(["はい"], notes: note, decisions([line], notes: [1])).topics.isEmpty)
    }

    // MARK: - 行をまとめすぎない

    @Test(arguments: [("C++ で書く", "C# で書く"), ("予算は $100", "予算は ¥100"), ("在庫 >5 個で発注", "在庫 <5 個で発注"), ("予算は €100", "予算は £100"), ("C で書く", "C++ で書く")])
    func linesThatDifferOnlyInASymbolStayApart(a: String, b: String) {
        #expect(check(["はい"], decisions([a, b])).decisions.map(\.text) == [a, b])
    }

    private func actions(_ rows: [(String?, String?)]) -> [Minutes.Action] {
        var draft = MinutesDraft()
        draft.actions = rows.enumerated().map { .init(text: "資料を確認する", owner: $0.element.0, due: $0.element.1, sources: [$0.offset]) }
        return check(["田中社長と田中部長、金曜と月曜で", "田中さん", "はい"], draft).actions
    }

    /// 担当だけの行と期限だけの行をつなぐと、誰も言っていない約束になる
    @Test func anOwnerAndADueFromTwoLinesDoNotBecomeOnePromise() {
        #expect(actions([(nil, "金曜"), ("田中さん", nil)]).count == 2)
        #expect(actions([("田中社長", "金曜"), ("田中部長", "金曜")]).map(\.owner) == ["田中社長", "田中部長"])
        #expect(actions([(nil, nil), ("田中さん", "金曜")]) == [.init(task: "資料を確認する", owner: "田中さん", due: "金曜", sources: [0, 1])])
        #expect(actions([("田中さん", "金曜"), ("田中", "金曜")]).count == 1)
        #expect(actions([("鈴木さん", "火曜"), (nil, nil)]) == [.init(task: "資料を確認する", owner: "鈴木さん", due: "火曜", sources: [0, 1], isOwnerUnconfirmed: true, isDueUnconfirmed: true)])
    }

    // MARK: - 速さ

    /// 会議にない名前の行が並んでも、行 × 名前 × 辞書の数だけ調べない
    @Test func unknownNamesAndABigDictionaryAreCheckedQuickly() {
        let said = (0..<200).map { "\($0) 番目の議題では、会場の受付と印刷の手配について、来週の金曜までに決めることを話しました。" }
        let dictionary = (0..<1_000).map { DictionaryTerm(term: "用語\($0)号", heard: ["ようご\($0)", "陽子\($0)"]) }
        func draft(_ rows: Int) -> MinutesDraft {
            var draft = MinutesDraft()
            draft.actions = (0..<rows).map { .init(text: "\($0) 個目の作業", owner: "鈴木\($0)、佐藤\($0)、高橋\($0)", due: "来週の金曜", sources: [$0]) }
            return draft
        }
        let one = cpuTime { _ = check(said, dictionary: dictionary, draft(1)) }, many = cpuTime { _ = check(said, dictionary: dictionary, draft(21)) }
        #expect(many < one * 3, "\(one) → \(many)")
    }
}
