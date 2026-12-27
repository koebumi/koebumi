import AppKit
import Combine
import SwiftUI

// 会議の窓。会話と答えを、同じ吹き出しの並びで出す。質問の欄と「…」は、窓に載せたときだけ出す

extension EnvironmentValues {
    /// 画像の書き出しで、相手が話しているところを描く
    @Entry var chatSpeaks = false
    /// 画像の書き出しで、知らせを広げたところを描く
    @Entry var opensChatNotice = false
}

struct ChatWindow: View {
    @ObservedObject var controller: MeetingController
    @ObservedObject var model: MeetingWindowModel
    @ObservedObject var answers: MeetingWindowAnswers
    var store: MeetingStore
    @EnvironmentObject private var dock: EdgeDock.State

    var body: some View {
        let height = min(MeetingWindowView.height, dock.room)
        VStack(spacing: 0) {
            // 広げた知らせは、下に答えが 1 つ見える分を残して、全文を見せる
            ChatNoticeBar(notices: controller.warnings.map { .init(text: $0.message) } + [answers.notice].compactMap { $0 }, limit: max(height / 2, height - 135))
                .layoutPriority(1)
            if let id = controller.meetingID {
                ChatLog(id: id, store: store, controller: controller, model: model, answers: answers).id(id)
            } else {
                // 止めた後の、消えていく間
                Color.clear
            }
        }
    }
}

// MARK: - 知らせ

/// 録音の警告と、質問を送れない理由。1 行だけ出し、押すと全文と、直すためのボタンを出す
struct ChatNoticeBar: View {
    var notices: [MeetingWindowAnswers.Notice]
    /// 広げたときの、高さの上限
    var limit: CGFloat
    @State private var isExpanded = false
    @Environment(\.opensChatNotice) private var opens
    private var isOpen: Bool { isExpanded || opens }

    var body: some View {
        if let first = notices.first {
            VStack(alignment: .leading, spacing: 0) {
                Button { withMotion(.reveal) { isExpanded.toggle() } } label: {
                    HStack(spacing: 7) {
                        EdgeAlertBadge(size: 14)
                        Text(first.text).lineLimit(1).truncationMode(.tail).frame(maxWidth: .infinity, alignment: .leading).opacity(isOpen ? 0 : 1)
                        if notices.count > 1, !isOpen { Text(t("ほか \(notices.count - 1) 件", "+\(notices.count - 1)")).foregroundStyle(ChatPalette.note).fixedSize() }
                        Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold)).foregroundStyle(ChatPalette.note).rotationEffect(.degrees(isOpen ? 180 : 0))
                    }
                    .font(.ui(12.5))
                    .foregroundStyle(ChatPalette.text)
                    .padding(.horizontal, ChatMetrics.inset)
                    .frame(height: ChatMetrics.notice)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(notices.map(\.text).joined(separator: "\n"))
                .accessibilityHint(isOpen ? t("短くします", "Shows less") : t("全文を出します", "Shows the full text"))
                if isOpen {
                    Squeeze(limit: max(0, limit - ChatMetrics.notice)) {
                        SqueezedScroll {
                            VStack(alignment: .leading, spacing: 12) { ForEach(Array(notices.enumerated()), id: \.offset) { _, notice in whole(notice) } }
                                .padding(.horizontal, ChatMetrics.inset)
                                .padding(.bottom, 10)
                        }
                        .squeezes(order: 0)
                    }
                    .transition(.opacity)
                }
            }
            .edgeOpens(0)
        }
    }

    private func whole(_ notice: MeetingWindowAnswers.Notice) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(notice.text).edgeText(12.5, height: 19).foregroundStyle(ChatPalette.text).fixedSize(horizontal: false, vertical: true)
            // 英語では横に並びきらない
            ForEach(Array(notice.choices.enumerated()), id: \.offset) { _, choice in
                Button(choice.title, action: choice.action).buttonStyle(EdgeButtonStyle(kind: .outline))
            }
        }
    }
}

// MARK: - 会話

