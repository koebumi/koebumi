import Combine
import Foundation

struct HistoryItem: Codable, Identifiable, Equatable {
    enum Status: String, Codable { case success, failed }
    /// 回答が最後まで届かなかった理由
    enum Cutoff: String, Codable {
        /// 自分で止めた
        case stopped
        /// 通信が切れた、長さの上限に達したなど
        case cut

        var title: String {
            switch self {
            case .stopped: return t("途中で止めた回答", "Stopped early")
            case .cut: return t("途中で切れた回答", "Cut off")
            }
        }
    }

    var id = UUID()
    var date = Date()
    var mode: Mode
    var status: Status = .success
    var rawTranscript: String = ""
    var output: String = ""
    /// AI を通さずに整えた文。AI の整形が output と違ったときだけ残す（履歴で AI が変えたところを見せる）
    var plainOutput: String?
    var errorMessage: String?
    var appName: String = ""
    var appBundleID: String?
    var category: AppCategory = .other
    var duration: TimeInterval = 0
    var wordCount: Int = 0
    var language: String?
    var targetLanguage: String?
    var selectedText: String?
    var askAction: String?  // answer / replace / insert / open_url
    /// 途中で終わった回答なら、その理由。output は届いた分
    var cutoff: Cutoff?
    /// 続けて質問したときの、1 つ前の質問の履歴
    var previousID: UUID?
    /// 質問した AI の送信先。前の版の履歴にはない
    var destination: AskDestination?
    var audioFile: String?
    var feedback: String?

    var audioURL: URL? { audioFile.map { Storage.audioDir.appendingPathComponent($0) } }
}

enum HistoryFilter: String, CaseIterable, Identifiable {
    case all, dictations, ask
    var id: String { rawValue }
    var title: String {
        switch self {
        case .all: return t("すべて", "All")
        case .dictations: return t("ディクテーション", "Dictations")
        case .ask: return "Ask anything"
        }
    }

    func includes(_ item: HistoryItem) -> Bool {
        switch self {
        case .all: return true
        case .dictations: return item.mode != .ask
        case .ask: return item.mode == .ask
        }
    }
}

/// 履歴はこの Mac の中だけに保存する。保存期間を過ぎたものは音声ごと削除する。
@MainActor
final class HistoryStore: ObservableObject {
    static let shared = HistoryStore()
    private static let fileName = "history.json"

    @Published private(set) var items: [HistoryItem] = [] { didSet { revision += 1 } }
    /// 履歴が変わるたびに増える。数千件の配列を比べずに、変わったことを見分ける
    private(set) var revision = 0
    /// false ならファイルに書かない（`--snapshot` の見本）
    private let persists: Bool

    private init() {
        persists = true
        items = Storage.load([HistoryItem].self, from: Self.fileName) ?? []
    }

    /// `--snapshot` で見本を表示するとき用
    init(preview: [HistoryItem]) {
        persists = false
        items = preview
    }

    func add(_ item: HistoryItem, retention: Retention) {
        guard retention != .never else {
            if let url = item.audioURL { try? FileManager.default.removeItem(at: url) }
            return
        }
        items.insert(item, at: 0)
        save()
    }

    func update(_ item: HistoryItem) {
        guard let i = items.firstIndex(where: { $0.id == item.id }) else { return }
        items[i] = item
        save()
    }

    func delete(_ item: HistoryItem) {
        if let url = item.audioURL { try? FileManager.default.removeItem(at: url) }
        items.removeAll { $0.id == item.id }
        save()
    }

    func deleteAll() {
        for item in items {
            if let url = item.audioURL { try? FileManager.default.removeItem(at: url) }
        }
        items = []
        save()
    }

    func prune(retention: Retention, now: Date = Date()) {
        guard let interval = retention.interval else { return }
        let cutoff = now.addingTimeInterval(-interval)
        let expired = items.filter { $0.date < cutoff }
        guard !expired.isEmpty else { return }
        for item in expired {
            if let url = item.audioURL { try? FileManager.default.removeItem(at: url) }
        }
        items.removeAll { $0.date < cutoff }
        save()
    }

    var lastOutput: String? {
        // 途中で止めた回答は、書きかけなので貼り付けない
        items.first { $0.status == .success && !$0.output.isEmpty && $0.cutoff == nil }?.output
    }

    /// 続けて質問した item の、前のやり取り（古い順）。途中の履歴が消えていて、たどりきれなければ nil
    func conversation(before item: HistoryItem) -> [AskTurn]? {
        var turns: [AskTurn] = []
        var next = item.previousID
        while let id = next {
            // 件数を超えてたどるのは、つながりが輪になっているときだけ
            guard turns.count < items.count, let found = items.first(where: { $0.id == id }) else { return nil }
            turns.append(AskTurn(question: found.rawTranscript, answer: found.output, selection: found.selectedText,
                                 destination: found.destination, isPartial: found.cutoff != nil))
            next = found.previousID
        }
        return turns.reversed()
    }

    /// 文を入力できた履歴を、新しい順に返す
    func recentOutputs(_ count: Int) -> [HistoryItem] {
        Array(items.lazy.filter { $0.status == .success && !$0.output.isEmpty }.prefix(count))
    }

    private func save() {
        guard persists else { return }
        Storage.save(items, to: Self.fileName)
    }

    nonisolated static func saveAudio(_ audio: RecordedAudio, id: UUID) -> String? {
        let name = "\(id.uuidString).wav"
        do {
            try WAV.encode(audio).write(to: Storage.audioDir.appendingPathComponent(name), options: .atomic)
            return name
        } catch {
            return nil
        }
    }
}
