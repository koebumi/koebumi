import AppKit
import SwiftUI

// MARK: - 色

extension NSColor {
    convenience init(hex: UInt32, alpha: CGFloat = 1) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xff) / 255,
                  green: CGFloat((hex >> 8) & 0xff) / 255,
                  blue: CGFloat(hex & 0xff) / 255,
                  alpha: alpha)
    }
}

extension Color {
    /// ライトとダークで切り替わる色。ウィンドウの外観（NSApp.appearance）に追従する。
    static func dynamic(_ light: UInt32, _ dark: UInt32, lightAlpha: CGFloat = 1, darkAlpha: CGFloat = 1) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
                ? NSColor(hex: dark, alpha: darkAlpha)
                : NSColor(hex: light, alpha: lightAlpha)
        })
    }
}

/// Aside の配色。ライトはヘルプセンター（docs.aside.com）、ダークはアプリ本体の設定画面に合わせている。
enum Palette {
    // 面
    static let shell = Color.dynamic(0xf5f6f8, 0x151618)
    static let shellGlass = Color.dynamic(0xf5f6f8, 0x151618, lightAlpha: 0.12, darkAlpha: 0.16)
    static let panel = Color.dynamic(0xffffff, 0x1b1c1f)
    static let panelBorder = Color.dynamic(0xe3e5e9, 0x2a2c31)
    static let card = Color.dynamic(0xf5f6f8, 0x232428)
    static let cardBorder = Color.dynamic(0xeceef1, 0x2b2d32)
    static let divider = Color.dynamic(0xe9ebee, 0x2d2f34)
    // ボタン・入力欄はカードより一段明るくする（ダークでは地 < カード < 部品の順に明るい）
    static let control = Color.dynamic(0xffffff, 0x2a2b2f)
    static let controlHover = Color.dynamic(0xf6f7f9, 0x313237)
    static let controlBorder = Color.dynamic(0xdde0e5, 0x3a3c42)
    static let track = Color.dynamic(0xeef0f3, 0x17181b)
    static let thumb = Color.dynamic(0xffffff, 0x303237)
    static let meter = Color.dynamic(0xe6e8ec, 0x313338)
    static let hover = Color.dynamic(0x0b0f19, 0xffffff, lightAlpha: 0.045, darkAlpha: 0.055)
    static let selection = Color.dynamic(0x0b0f19, 0xffffff, lightAlpha: 0.075, darkAlpha: 0.1)

    // 文字
    static let text = Color.dynamic(0x202428, 0xeceef0)
    static let textSecondary = Color.dynamic(0x626970, 0xa0a5ad)
    static let textTertiary = Color.dynamic(0x9aa1a9, 0x6c717a)
    static let sidebarText = Color.dynamic(0x41464c, 0xc9ccd2)

    // アクセント。音声バーと同じく色は使わず、白黒を反転させる
    static let accent = Color.dynamic(0x171717, 0xf4f4f5)
    static let accentText = Color.dynamic(0xfafafa, 0x171717)
    static let inverse = Color.dynamic(0x171717, 0xf4f4f5)
    static let inverseText = Color.dynamic(0xfafafa, 0x171717)
    static let success = Color.dynamic(0x16a34a, 0x4ade80)
    static let warning = Color.dynamic(0xd97706, 0xfbbf24)
    static let danger = Color.dynamic(0xdc2626, 0xf87171)
}

extension Font {
    static func ui(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight)
    }
}

enum Metrics {
    static let sidebarWidth: CGFloat = 236
    static let titlebarHeight: CGFloat = 40
    static let panelRadius: CGFloat = 14
    static let cardRadius: CGFloat = 12
    static let contentWidth: CGFloat = 700
}

extension EnvironmentValues {
    /// `--snapshot` で描画中。ウィンドウ越しのぼかしは画像に写らないので、代わりの背景を描く。
    @Entry var isSnapshot = false
}

// MARK: - 動き

/// 画面の動きの種類。時間と緩急はここだけで決め、各画面では名前で選ぶ。
/// 「視差効果を減らす」がオンのときは、位置と大きさはすぐに変え、色と不透明度だけをなめらかに変える。
/// 出てくるもの・消えるものは `.transition(.entrance(…))` を使う（動きを減らしても、フェードだけは残る）
enum Motion {
    /// ボタンや行にポインタを載せたときの色
    case hover
    /// ボタンを押し込んだときと、すぐ引っ込めたいものを消すとき
    case press
    /// 開閉、表示の切り替え、コピーの合図
    case reveal
    /// 画面の移り変わり、一覧の行の増減
    case page
    /// つまみや選択の印が横に滑る動き
    case slide
    /// 完了の印が出るとき
    case confirm
    /// グラフの棒が伸びるとき
    case grow
    /// 不透明度だけを変えるとき。位置や大きさを変えるものには使わない
    case fade

    /// 動きの長さ（ばねの動きでは response）。AppKit でパネルを動かすときにも使う
    var duration: TimeInterval {
        switch self {
        case .hover: return 0.12
        case .press: return 0.08
        case .reveal: return 0.2
        case .page: return 0.28
        case .slide: return 0.32
        case .confirm: return 0.35
        case .grow: return 0.55
        case .fade: return 0.15
        }
    }

    var animation: Animation {
        switch self {
        case .hover, .press, .fade: return .easeOut(duration: duration)
        case .reveal, .page: return .smooth(duration: duration)
        case .slide: return .spring(response: duration, dampingFraction: 0.82)
        case .confirm: return .spring(response: duration, dampingFraction: 0.7)
        case .grow: return .spring(response: duration, dampingFraction: 0.85)
        }
    }

    /// 色と不透明度だけを変える種類か。ほかの種類は、行の高さや位置も一緒に変わる
    var changesOnlyColor: Bool {
        switch self {
        case .hover, .fade: return true
        case .press, .reveal, .page, .slide, .confirm, .grow: return false
        }
    }

    /// 「視差効果を減らす」がオンのときは、位置や大きさが変わる種類を動かさない（すぐに変わる）
    func resolved(reduceMotion: Bool) -> Animation? { reduceMotion && !changesOnlyColor ? nil : animation }

    /// システムの「視差効果を減らす」
    @MainActor static var isReduced: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
}

/// 種類を選んで動かす
@MainActor
func withMotion<Result>(_ motion: Motion, _ body: () throws -> Result) rethrows -> Result {
    try withAnimation(motion.resolved(reduceMotion: Motion.isReduced), body)
}

private struct MotionModifier<Value: Equatable>: ViewModifier {
    var motion: Motion
    var value: Value
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.animation(motion.resolved(reduceMotion: reduceMotion), value: value)
    }
}

/// 出てくるときと消えるときの変わり方
struct Entrance: Equatable {
    var x: CGFloat = 0
    var y: CGFloat = 0
    var scale: CGFloat = 1
    /// 自分でフェードするか。オンでなければ、変えた側の withMotion に合わせて動く
    var fadesAlone = false

