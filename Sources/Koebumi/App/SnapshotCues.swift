import Foundation

/// 質問への答えの見本。会話と資料は作り物
@MainActor
enum SnapshotCues {
    /// lines: 質問、時刻（秒）、返事の文。質問の聞き取りは、言いよどみも含めて残る
    private static func cue(_ id: Int, _ question: String, at time: TimeInterval?, _ text: String, _ citations: [CueCitation] = [], state: MeetingCue.State = .finished,
                            change: (inout CueOutcome) -> Void = { _ in }) -> MeetingCue {
        var cue = MeetingCue(id: id, utterances: [id], question: question, time: time, request: CueRequest(kind: time == nil ? .typed : .automatic, context: [], utterance: question))
        cue.state = state
        cue.outcome = CueOutcome(isQuestion: true, text: text, citations: citations, firstLine: text.isEmpty ? nil : 1.2, completed: state == .finished ? 2.4 : nil)
        change(&cue.outcome)
        return cue
    }

    static let invoice = cue(3, t("そういえばインボイス制度ってそもそも何でしたっけ", "By the way, what was the invoice system again?"), at: 755,
                             t("消費税の控除に、登録番号の入った請求書が要る制度です。\n出典: 一般知識", "It requires invoices with a registration number to deduct consumption tax.\n出典: 一般知識"))
    /// 資料にない、長い答え。書きかけと、書き終わり
    static let taxes = lengthy(.finished), taxesWriting = lengthy(.running)
    private static func lengthy(_ state: MeetingCue.State) -> MeetingCue {
        cue(3, t("インボイス制度ってそもそも何でしたっけ", "What was the invoice system again?"), at: 755,
            t("消費税の控除を受けるために、登録番号の入った請求書を受け取って保存しておくことが必要になる制度です。\n- 2023 年 10 月から始まり、登録していない相手からの仕入れは、控除できる割合が段階的に下がります\n- 登録番号は T と 13 桁の数字で、国税庁のサイトで本物かどうかを確かめられます\n- 免税の事業者が登録すると、消費税を納める義務が生じます\n出典: 一般知識",
              "To deduct consumption tax, you have to receive and keep invoices that carry a registration number.\n- It began in October 2023, and the share you can deduct for purchases from unregistered sellers goes down in steps\n- The number is a T and 13 digits, and you can check it on the National Tax Agency site\n- A tax-exempt business that registers has to start paying consumption tax\n出典: 一般知識"), state: state)
    }
    static let brochures = cue(2, t("えっとパンフレットって何部刷る予定でしたっけ", "Um, how many brochures were we going to print?"), at: 747,
                               t("500 部の予定です。\n- 去年は 300 部で、昼に足りなくなりました\n出典: 1", "We plan to print 500.\n- Last year we had 300 and ran out by noon\n出典: 1"),
                               [CueCitation(document: t("準備メモ.pdf", "Prep notes.pdf"), place: .page(2),
                                            quote: t("パンフレットは 500 部を印刷する。去年は 300 部で、昼に足りなくなったため。印刷には 5 日かかる。",
                                                     "Print 500 brochures. Last year we had 300 and they ran out by noon. Printing takes five days."), number: 1)])
    static let booth = cue(1, t("ブースの場所はもう決まってますか", "Is the booth location set?"), at: 702,
                           t("入り口から近い A の 12 に決まりました。\n出典: 会話", "Yes, A-12, close to the entrance.\n出典: 会話"))
    static let answers = [booth, brochures, invoice]
    /// 相手の質問の答えを、考えている間
    static let pending = cue(2, brochures.question, at: 747, "", state: .running)
    /// 自分で打った質問
    static let asking = cue(6, t("去年の来場者は何人？", "How many visitors last year?"), at: nil, "", state: .running)
    static let askedAnswer = cue(6, asking.question, at: nil, t("約 1,200 人でした。\n出典: 1", "About 1,200.\n出典: 1"), brochures.outcome.citations)
    static let askedMissing = cue(6, asking.question, at: nil, "資料にありません")
    static let askingLong = cue(6, thinking.question, at: nil, "", state: .running)

