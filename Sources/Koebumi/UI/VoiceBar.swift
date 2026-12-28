import AppKit
import Combine
import SwiftUI

/// フォーカスを奪わないフローティングパネル。入力先アプリのカーソルを保ったままボタンを押せる。
class FloatingPanel: NSPanel {
    init() {
        super.init(contentRect: .zero, styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: true)
        isFloatingPanel = true
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        isReleasedWhenClosed = false
    }

    /// 中身が伸びると、SwiftUI は上の端をそろえてウインドウを下へ広げる。true なら、最後に置いた下の端にそろえて広げる
    var keepsBottom = false
    private var bottom: CGFloat?

    func place(_ frame: NSRect) {
        bottom = frame.minY
        setFrame(frame, display: true)
    }

    override func setFrame(_ frameRect: NSRect, display flag: Bool) {
        var frame = frameRect
        if keepsBottom, let bottom { frame.origin.y = bottom }
        super.setFrame(frame, display: flag)
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

enum ScreenPlacement {
    /// マウスがある画面（なければメイン画面）
    static var activeScreen: NSScreen? {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
    }

    /// 画面下中央にパネルを出す。SwiftUI の文字レイアウトが終わってから大きさが確定するので、少し後にもう一度合わせる。
    /// その間に高さが変わることがあるので、bottomOffset は置くたびに聞く
    @MainActor
    static func show(_ panel: FloatingPanel, hosting: NSView, bottomOffset: @escaping @MainActor () -> CGFloat, while shouldShow: @escaping @MainActor () -> Bool) {
        let screen = activeScreen
        func place() { Self.place(panel, hosting: hosting, on: screen, bottomOffset: bottomOffset()) }
        DispatchQueue.main.async {
            guard shouldShow() else { return }
            place()
            if !panel.isVisible { panel.alphaValue = 0 }
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { context in
                context.duration = Motion.fade.duration
                panel.animator().alphaValue = 1
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            if panel.isVisible, shouldShow() { place() }
        }
    }

    /// 中身の大きさに合わせて、画面下中央に置き直す
    @MainActor
    static func place(_ panel: FloatingPanel, hosting: NSView, on screen: NSScreen?, bottomOffset: CGFloat) {
        hosting.layoutSubtreeIfNeeded()
        guard let frame = frame(size: hosting.fittingSize, on: screen, bottomOffset: bottomOffset) else { return }
        panel.place(frame)
    }

    static func frame(size: NSSize, on screen: NSScreen?, bottomOffset: CGFloat) -> NSRect? {
        guard let visible = screen?.visibleFrame, size.width > 0 else { return nil }
        return NSRect(origin: NSPoint(x: visible.midX - size.width / 2, y: visible.minY + bottomOffset), size: size)
    }

    /// フェードしてから隠し、隠し終えたら hidden を呼ぶ。消えている途中でまた出すことになったら（shouldShow が true なら）隠さない。
    /// alphaValue だけでは見分けられない。録音の開始でメインスレッドが止まると、フェードが 0 まで進んだ後で show が出す動きを始め、
    /// その後に完了が呼ばれる。そこで隠すと、alphaValue は 1 に戻るのにパネルは隠れたままになり、録音の間ずっとバーが出なかった。
    @MainActor
    static func hide(_ panel: NSPanel, duration: TimeInterval = Motion.fade.duration, unless shouldShow: @escaping @MainActor () -> Bool,
                     then hidden: @escaping @MainActor () -> Void = {}) {
        guard panel.isVisible else { return }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = duration
            panel.animator().alphaValue = 0
        }, completionHandler: {
            MainActor.assumeIsolated {
                guard panel.alphaValue == 0, !shouldShow() else { return }
                panel.orderOut(nil)
                hidden()
            }
        })
    }
}

// MARK: - 音声バー

@MainActor
final class VoiceBarController {
    private let panel = FloatingPanel()
    private let hosting: FirstMouseHostingView<VoiceBarView>
    private let controller: DictationController
    private var cancellables: Set<AnyCancellable> = []