private struct ChatLog: View {
    var id: UUID
    @ObservedObject var store: MeetingStore
    var controller: MeetingController
    var model: MeetingWindowModel
    @ObservedObject var answers: MeetingWindowAnswers
    @ObservedObject private var drafts: MeetingDrafts
    @StateObject private var document: MeetingDocument
    @EnvironmentObject private var dock: EdgeDock.State
    @State private var follow = ChatFollow()
    @State private var position = ScrollPosition(edge: .bottom)
    @State private var place = UUID()
    @State private var arrivals = TranscriptArrivals()
    @State private var slide = TranscriptSlide()
    @State private var desk = Desk()
    @State private var isSpeaking = false
    @State private var isMenuOpen = false
    /// 打ちかけの文があるか
    @State private var isWriting = false
    @Environment(\.meetingsPreview) private var preview
    @Environment(\.chatSpeaks) private var speaks
    @Environment(\.accessibilityVoiceOverEnabled) private var hasVoiceOver

    /// 変わっても描き直さないもの
    @MainActor private final class Desk {
        private(set) var items: [ChatItem] = []
        private(set) var talk: [TranscriptItem] = []
        private var source: Source?
        /// 答えの、会話の中での上下の端
        var frames: [Int: ClosedRange<CGFloat>] = [:]
        var now: ChatFollow.Geometry?
        var voice = ChatVoice()
        /// 自分で置いた位置
        var expected: CGFloat?
        var isTouched = false
        /// 遠くへ動いている間
        var moving: Task<Void, Never>?
        /// 置いた位置に着いたかを確かめるまでの間
        var checking: Task<Void, Never>?
        func below(_ id: Int) -> Int { ChatItem.rows(below: id, in: items) }

        struct Source: Equatable {
            var rows: [TranscriptRow]
            var missed: [Meeting.Missed]
            var drafts: [MeetingDrafts.Row]
            var cues: [ChatCue]
            var tails: [ChatTail]
        }

        /// 欄やつまみの状態が変わるたびに描き直すので、元が同じなら並びを作り直さない（長い会議では、作るのも比べるのも重い）
        func arrange(_ new: Source) {
            guard source != new else { return }
            source = new
            talk = TranscriptItem.items(new.rows, missed: new.missed, drafts: new.drafts)
            items = ChatItem.items(talk, cues: new.cues, tails: new.tails)
        }
    }

    init(id: UUID, store: MeetingStore, controller: MeetingController, model: MeetingWindowModel, answers: MeetingWindowAnswers) {
        (self.id, self.store, self.controller, self.model, self.answers, drafts) = (id, store, controller, model, answers, controller.drafts)
        _document = StateObject(wrappedValue: MeetingDocument(id, store: store))
    }

    /// 画像の書き出しでは、読み返している途中を描ける
    private var shown: ChatFollow { preview?.unread.map { ChatFollow(place: .back, unread: $0) } ?? follow }
    private var isFootShown: Bool { dock.isOverWindow || dock.isTyping || isWriting || isMenuOpen || hasVoiceOver }
    private var showsAnswerNow: Bool { answers.asking != nil && dock.isTyping && !isWriting }
    private var rest: CGFloat { !isFootShown ? ChatFollow.rest : showsAnswerNow ? ChatFollow.typingRest : ChatFollow.footRest }

    private var tails: [ChatTail] {
        let hasDraft = drafts.rows.contains { $0.speaker != .me }
        return [(speaks || isSpeaking) && !hasDraft ? .speaking : nil, answers.asking?.isCatchingUp == true ? .catching : nil, answers.isPreparing ? .reading : nil].compactMap { $0 }
    }

