import AppKit
import ApplicationServices

/// T3 Code（Claude Code や Codex を動かすデスクトップアプリ）の入力欄の決まり。
/// 0.1.18-nightly.20261223.6656 のアプリと、同じ版の公開ソース（github.com/pingdotgg/t3code）で確かめた。
enum T3Code {
    /// 安定版と Nightly は同じ ID。開発版は後ろに「.dev.〜」が付くので、先頭一致で比べる
    static let bundleID = "com.t3tools.t3code"

    /// Claude Code と Codex のどちらを選んでいても、T3 Code が受け付けるコマンド。どちらを選んでいるかは確かに読めないので、
    /// 片方だけのもの（/context・/feedback）、スキル、秘密の値を入れる欄を開く /secret は候補にしない
    static let commands = ["btw", "clear", "compact", "fork", "goal", "model", "side", "usage-limits"]

    /// 入力欄に入れる文字列。カーソルの直前の語が「/」「@」「$」「#」「:」で始まると候補の一覧が開き、Enter は送信ではなく
    /// 候補の選択になる。後ろに空白を足すと一覧は閉じる（送るときに T3 Code が前後の空白を除く）。
    /// /model だけは送る文ではなく、一覧から選ぶとモデルの選択が開くので、空白を足さない
    static func textToInsert(_ text: String, isCommand: Bool, submit: Bool) -> String {
        if isCommand { return text == "/model" ? text : text + " " }
        guard submit, let last = text.last, !last.isWhitespace else { return text }
        // 全角の句読点の後（、@src）や $ 以外の通貨記号からも始まるので、最後の空白より後ろに記号があるかだけを見る
        let word = text.reversed().prefix { !$0.isWhitespace }
        let opensMenu = word.contains { "/@#:".contains($0) || $0.unicodeScalars.contains { $0.properties.generalCategory == .currencySymbol } }
        return opensMenu ? text + " " : text
    }

    /// フォーカス中の要素のクラスから、メッセージの入力欄か（Enter を押してよいか）を決める。中の端末で押すと文がコマンドとして実行され、
    /// ボタンやダイアログで押すとそれが決まってしまうので、入力欄だと確かめられたときだけ true にする。読めなければ nil を渡す
    static func isComposer(classes: [String]?) -> Bool {
        classes?.contains("composer-tiptap") == true
    }

    /// 入力欄にフォーカスがあるか。応答が遅くて一時的に読めないことがあるので、読めなければ少し待って読み直す
    @MainActor
    static func isComposerFocused(reading classes: () -> [String]?) async -> Bool {
        for attempt in 0..<4 {
            if attempt > 0 { try? await Task.sleep(for: .milliseconds(50)) }
            guard !Task.isCancelled else { return false }
            if let found = classes() { return isComposer(classes: found) }
        }
        return false
    }

    /// 前面の T3 Code でフォーカス中の要素のクラス。読めなければ nil、別のアプリに移っていたら空。
    /// 値・ラベル・タイトルには会話が入っているので読まない
    @MainActor
    static func focusedClasses() -> [String]? {
        guard CodingAgent.app(NSWorkspace.shared.frontmostApplication?.bundleIdentifier) == .t3Code else { return [] }
        guard let element = TextInserter.focusedElement() else { return nil }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, "AXDOMClassList" as CFString, &value) == .success else { return nil }
        return value as? [String]
    }
}
