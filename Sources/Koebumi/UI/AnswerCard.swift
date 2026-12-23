import AppKit
import Combine
import SwiftUI

// MARK: - 回答カード（Ask anything）

@MainActor
final class AnswerCardController {
    private let panel = FloatingPanel()
    private var cancellables: Set<AnyCancellable> = []
    /// カードを出しているか。回答が伸びるたびに出し直すと、フェードをやり直してちらつく
    private var isShown = false

    init(controller: DictationController) {
        let hosting = FirstMouseHostingView(rootView: AnswerCardView(controller: controller))
        panel.contentView = hosting
        // 回答が伸びたら、下の端をそろえたまま上に広げる。SwiftUI が大きさを決めた後に置く
        hosting.rootView.onResize = { [weak self, weak hosting] in
            DispatchQueue.main.async {
                guard let self, let hosting, self.isShown, self.panel.isVisible else { return }
                ScreenPlacement.place(self.panel, hosting: hosting, on: self.panel.screen ?? ScreenPlacement.activeScreen, bottomOffset: Self.bottomOffset)
            }
        }
        controller.$answer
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
                ScreenPlacement.show(panel, hosting: hosting, bottomOffset: Self.bottomOffset, while: shouldShow)
            }
            .store(in: &cancellables)
    }

    private static let bottomOffset: CGFloat = 84
}

struct AnswerCardView: View {
    @ObservedObject var controller: DictationController
    /// 大きさが変わったら呼ぶ（パネルを画面の下中央に置き直す）
    var onResize: () -> Void = {}
    @State private var copied = false
    /// 本文の高さ。測り終えるまでは、文の長さから見積もった高さを使う
    @State private var measured: CGFloat?

    /// これより長い回答は、カードの中でスクロールする
    static let maxAnswerHeight: CGFloat = 360

    var body: some View {
        if let content = controller.answer {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 9) {
                    SymbolBadge(symbol: "sparkles", size: 24)
                    Text("Ask anything")
                        .font(.ui(13, .medium))
                        .foregroundStyle(Palette.text)
                    Spacer()
                    KeyCap(text: "Esc", compact: true)
                    IconButton(symbol: "xmark", help: t("閉じる（Esc）", "Close (Esc)"), size: 24) {
                        controller.answer = nil
                    }
                    .accessibilityLabel(t("閉じる", "Close"))
                }
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Image(systemName: "quote.opening").font(.system(size: 9, weight: .bold))
                    Text(content.question).lineLimit(2)
                }
                .font(.ui(12.5))
                .foregroundStyle(Palette.textSecondary)
                .padding(.top, 14)
                Rectangle().fill(Palette.divider).frame(height: 1).padding(.top, 12)
                answer(content)
                HStack(spacing: 8) {
                    Spacer()
                    Button {
                        TextInserter.copyToClipboard(content.answer)
                        copied = true
                    } label: {
                        Label(copied ? t("コピーしました", "Copied") : t("コピー", "Copy"), systemImage: copied ? "checkmark" : "doc.on.doc")
                    }
                    .buttonStyle(.aside(compact: true))
                    Button {
                        let text = content.answer
                        controller.answer = nil
                        Task { await controller.insert(text) }
                    } label: {
                        Label(t("カーソル位置に入力", "Insert at cursor"), systemImage: "text.insert")
                    }
                    .buttonStyle(.aside(.primary, compact: true))
                }
                .padding(.top, 6)
            }
            .padding(16)
            .frame(width: 460)
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Palette.panel))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Palette.panelBorder))
            .onGeometryChange(for: CGFloat.self, of: \.size.height) { _ in onResize() }
            .onChange(of: content) { copied = false }
            // 閉じたら忘れる。次の回答を、前の回答の高さで出し始めない
            .onDisappear { measured = nil }
        }
    }

    private func answer(_ content: AnswerCardContent) -> some View {
        let height = measured ?? estimatedHeight(content.answer)
        let scrolls = height > Self.maxAnswerHeight
        return ScrollView {
            MarkdownView(text: content.answer, isStreaming: content.isStreaming)
                .padding(.vertical, 12)
                .onGeometryChange(for: CGFloat.self, of: \.size.height) { measured = $0 }
        }
        .scrollDisabled(!scrolls)
        // 続きがあることが分かるよう、スクロールする回答だけ上下の端をぼかす
        .mask { EdgeFade(top: scrolls ? 10 : 0, bottom: scrolls ? 22 : 0) }
        .frame(height: min(height, Self.maxAnswerHeight))
    }

    /// ScrollView は中身の高さを親に伝えない。カードを出す前に測れないので、装飾のない文として見積もる
    private func estimatedHeight(_ text: String) -> CGFloat {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 3
        let rect = (text as NSString).boundingRect(
            with: NSSize(width: 428, height: CGFloat.greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: NSFont.systemFont(ofSize: 13.5), .paragraphStyle: style]
        )
        return ceil(rect.height) + 24
    }
}