    init(controller: DictationController) {
        self.controller = controller
        hosting = FirstMouseHostingView(rootView: VoiceBarView(controller: controller, settings: SettingsStore.shared))
        // ガラスは縁と影を自分で描く。ウインドウの影を重ねると、ガラス越しに透けて縁が黒く見える。
        panel.hasShadow = false
        panel.contentView = hosting
        controller.$phase.combineLatest(controller.$mode)
            .receive(on: RunLoop.main)
            .sink { [weak self] phase, _ in self?.update(phase: phase) }
            .store(in: &cancellables)
        // 書き起こしの札が出たり伸びたりすると高さと幅が変わるので、出ている画面の下中央に置き直す。
        // SwiftUI が大きさを決めた後に置く
        hosting.rootView.onResize = { [weak self] in
            DispatchQueue.main.async { self?.relayout() }
        }
        // ガラスの下地もバーの色に合わせる。テーマと同じなら Koebumi の外観に従う
        SettingsStore.shared.$settings.map(\.voiceBarAppearance).removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] appearance in
                switch appearance {
                case .theme: self?.panel.appearance = nil
                case .light: self?.panel.appearance = NSAppearance(named: .aqua)
                case .dark: self?.panel.appearance = NSAppearance(named: .darkAqua)
                }
            }
            .store(in: &cancellables)
    }

    private func update(phase: DictationController.Phase) {
        let shouldShow = { [controller] in controller.phase != .idle }
        if phase == .idle {
            // 札とバーを一緒にフェードする（VoiceBarView は消える間、消える前の中身を出し続ける）
            ScreenPlacement.hide(panel, duration: 0.2, unless: shouldShow)
            return
        }
        // バーのまわりの余白（VoiceBarView.margin）の分だけ下げ、見た目の位置を前と同じにする
        ScreenPlacement.show(panel, hosting: hosting, bottomOffset: { Self.bottomOffset }, while: shouldShow)
    }

    private static let bottomOffset = 28 - VoiceBarView.margin

    private func relayout() {
        guard panel.isVisible, controller.phase != .idle else { return }
        ScreenPlacement.place(panel, hosting: hosting, on: panel.screen ?? ScreenPlacement.activeScreen, bottomOffset: Self.bottomOffset)
    }
}

struct VoiceBarView: View {
    @ObservedObject var controller: DictationController
    @ObservedObject var settings: SettingsStore
    @ObservedObject private var pen: PenSession
    /// 大きさが変わったら呼ぶ（パネルを画面の下中央に置き直す）
    var onResize: () -> Void = {}

    init(controller: DictationController, settings: SettingsStore) {
        self.controller = controller
        self.settings = settings
        pen = controller.pen
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isSnapshot) private var isSnapshot
    /// バーが消えていく間（.idle）に出し続ける、消える前の中身
    @State private var frozen: Shown?
    /// ポインタがバーの上にあるか。あれば取り消しと確定のボタンを出す
    @State private var hovering = false
    /// ポインタを載せた直後で、ボタンを押そうとしているかもしれない間
    @State private var aiming = false
    /// バーに出している知らせ。controller.notice から、ボタンが動く切り替えだけを遅らせたもの
    @State private var notice = RecordingNotice.none
    @Environment(\.previewsBarControls) private var previewsControls
    /// 札とバーの大きさと、パネルを縮めずに取っておく大きさ
    @State private var contentSize = CGSize.zero
    @State private var held = CGSize.zero

    /// バーと札に出す中身
    struct Shown: Equatable {
        var phase: DictationController.Phase
        var live: LiveTranscript
        var notice: RecordingNotice
        /// 取り消しと確定のボタンを出しているか
        var showsControls: Bool
        /// ペンで描いて、貼り付ける予定の画像の数
        var images = 0
        /// ペンを使えないことを知らせているか
        var showsPenNote = false

        /// 録音中に書き起こした内容は、バーの上に別の札で出す（バーの幅と位置は変えない）
        var showsCard: Bool { !live.text.isEmpty && (phase == .recording || phase == .processing) }
    }

    private var current: Shown {
        Shown(phase: controller.phase, live: controller.live, notice: notice,
              showsControls: controller.phase == .recording && (hovering || previewsControls),
              images: pen.count, showsPenNote: controller.phase == .recording && pen.note == .notAllowed)
    }

