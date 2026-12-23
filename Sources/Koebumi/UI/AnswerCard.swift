import AppKit
import Combine
import SwiftUI

// MARK: - 回答カード（Ask anything）

@MainActor
final class AnswerCardController {
    let panel = FloatingPanel()
    /// テストでは、システムの設定によらずに切り替える
    var reducesMotion = { Motion.isReduced }
    private var cancellables: Set<AnyCancellable> = []
    /// カードを出しているか。回答が伸びるたびに出し直すと、フェードをやり直してちらつく
    private var isShown = false
    /// 画面の下からカードまでの、今の高さ。動いている間は target へ近づいていく
    private var bottomOffset = AnswerCardController.restingOffset
    /// 落ち着く高さ。音声バーの上に書き起こしの札や長い知らせが出ている間は、重ならないように上げる
    private var target = AnswerCardController.restingOffset
    private var motion: Timer?
    private let hosting: FirstMouseHostingView<AnswerCardView>

    init(controller: DictationController) {
        hosting = FirstMouseHostingView(rootView: AnswerCardView(controller: controller))
        panel.contentView = hosting
        panel.keepsBottom = true
        // 回答が伸びたら、下の端をそろえたまま上に広げる。SwiftUI が大きさを決めた後に置く
        hosting.rootView.onResize = { [weak self] in
            DispatchQueue.main.async { self?.place() }
        }
        controller.answerCard.$content
            .receive(on: RunLoop.main)
            .sink { [weak self] content in
                guard let self else { return }
                let shouldShow = { [controller] in controller.answer != nil }
                guard content != nil else {
                    isShown = false
                    ScreenPlacement.hide(panel, unless: shouldShow)
                    return
                }
                guard !isShown else { return }
                isShown = true
                ScreenPlacement.show(panel, hosting: hosting, bottomOffset: { [weak self] in self?.bottomOffset ?? Self.restingOffset }, while: shouldShow)
            }
            .store(in: &cancellables)
        controller.$phase.map { _ in () }.merge(with: controller.$live.map(\.text.isEmpty).removeDuplicates().map { _ in () })
            .receive(on: RunLoop.main)
            .sink { [weak self, controller] in
                self?.move(to: Self.offset(phase: controller.phase,
                                           showsLiveText: !controller.live.text.isEmpty && SettingsStore.shared.settings.showLiveTranscript))
            }
            .store(in: &cancellables)
        // 外したディスプレイに出していたら、残っている画面に置き直す
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.place() }
            .store(in: &cancellables)
    }

    /// AppKit の動きに任せると、始めたときの大きさのまま動かし続け、途中で伸びたカードが下へずれる。
    /// 高さだけを自分で動かし、大きさはいつも今のものを使う
    private func move(to offset: CGFloat) {
        guard offset != target else { return }
        target = offset
        motion?.invalidate()
        guard isShown, panel.isVisible, !reducesMotion() else {
            bottomOffset = offset
            return place()
        }
        let start = bottomOffset, began = ContinuousClock.now
        let timer = Timer(timeInterval: 1 / 120, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { return timer.invalidate() }
                let left = max(0, 1 - (.now - began) / .seconds(Motion.reveal.duration))
                self.bottomOffset = left == 0 ? offset : offset + (start - offset) * left * left
                if left == 0 {
                    timer.invalidate()
                    self.place()
                } else if let frame = ScreenPlacement.frame(size: self.panel.frame.size, on: self.panel.screen, bottomOffset: self.bottomOffset) {
                    self.panel.place(frame)
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        motion = timer
    }

    /// 今の中身の大きさと高さに合わせて置き直す
    private func place() {
        guard isShown, panel.isVisible else { return }
        ScreenPlacement.place(panel, hosting: hosting, on: panel.screen ?? ScreenPlacement.activeScreen, bottomOffset: bottomOffset)
    }

    static let restingOffset: CGFloat = 84

    static func offset(phase: DictationController.Phase, showsLiveText: Bool) -> CGFloat {
        switch phase {
        // バーの下の空き 28、バー 42、札との間 8、2 行の札 60、カードとの間 12
        case .recording, .processing: return showsLiveText ? 150 : restingOffset
        // 知らせは 420 の幅で折り返し、3 行まで出る
        case .message(let text, _):
            let height = (text as NSString).boundingRect(
                with: NSSize(width: 420, height: CGFloat.greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .medium)]
            ).height
            return max(restingOffset, 28 + min(ceil(height), 50) + 14 + 12)
        case .idle, .done: return restingOffset
        }
    }
}