    var body: some View {
        let meeting = store.meeting(id), shown = shown, isStill = shown.place != .latest
        let _ = desk.arrange(Desk.Source(rows: document.rows, missed: meeting?.missed ?? [], drafts: drafts.rows, cues: answers.chat, tails: tails))
        let items = desk.items, talk = desk.talk
        let _ = arrivals.note(talk.suffix(TranscriptArrivals.tail), isStill: isStill)
        // 窓が出るとき、下の数行だけを、新しいほうから見せる
        let distances = Dictionary(uniqueKeysWithValues: items.suffix(12).reversed().enumerated().map { ($1.id, $0) })
        GeometryReader { space in
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(items) { item in
                            // 1 件を 1 つの部品に包む。包まないと、並べるたびに全部の発言の中身を作って数える
                            VStack(alignment: .leading, spacing: 0) { row(item, limit: ChatFollow.limit(space.size.height), isStill: isStill) }
                                .modifier(TranscriptRowPlays(distance: distances[item.id] ?? 12, opening: dock.opening))
                                .zIndex(item.isAnswer ? 1 : 0)
                        }
                    }
                    .padding(.horizontal, ChatMetrics.inset)
                    .padding(.top, ChatMetrics.inset)
                    .padding(.bottom, ChatFollow.reserve)
                    .frame(minHeight: space.size.height + ChatFollow.reserve - ChatFollow.rest, alignment: .bottom)
                    .background(TranscriptSlide.Anchor(slide: slide).accessibilityHidden(true))
                    .coordinateSpace(.named(Self.space))
                }
                .scrollIndicators(.never)
                .scrollPosition($position)
                .defaultScrollAnchor(preview?.unread == nil ? .bottom : UnitPoint(x: 0.5, y: 0.42), for: .initialOffset)
                .onScrollPhaseChange { _, phase in
                    desk.isTouched = phase == .interacting || phase == .tracking || phase == .decelerating
                    if phase == .idle { settle(proxy, jumps: true) }
                }
                .onScrollGeometryChange(for: ChatFollow.Geometry.self) {
                    ChatFollow.Geometry(offset: $0.contentOffset.y, contentHeight: $0.contentSize.height, viewHeight: $0.containerSize.height)
                } action: { moved(proxy, from: $0, to: $1) }
                .onChange(of: rest) { settle(proxy) }
                .onChange(of: [answers.reading, answers.pointed]) { hold(); settle(proxy) }
                .onChange(of: document.rows.count) { old, new in change { $0.added(new - old, below: desk.below) } }
                .onChange(of: answers.chat.last?.id) { old, new in
                    // 自分で頼んだものは、読み返していても、いちばん下に出たところを見せる
                    if let last = answers.chat.last, !last.isHeard, new ?? -1 > old ?? -1 { change { $0.toLatest() }; settle(proxy) }
                }
                .onAppear { hold() }
                .mask(EdgeFade(top: shown.topFade, bottom: 0))
                .overlay {
                    if items.allSatisfy(\.isTail) { waiting(meeting?.kind).padding(.bottom, isFootShown ? ChatFollow.footRest - ChatFollow.rest : 0) }
                }
                .overlay(alignment: .bottom) { foot(shown) { change { $0.toLatest() }; settle(proxy) } }
            }
        }
        .onReceive(controller.levels.$others.combineLatest(controller.levels.$me)) { others, me in
            desk.voice.hear(meeting?.kind == .inPerson ? max(others, me) : others, at: CACurrentMediaTime())
            if desk.voice.isSpeaking != isSpeaking { isSpeaking = desk.voice.isSpeaking }
        }
        .onChange(of: follow.place) { cover() }
        .onDisappear {
            desk.moving?.cancel()
            desk.checking?.cancel()
            answers.pointed = nil
            answers.actions.cover(false)
        }
        // 見えない間は、仮の文を作らせない（電池を使わない）
        .background(WindowVisibility { [drafts, place] in drafts.setNeeded($0, by: place) }.accessibilityHidden(true))
    }

    private static let space = "chat"

    // MARK: 見せる所

    private func change(_ body: (inout ChatFollow) -> Void) {
        var next = follow
        body(&next)
        if next != follow { follow = next }
    }

    private func hold() { change { $0.hold(reading: answers.reading, pointed: answers.pointed, below: desk.below) } }

    /// 読む時間が残っている答えを、読み返していて見ていない
    private func cover() {
        guard follow.place == .back, let id = answers.reading, let now = desk.now else { return answers.actions.cover(false) }
        let isSeen = desk.frames[id].map { $0.upperBound > now.offset && $0.lowerBound < now.offset + now.viewHeight } ?? false
        answers.actions.cover(!isSeen)
    }

    private func moved(_ proxy: ScrollViewProxy, from old: ChatFollow.Geometry, to new: ChatFollow.Geometry) {
        desk.now = new
        guard preview?.unread == nil else { return }
        // 知らせの行が出て上の端が下がっても、読んでいる字を動かさない
        if old.viewHeight != new.viewHeight, old.viewHeight > 0 {
            let lost = old.viewHeight - new.viewHeight
            change { $0.resized(lost) }
            if follow.place == .back { return put(min(max(0, new.offset + lost), new.end)) }
            return settle(proxy, jumps: true)
        }
        let isMine = desk.expected.map { abs($0 - new.offset) < 1 } ?? false
        if desk.isTouched || desk.moving == nil && !isMine && old.contentHeight == new.contentHeight && old.contentHeight > 0 {
            if desk.isTouched { stopMoving() }
            change { $0.scrolled(from: old, to: new, rest: rest) }
            return cover()
        }
        guard desk.moving == nil else { return }
        // 大きく増えたのは、並ぶ前の行の見積もりが変わったとき
        if old.contentHeight != new.contentHeight { settle(proxy, jumps: abs(new.contentHeight - old.contentHeight) >= 120 || follow.place != .latest) }
    }

    private func settle(_ proxy: ScrollViewProxy, jumps: Bool = false) {
        guard preview?.unread == nil, let now = desk.now, !desk.isTouched, desk.moving == nil else { return }
        // まだ並んでいない所へは、場所を見積もって進む。並んだら、合わせ直す
        if case .answer(let id) = follow.place, desk.frames[id] == nil { return proxy.scrollTo(ChatItem.answerID(id), anchor: .bottom) }
        guard let goal = goal() else { return }
        let distance = goal - now.offset
        guard abs(distance) > 0.5 else { return }
        if jumps || Motion.isReduced { return put(goal) }
        if abs(distance) <= 120 {
            put(goal)
            return slide.rise(distance)
        }
        // 並ぶ前の行の高さは見積もりで、動いている間に変わる。跳ねも行き過ぎもしないように、行き先を 1 コマごとに取り直す
        desk.expected = nil
        desk.moving = Task {
            var last = CACurrentMediaTime()
            let end = last + 1
            while last < end, (try? await Task.sleep(for: .milliseconds(8))) != nil, let now = desk.now, let goal = self.goal(), abs(goal - now.offset) > 0.5 {
                // コマが遅れても、一度に飛ばない
                let time = CACurrentMediaTime(), step = min(time - last, 1 / 30)
                slide.move(to: goal + (now.offset - goal) * exp(-step * 4 / Motion.page.duration))
                last = time
            }
            guard !Task.isCancelled else { return }
            desk.moving = nil
            settle(proxy, jumps: true)
        }
    }

    private func goal() -> CGFloat? {
        guard let now = desk.now else { return nil }
        var frame: ClosedRange<CGFloat>?, goal: CGFloat?
        if case .answer(let id) = follow.place { frame = desk.frames[id] }
        change { goal = $0.goal(now, answer: frame, rest: rest) }
        return goal
    }

    private func stopMoving() {
        desk.moving?.cancel()
        desk.moving = nil
    }

    private func put(_ y: CGFloat) {
        // 画面に反映されるのは、次に並べるとき。それまでに決める位置も、ここから数える
        desk.expected = y
        desk.now?.offset = y
        position.scrollTo(y: y)
        // 会話の高さが続けて変わると、置いた位置が使われないことも、変わった知らせが届かないこともある。並べ終わってから、実際の位置を確かめる
        guard desk.checking == nil else { return }
        desk.checking = Task {
            defer { desk.checking = nil }
            var last: CGFloat?
            for _ in 0..<50 {
                guard (try? await Task.sleep(for: .milliseconds(20))) != nil, !desk.isTouched, desk.moving == nil, let real = slide.geometry else { return }
                // 高さが動いている途中で合わせると、揺れる
                guard real.contentHeight == last else { last = real.contentHeight; continue }
                desk.now = real
                guard let goal = goal(), abs(goal - real.offset) > 0.5 else { return }
                desk.expected = goal
                slide.move(to: goal)
            }
        }
    }

    // MARK: 行

    @ViewBuilder
    private func row(_ item: ChatItem, limit: CGFloat, isStill: Bool) -> some View {
        switch item {
        case .talk(let talk, let showsName):
            ChatTalk(item: talk, showsName: showsName, draft: arrivals.draft(of: talk.id) ?? (arrivals.isNew(talk.id) ? "" : nil), isStill: isStill)
        case .question(_, let text):
            // 声に出した言葉と見分けられるように、地を塗らない
            Text(text).edgeText(ChatMetrics.size, height: ChatMetrics.line).foregroundStyle(ChatPalette.text).fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 12).padding(.vertical, 6)
                .overlay(RoundedRectangle(cornerRadius: ChatMetrics.radius, style: .circular).strokeBorder(ChatPalette.note.opacity(0.7), lineWidth: 1))
                .frame(maxWidth: ChatMetrics.bubble, alignment: .trailing)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.top, 10)
                .accessibilityLabel(t("自分の質問: ", "Your question: ") + text)
        case .answer(let id):
            if let card = answers.cards[id] { answer(id, card, limit: limit) }
        case .tail(.speaking):
            ChatDots(color: ChatPalette.dots).padding(.top, 14).padding(.horizontal, 6).padding(.bottom, 4)
                .accessibilityElement().accessibilityLabel(t("相手が話しています", "They’re speaking"))
        case .tail(.catching):
            ChatDots(color: ChatInk.newest.text).padding(.horizontal, 14).frame(height: 30)
                .background(RoundedRectangle(cornerRadius: ChatMetrics.radius, style: .circular).fill(ChatInk.newest.ground))
                .padding(.top, 12)
                .accessibilityElement().accessibilityLabel(t("聞き取り中", "Listening"))
        case .tail(.reading):
            ChatSmallLine(text: t("資料を読んでいます…", "Reading your documents…"))
        }
    }

    private func answer(_ id: Int, _ card: ChatCard, limit: CGFloat) -> some View {
        var retry: (@MainActor () -> Void)?
        if let asking = answers.asking, asking.problem == nil { retry = { [answers] in answers.actions.retry(id) } }
        return ChatAnswerRow(card: card, isNewest: answers.newest == id, limit: limit, retry: retry) { [answers] on in
            if on { answers.pointed = id } else if answers.pointed == id { answers.pointed = nil }
        }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.space)) } action: { frame in
            desk.frames[id] = frame.minY...max(frame.minY, frame.maxY)
            if follow.place == .answer(id) { settleAnswer(id) }
        }
        .onDisappear { desk.frames[id] = nil }
    }

    /// 答えが伸びた。上の端は動かさず、下が隠れるときだけ送る
    private func settleAnswer(_ id: Int) {
        guard preview?.unread == nil, let now = desk.now, !desk.isTouched, desk.moving == nil, let goal = goal(), abs(goal - now.offset) > 0.5 else { return }
        put(goal)
        if abs(goal - now.offset) <= 120 { slide.rise(goal - now.offset) }
    }

    private func waiting(_ kind: Meeting.Kind?) -> some View {
        let hint = answers.asking == nil ? "" : "\n" + (kind == .inPerson ? t("質問の欄を押して「直前の話に答える」を選ぶと、答えがここに出ます。", "Click the question box and choose “Answer the last remark” to see an answer here.")
            : t("質問が出ると、答えもここに出ます。", "When a question comes up, the answer appears here too."))
        return VStack(spacing: 0) {
            Text(t("声を待っています", "Waiting for speech")).edgeText(14, .medium, height: 21.7).foregroundStyle(ChatPalette.text)
            Text(t("話した言葉がここに出ます。", "What people say appears here.") + hint).edgeText(12.5, height: 20).foregroundStyle(ChatPalette.note)
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, ChatMetrics.inset)
        .allowsHitTesting(false)
    }

    // MARK: 欄

    private func foot(_ shown: ChatFollow, toLatest: @escaping @MainActor () -> Void) -> some View {
        let hides = shown.place == .back || shown.place != .latest && shown.unread > 0, isUp = isFootShown
        return ZStack(alignment: .bottom) {
            if hides, !isUp {
                TranscriptLatestButton(unread: shown.unread, action: toLatest).padding(.bottom, 10).transition(.entrance(y: 6))
            }
            ChatFoot(controller: controller, model: model, asking: answers.asking, sent: ChatSent(answers, model), isPinned: dock.isPinned, showsAnswerNow: showsAnswerNow,
                     unread: hides ? shown.unread : nil, toLatest: toLatest, isMenuOpen: $isMenuOpen, isWriting: $isWriting)
                .opacity(isUp ? 1 : 0)
                .offset(y: isUp || Motion.isReduced ? 0 : 8)
                .allowsHitTesting(isUp)
                .accessibilityHidden(!isUp)
                .animation(.easeOut(duration: 0.2), value: isUp)
        }
        .motion(.reveal, value: hides)
    }
}