    var body: some View {
        // 消えていく間に中身を消すと、空のガラスがフェードして見える。消える前の見た目のまま消す
        let shown = controller.phase == .idle ? frozen ?? current : current
        // `--snapshot` では、札の見た目を確かめるため設定に関係なく描く
        let showsCard = shown.showsCard && (settings.settings.showLiveTranscript || isSnapshot)
        VStack(spacing: 8) {
            if shown.showsPenNote {
                PenNoteCard()
                    .modifier(BarSurface(appearance: settings.settings.voiceBarAppearance))
                    .fixedSize()
                    .transition(.entrance(y: 6))
            }
            if showsCard {
                card(shown.live)
                    .transition(.entrance(y: 6))
            }
            bar(shown)
        }
        .padding(Self.margin)
        // 録音から処理中、完了へは、同じ形のまま中身と幅をなめらかに変える。録音の始まりは待たせず、すぐ切り替える
        .animation(shown.phase == .recording ? nil : Motion.reveal.resolved(reduceMotion: reduceMotion), value: shown.phase)
        .motion(.reveal, value: shown.showsControls)
        .motion(.reveal, value: shown.notice.text?.count)
        // 札はふわっと出入りし、字が増えたら幅と高さをなめらかに広げる。動きを減らす設定では、フェードだけにする
        .motion(.reveal, value: showsCard)
        .motion(.reveal, value: shown.showsPenNote)
        .motion(.reveal, value: shown.images)
        .motion(.reveal, value: shown.live.text)
        .onGeometryChange(for: CGSize.self, of: \.size) { size in
            held = CGSize(width: max(held.width, size.width), height: max(held.height, size.height))
            contentSize = size
        }
        // 札が縮んだり消えたりするときは、動き終わるまでパネルを縮めない（パネルの端で札が切れないように）
        .task(id: contentSize) {
            try? await Task.sleep(for: .seconds(0.3))
            if !Task.isCancelled { held = contentSize }
        }
        .frame(minWidth: held.width, minHeight: held.height, alignment: .bottom)
        .onGeometryChange(for: CGSize.self, of: \.size) { _ in onResize() }
        .onChange(of: current, initial: true) { _, new in
            if new.phase != .idle { frozen = new }
        }
        .onChange(of: controller.notice, initial: true) { _, new in notice = notice.next(new, holding: aiming) }
        .onChange(of: aiming) { notice = notice.next(controller.notice, holding: aiming) }
        // 録音が終わったら、ポインタの位置を忘れる。バーが消えると、出ていったことが届かないことがある
        .onChange(of: controller.phase) { _, phase in
            if phase != .recording { hovering = false }
        }
        // 載せてから 3 秒たてば、押そうとしているのではなく置いてあるだけとみなす
        .task(id: hovering) {
            aiming = hovering
            guard hovering else { return }
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { aiming = false }
        }
        // 消え終わったら、取っておいた中身を捨てる。次に出すときに前の札が消える動きを見せない
        .task(id: controller.phase == .idle) {
            guard controller.phase == .idle, frozen != nil else { return }
            try? await Task.sleep(for: .seconds(0.5))
            guard !Task.isCancelled else { return }
            var quiet = Transaction()
            quiet.disablesAnimations = true
            withTransaction(quiet) { frozen = nil }
        }
    }

    private func card(_ live: LiveTranscript) -> some View {
        CappedWidth(limit: 380) {
            LiveTextCard(live: live)
                .font(.ui(13))
                .foregroundStyle(Palette.text)
                .lineSpacing(3)
                .lineLimit(2)
                .truncationMode(.head)
        }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            // 札を広げる間も、字は広げ終えた幅で先に並べる（広げる途中で折り返して、1 行の文が 2 行に見えないように）。
            // 広がりきるまでは字が札からはみ出すので、札の形で切る
            .clipShape(BarShape())
            .modifier(BarSurface(appearance: settings.settings.voiceBarAppearance))
            .fixedSize()
            .accessibilityElement()
            .accessibilityLabel(live.text)
    }

    private func bar(_ shown: Shown) -> some View {
        let layout = layout(shown)
        return Group {
            switch shown.phase {
            // 録音中・処理中・完了で同じ部品を使い続け、線が点に集まってチェックに変わる動きをつなげる
            case .recording, .processing, .done:
                activeBar(shown, layout)
            // 録音中のバーと同じ高さ・同じ左の丸にそろえる
            case .message(let text, let isError):
                HStack(spacing: 12) {
                    SymbolBadge(symbol: isError ? "exclamationmark" : "checkmark")
                    CappedWidth(limit: 420) {
                        Text(text)
                            .font(.ui(13, .medium))
                            .foregroundStyle(Palette.text)
                            .lineLimit(3)
                    }
                }
                .padding(.leading, 7)
                .padding(.trailing, 18)
                .padding(.vertical, 7)
                .frame(minHeight: 42)
            case .idle:
                EmptyView()
            }
        }
        .background(PointerTracker { inside in
            if controller.phase == .recording { hovering = inside }
        }.accessibilityHidden(true))
        .modifier(BarSurface(appearance: settings.settings.voiceBarAppearance))
        .fixedSize()
        // 確定のボタンの分だけ、両側に先に場所を取っておく。バーは右にだけ伸び、左端とパネルの大きさは変わらないので、
        // 載せた瞬間にバーが動いて、押そうとした位置からボタンが逃げることがない
        .padding(.leading, layout.reserved)
        .padding(.trailing, layout.showsControls ? 0 : layout.reserved)
    }