    /// 「視差効果を減らす」がオンなら、動かさずにフェードだけにする。
    /// 変えた側は動きを付けないので（Motion.resolved）、フェードはここで付ける
    func resolved(reduceMotion: Bool) -> Entrance { reduceMotion ? Entrance(fadesAlone: true) : self }

    @MainActor var transition: AnyTransition {
        if fadesAlone { return .opacity.animation(Motion.fade.animation) }
        var result = AnyTransition.opacity
        if x != 0 || y != 0 { result = result.combined(with: .offset(x: x, y: y)) }
        if scale != 1 { result = result.combined(with: .scale(scale: scale)) }
        return result
    }
}

extension AnyTransition {
    /// フェードしながら出す。x・y・scale を渡すと、その位置や大きさから動いて出る（動きを減らす設定ではフェードだけ）
    @MainActor static func entrance(x: CGFloat = 0, y: CGFloat = 0, scale: CGFloat = 1) -> AnyTransition {
        Entrance(x: x, y: y, scale: scale).resolved(reduceMotion: Motion.isReduced).transition
    }
}

extension View {
    func motion<Value: Equatable>(_ motion: Motion, value: Value) -> some View {
        modifier(MotionModifier(motion: motion, value: value))
    }
}

// MARK: - 背景

struct VisualEffect: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .sidebar

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.blendingMode = .behindWindow
        view.state = .followsWindowActiveState
        view.material = material
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.material = material
    }
}

/// サイドバーとタイトルバーの下地。透明のときはデスクトップをぼかして透かす。
struct ShellBackground: View {
    var material: SidebarMaterial
    @Environment(\.isSnapshot) private var isSnapshot

    var body: some View {
        switch material {
        case .tinted:
            Palette.shell
        case .transparent:
            ZStack {
                if isSnapshot {
                    SnapshotWallpaper()
                    Color.dynamic(0xf4f5f7, 0x1d1e21, lightAlpha: 0.74, darkAlpha: 0.8)
                } else {
                    VisualEffect()
                }
                Palette.shellGlass
            }
        }
    }
}

/// スナップショット用の壁紙（ぼかしたデスクトップの代わり）
struct SnapshotWallpaper: View {
    var body: some View {
        LinearGradient(colors: [Color(red: 0.36, green: 0.55, blue: 0.95), Color(red: 0.62, green: 0.48, blue: 0.92), Color(red: 0.95, green: 0.62, blue: 0.7)],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}

// MARK: - ロゴ

/// オウムの横顔のモノクロのマーク（アプリアイコンと同じ形）
struct KoebumiMark: View {
    /// くちばしの開き方。アプリ内のロゴはアプリアイコンと同じ .open、メニューバーは話しているかどうかで変える。
    enum Mouth: CaseIterable { case closed, open, wideOpen }

    var size: CGFloat = 18
    var color: Color = Palette.text
    /// 目の開き。1 で開いている。まばたきに使う
    var lid = 1.0

    var body: some View {
        ParrotShape()
            .fill(color)
            .overlay {
                // 目はくり抜いた穴なので、閉じた分だけ、頭と同じ色で埋める
                if lid < 1 { EyelidShape(lid: lid).fill(color, style: FillStyle(eoFill: true)) }
            }
            .frame(width: size, height: size)
    }

    /// メニューバー用。テンプレート画像なので、メニューバーの明暗に合わせて色が変わる。
    /// 会議の録音中は、右に丸を付ける。くちばしの開き方は音声入力の状態を表すので、同時に起きても両方が分かる
    static func menuBarImage(mouth: Mouth, recordsMeeting: Bool = false) -> NSImage {
        let image = NSImage(size: NSSize(width: recordsMeeting ? 26 : 18, height: 18), flipped: true) { bounds in
            let rect = NSRect(x: 0, y: 0, width: 18, height: bounds.height)
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.addPath(ParrotShape(mouth: mouth).path(in: rect.insetBy(dx: 1, dy: 1)).cgPath)
            context.fillPath()
            if recordsMeeting { context.fillEllipse(in: CGRect(x: 19.5, y: 6, width: 6, height: 6)) }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = recordsMeeting ? t("Koebumi、会議を録音中", "Koebumi, recording a meeting") : "Koebumi"
        return image
    }
}

/// 目の穴のうち、まぶたが隠す所
private struct EyelidShape: Shape {
    var lid: Double

    func path(in rect: CGRect) -> Path {
        // ParrotShape の目と同じ場所と大きさ
        let unit = rect.width / 762, center = CGPoint(x: rect.minX + 400 * unit, y: rect.minY + 354 * unit), r = 46 * unit
        var path = Path(ellipseIn: CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2))
        path.addEllipse(in: CGRect(x: center.x - r, y: center.y - r * lid, width: r * 2, height: r * 2 * lid))
        return path
    }
}

/// アプリアイコン（Resources/AppIcon.icon）の頭とくちばしを 1×1 に収めた形。目は抜いてある。
/// 座標はアイコンの SVG（1024×1024）と同じ値で書き、描くときに枠の大きさへ縮める。
private struct ParrotShape: Shape {
    var mouth: KoebumiMark.Mouth = .open

    func path(in rect: CGRect) -> Path {
        // SVG の中で鳥が収まる正方形
        let origin = CGPoint(x: 140, y: 122), side: CGFloat = 762
        return Self.shapes[mouth, default: Path()]
            .applying(CGAffineTransform(translationX: rect.minX, y: rect.minY)
                .scaledBy(x: rect.width / side, y: rect.height / side)
                .translatedBy(x: -origin.x, y: -origin.y))
    }

    /// 形の足し引きは、Path のままだと描くたびに計算し直される。画面の端のつまみは動く間ずっと描くので、CGPath にして 1 回で済ませる
    private static let shapes = Dictionary(uniqueKeysWithValues: KoebumiMark.Mouth.allCases.map { ($0, Path(shape($0).cgPath)) })

    private static func shape(_ mouth: KoebumiMark.Mouth) -> Path {
        let head = Self.crest.reduce(Self.head) { $0.union($1) }
        // 閉じた形では上下が重なる。1 つの Path に足すと、向きの違う重なりが穴になるので union で合わせる
        let beak = Self.upperBeak.union(Self.lowerBeak(mouth))
        // SVG と同じ太さの線で角を丸める。頭とも少し重なるので、継ぎ目の線が消える
        let rounded = beak.union(beak.strokedPath(StrokeStyle(lineWidth: 14, lineJoin: .round)))
        // 小さく出すので、目はアイコン（半径 38）より少し大きくする
        let eye = Path(ellipseIn: CGRect(x: 540, y: 476, width: 0, height: 0).insetBy(dx: -44, dy: -44))
        return head.union(rounded).subtracting(eye)
    }

    private static func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }

    private static func closed(_ draw: (inout Path) -> Void) -> Path {
        var path = Path()
        draw(&path)
        path.closeSubpath()
        return path
    }

    /// 冠羽。上から順に 3 枚
    private static let crest = [
        closed {
            $0.move(to: pt(560, 246))
            $0.addCurve(to: pt(302, 122), control1: pt(450, 216), control2: pt(356, 196))
            $0.addCurve(to: pt(452, 330), control1: pt(262, 214), control2: pt(322, 312))
            $0.addLine(to: pt(600, 400))
        },
        closed {
            $0.move(to: pt(470, 306))
            $0.addCurve(to: pt(158, 230), control1: pt(350, 330), control2: pt(236, 304))
            $0.addCurve(to: pt(386, 406), control1: pt(140, 352), control2: pt(232, 424))
            $0.addLine(to: pt(520, 420))
        },
        closed {
            $0.move(to: pt(400, 386))
            $0.addCurve(to: pt(172, 414), control1: pt(318, 430), control2: pt(244, 440))
            $0.addCurve(to: pt(346, 506), control1: pt(188, 492), control2: pt(262, 530))
            $0.addLine(to: pt(480, 520))
        },
    ]

    /// 冠羽を除いた頭と首
    private static let head = closed {
        $0.move(to: pt(712, 361))
        $0.addCurve(to: pt(520, 238), control1: pt(668, 283), control2: pt(604, 250))
        $0.addCurve(to: pt(410, 384), control1: pt(460, 240), control2: pt(420, 300))
        $0.addCurve(to: pt(330, 510), control1: pt(404, 440), control2: pt(346, 470))
        $0.addCurve(to: pt(262, 668), control1: pt(288, 552), control2: pt(262, 606))
        $0.addCurve(to: pt(540, 884), control1: pt(262, 790), control2: pt(372, 884))
        $0.addCurve(to: pt(712, 866), control1: pt(600, 884), control2: pt(660, 880))
        $0.addCurve(to: pt(638, 592), control1: pt(716, 760), control2: pt(644, 706))
        // くちばしの下に少し潜らせて、頭との間に隙間を出さない
        $0.addCurve(to: pt(712, 361), control1: pt(648, 500), control2: pt(676, 428))
    }

    private static let upperBeak = closed {
        $0.move(to: pt(712, 366))
        $0.addCurve(to: pt(878, 536), control1: pt(800, 392), control2: pt(872, 452))
        $0.addCurve(to: pt(642, 584), control1: pt(800, 530), control2: pt(722, 552))
        $0.addCurve(to: pt(712, 366), control1: pt(642, 500), control2: pt(668, 428))
    }

    private static func lowerBeak(_ mouth: KoebumiMark.Mouth) -> Path {
        closed {
            switch mouth {
            case .closed:
                // 閉じた下のくちばし。上のくちばしの下の縁に沿わせ（少し食い込ませて継ぎ目を消す）、喉につなぐ
                $0.move(to: pt(642, 584))
                $0.addLine(to: pt(826, 530))
                $0.addCurve(to: pt(674, 716), control1: pt(818, 616), control2: pt(752, 690))
                $0.addLine(to: pt(600, 660))
            case .open:
                $0.move(to: pt(656, 622))
                $0.addCurve(to: pt(832, 644), control1: pt(722, 628), control2: pt(780, 634))
                $0.addCurve(to: pt(714, 734), control1: pt(810, 690), control2: pt(766, 720))
                $0.addCurve(to: pt(656, 622), control1: pt(676, 706), control2: pt(660, 668))
            case .wideOpen:
                // 大きく開けた下のくちばし。口の角から 40° 下へ向け、下の縁を喉につなぐ
                $0.move(to: pt(642, 584))
                $0.addLine(to: pt(812, 728))
                $0.addCurve(to: pt(676, 780), control1: pt(786, 768), control2: pt(732, 788))
                $0.addLine(to: pt(600, 660))
            }
        }
    }
}

// MARK: - ボタン

struct AsideButtonStyle: ButtonStyle {
    enum Kind { case primary, secondary, accent, ghost, destructive, field }
    var kind: Kind = .secondary
    var compact = false