/// 会話の中の、答えの置き場所
private struct ChatAnswerRow: View {
    @ObservedObject var card: ChatCard
    var isNewest: Bool
    var limit: CGFloat
    var retry: (@MainActor () -> Void)?
    var point: @MainActor (Bool) -> Void

    var body: some View {
        // 吹き出しにしない小さな 1 行は、質問に近づける
        let isSmall = switch card.look { case .missing, .failed: true; case .thinking, .answer: false }
        ChatAnswer(card: card, isNewest: isNewest, limit: limit, retry: retry, point: point).padding(.top, isSmall ? 5 : 12).padding(.bottom, isSmall ? 2 : 4)
    }
}

extension ChatItem {
    var isAnswer: Bool { if case .answer = self { true } else { false } }
    var isTail: Bool { if case .tail = self { true } else { false } }
}

private struct ChatSmallLine: View {
    var text: String
    var body: some View {
        Text(text).edgeText(12, height: 18).foregroundStyle(ChatPalette.note).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity).padding(.vertical, 8)
    }
}

/// 発言・話している途中の文・録音が抜けた所
private struct ChatTalk: View {
    var item: TranscriptItem
    var showsName: Bool
    /// 替わる前の仮の文。新しい行では空
    var draft: String?
    var isStill: Bool
    @Environment(\.draftBefore) private var before