    /// 録音中・処理中・完了のバーの寸法
    private struct BarLayout {
        var showsControls: Bool
        /// 確定のボタンの左に、ペンのボタンを出すか
        var showsPen: Bool
        var label: String?
        /// 確定のボタンがないときの、右端の余白
        var trailing: CGFloat
        /// 確定のボタンの左の空き
        var confirmGap: CGFloat
        var reserved: CGFloat
    }

    private func layout(_ shown: Shown) -> BarLayout {
        let recording = shown.phase == .recording
        // ペンをしまった後も、貼り付ける画像があることが分かるようにする
        let images = shown.images > 0 ? PenHintView.imageCount(shown.images) : nil
        let label = recording ? [shown.notice.text, images].compactMap { $0 }.joined(separator: " · ") : ""
        let showsPen = recording && controller.mode == .dictate
        // 線を左のアイコンの右側の真ん中に置くと右に寄って見え、バー全体の真ん中に置くと右が空きすぎる。その間を取る
        let trailing: CGFloat = showsLanguageChip ? 8 : !label.isEmpty ? 17 : 24
        let gap: CGFloat = showsLanguageChip ? 8 : 13
        return BarLayout(showsControls: shown.showsControls, showsPen: showsPen, label: label.isEmpty ? nil : label, trailing: trailing, confirmGap: gap,
                         reserved: recording ? gap + (showsPen ? Self.badgeSize + Self.penGap : 0) + Self.badgeSize + Self.inset - trailing : 0)
    }

    /// バーが広がってから出し、狭まる前に消す。広がる途中では場所が足りず、線やバーの縁に重なって見える。
    /// 動きを減らす設定では幅がすぐ変わるので、待たずにフェードだけする
    private var afterWidening: AnyTransition {
        reduceMotion ? fade : .asymmetric(insertion: .opacity.animation(Motion.fade.animation.delay(0.1)),
                                          removal: .opacity.animation(Motion.press.animation))
    }

    /// 同じ場所での入れ替え。動きを減らす設定では、まわりの動きがなくてもフェードする
    private var fade: AnyTransition {
        reduceMotion ? .opacity.animation(Motion.fade.animation) : .opacity
    }

    private static let badgeSize: CGFloat = 28
    private static let inset: CGFloat = 7
    /// ペンと確定のボタンの間
    private static let penGap: CGFloat = 8

    private func activeBar(_ shown: Shown, _ layout: BarLayout) -> some View {
        let phase = shown.phase
        return HStack(spacing: 0) {
            // 取り消しは左の丸と同じ場所に出す
            ZStack {
                if layout.showsControls {
                    BarButton(symbol: "xmark", label: t("取り消す", "Cancel"), prominent: false) { controller.cancel() }
                        .transition(fade)
                } else {
                    SymbolBadge(symbol: controller.mode.symbol, size: Self.badgeSize)
                        .transition(fade)
                }
            }
            .frame(width: Self.badgeSize, height: Self.badgeSize)
            ZStack {
                VoiceDots(source: controller.voiceLevel, processing: phase != .recording)
                    .opacity(phase == .done ? 0 : 1)
                if phase == .done { DrawnCheck() }
            }
            .padding(.leading, 13)
            .accessibilityElement()
            .accessibilityLabel(statusLabel(shown))
            if let label = layout.label {
                Text(label)
                    .font(.ui(12, .medium).monospacedDigit())
                    .foregroundStyle(Palette.text.opacity(shown.notice.isSameKind(as: .elapsed(0)) ? 0.62 : 1))
                    .fixedSize()
                    .padding(.leading, 10)
                    .transition(afterWidening)
                    .accessibilityHidden(true)
            }
            if showsLanguageChip {
                // 処理中もチップを残してバーの幅を変えない（切り替えは録音中だけ効く）
                languageChip
                    .allowsHitTesting(phase == .recording)
                    .padding(.leading, 10)
            }
            if layout.showsControls {
                HStack(spacing: Self.penGap) {
                    if layout.showsPen {
                        BarButton(symbol: "pencil.tip", label: penLabel, prominent: false, isOn: pen.isOut) { controller.togglePen() }
                    }
                    BarButton(symbol: "checkmark", label: t("確定", "Finish"), prominent: true) { controller.finish() }
                }
                    .padding(.leading, layout.confirmGap)
                    .transition(afterWidening)
            }
        }
        .padding(.leading, Self.inset)
        .padding(.trailing, layout.showsControls ? Self.inset : layout.trailing)
        .frame(height: 42)
        .accessibilityElement(children: .contain)
        .accessibilityActions {
            // ボタンはポインタを載せたときだけ出るので、VoiceOver からはいつでも使えるようにする
            if phase == .recording {
                Button(t("確定", "Finish")) { controller.finish() }
                Button(t("取り消す", "Cancel")) { controller.cancel() }
                if controller.mode == .dictate { Button(penLabel) { controller.togglePen() } }
            }
        }
    }