    func makeBody(configuration: Configuration) -> some View {
        AsideButtonBody(configuration: configuration, kind: kind, compact: compact)
    }
}

extension ButtonStyle where Self == AsideButtonStyle {
    static var aside: AsideButtonStyle { AsideButtonStyle() }
    static func aside(_ kind: AsideButtonStyle.Kind = .secondary, compact: Bool = false) -> AsideButtonStyle {
        AsideButtonStyle(kind: kind, compact: compact)
    }
}

private struct AsideButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let kind: AsideButtonStyle.Kind
    let compact: Bool
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: compact ? 7 : 8, style: .continuous)
        configuration.label
            .labelStyle(TightLabelStyle())
            .font(.ui(compact ? 12 : 13, kind == .field ? .regular : .medium))
            .lineLimit(1)
            .padding(.horizontal, compact ? 9 : (kind == .field ? 10 : 12))
            .frame(height: compact ? 24 : 30)
            .foregroundStyle(foreground)
            .background(shape.fill(fill))
            .overlay(shape.strokeBorder(border, lineWidth: 1))
            .overlay(shape.fill(Color.black.opacity(configuration.isPressed ? 0.06 : 0)))
            .contentShape(shape)
            .opacity(isEnabled ? 1 : 0.45)
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .motion(.hover, value: hovering)
            .motion(.press, value: configuration.isPressed)
            .onHover { hovering = $0 && isEnabled }
    }

    private var fill: Color {
        switch kind {
        case .primary: return Palette.inverse.opacity(hovering ? 0.86 : 1)
        case .accent: return Palette.accent.opacity(hovering ? 0.88 : 1)
        case .secondary, .field: return hovering ? Palette.controlHover : Palette.control
        case .ghost: return hovering ? Palette.hover : .clear
        case .destructive: return hovering ? Palette.danger.opacity(0.08) : Palette.control
        }
    }

    private var foreground: Color {
        switch kind {
        case .primary: return Palette.inverseText
        case .accent: return Palette.accentText
        case .secondary, .field: return Palette.text
        case .ghost: return hovering ? Palette.text : Palette.textSecondary
        case .destructive: return Palette.danger
        }
    }

    private var border: Color {
        switch kind {
        case .secondary, .field: return Palette.controlBorder
        case .destructive: return Palette.danger.opacity(hovering ? 0.4 : 0.25)
        default: return .clear
        }
    }
}

struct TightLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) {
            configuration.icon.font(.system(size: 11.5, weight: .semibold))
            configuration.title
        }
    }
}

