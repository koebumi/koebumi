import Foundation

extension CLI {
    /// 開発用: `--meeting-window-report <会議のフォルダ>`。会議の画面の記録（window/）から、何が読めたかをまとめて標準出力に出す。
    /// 出力はクラウドの AI に渡せるように、名前・題名・URL などの文を含まない。フォルダの場所や macOS のエラーの文も、利用者の名前が入ることがあるので出さない
    static func meetingWindowReport(_ args: [String]) -> Int32 {
        guard let i = args.firstIndex(of: "--meeting-window-report"), i + 1 < args.count else {
            print("usage: Koebumi --meeting-window-report <meeting folder>")
            return 2
        }
        guard let report = try? ProbeReport(URL(fileURLWithPath: args[i + 1], isDirectory: true)) else {
            print("ERROR: この会議には、画面の記録（window/events.jsonl）がありません")
            return 1
        }
        print(report.text(), terminator: "")
        return 0
    }
}