    private var penLabel: String { pen.isOut ? t("ペンをしまう", "Put the pen away") : t("画面に描く", "Draw on screen") }

    private func statusLabel(_ shown: Shown) -> String {
        switch shown.phase {
        case .processing: return processingLabel
        case .done: return t("入力しました", "Done")
        default: return [t("聞いています", "Listening"), shown.notice.text, shown.images > 0 ? PenHintView.imageCount(shown.images) : nil].compactMap { $0 }.joined(separator: " ")
        }
    }

    /// ガラスの縁の光と影がウインドウの端で切れないよう、まわりに空ける透明な余白
    static let margin: CGFloat = 12

    private var processingLabel: String {
        switch controller.mode {
        case .dictate: return t("整えています…", "Polishing…")
        case .translate: return t("翻訳しています…", "Translating…")
        case .ask: return t("考えています…", "Thinking…")
        }
    }

    /// 言語のチップを出すか。翻訳では訳す先、言語を指定する認識エンジンでは話す言語を選べるようにする。
    /// モデルが認識できる言語が 1 つだけなら（Haas は日本語だけ）、選ぶものがないので出さない
    private var showsLanguageChip: Bool {
        controller.mode == .translate || choosesDictationLanguage
    }

    private var choosesDictationLanguage: Bool {
        Self.choosesDictationLanguage(settings.settings, missingModel: controller.missingModel)
    }

    /// 選んだモデルが言語を判定するものでも、代わりに使っている Apple の音声認識には言語を指定する
    static func choosesDictationLanguage(_ s: AppSettings, missingModel: LocalSpeechModel?) -> Bool {
        (s.sttNeedsFixedLanguage || missingModel != nil) && s.selectableDictationLanguages.count > 1
    }

    @ViewBuilder
    private var languageChip: some View {
        let s = settings.settings
        if controller.mode == .translate {
            MenuButton(entries: {
                s.translationTargets.map { lang in
                    .item(Languages.name(lang), checked: lang == s.currentTranslationTarget) { controller.changeTranslationTarget(lang) }
                }
            }) {
                chipLabel(s.currentTranslationTarget, among: s.translationTargets, symbol: "arrow.right")
            }
            .buttonStyle(.plain)
        } else if choosesDictationLanguage {
            let langs = s.selectableDictationLanguages
            MenuButton(entries: {
                langs.map { lang in
                    .item(Languages.name(lang), checked: lang == s.currentDictationLanguage) { controller.changeDictationLanguage(lang) }
                }
            }) {
                chipLabel(s.currentDictationLanguage, among: langs, symbol: nil)
            }
            .buttonStyle(.plain)
        }
    }