/// 枠のないアイコンだけのボタン。ホバーで背景が出る。
struct IconButton: View {
    var symbol: String
    var help: String
    var size: CGFloat = 26
    var action: () -> Void
    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(hovering ? Palette.text : Palette.textSecondary)
                .frame(width: size, height: size)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(hovering ? Palette.hover : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(isEnabled ? 1 : 0.4)
        .help(help)
        .accessibilityLabel(help)
        .onHover { hovering = $0 && isEnabled }
        .motion(.hover, value: hovering)
    }
}

/// コピーのボタン。押すとその場でチェックに変わる
struct CopyButton: View {
    var text: String
    /// 記号の横に「コピーしました」と出す
    var showsLabel = false
    @Binding var copied: Bool
    @State private var reset: Task<Void, Never>?

    var body: some View {
        HStack(spacing: 2) {
            if showsLabel && copied {
                Text(t("コピーしました", "Copied"))
                    .font(.ui(11.5, .medium))
                    .foregroundStyle(Palette.textSecondary)
                    .fixedSize()
                    .transition(.entrance())
            }
            IconButton(symbol: copied ? "checkmark" : "doc.on.doc", help: copied ? t("コピーしました", "Copied") : t("コピー", "Copy"), action: copy)
        }
    }

    private func copy() {
        TextInserter.copyToClipboard(text)
        AccessibilityNotification.Announcement(t("コピーしました", "Copied")).post()
        withMotion(.reveal) { copied = true }
        reset?.cancel()
        reset = Task {
            try? await Task.sleep(for: .seconds(1.4))
            if !Task.isCancelled { withMotion(.reveal) { copied = false } }
        }
    }
}

// MARK: - メニュー

/// AppKit のメニューを出すボタンの中身。SwiftUI の Menu はラベルの見た目を変えられないので NSMenu を使う。
enum MenuEntry {
    /// after は、メニューを作ってから選べるようになるまでの秒数。help は、選ぶと何が起きるか
    case item(String, symbol: String? = nil, checked: Bool = false, destructive: Bool = false, enabled: Bool = true, after: Double = 0, help: String? = nil, action: () -> Void)
    case header(String)
    /// 押せない説明の文。長ければ折り返す
    case note(String)
    case separator
}

private final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    @objc private func fire() { handler() }
}

final class MenuAnchor {
    weak var view: NSView?
}

struct MenuAnchorView: NSViewRepresentable {
    let anchor: MenuAnchor
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        anchor.view = view
        return view
    }
    func updateNSView(_ view: NSView, context: Context) { anchor.view = view }
}

/// メニューの窓は AppKit が作り、開く直前に NSApp.windows に加わる。画面に出る前に、増えた窓だけを撮影から外す
@MainActor
final class MenuHiding: NSObject, NSMenuDelegate {
    private let known: Set<ObjectIdentifier>

    init(besides windows: [NSWindow]) { known = Set(windows.map { ObjectIdentifier($0) }) }

    func menuWillOpen(_ menu: NSMenu) { hide(NSApp.windows) }

    func hide(_ windows: [NSWindow]) {
        for window in windows where !known.contains(ObjectIdentifier(window)) { window.sharingType = .none }
    }
}

@MainActor
enum MenuPresenter {
    /// メニューの項目は、改行のある所でしか折り返さない。width に入る所で、先に分けておく
    static func note(_ text: String, width: Double = 230) -> NSMenuItem {
        let item = NSMenuItem(title: text, action: nil, keyEquivalent: ""), whole = NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 11.5)])
        let setter = CTTypesetterCreateWithAttributedString(whole)
        var lines: [String] = [], start = 0
        while start < whole.length {
            let count = max(1, CTTypesetterSuggestLineBreak(setter, start, width))
            lines.append((text as NSString).substring(with: NSRange(location: start, length: count)).trimmingCharacters(in: .whitespaces))
            start += count
        }
        item.attributedTitle = NSAttributedString(string: lines.joined(separator: "\n"), attributes: [.font: NSFont.systemFont(ofSize: 11.5), .foregroundColor: NSColor.secondaryLabelColor])
        item.setAccessibilityLabel(text)
        item.isEnabled = false
        return item
    }

    static func present(_ entries: [MenuEntry], from anchor: MenuAnchor, trailing: Bool, isUnshared: Bool = false) {
        guard let view = anchor.view else { return }
        let menu = menu(entries)
        menu.minimumWidth = view.bounds.width
        let x = trailing ? view.bounds.width - max(menu.size.width, view.bounds.width) : 0
        let y = view.isFlipped ? view.bounds.height + 4 : -4
        if isUnshared { popUpUnshared(menu, at: NSPoint(x: x, y: y), in: view) } else { menu.popUp(positioning: nil, at: NSPoint(x: x, y: y), in: view) }
    }

    /// 会議の窓と同じく、画面共有に映りにくくして出す。メニューが閉じるまで戻らない
    static func popUpUnshared(_ menu: NSMenu, at point: NSPoint, in view: NSView? = nil) {
        let hiding = MenuHiding(besides: NSApp.windows)
        menu.delegate = hiding
        // delegate は弱い参照なので、閉じるまで持っておく
        withExtendedLifetime(hiding) { _ = menu.popUp(positioning: nil, at: point, in: view) }
    }

    static func menu(_ entries: [MenuEntry]) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for entry in entries {
            switch entry {
            case .separator:
                menu.addItem(.separator())
            case .header(let title):
                menu.addItem(.sectionHeader(title: title))
            case .note(let text):
                menu.addItem(note(text))
            case let .item(title, symbol, checked, destructive, enabled, wait, help, action):
                let item = ClosureMenuItem(title: title, handler: action)
                item.state = checked ? .on : .off
                item.isEnabled = enabled && wait <= 0
                item.toolTip = help
                if enabled, wait > 0 {
                    // メニューが出ている間も動くように、common に入れる
                    RunLoop.main.add(Timer(timeInterval: wait, repeats: false) { [weak item] _ in MainActor.assumeIsolated { item?.isEnabled = true } }, forMode: .common)
                }
                if let symbol { item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
                if destructive {
                    item.attributedTitle = NSAttributedString(string: title, attributes: [.foregroundColor: NSColor.systemRed])
                }
                menu.addItem(item)
            }
        }
        return menu
    }
}

struct MenuButton<Label: View>: View {
    var trailing = false
    /// メニューも、画面共有に映りにくくする
    var isUnshared = false
    var entries: () -> [MenuEntry]
    /// メニューを出す前と、閉じた後に伝える
    var isPresenting: @MainActor (Bool) -> Void = { _ in }
    @ViewBuilder var label: Label
    @State private var anchor = MenuAnchor()

    var body: some View {
        Button {
            isPresenting(true)
            // メニューが閉じるまで戻らない
            MenuPresenter.present(entries(), from: anchor, trailing: trailing, isUnshared: isUnshared)
            isPresenting(false)
        } label: {
            label
        }
        .background(MenuAnchorView(anchor: anchor))
    }
}

