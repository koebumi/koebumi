import Foundation
import ImageIO
import UniformTypeIdentifiers

extension MeetingFiles {
    /// 会議の画面を調べた記録を置くフォルダ
    static let window = "window"
    /// 報告の番号（C12 など）と、元の名前の表。Mac の中で見るためのもので、報告には出さない
    static let names = "names.tsv"
    static let events = "events.jsonl", microphoneLevels = "mic.levels", systemLevels = "system.levels"

    static func window(in folder: URL) -> URL { folder.appendingPathComponent(window, isDirectory: true) }

    /// 会議のフォルダを消す前に呼ぶ。消している間に新しい画像が書かれると、フォルダを消し切れずに残ってしまう。
    /// 名前を変えると、書く側からは一度に見えなくなる
    static func detachWindow(in folder: URL) {
        let window = window(in: folder)
        guard FileManager.default.fileExists(atPath: window.path) else { return }
        try? FileManager.default.moveItem(at: window, to: folder.appendingPathComponent("deleted-\(UUID().uuidString)", isDirectory: true))
    }
}

/// 記録の 1 行。t は会議の始まりからの秒数で、録音のファイルの中の位置と同じ
struct ProbeEvent: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case start
        /// マイクを使っているアプリが増えた
        case apps
        /// 会議のウインドウを見つけたか、題名や種類が変わった
        case window
        case closed
        /// ページの中身を出してもらう頼み方が決まったか、変わった
        case access
        case add, change, remove
        /// 木を 1 回分読んだ
        case round
        case image
        /// 読めなかったか、撮れなかった
        case skip
        case stop
        /// ウインドウの様子（status）が変わった
        case status
    }

    /// 決まった語だけにする。文を入れると、報告に出せない
    enum Reason: String, Codable, CaseIterable, Sendable {
        case noAccessibility, noScreenCapture
        /// ウインドウの一覧に、撮るウインドウが見つからない
        case notListed
        case captureFailed
        case encodeFailed
        /// 撮影を頼んだまま、返ってこない
        case captureStuck
        /// ウインドウの一覧を頼んだまま、返ってこない
        case listStuck
        /// 会議の画面だと確かめる間に、返事がなかった
        case noAnswer
        /// 会議のウインドウの URL が、今は読めない
        case noAddress
        /// 会議の画面ではなくなった（ほかのタブに移った、通話が終わった）
        case notMeeting
        /// 会議のページの位置が読めないか、ウインドウの中にない
        case noArea
        /// 撮っている間に、ページかウインドウの位置か大きさが変わった
        case moved
        /// 木のウインドウから、撮るための番号を引けない
        case noWindowNumber
        /// 設定がないか、控えを書けないので、変えなかった
        case settingUnreadable, settingNotRemembered
        /// 変えた設定を戻せなかった。控えに残し、次の起動か録音で戻す
        case settingNotRestored
        case lowDisk, sizeLimit, writeFailed
        case timeLimit, recordingStopped
    }

    /// discardedTree と discardedImage は、読んだ後や撮った後に会議だと確かめられず、捨てたもの
    enum Part: String, Codable, Sendable { case tree, image, discardedTree, discardedImage }

    /// 会議だと 1 度分かったウインドウの、今の様子
    struct Status: Codable, Equatable, Sendable {
        enum State: String, Codable, CaseIterable, Sendable {
            case read
            /// 会議のウインドウだが、ページか、その中身が見つからない
            case empty
            /// 会議の画面かどうか、確かめられない
            case unknown
            /// 会議の画面ではない
            case away
        }
        var state: State
        /// 確かめられない理由
        var reason: Reason?
        /// アプリのウインドウの一覧にあるか。別のデスクトップにあるウインドウは、一覧に出ない
        var isListed = true
    }

    struct Window: Codable, Equatable, Sendable {
        var bundleID: String
        /// 会議かどうか分からなければ nil
        var kind: MeetingWindowKind?
        var reason: MeetingWindowRules.Reason?
        var title: String?
        var subrole: String?
        var width: Int
        var height: Int
    }

    var k: Kind
    var t: TimeInterval
    /// ウインドウの番号
    var w: Int?
    var window: Window?
    var status: Status?
    var apps: [String]?
    var bundleID: String?
    var level: ProbeAccess.Level?
    /// 頼み方が決まったか
    var isSettled: Bool?
    var id: Int?
    var parent: Int?
    var node: ProbeNode?
    var ids: [Int]?
    /// かかった時間（ミリ秒）
    var ms: Double?
    var count: Int?
    var isComplete: Bool?
    var isTruncated: Bool?
    var isBusy: Bool?
    var file: String?
    var width: Int?
    var height: Int?
    /// 画像に残した範囲の、ウインドウの中の位置。ウインドウ全体なら nil
    var area: ProbeRect?
    var isOnScreen: Bool?
    var part: Part?
    var reason: Reason?
    /// macOS のエラーの番号
    var code: Int?

    init(_ kind: Kind, at time: TimeInterval, window: Int? = nil) {
        k = kind
        // ミリ秒より細かい桁は要らない
        t = (time * 1000).rounded() / 1000
        w = window
    }

    init(_ change: ProbeTreeReader.Change, at time: TimeInterval, window: Int) {
        switch change {
        case .add(let id, let parent, let node):
            self.init(.add, at: time, window: window)
            (self.id, self.parent, self.node) = (id, parent, node)
        case .change(let id, let node):
            self.init(.change, at: time, window: window)
            (self.id, self.node) = (id, node)
        case .remove(let ids):
            self.init(.remove, at: time, window: window)
            self.ids = ids
        }
    }
}