struct AnswerCardView: View {
    let controller: DictationController
    /// カードの中身だけを見る。controller を見ると、録音の経過時間が変わるたびに長い回答まで作り直す
    @ObservedObject private var card: AnswerCardModel
    /// 大きさが変わったら呼ぶ（パネルを画面の下中央に置き直す）
    var onResize: () -> Void = {}
    @State private var copied = false
    /// 本文の高さ。測り終えるまでは、文の長さから見積もった高さを使う
    @State private var measured: CGFloat?
    /// 続けて質問したとき、今の質問が見えるところまで送り続けるか。利用者がスクロールしたらやめる
    @State private var follows = true

    /// これより長い回答は、カードの中でスクロールする
    static let maxAnswerHeight: CGFloat = 360

    init(controller: DictationController) {
        self.controller = controller
        card = controller.answerCard
    }

    var body: some View {
        if let content = card.content {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 9) {
                    SymbolBadge(symbol: "sparkles", size: 24)
                    Text("Ask anything")
                        .font(.ui(13, .medium))
                        .foregroundStyle(Palette.text)
                    Spacer()
                    KeyCap(text: "Esc", compact: true)
                    IconButton(symbol: "xmark", help: t("閉じる（Esc）", "Close (Esc)"), size: 24) {
                        controller.closeAnswer()
                    }
                    .accessibilityLabel(t("閉じる", "Close"))
                }
                // 質問が 1 つなら上に置いたままにし、続けて質問したら、やり取りごとスクロールする
                if content.previous.isEmpty {
                    QuestionLine(text: content.question).padding(.top, 14)
                }
                Rectangle().fill(Palette.divider).frame(height: 1).padding(.top, 12)
                conversation(content)
                if let interruption = content.interruption {
                    InterruptionLine(text: interruption).padding(.top, 2).padding(.bottom, 8)
                }
                HStack(spacing: 8) {
                    FollowUpControl(controller: controller, isStreaming: content.isStreaming)
                    Spacer(minLength: 0)
                    Group {
                        Button {
                            TextInserter.copyToClipboard(content.answer)
                            withMotion(.reveal) { copied = true }
                        } label: {
                            Label(copied ? t("コピーしました", "Copied") : t("コピー", "Copy"), systemImage: copied ? "checkmark" : "doc.on.doc")
                        }
                        .buttonStyle(.aside(compact: true))
                        Button {
                            let text = content.answer
                            controller.closeAnswer()
                            Task { await controller.insert(text) }
                        } label: {
                            Label(t("カーソル位置に入力", "Insert at cursor"), systemImage: "text.insert")
                        }
                        .buttonStyle(.aside(.primary, compact: true))
                    }
                    .disabled(content.isStreaming)
                }
                .padding(.top, 6)
            }
            .padding(16)
            .frame(width: 460)
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Palette.panel))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Palette.panelBorder))
            .onGeometryChange(for: CGFloat.self, of: \.size.height) { _ in onResize() }
            .onChange(of: content) { copied = false }
            .onChange(of: content.previous.count) { follows = true }
            // 閉じたら忘れる。次の回答を、前の回答の高さで出し始めない
            .onDisappear {
                measured = nil
                follows = true
            }
        }
    }

    private func conversation(_ content: AnswerCardContent) -> some View {
        let height = measured ?? estimatedHeight(content)
        let scrolls = height > Self.maxAnswerHeight
        return ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(content.previous.enumerated()), id: \.offset) { _, turn in
                        PastTurn(question: turn.question, answer: turn.answer, isPartial: turn.isPartial).equatable()
                    }
                    VStack(alignment: .leading, spacing: 0) {
                        if !content.previous.isEmpty {
                            QuestionLine(text: content.question).padding(.top, 14)
                        }
                        MarkdownView(text: content.answer, isStreaming: content.isStreaming)
                            .padding(.vertical, 12)
                    }
                    .id(Self.currentTurn)
                    // 今のやり取りだけでカードが埋まれば、質問は一番上にある。続きは下に伸びるので、もう送らない
                    .onGeometryChange(for: Bool.self, of: { $0.size.height >= Self.maxAnswerHeight }) { fills in
                        guard fills, follows, !content.previous.isEmpty else { return }
                        proxy.scrollTo(Self.currentTurn, anchor: .top)
                        follows = false
                    }
                }
                .onGeometryChange(for: CGFloat.self, of: \.size.height) { height in
                    measured = height
                    if follows, !content.previous.isEmpty { proxy.scrollTo(Self.currentTurn, anchor: .top) }
                }
            }
            .onScrollPhaseChange { _, phase in
                if phase == .tracking || phase == .interacting { follows = false }
            }
        }
        .scrollDisabled(!scrolls)
        // 続きがあることが分かるよう、スクロールする回答だけ上下の端をぼかす
        .mask { EdgeFade(top: scrolls ? 10 : 0, bottom: scrolls ? 22 : 0) }
        .frame(height: min(height, Self.maxAnswerHeight))
    }

    private static let currentTurn = "current"

    /// ScrollView は中身の高さを親に伝えない。カードを出す前に測れないので、装飾のない文として見積もる
    private func estimatedHeight(_ content: AnswerCardContent) -> CGFloat {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 3
        func height(_ text: String) -> CGFloat {
            ceil((text as NSString).boundingRect(
                with: NSSize(width: 428, height: CGFloat.greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [.font: NSFont.systemFont(ofSize: 13.5), .paragraphStyle: style]
            ).height) + 24
        }
        guard !content.previous.isEmpty else { return height(content.answer) }
        return content.previous.reduce(height(content.answer) + 32) { $0 + height($1.answer) + 33 }
    }
}