/// 値と ⌃⌄ を並べたポップアップ（Aside の設定画面のセレクタ）
struct PopupPicker<Value: Hashable>: View {
    @Binding var selection: Value
    var options: [Value]
    var title: (Value) -> String
    var symbol: ((Value) -> String?)? = nil
    var minWidth: CGFloat = 0

    var body: some View {
        MenuButton(entries: {
            options.map { option in
                .item(title(option), symbol: symbol?(option) ?? nil, checked: option == selection) { selection = option }
            }
        }) {
            HStack(spacing: 8) {
                if let s = symbol?(selection) ?? nil {
                    Image(systemName: s).font(.system(size: 12)).foregroundStyle(Palette.textSecondary)
                }
                Text(title(selection)).lineLimit(1)
                Spacer(minLength: 2)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Palette.textSecondary)
            }
            .frame(minWidth: minWidth)
        }
        .buttonStyle(.aside(.field))
        .fixedSize()
    }
}

// MARK: - 入力

struct AsideSwitch: View {
    @Binding var isOn: Bool
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        // 音声バーの左の丸と同じく、オンは白黒を反転させる（色は使わない）
        Capsule()
            .fill(isOn ? Palette.inverse : Color.dynamic(0xd3d7dd, 0x3a3d43))
            .frame(width: 34, height: 20)
            .overlay(alignment: isOn ? .trailing : .leading) {
                Circle()
                    .fill(isOn ? Palette.inverseText : Color.white)
                    .shadow(color: .black.opacity(0.2), radius: 1.5, y: 1)
                    .padding(2)
            }
            .contentShape(Capsule())
            .onTapGesture {
                guard isEnabled else { return }
                withMotion(.slide) { isOn.toggle() }
            }
            .opacity(isEnabled ? 1 : 0.45)
            .accessibilityElement()
            .accessibilityAddTraits(.isButton)
            .accessibilityValue(isOn ? t("オン", "On") : t("オフ", "Off"))
            .accessibilityAction { isOn.toggle() }
    }
}

struct FieldChrome: ViewModifier {
    var focused: Bool
    var height: CGFloat = 30

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        content
            .textFieldStyle(.plain)
            .focusEffectDisabled()
            .font(.ui(13))
            .foregroundStyle(Palette.text)
            .padding(.horizontal, 10)
            .frame(height: height)
            .background(shape.fill(Palette.control))
            .overlay(shape.strokeBorder(focused ? Palette.inverse.opacity(0.6) : Palette.controlBorder, lineWidth: 1))
            .background(
                RoundedRectangle(cornerRadius: 10.5, style: .continuous)
                    .stroke(Palette.inverse.opacity(focused ? 0.1 : 0), lineWidth: 3)
                    .padding(-1.5)
            )
            .motion(.hover, value: focused)
    }
}

struct AsideTextField: View {
    var placeholder: String
    @Binding var text: String
    var secure = false
    var onSubmit: () -> Void = {}
    @FocusState private var focused: Bool

    var body: some View {
        Group {
            if secure {
                SecureField("", text: $text, prompt: Text(placeholder).foregroundStyle(Palette.textTertiary))
            } else {
                TextField("", text: $text, prompt: Text(placeholder).foregroundStyle(Palette.textTertiary))
            }
        }
        .focused($focused)
        .onSubmit(onSubmit)
        .modifier(FieldChrome(focused: focused))
    }
}

/// 複数行の入力欄
struct AsideTextEditor: View {
    @Binding var text: String
    var minHeight: CGFloat = 90
    /// 出てきたときにカーソルを入れる
    var autofocus = false
    @FocusState private var focused: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        TextEditor(text: $text)
            .font(.ui(13.5))
            .foregroundStyle(Palette.text)
            .scrollContentBackground(.hidden)
            .focused($focused)
            .focusEffectDisabled()
            .onAppear { if autofocus { focused = true } }
            .padding(.horizontal, 6)
            .padding(.vertical, 8)
            .frame(minHeight: minHeight)
            .background(shape.fill(Palette.control))
            .overlay(shape.strokeBorder(focused ? Palette.inverse.opacity(0.6) : Palette.controlBorder, lineWidth: 1))
            .background(
                RoundedRectangle(cornerRadius: 12.5, style: .continuous)
                    .stroke(Palette.inverse.opacity(focused ? 0.1 : 0), lineWidth: 3)
                    .padding(-1.5)
            )
            .motion(.hover, value: focused)
    }
}

struct SearchField: View {
    var placeholder: String
    @Binding var text: String
    var shortcut: [String] = []
    var focus: FocusState<Bool>.Binding

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Palette.textSecondary)
            TextField("", text: $text, prompt: Text(placeholder).foregroundStyle(Palette.textSecondary))
                .focused(focus)
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 12)).foregroundStyle(Palette.textTertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(t("検索語を消す", "Clear search"))
            } else if !shortcut.isEmpty && !focus.wrappedValue {
                HStack(spacing: 3) { ForEach(shortcut, id: \.self) { KeyCap(text: $0, compact: true) } }
            }
        }
        .modifier(FieldChrome(focused: focus.wrappedValue, height: 32))
    }
}

/// タブに付ける、小さな丸の印
struct SegmentMark {
    var color: Color
    /// VoiceOver で読む文
    var label: String
}

/// スライドする選択インジケータ付きのセグメント
struct SegmentedControl<Value: Hashable>: View {
    @Binding var selection: Value
    var options: [Value]
    var title: (Value) -> String
    var symbol: ((Value) -> String)? = nil
    var iconOnly = false
    var mark: (Value) -> SegmentMark? = { _ in nil }
    @Namespace private var namespace

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.self) { option in
                let selected = option == selection
                Button {
                    withMotion(.slide) { selection = option }
                } label: {
                    HStack(spacing: 5) {
                        if let symbol { Image(systemName: symbol(option)).font(.system(size: 11.5, weight: .medium)) }
                        if !iconOnly { Text(title(option)) }
                        if let mark = mark(option) { Circle().fill(mark.color).frame(width: 6, height: 6).accessibilityLabel(mark.label) }
                    }
                    .font(.ui(12.5, selected ? .medium : .regular))
                    .foregroundStyle(selected ? Palette.text : Palette.textSecondary)
                    .padding(.horizontal, iconOnly ? 0 : 11)
                    .frame(width: iconOnly ? 26 : nil, height: 24)
                    .background {
                        if selected {
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(Palette.thumb)
                                .shadow(color: .black.opacity(0.1), radius: 1, y: 0.5)
                                .matchedGeometryEffect(id: "thumb", in: namespace)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(title(option))
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Palette.track))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Palette.cardBorder))
    }
}

// MARK: - 小物

struct KeyCap: View {
    var text: String
    var compact = false