    /// 言語は短いコード（JA・EN）で出し、正式な名前はメニューとツールチップで見せる。
    /// 文字幅は JA と EN で違うので、選べる言語のうち一番幅の広いコードに合わせて、切り替えてもチップの幅を変えない。
    private func chipLabel(_ lang: String, among langs: [String], symbol: String?) -> some View {
        HStack(spacing: 3) {
            if let symbol { Image(systemName: symbol).font(.system(size: 8.5, weight: .bold)).foregroundStyle(Palette.textSecondary) }
            ZStack {
                ForEach(langs, id: \.self) { Text(Languages.shortName($0, among: langs)).hidden() }
                Text(Languages.shortName(lang, among: langs))
            }
            .font(.ui(10.5, .semibold))
            .tracking(0.4)
            .lineLimit(1)
            Image(systemName: "chevron.up.chevron.down").font(.system(size: 6.5, weight: .bold)).foregroundStyle(Palette.textTertiary)
        }
        .foregroundStyle(Palette.text)
        .padding(.leading, 7)
        .padding(.trailing, 6)
        .frame(height: 22)
        .background(Capsule().fill(Color.dynamic(0xffffff, 0xffffff, lightAlpha: 0.55, darkAlpha: 0.14)))
        .contentShape(Capsule())
        .help(Languages.name(lang))
        .accessibilityLabel(Languages.name(lang))
    }
}

/// 中身を 1 行に並べた幅で置き、limit を超えるなら limit で折り返す。
/// frame(maxWidth:) を fixedSize の中で使うと、高さが 1 行の分しか取られず、2 行目が上下の縁にはみ出していた
private struct CappedWidth: Layout {
    var limit: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let content = subviews.first else { return .zero }
        let ideal = content.sizeThatFits(.unspecified)
        return ideal.width <= limit ? ideal : content.sizeThatFits(ProposedViewSize(width: limit, height: nil))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

/// 音声バーの下地。macOS 26 の Liquid Glass で、後ろの画面をぼかして透かす。ホームの見本のバーでも使う。
/// ライト・ダークを選んだときは、後ろの画面が明るくても暗くても白・黒に見えるよう、ガラスに色を付ける。
struct BarSurface: ViewModifier {
    var appearance: VoiceBarAppearance
    @Environment(\.isSnapshot) private var isSnapshot
    @Environment(\.colorScheme) private var themeScheme

    func body(content: Content) -> some View {
        Group {
            if isSnapshot {
                // ガラスは画像に写らないので、すりガラスに近い色で塗る
                content.background(BarShape().fill(Color.dynamic(0xeef4fb, 0x2a2d35, lightAlpha: 0.86, darkAlpha: 0.86)))
            } else {
                content.glassEffect(glass, in: BarShape())
            }
        }
        .overlay(BarRim().allowsHitTesting(false))
        // 左の丸・線・文字の色もバーの色に合わせる
        .environment(\.colorScheme, scheme)
    }

    private var scheme: ColorScheme {
        switch appearance {
        case .theme: return themeScheme
        case .light: return .light
        case .dark: return .dark
        }
    }

    private var glass: Glass {
        switch appearance {
        case .theme: return .regular
        case .light: return .regular.tint(.white.opacity(0.75))
        case .dark: return .regular.tint(Color(nsColor: NSColor(hex: 0x16171a, alpha: 0.75)))
        }
    }
}

/// ガラスの上の縁に入れる細い光と、上半分のつや。暗い背景の上でもバーの形がわかるようにする。
private struct BarRim: View {
    var body: some View {
        ZStack {
            BarShape().fill(LinearGradient(colors: [Color.dynamic(0xffffff, 0xffffff, lightAlpha: 0.18, darkAlpha: 0.06), .clear],
                                          startPoint: .top, endPoint: .center))
            // 線（strokeBorder）で描くとカプセルの左右の端の外に縦線が出るので、外形と 1pt 内側の形の差を塗る
            BarRing(width: 1)
                .fill(LinearGradient(colors: [Color.dynamic(0xffffff, 0xffffff, lightAlpha: 0.75, darkAlpha: 0.34),
                                              Color.dynamic(0x000000, 0xffffff, lightAlpha: 0.08, darkAlpha: 0.1)],
                                     startPoint: .top, endPoint: .bottom),
                      style: FillStyle(eoFill: true))
        }
    }
}

/// 音声バーの形。高さ 42pt の 1 行ではカプセルになり、メッセージが折り返して高くなっても角だけが丸い。
private struct BarShape: Shape {
    func path(in rect: CGRect) -> Path {
        RoundedRectangle(cornerRadius: min(21, rect.height / 2), style: .circular).path(in: rect)
    }
}

/// BarShape の縁だけの形（外形から width だけ内側の形をくり抜く）
private struct BarRing: Shape {
    var width: CGFloat