    var body: some View {
        switch item {
        case .row(let row):
            bubble(TranscriptVoice(row.utterance.speaker)) { ink in ChatText(text: row.utterance.text, ground: ink, old: draft, isStill: isStill).textSelection(.enabled) }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel([row.utterance.speaker.title, row.utterance.text].filter { !$0.isEmpty }.joined(separator: "、"))
                .accessibilityValue(playbackTime(row.utterance.start))
                .accessibilityAction(named: t("この発言をコピー", "Copy this remark")) { TranscriptCopyButton.copy(row.utterance.text) }
        case .draft(let row, _):
            bubble(TranscriptVoice(row.speaker)) { ink in ChatDraft(line: row.line, ground: ink, old: draft ?? before, isStill: isStill) }
                // 1 秒に何度も変わる文は読み上げない。確定した発言だけを読める
                .accessibilityHidden(true)
        case .missed(_, let missed):
            ChatSmallLine(text: t("書き起こせなかったところ ", "Couldn’t be transcribed ") + missed.label)
        }
    }

    private func bubble(_ voice: TranscriptVoice, @ViewBuilder content: (Color) -> some View) -> some View {
        // 誰の声か分からない会議では、すべて左の灰色にする
        let isMine = voice.isMine && !voice.name.isEmpty, side = isMine ? HorizontalAlignment.trailing : .leading, ink = isMine ? ChatPalette.mine : ChatPalette.others
        return VStack(alignment: side, spacing: 3) {
            if showsName {
                Text(voice.name).font(.ui(12.5)).foregroundStyle(isMine ? ChatPalette.mineName : ChatPalette.othersName).padding(.horizontal, 4)
            }
            content(ink)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: ChatMetrics.radius, style: .circular).fill(ink))
        }
        .frame(maxWidth: ChatMetrics.bubble, alignment: Alignment(horizontal: side, vertical: .center))
        .frame(maxWidth: .infinity, alignment: Alignment(horizontal: side, vertical: .center))
        .padding(.top, showsName ? 10 : 4)
    }
}

