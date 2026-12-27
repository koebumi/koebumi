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
            let notices = answers.notices(controller)
            ChatNoticeBar(notices: notices, limit: max(height / 2, height - 135))
                .layoutPriority(1)
            if let id = controller.meetingID {
                // 読む答えがあるときに開いたら、作り直して、初めの 1 コマからその答えを見せる
                ChatLog(id: id, store: store, controller: controller, model: model, answers: answers, notice: notices.isEmpty ? 0 : ChatMetrics.notice, height: height).id([AnyHashable(id), AnyHashable(answers.entry)])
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
        VStack(spacing: 0) { bar }
            // 広げたままにすると、次の知らせも広がって出て、会話を隠す
            .onChange(of: notices.first?.text) { isExpanded = false }
    }

    @ViewBuilder private var bar: some View {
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
    @State private var follow: ChatFollow
    @State private var position: ScrollPosition
    /// 答えの番号で場所を決めている間。並んだ後は、位置（pt）で決める。両方を使うと、上の余白の分だけずれる
    @State private var isEntering: Bool
    @State private var place = UUID()
    @State private var arrivals = TranscriptArrivals()
    @State private var slide = TranscriptSlide()
    @State private var desk = Desk()
    @State private var isSpeaking = false
    @State private var isMenuOpen = false
    /// 打ちかけの文があるか
    @State private var isWriting = false
    @Environment(\.meetingsPreview) private var preview
    @Environment(\.isSnapshot) private var isSnapshot
    @Environment(\.chatSpeaks) private var speaks
    @Environment(\.accessibilityVoiceOverEnabled) private var hasVoiceOver

    private enum Row: Identifiable, Equatable {
        case item(ChatItem), mark(Int, isTop: Bool)
        var id: AnyHashable {
            switch self {
            case .item(let item): item.id
            case .mark(let id, let isTop): ChatItem.markID(id, isTop: isTop)
            }
        }
        var isAnswer: Bool { if case .item(.answer) = self { true } else { false } }
    }

    /// 変わっても描き直さないもの
    @MainActor private final class Desk {
        private(set) var items: [ChatItem] = []
        /// 答えの上と下に、目印を足した並び
        private(set) var rows: [Row] = []
        private(set) var talk: [TranscriptItem] = []
        private var source: Source?
        /// 答えの、会話の中での上下の端（上に足した空きを除く）
        var frames: [Int: ClosedRange<CGFloat>] = [:]
        /// 画面から離れて、並んでいない答え
        var away: Set<Int> = []
        var now: ChatFollow.Geometry?
        var voice = ChatVoice()
        /// 最後に届いた音の大きさ
        var level: Float = 0
        /// 窓を画面に出す前に、並べ終えるまでの間。並べ直すのは、続けて一度に済む
        var isOpening = true
        /// 自分で置いた位置
        var expected: CGFloat?
        var isTouched = false
        /// 利用者の操作で動いた時刻。始まりと終わりの知らせがない、ふつうのマウスのホイールでも分かる
        var livedAt = -Double.infinity
        var isLive: Bool { CACurrentMediaTime() - livedAt < 0.2 }
        /// そのときの位置
        var lived: CGFloat?
        /// 動かしている間に決まった、見せる所への動き。動かし終えてから動かす
        var isOwed = false
        /// ホイールが止まるのを待つ間
        var resting: Task<Void, Never>?
        /// 今の答えの前に見せていた答え
        var from: Int?
        /// 遠くへ動いている間
        var moving: Task<Void, Never>?
        /// その動きで、最後に置いた位置。知らせは遅れて届くので、利用者が動かした長さは、ここから数える
        var slid: CGFloat?
        /// 置いた位置に着いたかを確かめるまでの間
        var checking: Task<Void, Never>?
        /// まだ並んでいない答えを、場所を見積もって探している間
        var seeking: Task<Void, Never>?
        /// 探した後、その動きの知らせが遅れて届く間
        var soughtAt = -Double.infinity
        /// 声が止んでから、点を消すまでの間
        var quieting: Task<Void, Never>?
        /// 動いているのは、利用者ではなく自分か
        var isSeeking: Bool { seeking != nil || CACurrentMediaTime() - soughtAt < 0.3 }
        func frame(_ id: Int, passed: Bool = false) -> ClosedRange<CGFloat>? {
            guard passed || !away.contains(id), let now, let frame = frames[id] else { return nil }
            let (low, high) = (frame.lowerBound + now.lead, frame.upperBound + now.lead)
            // 見えない所に並んだ行は、上の行の高さの見積もりが変わっても、場所の知らせが来ないまま残る。見えている答えと、いちばん下に足されたばかりの答えだけを信じる
            guard passed || high > now.offset && (low < now.offset + now.viewHeight || below(id) == 0) else { return nil }
            return low...high
        }
        /// id の答えは、other の答えより下にあるか
        func isBelow(_ id: Int, _ other: Int) -> Bool {
            guard let a = items.lastIndex(of: .answer(id)), let b = items.lastIndex(of: .answer(other)) else { return false }
            return a > b
        }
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
            rows = items.flatMap { item -> [Row] in
                guard case .answer(let id) = item else { return [.item(item)] }
                return [.mark(id, isTop: true), .item(item), .mark(id, isTop: false)]
            }
        }
    }

    init(id: UUID, store: MeetingStore, controller: MeetingController, model: MeetingWindowModel, answers: MeetingWindowAnswers, notice: CGFloat, height: CGFloat) {
        (self.id, self.store, self.controller, self.model, self.answers, drafts) = (id, store, controller, model, answers, controller.drafts)
        let entry = answers.entry
        _follow = State(initialValue: entry.map { ChatFollow(opening: $0.cue, start: $0.top.map { $0 - notice }) } ?? ChatFollow())
        _isEntering = State(initialValue: entry != nil)
        _position = State(initialValue: entry.map { entry in
            let aim = Self.aim(entry.cue, start: entry.top.map { $0 - notice }, look: answers.cards[entry.cue]?.look, height: height - notice)
            return ScrollPosition(id: aim.id, anchor: aim.anchor)
        } ?? ScrollPosition(edge: .bottom))
        _document = StateObject(wrappedValue: MeetingDocument(id, store: store))
    }

    /// 答えを見せるときに合わせる目印。並ぶ前の答えは高さが分からないので、すぐ上か下に置いた、高さのない目印で合わせる。
    /// start は、見える範囲の上の端から、答えの上の端まで。nil なら、答えの下に below だけ空ける
    private static func aim(_ id: Int, start: CGFloat?, below: CGFloat = ChatFollow.below, look: ChatCard.Look?, height: CGFloat) -> (id: AnyHashable, anchor: UnitPoint) {
        let space = ChatMetrics.space(look), y = start.map { $0 - space.top } ?? height - below + space.bottom
        return (ChatItem.markID(id, isTop: start != nil), UnitPoint(x: 0.5, y: y / max(1, height)))
    }

    /// 画像の書き出しでは、読み返している途中を描ける
    private var shown: ChatFollow { preview?.unread.map { ChatFollow(place: .back, unread: $0) } ?? follow }
    private var isFootShown: Bool { dock.isOverWindow || dock.isTyping || isWriting || isMenuOpen || hasVoiceOver }
    /// 窓が、ふだんの高さより低いか
    private var isLow: Bool { dock.room < MeetingWindowView.height }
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
        // 初めから見せる答えは、もう読んでいる字なので、動かさない
        let entered = answers.entry.map { ChatItem.answerID($0.cue) }
        GeometryReader { space in
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(desk.rows) { item in
                            // 1 件を 1 つの部品に包む。包まないと、並べるたびに全部の発言の中身を作って数える
                            VStack(alignment: .leading, spacing: 0) {
                                if case .item(let item) = item { row(item, limit: ChatFollow.limit(space.size.height, isLow: isLow, hasFoot: isFootShown), isStill: isStill) } else { Color.clear.frame(height: 0) }
                            }
                                .modifier(TranscriptRowPlays(distance: distances[item.id] ?? 12, opening: item.id == entered ? nil : dock.opening))
                                .zIndex(item.isAnswer ? 1 : 0)
                        }
                    }
                    .scrollTargetLayout(isEnabled: isEntering)
                    .padding(.horizontal, ChatMetrics.inset)
                    .padding(.top, ChatMetrics.inset + follow.lead)
                    .padding(.bottom, ChatFollow.reserve + follow.tail)
                    .frame(minHeight: space.size.height + ChatFollow.reserve - ChatFollow.rest + follow.lead + follow.tail, alignment: .bottom)
                    .background(TranscriptSlide.Anchor(slide: slide).accessibilityHidden(true))
                    .coordinateSpace(.named(Self.space))
                }
                .scrollIndicators(.never)
                .scrollPosition($position)
                .defaultScrollAnchor(preview?.unread != nil ? UnitPoint(x: 0.5, y: 0.42) : entered == nil ? .bottom : nil, for: .initialOffset)
                .onScrollPhaseChange { _, phase in
                    desk.isTouched = phase == .interacting || phase == .tracking || phase == .decelerating
                    guard phase == .idle else { return }
                    if desk.resting == nil { desk.livedAt = -.infinity }
                    hold()
                    settle(proxy, jumps: !follow.owes)
                }
                .onReceive(NotificationCenter.default.publisher(for: NSScrollView.didLiveScrollNotification)) { note in
                    if slide.isIn(note.object) { lived(proxy) }
                }
                .onScrollGeometryChange(for: ChatFollow.Geometry.self) {
                    ChatFollow.Geometry(offset: $0.contentOffset.y, contentHeight: $0.contentSize.height, viewHeight: $0.containerSize.height, lead: follow.lead, tail: follow.tail)
                } action: { moved(proxy, from: $0, to: $1) }
                .onChange(of: rest) { settle(proxy) }
                .onChange(of: [answers.reading, answers.pointed]) { hold(); settle(proxy) }
                .onChange(of: document.rows.count) { old, new in change { $0.added(new - old, below: desk.below) } }
                .onChange(of: answers.chat.last?.id) { old, new in
                    // 自分で頼んだものは、読み返していても、いちばん下に出たところを見せる
                    if let last = answers.chat.last, !last.isHeard, new ?? -1 > old ?? -1 { change { $0.toLatest() }; settle(proxy) }
                }
                .onAppear {
                    answers.arranged = { arranged() }
                    Task { desk.isOpening = false }
                    hold()
                    // 画像では、質問を送ったところから始まる。アプリでは、送ったときにいちばん下を見せる
                    if isSnapshot, let last = answers.chat.last, !last.isHeard, answers.cards[last.id]?.look == .thinking { change { $0.toLatest() } }
                    settle(proxy, jumps: true)
                }
                .mask(EdgeFade(top: shown.topFade, bottom: 0))
                .overlay {
                    if items.allSatisfy(\.isTail) { waiting(meeting?.kind).padding(.bottom, isFootShown ? ChatFollow.footRest - ChatFollow.rest : 0) }
                }
                .overlay(alignment: .bottom) { foot(shown) { change { $0.toLatest() }; settle(proxy) } }
            }
        }
        .onReceive(controller.levels.$others.combineLatest(controller.levels.$me)) { others, me in
            desk.level = meeting?.kind == .inPerson ? max(others, me) : others
            desk.voice.hear(desk.level, at: CACurrentMediaTime())
            if desk.voice.isSpeaking != isSpeaking { isSpeaking = desk.voice.isSpeaking }
            if isSpeaking { quiet() }
        }
        .onChange(of: follow.place) { cover() }
        .onDisappear {
            desk.moving?.cancel()
            desk.checking?.cancel()
            desk.seeking?.cancel()
            desk.quieting?.cancel()
            desk.resting?.cancel()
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

    /// 見せる答えが替わったら true
    @discardableResult private func hold() -> Bool {
        let old = follow.place
        change { $0.hold(reading: answers.reading, pointed: answers.pointed, below: desk.below) }
        guard follow.place != old else { return false }
        if case .answer(let id) = old { desk.from = id } else { desk.from = nil }
        return true
    }

    /// 読む時間が残っている答えを、読み返していて見ていない
    private func cover() {
        guard follow.place == .back, let id = answers.reading, let now = desk.now else { return answers.actions.cover(false) }
        let isSeen = desk.frame(id).map { $0.upperBound > now.offset && $0.lowerBound < now.offset + now.viewHeight } ?? false
        answers.actions.cover(!isSeen)
        if let frame = desk.frame(id), frame.lowerBound >= now.offset, frame.upperBound <= now.offset + now.viewHeight { change { $0.saw(id) } }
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
        let isStray = desk.moving == nil && !desk.isSeeking && !isMine && old.contentHeight == new.contentHeight && old.contentHeight > 0
        // 自分で置いた位置も、並べ直しが混むと遅れて届く。利用者の操作だと分かるときだけ、任せる。VoiceOver は、操作の知らせを出さずに動かす
        // 会話が伸びただけなら、触った直後でも、最新か答えを見せる
        let isLived = desk.isLive && old.offset != new.offset && (desk.lived.map { abs($0 - new.offset) < 1 } ?? false || !isMine && !desk.isSeeking && desk.moving == nil)
        if desk.isTouched || isLived || isStray && (hasVoiceOver || NSEvent.pressedMouseButtons != 0) {
            if desk.isTouched { stopMoving() }
            var old = old
            if let slid = desk.slid {
                // 自分で動いた分の知らせは、いくつも遅れて届く。実際の位置に追いつくまでは数えない
                guard slide.geometry.map({ abs($0.offset - new.offset) < 1 }) ?? true else { return }
                old.offset = slid
            }
            desk.slid = nil
            change { $0.scrolled(from: old, to: new, rest: rest) }
            return cover()
        }
        // 答えが届いた知らせより先に、伸びた会話の位置が届く。最新を追ってから戻ると、行き過ぎて見える
        let isArriving = hold()
        guard desk.moving == nil else { return }
        desk.slid = nil
        // 大きく増えたのは、並ぶ前の行の見積もりが変わったとき
        if old.contentHeight != new.contentHeight || isStray { settle(proxy, jumps: !isArriving && (isStray || abs(new.contentHeight - old.contentHeight) >= 120 || follow.place != .latest)) }
    }

    /// 利用者が動かした。始まりと終わりの知らせがない、ふつうのマウスのホイールでは、止まるのを待ってから、見せる所へ動かす
    private func lived(_ proxy: ScrollViewProxy) {
        (desk.livedAt, desk.lived) = (CACurrentMediaTime(), slide.geometry?.offset)
        if desk.moving != nil {
            stopMoving()
            desk.isOwed = true
        }
        guard desk.resting == nil, !desk.isTouched else { return }
        desk.resting = Task {
            while desk.isLive { guard (try? await Task.sleep(for: .milliseconds(20))) != nil else { return } }
            desk.resting = nil
            guard !desk.isTouched, follow.place != .back, desk.isOwed || follow.owes else { return }
            hold()
            settle(proxy)
        }
    }

    private func settle(_ proxy: ScrollViewProxy, jumps: Bool = false) {
        guard preview?.unread == nil, let now = desk.now, !desk.isTouched, desk.moving == nil else { return }
        desk.isOwed = desk.isLive
        guard !desk.isLive else { return }
        let jumps = jumps || Motion.isReduced || dock.opening.isNow
        // 並んでいない答えは、上にある。下にあるのは、前の答えから次の答えへ移るときだけ
        var blind: CGFloat = -1
        if case .answer(let id) = follow.place, desk.frame(id) == nil {
            if jumps { return seek(proxy, id) }
            if let from = desk.from, desk.isBelow(id, from) { blind = 1 }
        } else {
            guard let goal = goal() else { return }
            let distance = goal - now.offset
            guard abs(distance) > 0.5 else { return }
            if jumps { return put(goal) }
            if abs(distance) <= 120 {
                put(goal)
                return slide.rise(distance)
            }
        }
        // 並ぶ前の行の高さは見積もりで、動いている間に変わる。跳ねも行き過ぎもしないように、行き先を 1 コマごとに取り直す
        desk.expected = nil
        desk.moving = Task {
            var last = CACurrentMediaTime()
            var end = last + 1, place = follow.place, isFound = false
            while last < end, (try? await Task.sleep(for: .milliseconds(8))) != nil, let now = desk.now, follow.place != .back {
                let found = self.goal()
                // 行き先が替わったか、見つかったら、そこから数え直す
                if place != follow.place || !isFound && found != nil { (place, isFound, end) = (follow.place, found != nil, last + 1) }
                // 見つかるまでは、そちらへ進む。通った行から並ぶ
                let goal = found ?? now.offset + blind * now.viewHeight
                guard abs(goal - now.offset) > 0.5 else {
                    slide.move(to: goal)
                    break
                }
                // コマが遅れても、一度に飛ばない
                let time = CACurrentMediaTime(), step = min(time - last, 1 / 30)
                slide.move(to: goal + (now.offset - goal) * exp(-step * 4 / Motion.page.duration))
                desk.slid = slide.geometry?.offset
                last = time
            }
            guard !Task.isCancelled else { return }
            desk.moving = nil
            settle(proxy, jumps: true)
        }
    }

    /// まだ並んでいない答えの所へ、すぐに移る。着く所は見積もりなので、並ぶまで繰り返してから、合わせ直す
    private func seek(_ proxy: ScrollViewProxy, _ id: Int) {
        guard desk.seeking == nil else { return }
        let aim = Self.aim(id, start: follow.start, below: max(ChatFollow.below, rest + ChatFollow.sourceRoom), look: answers.cards[id]?.look, height: desk.now?.viewHeight ?? 0)
        proxy.scrollTo(aim.id, anchor: aim.anchor)
        desk.seeking = Task {
            for _ in 0..<40 {
                guard (try? await Task.sleep(for: .milliseconds(8))) != nil else { return }
                guard follow.place == .answer(id), !desk.isTouched, desk.frame(id) == nil else { break }
                proxy.scrollTo(aim.id, anchor: aim.anchor)
            }
            (desk.seeking, desk.soughtAt) = (nil, CACurrentMediaTime())
            if follow.place != .answer(id) || desk.frame(id) != nil { settle(proxy, jumps: true) }
        }
    }

    /// 窓を画面に出す前に、並べ終わった実際の位置から合わせる。次に並べるのを待つと、違う所が 1 コマ見える
    private func arranged() {
        guard follow.place != .back, !desk.isTouched, desk.moving == nil, var real = slide.geometry else { return }
        (real.lead, real.tail) = (desk.now?.lead ?? 0, desk.now?.tail ?? 0)
        desk.now = real
        // 見積もりで通り過ぎて、並びから外れた答えは、並んでいたときの場所へ戻る
        guard let goal = goal(passed: true) else { return }
        guard isEntering || abs(goal - real.offset) > 0.5 else { return }
        put(goal)
        slide.move(to: goal)
    }

    private func goal(passed: Bool = false) -> CGFloat? {
        guard let now = desk.now else { return nil }
        var frame: ClosedRange<CGFloat>?, goal: CGFloat?
        if case .answer(let id) = follow.place { frame = desk.frame(id, passed: passed) }
        change { goal = $0.goal(now, answer: frame, rest: rest, isLow: isLow, isOpening: desk.isOpening) }
        return goal
    }

    /// 音の大きさは、変わったときにしか届かない。黙ったままでも、時間で点を消す
    private func quiet() {
        guard desk.quieting == nil else { return }
        desk.quieting = Task {
            defer { desk.quieting = nil }
            while desk.voice.isSpeaking {
                guard (try? await Task.sleep(for: .seconds(max(0.01, desk.voice.ends - CACurrentMediaTime() + 0.02)))) != nil else { return }
                desk.voice.hear(desk.level, at: CACurrentMediaTime())
            }
            isSpeaking = false
        }
    }

    private func stopMoving() {
        desk.moving?.cancel()
        desk.moving = nil
    }

    private func put(_ y: CGFloat) {
        // 画面に反映されるのは、次に並べるとき。それまでに決める位置も、ここから数える
        desk.expected = y
        desk.slid = nil
        desk.now?.offset = y
        if isEntering { isEntering = false }
        position.scrollTo(y: y)
        // 会話の高さが続けて変わると、置いた位置が使われないことも、変わった知らせが届かないこともある。並べ終わってから、実際の位置を確かめる
        guard desk.checking == nil else { return }
        desk.checking = Task {
            defer { desk.checking = nil }
            var last: CGFloat?
            for _ in 0..<50 {
                guard (try? await Task.sleep(for: .milliseconds(20))) != nil, !desk.isTouched, !desk.isLive, desk.moving == nil, var real = slide.geometry else { return }
                // 高さが動いている途中で合わせると、揺れる
                guard real.contentHeight == last else { last = real.contentHeight; continue }
                (real.lead, real.tail) = (desk.now?.lead ?? 0, desk.now?.tail ?? 0)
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
        let lead = follow.lead
        return ChatAnswerRow(card: card, isNewest: answers.newest == id, limit: limit, retry: retry, point: { [answers] on in
            if on { answers.pointed = id } else if answers.pointed == id { answers.pointed = nil }
        }, place: { content in
            content.onGeometryChange(for: ClosedRange<CGFloat>.self) { space in
                let frame = space.frame(in: .named(Self.space))
                return frame.minY - lead...max(frame.minY, frame.maxY) - lead
            } action: { frame in
                desk.frames[id] = frame
                desk.away.remove(id)
                if follow.place == .answer(id) { settleAnswer(id) }
            }
        })
        .onAppear { desk.away.remove(id) }
        .onDisappear { desk.away.insert(id) }
    }

    /// 答えが伸びた。上の端は動かさず、下が隠れるときだけ送る
    private func settleAnswer(_ id: Int) {
        guard preview?.unread == nil, let now = desk.now, !desk.isTouched, desk.moving == nil else { return }
        desk.isOwed = desk.isLive
        guard !desk.isLive, let goal = goal(), abs(goal - now.offset) > 0.5 else { return }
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
        let hides = shown.place == .back || shown.place != .latest && shown.unread > 0 && shown.hidesLatest, isUp = isFootShown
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
private struct ChatAnswerRow<Placed: View>: View {
    @ObservedObject var card: ChatCard
    var isNewest: Bool
    var limit: CGFloat
    var retry: (@MainActor () -> Void)?
    var point: @MainActor (Bool) -> Void
    /// 前後の空きを除いた、答えの場所を調べる
    var place: @MainActor (ChatAnswer) -> Placed

    var body: some View {
        let space = ChatMetrics.space(card.look)
        place(ChatAnswer(card: card, isNewest: isNewest, limit: limit, retry: retry, point: point)).padding(.top, space.top).padding(.bottom, space.bottom)
    }
}

extension ChatMetrics {
    /// 答えの上と下に空ける高さ。吹き出しにしない小さな 1 行は、質問に近づける
    static func space(_ look: ChatCard.Look?) -> (top: CGFloat, bottom: CGFloat) {
        switch look {
        case .missing, .failed: (5, 2)
        case .thinking, .answer, nil: (12, 4)
        }
    }
}

extension ChatItem {
    /// 答えのすぐ上か下に置く、高さのない目印
    static func markID(_ id: Int, isTop: Bool) -> AnyHashable { AnyHashable("mark-\(isTop)-\(id)") }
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
        isMenuOpen = true
        ChatMenu.present(button: button, visible: visible, sent: sent, isPinned: isPinned, start: controller.startedAt ?? model.start, actions: model.actions)
        isMenuOpen = false
    }
}

enum ChatMenu {
    /// 「…」か、つまみの VoiceOver の操作から出す。button は押した所の範囲（画面の座標）。メニューが閉じるまで戻らない
    @MainActor
    static func present(button: CGRect, visible: CGRect, sent: ChatSent, isPinned: Bool, start: Date?, actions: MeetingWindowModel.Actions) {
        var opened = EdgeSettling()
        opened.start()
        func menu(_ stopsFirst: Bool) -> NSMenu {
            MenuPresenter.menu(entries(sent, isPinned: isPinned, elapsed: start.map { Date().timeIntervalSince($0) }, stopsFirst: stopsFirst, opened: opened, open: actions.open, pin: actions.pin, stop: actions.stop))
        }
        let first = menu(false), place = ChatMenuPlace.place(first.size, button: button, visible: visible)
        actions.keep(.menu, true)
        (place.stopsFirst ? menu(true) : first).popUp(positioning: nil, at: NSPoint(x: place.frame.minX, y: place.frame.maxY), in: nil)
        actions.keep(.menu, false)
    }

    /// メニューを出してから、「記録を止める」を選べるようになるまでの秒数。それまでは薄く見せる
    static let wait = 0.6

    /// 「記録を止める」は、「…」から遠い端に、線で離して置く。opened はメニューを出した時刻。続けて押した 2 回目が当たっても、止めない
    @MainActor
    static func entries(_ sent: ChatSent, isPinned: Bool, elapsed: TimeInterval?, stopsFirst: Bool, opened: EdgeSettling = EdgeSettling(), open: @escaping @MainActor () -> Void, pin: @escaping @MainActor (Bool) -> Void,
                        stop: @escaping @MainActor () -> Void) -> [MenuEntry] {
        let title = elapsed.map { t("記録を止める（\(playbackTime($0))）", "Stop recording (\(playbackTime($0)))") } ?? t("記録を止める", "Stop recording")
        let stop = MenuEntry.item(title, after: opened.elapsed == nil ? 0 : wait) { if opened.elapsed ?? wait >= wait { stop() } }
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