    func path(in rect: CGRect) -> Path {
        var path = BarShape().path(in: rect)
        path.addPath(BarShape().path(in: rect.insetBy(dx: width, dy: width)))
        return path
    }
}

/// 声に合わせて伸びる 9 本の線。黙ると点に戻り、処理中は 3 つの点に集まって波打つ。
struct VoiceDots: View {
    /// 声の大きさ。描くたびに読むので、変わってもまわりの画面を作り直さない
    private var level: @MainActor () -> Float
    private var processing: Bool
    @State private var motion = VoiceDotsMotion()
    @Environment(\.isSnapshot) private var isSnapshot
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    init(level: Float, processing: Bool) {
        self.level = { level }
        self.processing = processing
    }

    init(source: VoiceLevel, processing: Bool) {
        level = { source.value }
        self.processing = processing
    }

    var body: some View {
        let still = isSnapshot || reduceMotion
        // ガラスの上では .primary などの前景色がガラス用の色に置き換わり、Canvas では何も描かれない。色をそのまま指定する。
        let ink = colorScheme == .dark ? Color.white.opacity(0.95) : Color(nsColor: NSColor(hex: 0x0b0d12))
        TimelineView(.animation(minimumInterval: 1 / 60, paused: isSnapshot)) { context in
            let level = Double(level())
            Canvas { gc, size in
                motion.step(to: context.date, level: level, processing: processing, still: still)
                gc.fill(motion.path(in: size), with: .color(ink))
            }
        }
        .frame(width: VoiceDotsMotion.width, height: 42)
    }
}

/// VoiceDots の動き。描くたびに経過時間だけ進め、バネの速さや点の集まり具合を前のフレームから引き継ぐ。
final class VoiceDotsMotion {
    static let width: CGFloat = 52
    private static let count = 9
    private static let spacing = 6.2
    /// 線の太さ。黙っているときは、この大きさの点になる
    private static let barWidth = 1.8
    private static let maxHeight = 28.0
    /// 処理中の 3 つの点の大きさ・間隔・上下に動く幅
    private static let dotSize = 2.3
    private static let dotSpacing = 4.6
    private static let dotLift = 2.3
    private static let wavePeriod = 1.2

    private var heights = Array(repeating: VoiceDotsMotion.barWidth, count: VoiceDotsMotion.count)
    private var velocities = Array(repeating: 0.0, count: VoiceDotsMotion.count)
    /// 線ごとの揺れ方。同じ音量でも線ごとに高さを少しずつ変える
    private let wobble = (0..<VoiceDotsMotion.count).map { _ in
        (Double.random(in: 5...10), Double.random(in: 0...6.28), Double.random(in: 3...7), Double.random(in: 0...6.28))
    }
    private var envelope = 0.0
    private var time = 0.0
    private var lastDate: Date?
    private var still = false
    private var wasProcessing: Bool?
    /// 0 で 3 つの点、1 で 9 本の線。バーが出た直後は 3 つの点から広げる
    private var spreadFrom = 0.0, spreadTo = 0.0, spreadStart = 0.0

    private var spread: Double {
        let x = min(1, max(0, (time - spreadStart) / 0.33))
        let eased = x < 0.5 ? 4 * x * x * x : 1 - pow(-2 * x + 2, 3) / 2
        return spreadFrom + (spreadTo - spreadFrom) * eased
    }

    func step(to date: Date, level: Double, processing: Bool, still: Bool) {
        let dt = lastDate.map { min(0.05, max(0, date.timeIntervalSince($0))) } ?? 0
        lastDate = date
        time += dt
        self.still = still
        if processing != wasProcessing {
            spreadFrom = wasProcessing == nil ? 0 : spread
            spreadTo = processing ? 0 : 1
            // 処理に入るときは、線が点に戻るのを少し待ってから集める
            spreadStart = still ? time - 1 : time + (processing ? 0.2 : 0.1)
            wasProcessing = processing
        }

        // 声が大きくなるときはすぐ追い、小さくなるときはゆっくり下げる
        if still {
            envelope = level
        } else {
            let tau = level > envelope ? 0.04 : 0.2
            envelope += (level - envelope) * (1 - exp(-dt / tau))
        }
        let loudness = min(1, envelope * 1.25)
        for i in 0..<Self.count {
            let c = (Double(i) - 4) / 4
            let profile = 0.45 + 0.55 * exp(-c * c * 1.6)  // 真ん中の線ほど高く伸びる
            let (f1, p1, f2, p2) = wobble[i]
            let jitter = 0.5 + 0.5 * sin(time * f1 + p1) * cos(time * f2 + p2)
            let target = processing ? Self.barWidth : Self.barWidth + (Self.maxHeight - Self.barWidth) * loudness * profile * (0.4 + 0.6 * jitter)
            if still {
                heights[i] = target
                velocities[i] = 0
                continue
            }
            // バネで追いかけ、少しだけ行き過ぎて戻る
            let k = 420.0, damping = 2 * 0.72 * k.squareRoot(), sub = dt / 3
            for _ in 0..<3 {
                velocities[i] += (k * (target - heights[i]) - damping * velocities[i]) * sub
                heights[i] += velocities[i] * sub
            }
            if heights[i] < Self.barWidth {
                heights[i] = Self.barWidth
                velocities[i] = 0
            }
        }
    }