    static let thinking = cue(5, t("デモ機は何台持っていく予定ですか、それと電源は足りそうですか、会場にはもう確かめてもらえたんでしたっけ", "How many demo units are we bringing, do we have enough outlets, and did someone already check with the venue about that?"),
                              at: 812, "", state: .running)
    static let writing = cue(4, t("印刷の締め切りはいつですか", "When is the print deadline?"), at: 790, t("来週の金曜です。\n- 印刷に", "Next Friday.\n- Printing"), state: .running)
    static let missing = cue(6, t("会場の Wi-Fi のパスワードは", "What’s the venue’s Wi-Fi password?"), at: 830, "資料にありません")
    static let long = cue(2, t("来週の展示会の準備って、いまどこまで進んでいて、あと何が残っていますか", "How far along are we with next week’s exhibition, and what is still left to do before it starts?"), at: 747,
                           t("ブースと担当の割り振りは終わり、残りは印刷と電源の確認、それに会場への搬入の手配です。\n- パンフレットは月曜までに原稿をまとめ、火曜に印刷所へ送ります。届くのは金曜の午後です\n- 電源の数は、これから会場に確かめます。デモ機 2 台とモニター 1 台で、少なくとも 4 口要ります\n- 搬入は前日の 15 時から 18 時です。車は 1 台だけ入れます\n資料にないこと: 搬入の車を誰が出すか\n出典: 1",
                             "The booth and shifts are settled; printing, power and delivery to the venue remain.\n- The brochure copy is due Monday and goes to the printer on Tuesday. It arrives Friday afternoon\n- We still need to confirm the outlets with the venue. Two demo units and a monitor need at least four\n- Delivery is from 3 to 6 pm the day before, one vehicle only\n資料にないこと: Who is bringing the vehicle\n出典: 1"),
                           [CueCitation(document: t("準備メモ.pdf", "Prep notes.pdf"), place: .page(2), quote: t("残りは印刷と電源", "Printing and power remain"), number: 1)])
    /// 資料に一部がない
    static let lacking = cue(2, t("搬入って何時からですか、車は誰が出すんでしたっけ", "When is delivery, and who is bringing the vehicle?"), at: 747,
                             t("前日の 15 時から 18 時です。\n- 車は 1 台だけ入れます\n資料にないこと: 搬入の車を誰が出すか\n出典: 1", "From 3 to 6 pm the day before.\n- One vehicle only\n資料にないこと: Who is bringing the vehicle\n出典: 1"), brochures.outcome.citations)
    /// 1 行に収まらない、切れ目のない語
    static let word = cue(2, t("申し込みのページはどこですか", "Where do we sign up?"), at: 747,
                          "https://example.com/exhibition/registration/2026-winter-tokyo-booth-application" + t(" で申し込みます。\n出典: 1", "\n出典: 1"), brochures.outcome.citations)
    /// 書いている途中で、通信が切れた
    static let stopped = cue(2, brochures.question, at: 747, t("500 部の予定です。\n- 去年は 300 部で", "We plan to print 500.\n- Last year we had")) {
        $0.error = t("OpenAI から 10 秒返事がありませんでした。", "No response from OpenAI for 10 seconds.")
        $0.completed = nil
    }
    static let failed = cue(8, t("受付は何人でしたか", "How many people at reception?"), at: 899, "") {
        $0.error = t("OpenAI から 10 秒返事がありませんでした。", "No response from OpenAI for 10 seconds.")
        $0.completed = nil
    }
    static let cutOff = cue(7, t("予算はいくらですか", "What’s the budget?"), at: 866, t("40 万円です。\n- うち印刷が", "400,000 yen.\n- Of that, printing"), state: .finished) { $0.completed = nil }

    /// 画面で見せる、送れない理由と失敗
    static let budget = MeetingCues.Pause(reason: t("この会議で約 $1 使ったので、自動で答えるのを止めました", "Stopped answering automatically: this meeting has used about $1"), canResume: false, isSpending: true)
    static let unpaid = MeetingCues.Pause(reason: t("OpenAI の残高がありません。", "Your OpenAI account is out of credit."), link: URL(string: "https://platform.openai.com"))
    static let unchecked = MeetingCues.Failure(cue: 9, question: t("それっていつまでですか", "When is that due?"), reason: t("OpenAI から 10 秒返事がありませんでした。", "No response from OpenAI for 10 seconds."))
    static let uncheckedCue = {
        var cue = SnapshotCues.cue(9, unchecked.question, at: 899, "")
        cue.outcome.isQuestion = false
        return cue
    }()
    static let deaf = t("音声認識のモデルを使えません。", "The speech model isn’t available.")