private struct QuestionLine: View {
    var text: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Image(systemName: "quote.opening").font(.system(size: 9, weight: .bold)).accessibilityHidden(true)
            Text(text).lineLimit(2)
        }
        .font(.ui(12.5))
        .foregroundStyle(Palette.textSecondary)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(t("質問: \(text)", "Question: \(text)"))
    }
}

/// 回答が途中で終わった知らせ
private struct InterruptionLine: View {
    var text: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 10.5))
                .foregroundStyle(Palette.warning)
                .accessibilityHidden(true)
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
        .font(.ui(12))
        .foregroundStyle(Palette.textSecondary)
    }
}

/// 続けて質問する前の、終わったやり取り。次の回答が伸びる間は変わらないので作り直さない
private struct PastTurn: View, Equatable {
    var question: String
    var answer: String
    var isPartial: Bool

    nonisolated static func == (a: Self, b: Self) -> Bool { a.question == b.question && a.answer == b.answer && a.isPartial == b.isPartial }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            QuestionLine(text: question).padding(.top, 14)
            MarkdownView(text: answer).padding(.vertical, 12)
            if isPartial {
                InterruptionLine(text: t("この回答は途中で終わっています", "This answer ended early")).padding(.top, -4).padding(.bottom, 12)
            }
            Rectangle().fill(Palette.divider).frame(height: 1)
        }
    }
}

/// カードの左下。続きの質問を話し始めるボタンで、答えている間は今の様子を出す。
/// 録音の状態が変わっても回答まで作り直さないよう、controller を見るのはここだけにする
private struct FollowUpControl: View {
    @ObservedObject var controller: DictationController
    var isStreaming: Bool

    var body: some View {
        let isAsking = controller.mode == .ask
        if isStreaming || (controller.phase == .processing && isAsking) {
            Text(isStreaming ? t("書いています…", "Writing…") : t("考えています…", "Thinking…"))
                .font(.ui(12))
                .foregroundStyle(Palette.textSecondary)
                .padding(.leading, 2)
        } else if controller.phase == .recording, isAsking {
            Button { controller.followUp() } label: {
                Label(t("話し終える", "Finish"), systemImage: "stop.fill")
            }
            .buttonStyle(.aside(compact: true))
            .accessibilityLabel(t("続きの質問を話し終える", "Finish the follow-up question"))
        } else {
            Button { controller.followUp() } label: {
                Label(t("続けて質問", "Follow up"), systemImage: "mic")
            }
            .buttonStyle(.aside(compact: true))
            .disabled(controller.engineState != .idle)
            .accessibilityLabel(t("続けて質問する", "Ask a follow-up question"))
            .help(t("この回答をふまえて、続きの質問を話します", "Speak a question that builds on this answer"))
        }
    }
}