    func path(in size: CGSize) -> Path {
        let cx = size.width / 2, cy = size.height / 2
        let s = spread
        let w = Self.dotSize + (Self.barWidth - Self.dotSize) * s
        var path = Path()
        for i in 0..<Self.count {
            // 3 本ずつ左・中・右の点に集まる。処理中の点は右から順に上下する
            let group = Double(i / 3 - 1)
            let dotX = cx + group * Self.dotSpacing
            let dotY = cy - (still ? 0 : Self.dotLift * sin(time * 2 * .pi / Self.wavePeriod + group * 1.15))
            let lineX = cx + (Double(i) - 4) * Self.spacing
            let x = dotX + (lineX - dotX) * s
            let y = dotY + (cy - dotY) * s
            let h = max(w, w + (heights[i] - Self.barWidth) * s)
            path.addRoundedRect(in: CGRect(x: x - w / 2, y: y - h / 2, width: w, height: h),
                                cornerSize: CGSize(width: w / 2, height: w / 2), style: .circular)
        }
        return path
    }
}

/// 入力し終えたときに、線のあった場所に描くチェック
private struct DrawnCheck: View {
    @State private var drawn = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        CheckShape()
            .trim(from: 0, to: drawn || reduceMotion ? 1 : 0)
            .stroke(Palette.text, style: StrokeStyle(lineWidth: 2.4, lineCap: .round, lineJoin: .round))
            .frame(width: 16, height: 12)
            .onAppear {
                withMotion(.reveal) { drawn = true }
            }
    }
}

private struct CheckShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY + rect.height * 0.55))
        path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.36, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        return path
    }
}

/// バーの中の丸いボタン。確定は塗りつぶし、取り消しは薄い丸にする。押せる範囲はバーの高さいっぱいに広げる
private struct BarButton: View {
    var symbol: String
    var label: String
    var prominent: Bool
    /// 使っている最中か（ペンを出している）。縁を付ける
    var isOn = false
    var action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(prominent ? Palette.inverseText : Palette.text)
                .frame(width: 28, height: 28)
                .background(Circle().fill(Palette.inverse.opacity(prominent ? (hovering ? 0.82 : 1) : (hovering ? 0.22 : 0.12))))
                .overlay(Circle().strokeBorder(Palette.text, lineWidth: 1.5).opacity(isOn ? 1 : 0))
                .contentShape(Rectangle().inset(by: prominent ? -7 : -4))
        }
        .buttonStyle(PressScaleStyle())
        .background(PointerTracker { hovering = $0 }.accessibilityHidden(true))
        .help(label)
        .accessibilityLabel(label)
    }
}

private struct PressScaleStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.scaleEffect(configuration.isPressed ? 0.92 : 1)
    }
}

/// ポインタが載っているかを知らせる。バーは手前のアプリにならないパネルに出るので、
/// 前面でないアプリでも届くように、自分で追跡範囲（activeAlways）を置く
struct PointerTracker: NSViewRepresentable {
    var onChange: (Bool) -> Void

    func makeNSView(context: Context) -> TrackingView { TrackingView() }
    func updateNSView(_ view: TrackingView, context: Context) { view.onChange = onChange }

    final class TrackingView: NSView {
        var onChange: (Bool) -> Void = { _ in }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            guard trackingAreas.isEmpty else { return }
            // バーがポインタの下に出たときは「入った」が届かないので、中で動いたことも入ったとみなす
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self))
        }

        override func mouseEntered(with event: NSEvent) { onChange(true) }
        override func mouseMoved(with event: NSEvent) { onChange(true) }
        override func mouseExited(with event: NSEvent) { onChange(false) }
        /// クリックは上のボタンに任せる
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

extension EnvironmentValues {
    /// `--snapshot` で、ポインタを載せたときのバーを描く
    @Entry var previewsBarControls = false
}