    var body: some View {
        Text(text)
            .font(.system(size: compact ? 10.5 : 11, weight: .medium))
            .foregroundStyle(Palette.textSecondary)
            .padding(.horizontal, compact ? 4 : 6)
            .frame(minWidth: compact ? 18 : 22, minHeight: compact ? 18 : 22)
            .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Palette.control))
            .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(Palette.controlBorder))
            .shadow(color: .black.opacity(0.05), radius: 0, y: 1)
    }
}

struct ShortcutKeys: View {
    var shortcut: Shortcut
    var compact = false

    var body: some View {
        HStack(spacing: 3) {
            ForEach(Array(shortcut.display.components(separatedBy: " + ").enumerated()), id: \.offset) { _, part in
                KeyCap(text: part, compact: compact)
            }
        }
    }
}

struct Badge: View {
    enum Tone { case accent, neutral, success, warning, danger }
    var text: String
    var tone: Tone = .accent
    var symbol: String? = nil

    var body: some View {
        HStack(spacing: 4) {
            if let symbol { Image(systemName: symbol).font(.system(size: 9, weight: .bold)) }
            Text(text)
        }
        .font(.ui(11, .medium))
        .foregroundStyle(color)
        .padding(.horizontal, 7)
        .frame(height: 19)
        .background(Capsule().fill(tone == .neutral ? Palette.hover : color.opacity(0.12)))
    }

    private var color: Color {
        switch tone {
        case .accent: return Palette.accent
        case .neutral: return Palette.textSecondary
        case .success: return Palette.success
        case .warning: return Palette.warning
        case .danger: return Palette.danger
        }
    }
}

/// 角丸の四角に入ったアイコン（ヘルプセンターのカードと同じ）
struct IconTile: View {
    var symbol: String
    var tint: Color = Palette.accent
    var size: CGFloat = 30

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
        Image(systemName: symbol)
            .font(.system(size: size * 0.44, weight: .medium))
            .foregroundStyle(tint)
            .frame(width: size, height: size)
            .background(shape.fill(tint.opacity(0.1)))
            .overlay(shape.strokeBorder(tint.opacity(0.16)))
    }
}

/// 白黒を反転した丸に記号だけを置いたアイコン。音声バーの左の丸と同じ作りで、色は使わない。
struct SymbolBadge: View {
    var symbol: String
    var size: CGFloat = 28

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.52, weight: .semibold))
            .foregroundStyle(Palette.inverseText)
            .frame(width: size, height: size)
            .background(Circle().fill(Palette.inverse))
    }
}

struct ProgressBar: View {
    var value: Double
    var tint: Color = Palette.inverse

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Palette.meter)
                Capsule()
                    .fill(LinearGradient(colors: [tint.opacity(0.75), tint], startPoint: .leading, endPoint: .trailing))
                    .frame(width: max(6, geo.size.width * min(max(value, 0), 1)))
            }
        }
        .frame(height: 6)
        .motion(.grow, value: value)
    }
}

// MARK: - レイアウト

/// 1 ページ分のスクロール領域。上下の端はフェードさせる。
/// ⌘K の窓から設定の項目を選んで来たときは、その行まで進めて一瞬だけ色を付ける
struct Page<Content: View>: View {
    /// 上に固定の見出しを置く画面では、空きを狭くする
    var top: CGFloat = 46
    /// 下の端を、なめらかに消す高さ
    var fade: CGFloat = 40
    @ViewBuilder var content: Content
    @Environment(\.pageTarget) private var target
    @State private var highlighted: AnyHashable?

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 22) { content }
                    .frame(maxWidth: Metrics.contentWidth, alignment: .leading)
                    .padding(.horizontal, 44)
                    .padding(.top, top)
                    .padding(.bottom, 72)
                    .frame(maxWidth: .infinity)
            }
            .environment(\.highlightedAnchor, highlighted)
            .environment(\.pageProxy, proxy)
            .task(id: target) {
                guard let target, let anchor = target.anchor else { return }
                await reveal(anchor, inLongList: target.isInLongList, with: proxy)
                // 見せ終わる前に取り消されたら、行き先は残す（同じ画面が作り直されたときに見せ直せるように）
                if !Task.isCancelled { Navigation.shared.finish(target) }
            }
        }
        .mask(EdgeFade(bottom: fade))
        // タイトルバーの安全領域に接していると、macOS 26 はスクロールビューをツールバーの下まで伸ばし、
        // トップバーのボタンへのクリックを奪う。1pt 離して伸ばさないようにする。
        .padding(.top, 1)
    }

    private func reveal(_ anchor: AnyHashable, inLongList: Bool, with proxy: ScrollViewProxy) async {
        // 画面を切り替えた直後は、まだ行が並んでいない
        try? await Task.sleep(for: .milliseconds(80))
        guard !Task.isCancelled else { return }
        highlighted = anchor
        if inLongList {
            // 離れた行は位置を見積もって進むので、1 回では行き過ぎたり届かなかったりする。
            // 動かさずに飛び、周りの行が並ぶたびに合わせ直す
            for _ in 0..<5 {
                proxy.scrollTo(anchor, anchor: .center)
                try? await Task.sleep(for: .milliseconds(70))
                guard !Task.isCancelled else { break }
            }
        } else {
            withMotion(.page) { proxy.scrollTo(anchor, anchor: .center) }
        }
        try? await Task.sleep(for: .milliseconds(1500))
        if highlighted == anchor { highlighted = nil }
    }
}

extension EnvironmentValues {
    /// ⌘K の窓などから指定された、この画面で見せる場所
    @Entry var pageTarget: PageTarget? = nil
    /// いま色を付けている行
    @Entry var highlightedAnchor: AnyHashable? = nil
    /// 画面の中の部品が、自分の行を見せるためのもの（検索など）
    @Entry var pageProxy: ScrollViewProxy? = nil
}

private struct PageAnchorModifier: ViewModifier {
    var anchor: AnyHashable
    /// 行の外に広げる幅（カードの外に置く見出し用）
    var outset: CGFloat
    var corners = RectangleCornerRadii()
    @Environment(\.highlightedAnchor) private var highlighted

    func body(content: Content) -> some View {
        // id を外に出すと、SettingsGroup が行を並べるときの id と混ざる。入れ物で包んで中に留める
        ZStack { content.id(anchor) }
            .background {
                UnevenRoundedRectangle(cornerRadii: outset > 0 ? .init(topLeading: 8, bottomLeading: 8, bottomTrailing: 8, topTrailing: 8) : corners, style: .continuous)
                    .fill(Palette.selection)
                    .padding(-outset)
                    .opacity(highlighted == anchor ? 1 : 0)
                    .motion(.fade, value: highlighted == anchor)
            }
    }
}

