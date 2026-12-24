import Foundation

/// T3 Code（Claude Code や Codex を動かすデスクトップアプリ）の入力欄の決まり。
/// 0.1.18-nightly.20261223.6656 のアプリと、同じ版の公開ソース（github.com/pingdotgg/t3code）で確かめた。
enum T3Code {
    /// 安定版と Nightly は同じ ID。開発版は後ろに「.dev.〜」が付くので、先頭一致で比べる
    static let bundleID = "com.t3tools.t3code"

    /// Claude Code と Codex のどちらを選んでいても、T3 Code が受け付けるコマンド。片方だけのものとスキルは、
    /// 開いているスレッドのエージェントが分かったときに足す（T3Thread.swift）。秘密の値を入れる欄を開く /secret は候補にしない
    static let commands = ["btw", "clear", "compact", "fork", "goal", "model", "side", "usage-limits"]

    /// 入力欄に入れるコマンド。カーソルの直前の語が「/」や「$」で始まると候補の一覧が開き、Enter は送信ではなく候補の選択になる。
    /// 後ろに空白を足すと一覧は閉じるので、利用者が Enter を押せば送れる（送るときに T3 Code が前後の空白を除く）。
    /// /model だけは送る文ではなく、一覧から選ぶとモデルの選択が開くので、空白を足さない
    static func textToInsert(_ command: String) -> String { command == "/model" ? command : command + " " }
}