/// 文が変わったときは、ここだけを描き直す
private struct ChatDraft: View {
    @ObservedObject var line: MeetingDrafts.Line
    var ground: Color
    var old: String?
    var isStill: Bool
    var body: some View { ChatText(text: line.text, ground: ground, isDraft: true, old: old, isStill: isStill) }
}

private struct ChatText: View {
    var text: String
    var ground: Color
    var isDraft = false
    /// 仮の文から替わったばかりの発言で、前に出ていた文
    var old: String?
    var isStill: Bool
    /// 後から old が消えても、動きを途中で止めない
    @State private var start: String?

    init(text: String, ground: Color, isDraft: Bool = false, old: String?, isStill: Bool) {
        (self.text, self.ground, self.isDraft, self.old, self.isStill) = (text, ground, isDraft, old, isStill)
        _start = State(initialValue: old)
    }

    var body: some View {
        Text(verbatim: text)
            .edgeText(ChatMetrics.size, height: ChatMetrics.line)
            .foregroundStyle(isDraft ? ChatPalette.draft : ChatPalette.text)
            .fixedSize(horizontal: false, vertical: true)
            .overlayPreferenceValue(Text.LayoutKey.self) { layouts in
                if let layout = layouts.first, isDraft || start != nil { FreshInkVeil(text: text, layout: layout, ground: ground, old: isDraft ? old : start, isStill: isStill) }
            }
    }
}