/// 記録を書き足す。どのスレッドから呼んでもよい。1 度でも書けなければ、もう書かない
final class ProbeLog: @unchecked Sendable {
    private struct State {
        var file: FileHandle?
        var written = 0
        var isFull = false
    }

    let folder: URL
    /// 記録と画像を合わせた大きさの上限（バイト）
    private let limit: Int
    private let state: Locked<State>

    /// 会議のフォルダの中に作る。会議のフォルダがなければ（消されていれば）作らない
    init(meeting: URL, limit: Int) throws {
        folder = MeetingFiles.window(in: meeting)
        self.limit = limit
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let url = folder.appendingPathComponent(MeetingFiles.events)
        try Data().write(to: url)
        state = Locked(State(file: try FileHandle(forWritingTo: url)))
    }

    var isWritable: Bool { state.withLock { $0.file != nil } }
    var isFull: Bool { state.withLock { $0.isFull } }

    /// 上限を超える分は書かない。終わりの印（isLast）だけは、超えていても書く
    func append(_ events: [ProbeEvent], isLast: Bool = false) {
        guard !events.isEmpty else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        var data = Data()
        for event in events {
            guard let line = try? encoder.encode(event) else { continue }
            data.append(line)
            data.append(UInt8(ascii: "\n"))
        }
        state.withLock {
            $0.isFull = $0.isFull || $0.written + data.count > limit
            guard isLast || !$0.isFull else { return }
            do {
                try $0.file?.write(contentsOf: data)
                $0.written += data.count
            } catch {
                try? $0.file?.close()
                $0.file = nil
            }
        }
    }

    /// 画像を縮めずに書く。書けなければ false
    func write(_ image: CGImage, name: String) -> Bool {
        autoreleasepool {
            // 1 枚の大きさは、同じ見た目の JPEG の半分ほどになる
            guard let data = Self.encode(image) else { return false }
            let fits = state.withLock {
                $0.isFull = $0.isFull || $0.written + data.count > limit
                return !$0.isFull
            }
            guard fits else { return false }
            // 別の名前で書いてから移す（.atomic）と、消した会議のフォルダに残ることがある
            guard (try? data.write(to: folder.appendingPathComponent(name))) != nil else { return false }
            state.withLock { $0.written += data.count }
            return true
        }
    }

    static func encode(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.heic.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.7] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}

/// 録音の 10 ミリ秒ごとの大きさ（RMS）。録音を消した後も、印や枠と相手の声を比べられるように残す
enum ProbeLevels {
    static let hop = AudioFileReader.sampleRate / 100
    /// 調べる時間（最長 10 分）の少し先まであればよい
    static let maxHops = Int(MeetingWindowProbe.maxDuration + 10) * 100

    /// 録音を閉じた後か、消す前に呼ぶ。window/ がなければ何もしない。もう書いてあれば、書き直さない
    static func save(in folder: URL) {
        let window = MeetingFiles.window(in: folder)
        guard FileManager.default.fileExists(atPath: window.path) else { return }
        for (audio, name) in [(MeetingFiles.microphone, MeetingFiles.microphoneLevels), (MeetingFiles.system, MeetingFiles.systemLevels)] {
            let url = window.appendingPathComponent(name)
            guard !FileManager.default.fileExists(atPath: url.path), let levels = measure(folder.appendingPathComponent(audio)) else { continue }
            try? levels.map(\.bitPattern.littleEndian).withUnsafeBytes { Data($0) }.write(to: url, options: .atomic)
        }
    }

    /// 保存した大きさ。なければ、残っている録音から測る
    static func load(_ name: String, audio: String, in folder: URL) -> [Float]? {
        guard let data = try? Data(contentsOf: MeetingFiles.window(in: folder).appendingPathComponent(name)) else {
            return measure(folder.appendingPathComponent(audio))
        }
        return data.withUnsafeBytes { bytes in
            (0..<bytes.count / 4).map { Float(bitPattern: UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self))) }
        }
    }

    static func measure(_ url: URL) -> [Float]? {
        guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        var levels: [Float] = []
        // 1 回に 10 秒分
        while levels.count < maxHops, let data = try? file.read(upToCount: hop * 2 * 1000), data.count >= hop * 2 {
            data.withUnsafeBytes { bytes in
                for start in stride(from: 0, through: bytes.count - hop * 2, by: hop * 2) {
                    var sum: Float = 0
                    for i in 0..<hop {
                        let sample = Float(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: start + i * 2, as: Int16.self))) / Float(Int16.max)
                        sum += sample * sample
                    }
                    levels.append((sum / Float(hop)).squareRoot())
                }
            }
        }
        return levels
    }
}