/// 画面に出ている設定の行（true）と小見出し（false）。候補と食い違っていないかをテストで確かめる
struct SettingAnchorsKey: PreferenceKey {
    static let defaultValue: [String: Bool] = [:]
    static func reduce(value: inout [String: Bool], nextValue: () -> [String: Bool]) {
        value.merge(nextValue()) { $0 || $1 }
    }
}

private struct SettingAnchorModifier: ViewModifier {
    var title: String
    var isRow: Bool
    var outset: CGFloat
    @Environment(\.settingScope) private var scope

    func body(content: Content) -> some View {
        let anchor = SettingScope.anchor(title, in: scope)
        content
            .pageAnchor(anchor, outset: outset)
            .transformPreference(SettingAnchorsKey.self) { $0[anchor] = isRow }
    }
}

extension EnvironmentValues {
    /// 同じ見出しの行を見分けるための、まとまりの名前
    @Entry var settingScope: SettingScope? = nil
}

extension View {
    /// ⌘K の窓から移ってこられる設定の行（isRow が false なら小見出し）にする
    func settingAnchor(_ title: String, isRow: Bool = true, outset: CGFloat = 0) -> some View {
        modifier(SettingAnchorModifier(title: title, isRow: isRow, outset: outset))
    }

    /// ⌘K の窓から移ってこられる場所にする
    func pageAnchor(_ anchor: some Hashable, outset: CGFloat = 0) -> some View {
        modifier(PageAnchorModifier(anchor: AnyHashable(anchor), outset: outset))
    }
}

/// 数の多い一覧で、行を 1 つずつ描きながら角丸のカードに見せる背景（SettingsGroup は全部の行を一度に作る）
private struct CardRowModifier: ViewModifier {
    var anchor: AnyHashable
    var first: Bool
    var last: Bool
    @State private var hovering = false

    func body(content: Content) -> some View {
        let top = first ? Metrics.cardRadius : 0, bottom = last ? Metrics.cardRadius : 0
        let corners = RectangleCornerRadii(topLeading: top, bottomLeading: bottom, bottomTrailing: bottom, topTrailing: top)
        let shape = UnevenRoundedRectangle(cornerRadii: corners, style: .continuous)
        content
            .modifier(PageAnchorModifier(anchor: anchor, outset: 0, corners: corners))
            .overlay(alignment: .top) { if !first { Rectangle().fill(Palette.divider).frame(height: 1) } }
            // clipShape で切り抜かない。上下で丸みが違う形だと、中の層のある記号（sparkles など）が白く描かれることがある
            .background(shape.fill(Palette.hover.opacity(hovering ? 0.6 : 0)))
            .background(shape.fill(Palette.card))
            .onHover { hovering = $0 }
            .motion(.hover, value: hovering)
    }
}

extension View {
    /// anchor は ⌘K の窓から移ってくるときの目印
    func cardRow(_ anchor: some Hashable, first: Bool, last: Bool) -> some View {
        modifier(CardRowModifier(anchor: AnyHashable(anchor), first: first, last: last))
    }
}

/// 左から並べ、入りきらなければ次の行に送る
struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(subviews, width: proposal.width ?? .infinity).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, frame) in zip(subviews, arrange(subviews, width: bounds.width).frames) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), proposal: ProposedViewSize(frame.size))
        }
    }

    private func arrange(_ subviews: Subviews, width: CGFloat) -> (size: CGSize, frames: [CGRect]) {
        var frames: [CGRect] = []
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, used: CGFloat = 0
        for subview in subviews {
            var size = subview.sizeThatFits(.unspecified)
            if size.width > width { size = subview.sizeThatFits(ProposedViewSize(width: width, height: nil)) }
            if x > 0, x + size.width > width {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            frames.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
            x += size.width + spacing
            used = max(used, x - spacing)
            rowHeight = max(rowHeight, size.height)
        }
        return (CGSize(width: used, height: y + rowHeight), frames)
    }
}

struct EdgeFade: View {
    var top: CGFloat = 14
    var bottom: CGFloat = 40

    var body: some View {
        VStack(spacing: 0) {
            LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom).frame(height: top)
            Rectangle().fill(.black)
            LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: bottom)
        }
    }
}

struct PageHeader<Trailing: View>: View {
    var eyebrow: String?
    var title: String
    var subtitle: String?
    @ViewBuilder var trailing: Trailing

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let eyebrow {
                Text(eyebrow)
                    .font(.ui(12.5, .medium))
                    .foregroundStyle(Palette.textSecondary)
                    .padding(.bottom, 10)
            }
            HStack(alignment: .center, spacing: 12) {
                Text(title)
                    .font(.ui(30))
                    .tracking(-0.4)
                    .foregroundStyle(Palette.text)
                Spacer(minLength: 0)
                trailing
            }
            if let subtitle {
                Text(subtitle)
                    .font(.ui(14))
                    .foregroundStyle(Palette.textSecondary)
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 10)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.bottom, 6)
    }
}

extension PageHeader where Trailing == EmptyView {
    init(eyebrow: String? = nil, title: String, subtitle: String? = nil) {
        self.init(eyebrow: eyebrow, title: title, subtitle: subtitle) { EmptyView() }
    }
}

extension Text {
    /// 地球儀キーの 🌐 を、絵文字ではなくキーの刻印と同じ線の記号で描く
    init(keyTitle: String) {
        let parts = keyTitle.components(separatedBy: "🌐")
        self = parts.dropFirst().reduce(Text(verbatim: parts[0])) { Text("\($0)\(Image(systemName: "globe"))\(Text(verbatim: $1))") }
    }
}

/// カードの外に置く小見出し（設定画面の「Tabs」など）
struct SectionLabel<Trailing: View>: View {
    var title: String
    var subtitle: String?
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(alignment: .lastTextBaseline, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(keyTitle: title).font(.ui(14, .medium)).foregroundStyle(Palette.textSecondary)
                if let subtitle {
                    Text(subtitle)
                        .font(.ui(12.5))
                        .foregroundStyle(Palette.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
            trailing
        }
        .settingAnchor(title, isRow: false, outset: 6)
        .padding(.leading, 16)
        .padding(.trailing, 4)
        .padding(.top, 10)
        .padding(.bottom, -10)
    }
}

extension SectionLabel where Trailing == EmptyView {
    init(_ title: String, subtitle: String? = nil) {
        self.init(title: title, subtitle: subtitle) { EmptyView() }
    }
}

/// 行を区切り線でつなげた角丸のカード
struct SettingsGroup<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous)
        VStack(spacing: 0) {
            Group(subviews: content) { subviews in
                ForEach(subviews) { subview in
                    if subview.id != subviews.first?.id {
                        Rectangle().fill(Palette.divider).frame(height: 1)
                    }
                    subview
                }
            }
        }
        .background(shape.fill(Palette.card))
        .clipShape(shape)
    }
}