// MARK: - 質問の欄と「…」

private struct ChatFoot: View {
    var controller: MeetingController
    var model: MeetingWindowModel
    /// nil なら、「…」だけを出す
    var asking: MeetingWindowAnswers.Asking?
    var sent: ChatSent
    var isPinned: Bool
    var showsAnswerNow: Bool
    /// 隠れている新しい発言の数。隠れていなければ nil
    var unread: Int?
    var toLatest: @MainActor () -> Void
    @Binding var isMenuOpen: Bool
    @Binding var isWriting: Bool
    @State private var anchor = MenuAnchor()
    /// 最後に質問を送った時刻
    @State private var sentAt = EdgeSettling()

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if showsAnswerNow, let asking { answerNow(asking) }
            HStack(spacing: 4) {
                if let asking {
                    ChatField(asking: asking, isWriting: $isWriting) { sentAt.start(); toLatest() }
                } else {
                    Spacer(minLength: 0)
                }
                if let unread { latest(unread) }
                Button(action: present) { Image(systemName: "ellipsis") }
                    .buttonStyle(EdgeIconStyle(size: ChatMetrics.field, radius: ChatMetrics.field / 2) { model.actions.keep(.press, $0) })
                    .background(MenuAnchorView(anchor: anchor))
                    .help(t("その他", "More"))
                    .accessibilityLabel(t("その他", "More"))
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity)
        .background(ChatPalette.ground)
        .onChange(of: asking == nil) { _, isOff in if isOff { isWriting = false } }
    }

    private func latest(_ unread: Int) -> some View {
        Button(action: toLatest) {
            HStack(spacing: 4) {
                // 打っている間は、欄に場所を譲る
                Text(isWriting ? (unread > 0 ? "\(unread)" : "") : TranscriptLatestButton.title(unread)).monospacedDigit()
                Image(systemName: "arrow.down").font(.system(size: 10.5, weight: .semibold))
            }
            .font(.ui(12.5, .medium))
            .foregroundStyle(Palette.inverseText)
            .padding(.horizontal, 11)
            .frame(height: ChatMetrics.field)
            .background(Capsule(style: .circular).fill(Palette.inverse))
            .contentShape(Capsule(style: .circular))
            .fixedSize()
        }
        .buttonStyle(.plain)
        .accessibilityLabel(TranscriptLatestButton.title(unread))
    }

    private func answerNow(_ asking: MeetingWindowAnswers.Asking) -> some View {
        Button {
            // 続けて 2 回押しても、別の質問を送らない
            guard sentAt.isDone else { return }
            sentAt.start()
            asking.answerNow()
            toLatest()
        } label: {
            // 押したことが分かるように、文にしている間は字を替える。幅は変えない
            Text(t("直前の話に答える", "Answer the last remark")).opacity(asking.isCatchingUp ? 0 : 1)
                .overlay { if asking.isCatchingUp { Text(t("聞き取り中…", "Listening…")) } }
                .font(.ui(13, .medium))
                .foregroundStyle(ChatPalette.text)
                .padding(.horizontal, 13)
                .frame(height: 30)
                .background(Capsule(style: .circular).fill(ChatPalette.others))
                .contentShape(Capsule(style: .circular))
        }
        .buttonStyle(.plain)
        .opacity(asking.problem == nil && (asking.canAnswerNow || asking.isCatchingUp) ? 1 : 0.5)
        .disabled(asking.problem != nil || !asking.canAnswerNow)
        .help(t("相手の直前の話に答えます", "Answers the last thing said"))
    }

    private func present() {
        guard let view = anchor.view, let window = view.window else { return }
        let button = window.convertToScreen(view.convert(view.bounds, to: nil)), visible = (window.screen ?? NSScreen.main)?.visibleFrame ?? button
        var opened = EdgeSettling()
        opened.start()
        let start = controller.startedAt ?? model.start, sent = sent, isPinned = isPinned, actions = model.actions
        func menu(_ stopsFirst: Bool) -> NSMenu {
            MenuPresenter.menu(ChatMenu.entries(sent, isPinned: isPinned, elapsed: start.map { Date().timeIntervalSince($0) }, stopsFirst: stopsFirst, opened: opened, open: actions.open, pin: actions.pin, stop: actions.stop))
        }
        let first = menu(false), place = ChatMenuPlace.place(first.size, button: button, visible: visible)
        isMenuOpen = true
        actions.keep(.menu, true)
        // メニューが閉じるまで戻らない
        (place.stopsFirst ? menu(true) : first).popUp(positioning: nil, at: NSPoint(x: place.frame.minX, y: place.frame.maxY), in: nil)
        actions.keep(.menu, false)
        isMenuOpen = false
    }
}