    /// 答えの元になった質問を、会話に入れる
    static func talk(_ content: MeetingContent, _ cues: [MeetingCue]) -> MeetingContent {
        var content = content
        for cue in cues where cue.request.kind == .automatic {
            guard let time = cue.time else { continue }
            content.utterances.append(Utterance(id: 9000 + cue.id, speaker: .others, start: time, end: time + 5, text: cue.question))
        }
        content.utterances.sort { $0.start < $1.start }
        return content
    }

    /// 質問の後に、会話が count 件進んだところ
    static func later(_ content: MeetingContent, _ cues: [MeetingCue], _ count: Int) -> MeetingContent {
        var content = talk(content, cues)
        let texts = [t("それから、受付の担当も決めておきたいです。", "We should also settle who runs the reception."), t("わたしは午前なら入れます。", "I can take the morning."),
                     t("では、午後は交代で回しましょう。", "Then let’s take turns in the afternoon.")], start = (content.utterances.map(\.end).max() ?? 0) + 5
        content.utterances.removeAll { utterance in cues.contains { ($0.time ?? .infinity) + 1 < utterance.start } }
        for i in 0..<count {
            content.utterances.append(Utterance(id: 9500 + i, speaker: i % 3 == 1 ? .me : .others, start: start + Double(i) * 6, end: start + Double(i) * 6 + 4, text: texts[i % 3]))
        }
        return content
    }

    static func materials() -> CueMaterialStore {
        CueMaterialStore(preview: [(t("準備メモ.pdf", "Prep notes.pdf"), .ready(tokens: 2300)), (t("展示会の計画.pptx", "Exhibition plan.pptx"), .ready(tokens: 8100)),
                                   (t("古い見積もり.docx", "Old quote.docx"), .problem(MaterialReader.Problem.missing.localizedDescription))])
    }
    static let unread = CueMaterialStore(preview: [(t("準備メモ.pdf", "Prep notes.pdf"), .reading)])
    static let noMaterials = CueMaterialStore(preview: [])
    static let unreadable = CueMaterialStore(preview: [(t("古い見積もり.docx", "Old quote.docx"), .problem(MaterialReader.Problem.missing.localizedDescription))])
    /// 自分で打った質問が、順番を待っている
    static let asked = (10..<13).map { cue($0, t("質問 \($0 - 9) の答えは", "What about item \($0 - 9)?"), at: nil, "", state: .waiting) }

    static func cues(_ meeting: Meeting, _ list: [MeetingCue] = [], isOn: Bool = true, isGeneral: Bool = false, materials: CueMaterialStore? = nil, isActive: Bool = true, key: String? = "sk-preview",
                     preparation: MeetingCues.Preparation = .ready, pause: MeetingCues.Pause? = nil, failure: MeetingCues.Failure? = nil,
                     isCatchingUp: Bool = false, hearingProblem: String? = nil) -> MeetingCues {
        MeetingCues(preview: list, settings: store(settings(isOn: isOn, isGeneral: isGeneral)), materials: materials ?? self.materials(),
                    key: key, kind: meeting.kind, meeting: meeting.id, isActive: isActive, preparation: preparation, pause: pause, failure: failure,
                    isCatchingUp: isCatchingUp, hearingProblem: hearingProblem)
    }

    /// 本物のキーチェーンを読まない設定
    static func store(_ settings: AppSettings) -> SettingsStore { SettingsStore(preview: settings, readKey: { _ in "" }, writeKey: { _, _ in }) }

    /// 録音を始める前の、質問に答える準備の具合。資料が多いときと、送れる量を超えたときも
    static func beforeRecording(isOn: Bool = true, isGeneral: Bool = false, materials: CueMaterialStore? = nil, key: String? = "sk-preview", change: (inout AppSettings) -> Void = { _ in }) -> MeetingCues {
        var settings = settings(isOn: isOn, isGeneral: isGeneral)
        change(&settings)
        return MeetingCues(preview: [], settings: store(settings), materials: materials ?? self.materials(), key: key, isActive: false, preparation: .none)
    }
    static func many(tokens: Int = 1200) -> CueMaterialStore {
        CueMaterialStore(preview: (1...14).map { (t("第 \($0) 回の議事録.docx", "Minutes \($0).docx"), .ready(tokens: tokens)) })
    }

    static func settings(isOn: Bool, isGeneral: Bool = false) -> AppSettings {
        var settings = AppSettings()
        settings.minutesProvider = .claude
        settings.meetingCueOn = isOn
        settings.meetingCueGeneral = isGeneral
        return settings
    }
}