struct SettingRow<Trailing: View>: View {
    var title: String
    var subtitle: String?
    var symbol: String?
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 14))
                    .foregroundStyle(Palette.textSecondary)
                    .frame(width: 20)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(keyTitle: title)
                    .font(.ui(13.5, .medium))
                    .foregroundStyle(Palette.text)
                if let subtitle {
                    Text(subtitle)
                        .font(.ui(12.5))
                        .foregroundStyle(Palette.textSecondary)
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            trailing
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(minHeight: 56)
        .settingAnchor(title)
    }
}

extension SettingRow where Trailing == EmptyView {
    init(title: String, subtitle: String? = nil, symbol: String? = nil) {
        self.init(title: title, subtitle: subtitle, symbol: symbol) { EmptyView() }
    }
}

struct ToggleRow: View {
    var title: String
    var subtitle: String?
    @Binding var isOn: Bool

    var body: some View {
        SettingRow(title: title, subtitle: subtitle) { AsideSwitch(isOn: $isOn).accessibilityLabel(title) }
    }
}

/// 押すと別の画面か窓が開く、1 行のカード。右の端に、することと矢印を置く
struct LinkRow<Label: View>: View {
    var action: String
    var open: () -> Void
    @ViewBuilder var label: Label

    var body: some View {
        Button(action: open) {
            HStack(spacing: 12) {
                label.frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 6) {
                    Text(action).font(.ui(13, .medium)).foregroundStyle(Palette.text)
                    Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(Palette.textTertiary).accessibilityHidden(true)
                }
                .fixedSize()
            }
            .font(.ui(13))
            .multilineTextAlignment(.leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .cardRow("link", first: true, last: true)
    }
}

/// 自由な中身を行と同じ余白で並べる
struct RowContent<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 10) { content }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 13)
    }
}

/// カードの外に置く注記
struct Footnote: View {
    var text: String
    var symbol: String? = nil

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if let symbol { Image(systemName: symbol).font(.system(size: 11)) }
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
        .font(.ui(12))
        .foregroundStyle(Palette.textTertiary)
        .lineSpacing(2)
        .padding(.horizontal, 16)
        .padding(.top, -10)
    }
}

/// 汎用のカード
struct CardBox<Content: View>: View {
    var padding: CGFloat = 18
    @ViewBuilder var content: Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous)
        VStack(alignment: .leading, spacing: 12) { content }
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(shape.fill(Palette.card))
    }
}

/// 警告や案内を出す帯。音声バーのエラー・完了と同じく、色は使わず左の白黒の丸に記号（「!」「✓」）を置く。
struct Callout<Trailing: View>: View {
    var symbol: String
    var text: String
    @ViewBuilder var trailing: Trailing

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        HStack(spacing: 10) {
            SymbolBadge(symbol: symbol, size: 20)
            Text(text).font(.ui(13)).foregroundStyle(Palette.text).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            trailing
        }
        .padding(.leading, 11)
        .padding(.trailing, 14)
        .padding(.vertical, 10)
        .background(shape.fill(Palette.card))
    }
}

struct EmptyStateView: View {
    var symbol: String
    var title: String
    var message: String

    var body: some View {
        VStack(spacing: 12) {
            IconTile(symbol: symbol, tint: Palette.textSecondary, size: 44)
            Text(title).font(.ui(15, .medium)).foregroundStyle(Palette.text)
            Text(message)
                .font(.ui(13))
                .foregroundStyle(Palette.textSecondary)
                .multilineTextAlignment(.center)
                .lineSpacing(2)
                .frame(maxWidth: 340)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 56)
        .background(
            RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous)
                .strokeBorder(Palette.divider, style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
        )
    }
}

/// シートの共通レイアウト（タイトル・説明・本文・ボタン）
struct SheetLayout<Content: View, Buttons: View>: View {
    var title: String
    var subtitle: String?
    var width: CGFloat = 480
    @ViewBuilder var content: Content
    @ViewBuilder var buttons: Buttons

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                Text(title).font(.ui(22)).tracking(-0.3).foregroundStyle(Palette.text)
                if let subtitle {
                    Text(subtitle)
                        .font(.ui(13))
                        .foregroundStyle(Palette.textSecondary)
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.bottom, 18)
            VStack(alignment: .leading, spacing: 14) { content }
            HStack(spacing: 8) { buttons }
                .padding(.top, 22)
        }
        .padding(26)
        .frame(width: width)
        .background(Palette.panel)
    }
}

/// フォーム内の小さなラベル
struct FieldLabel: View {
    var text: String
    var body: some View {
        Text(text).font(.ui(12.5, .medium)).foregroundStyle(Palette.textSecondary)
    }
}

/// アプリのアイコン。履歴の行ごとに引くと重いので覚えておく。
@MainActor
enum AppIconCache {
    /// 見つからなかったことも覚える（消したアプリの行を描くたびに探さない）
    private static var icons: [String: NSImage?] = [:]

    static func icon(_ bundleID: String) -> NSImage? {
        if let icon = icons[bundleID] { return icon }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            icons[bundleID] = .some(nil)
            return nil
        }
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        icons[bundleID] = icon
        return icon
    }
}

struct AppIcon: View {
    var bundleID: String
    var size: CGFloat = 28

    var body: some View {
        if let icon = AppIconCache.icon(bundleID) {
            Image(nsImage: icon)
                .resizable()
                .interpolation(.high)
                .frame(width: size, height: size)
        } else {
            IconTile(symbol: "app", tint: Palette.textSecondary, size: size)
        }
    }
}

/// 日付の書き方（ホーム・履歴・⌘K の窓で共通）。今日・昨日か、「12月22日(火)」「Tue, Dec 22」。今年でなければ年を付ける
func dayText(_ date: Date, english: Bool = L10n.current == .en, now: Date = Date(), calendar: Calendar = .current) -> String {
    if calendar.isDate(date, inSameDayAs: now) { return english ? "Today" : "今日" }
    if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
        return english ? "Yesterday" : "昨日"
    }
    let f = DateFormatter()
    f.locale = Locale(identifier: english ? "en_US" : "ja_JP")
    f.calendar = calendar
    f.timeZone = calendar.timeZone
    let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: now)
    f.setLocalizedDateFormatFromTemplate(sameYear ? "MMMdEEE" : "yMMMdEEE")
    return f.string(from: date)
}

/// 時刻の書き方。どの画面でも 24 時間で「23:30」と書く
func clockTime(_ date: Date, calendar: Calendar = .current) -> String {
    let c = calendar.dateComponents([.hour, .minute], from: date)
    return String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
}

/// 日付と時刻（ホーム・⌘K の窓・レポート）
func relativeDate(_ date: Date, english: Bool = L10n.current == .en, now: Date = Date(), calendar: Calendar = .current) -> String {
    dayText(date, english: english, now: now, calendar: calendar) + (english ? ", " : " ") + clockTime(date, calendar: calendar)
}