enum ChatMenu {
    /// 「記録を止める」は、「…」から遠い端に、線で離して置く。opened はメニューを出した時刻。続けて押した 2 回目が当たっても、止めない
    @MainActor
    static func entries(_ sent: ChatSent, isPinned: Bool, elapsed: TimeInterval?, stopsFirst: Bool, opened: EdgeSettling = EdgeSettling(), open: @escaping @MainActor () -> Void, pin: @escaping @MainActor (Bool) -> Void,
                        stop: @escaping @MainActor () -> Void) -> [MenuEntry] {
        let title = elapsed.map { t("記録を止める（\(playbackTime($0))）", "Stop recording (\(playbackTime($0)))") } ?? t("記録を止める", "Stop recording")
        let stop = MenuEntry.item(title) { if opened.isDone { stop() } }
        let rest: [MenuEntry] = [.item(t("議事録の画面を開く", "Open the meeting")) { open() }, .item(t("開いたままにする", "Keep open"), checked: isPinned) { pin(!isPinned) },
                                 .note(sent.text), .note(sent.audio)]
        return stopsFirst ? [stop, .separator] + rest : rest + [.separator, stop]
    }
}

/// 打ちかけの文が変わるたびに描き直すのは、ここだけにする
private struct ChatField: View {
    var asking: MeetingWindowAnswers.Asking
    @ObservedObject var desk: CueDesk
    @Binding var isWriting: Bool
    var sent: @MainActor () -> Void

    init(asking: MeetingWindowAnswers.Asking, isWriting: Binding<Bool>, sent: @escaping @MainActor () -> Void) {
        (self.asking, desk, _isWriting, self.sent) = (asking, asking.desk, isWriting, sent)
    }

    var body: some View {
        EdgeTextField(placeholder: t("質問する", "Ask a question"), isRound: true, sendTitle: t("質問を送る", "Send the question"), text: $desk.question, canSend: asking.problem == nil) { question in
            guard asking.problem == nil, asking.ask(question) else { return false }
            sent()
            return true
        }
        .onChange(of: desk.question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, initial: true) { _, isBlank in if isWriting == isBlank { isWriting = !isBlank } }
    }
}
