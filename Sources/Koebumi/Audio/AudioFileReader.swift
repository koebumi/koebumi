import AVFoundation
import Foundation
import UniformTypeIdentifiers

/// 音声・動画ファイルを読めない理由
enum AudioFileError: LocalizedError, Equatable {
    case notFound
    case folder
    case unsupported(String)
    case damaged
    /// 入れ物（m4a など）は読めるが、中の音声の圧縮形式を読めない
    case undecodable
    case noAudio
    case protected
    case empty
    /// 途中まで読めたが、その先が壊れている
    case brokenAfter(TimeInterval)
    /// 途中で読めなくなった。ディスクが外れたときのように、やり直すと読めることがある
    case readFailed(TimeInterval)
    /// 書き起こしを止めている間に、同じ場所のファイルが別のものになった
    case changed

    var errorDescription: String? {
        switch self {
        case .notFound:
            return t("ファイルが見つかりません。移動したり消したりしていないか確かめてください。", "The file was not found. Check that it hasn’t been moved or deleted.")
        case .folder:
            return t("フォルダは読めません。音声か動画のファイルを 1 つ選んでください。", "Folders can’t be read. Choose one audio or video file.")
        case .unsupported(let ext):
            let name = ext.isEmpty ? "" : t("（.\(ext)）", " (.\(ext))")
            return t("この形式\(name)は読めません。mp3・m4a・wav・mp4・mov などに変換してください。",
                     "This format\(name) can’t be read. Convert it to mp3, m4a, wav, mp4 or mov.")
        case .damaged:
            return t("ファイルを開けません。壊れているか、書き出しが途中で止まっています。", "The file can’t be opened. It is damaged or was not fully exported.")
        case .undecodable:
            return t("中の音声の圧縮形式に対応していないので、読めません。ほかのアプリで mp3 や wav などに変換してください。",
                     "The audio inside uses a compression format that can’t be read. Convert it to mp3 or wav in another app.")
        case .noAudio:
            return t("このファイルには音声が入っていません。", "This file has no audio.")
        case .protected:
            return t("コピー防止で保護されたファイルなので読めません。", "This file is copy-protected and can’t be read.")
        case .empty:
            return t("音声の長さが 0 秒です。", "The audio is 0 seconds long.")
        case .brokenAfter(let time):
            return t("ファイルが途中で壊れているため、\(playbackTime(time)) より後を読めません。", "The file is damaged, so nothing after \(playbackTime(time)) can be read.")
        case .readFailed(let time):
            return t("\(playbackTime(time)) から先を読めませんでした。ファイルのあるディスクが外れたか、ファイルが壊れているかもしれません。確かめてから「続きから」を押してください。",
                     "The file couldn’t be read past \(playbackTime(time)). Its disk may have been disconnected, or the file may be damaged. Check it, then press “Resume”.")
        case .changed:
            return t("ファイルが変わったので、最初からやり直してください。", "The file has changed, so start again from the beginning.")
        }
    }
}

/// 長さと位置の書き方。1 時間以上なら「1:02:03」、それより短ければ「2:03」
func playbackTime(_ seconds: TimeInterval) -> String {
    let s = Int(max(0, seconds.isFinite ? seconds : 0))
    return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
}

/// 16 kHz モノラルの音声を、少しずつ読める元
protocol AudioSource: AnyObject {
    var duration: TimeInterval { get }
    /// 次に返す音声の、ファイルの先頭からの位置（サンプル数）
    var position: Int { get }
    /// 続きの音声。終わりまで読んだら nil
    func next() throws -> [Float]?
    /// next が続きを待っていたら、CancellationError を投げて抜けさせる。別のスレッドから呼ばれる。待つことのない元では何もしない
    func cancel()
}

extension AudioSource {
    func cancel() {}
}

/// 音声・動画ファイルの音声を、16 kHz モノラルにしながら少しずつ読む。長いファイルでも全部はメモリに載せない
final class AudioFileReader: AudioSource {
    static let sampleRate = 16000

    /// 読める音声が入っているかを確かめて、長さを返す
    static func duration(of url: URL) async throws -> TimeInterval {
        try await open(url).duration
    }

    private static func open(_ url: URL) async throws -> (asset: AVURLAsset, tracks: [AVAssetTrack], duration: TimeInterval) {
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder) else { throw AudioFileError.notFound }
        guard !isFolder.boolValue else { throw AudioFileError.folder }
        // 長さを見積もらずに数える。見積もりのままだと、可変ビットレートの mp3 で字幕の時刻がずれる
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        do {
            if try await asset.load(.hasProtectedContent) { throw AudioFileError.protected }
            let all = try await asset.load(.tracks)
            guard !all.isEmpty else { throw unreadable(url) }
            var audio: [AVAssetTrack] = []
            for track in all where track.mediaType == .audio {
                if try await track.load(.isDecodable) { audio.append(track) }
            }
            guard let first = audio.first else { throw all.contains { $0.mediaType == .audio } ? AudioFileError.undecodable : .noAudio }
            // 吹き替えなど、切ってあるトラックは混ぜない
            var tracks: [AVAssetTrack] = []
            for track in audio where try await track.load(.isEnabled) { tracks.append(track) }
            if tracks.isEmpty { tracks = [first] }
            var end = CMTime.zero
            for track in tracks { end = max(end, try await track.load(.timeRange).end) }
            let duration = end.seconds
            guard duration.isFinite, duration > 0 else { throw AudioFileError.empty }
            return (asset, tracks, duration)
        } catch let error as AudioFileError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            NSLog("Koebumi: could not open the audio file: \((error as NSError).domain) \((error as NSError).code)")
            throw unreadable(url)
        }
    }

    /// AVFoundation が読む形式なのに開けなければ、中身が壊れている
    private static func unreadable(_ url: URL) -> AudioFileError {
        let ext = url.pathExtension.lowercased()
        let known = UTType(filenameExtension: ext).map { type in AVURLAsset.audiovisualContentTypes.contains { type.conforms(to: $0) } } ?? false
        return known ? .damaged : .unsupported(ext)
    }

    let duration: TimeInterval
    private let asset: AVURLAsset
    private let reader: AVAssetReader
    private let output: AVAssetReaderAudioMixOutput
    /// 読み出すチャンネルの数。元がモノラルなら 1、それより多ければ 2 で読んで自分で混ぜる
    private let channels: Int
    /// 次に返す音声の、ファイルの先頭からの位置（サンプル数）
    private(set) var position: Int
    /// 音声が途切れているところを埋める無音の残り
    private var gap = 0
    private var waiting: [Float] = []

    /// start 秒の位置から読む
    init(_ url: URL, from start: TimeInterval = 0) async throws {
        let (asset, tracks, duration): (AVURLAsset, [AVAssetTrack], TimeInterval)
        do {
            (asset, tracks, duration) = try await Self.open(url)
        } catch AudioFileError.damaged where start > 0 {
            // 前は途中まで読めたので、壊れているとは限らない
            throw AudioFileError.readFailed(start)
        }
        self.asset = asset
        self.duration = duration
        position = Int(start * Double(Self.sampleRate))
        do { reader = try AVAssetReader(asset: asset) } catch { throw Self.failure(error, at: start) }
        reader.timeRange = CMTimeRange(start: CMTime(value: CMTimeValue(position), timescale: CMTimeScale(Self.sampleRate)), duration: .positiveInfinity)
        var channels = 1
        for track in tracks {
            for format in try await track.load(.formatDescriptions) {
                if let count = format.audioStreamBasicDescription?.mChannelsPerFrame, count > 1 { channels = 2 }
            }
        }
        self.channels = channels
        output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: Self.sampleRate, AVNumberOfChannelsKey: channels,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw AudioFileError.damaged }
        reader.add(output)
        guard reader.startReading() else { throw Self.failure(reader.error, at: start) }
    }

    deinit { reader.cancelReading() }

    /// 読み取りの失敗。理由は種類と番号だけをログに残す（ファイル名は書かない）
    private static func failure(_ error: Error?, at time: TimeInterval) -> AudioFileError {
        let error = error as NSError?
        let cause = error?.userInfo[NSUnderlyingErrorKey] as? NSError
        NSLog("Koebumi: reading the audio file failed: \(error?.domain ?? "unknown") \(error?.code ?? 0) (\(cause?.domain ?? "-") \(cause?.code ?? 0))")
        return .readFailed(time)
    }

    /// 続きの音声。終わりまで読んだら nil。間が空いているところは無音で埋め、返した長さと時刻をそろえる
    func next() throws -> [Float]? {
        while true {
            if gap > 0 {
                let count = min(gap, Self.sampleRate * 10)
                gap -= count
                position += count
                return [Float](repeating: 0, count: count)
            }
            if !waiting.isEmpty {
                defer { waiting = [] }
                position += waiting.count
                return waiting
            }
            guard let buffer = output.copyNextSampleBuffer() else {
                let end = Double(position) / Double(Self.sampleRate)
                // 書き出しが途中で切れたファイルは、失敗にならずに早く終わることがある
                guard reader.status == .completed else { throw Self.failure(reader.error, at: end) }
                guard end > duration - 2 else { throw AudioFileError.brokenAfter(end) }
                return nil
            }
            guard var samples = Self.samples(buffer).map({ channels == 2 ? Self.mono($0) : $0 }), !samples.isEmpty else { continue }
            let time = CMSampleBufferGetPresentationTimeStamp(buffer)
            let start = time.isNumeric ? Int((time.seconds * Double(Self.sampleRate)).rounded()) : position
            // 端数の違いは無視する
            if start > position + 160 {
                gap = start - position
            } else if start < position - 160 {
                samples.removeFirst(min(position - start, samples.count))
            }
            waiting = samples
        }
    }

    /// 左右を平均して 1 つにする。左右が逆位相で打ち消し合うところは、大きいほうだけを使う
    static func mono(_ stereo: [Float]) -> [Float] {
        let count = stereo.count / 2
        var mixed = [Float](repeating: 0, count: count)
        var energy: (left: Float, right: Float, mixed: Float) = (0, 0, 0)
        for i in 0..<count {
            let left = stereo[2 * i], right = stereo[2 * i + 1], both = (left + right) / 2
            mixed[i] = both
            energy = (energy.left + left * left, energy.right + right * right, energy.mixed + both * both)
        }
        // 片方だけに声があるときは 1/4、左右に関係のない音なら 1/2 になる。それより小さければ打ち消し合っている
        guard energy.mixed < max(energy.left, energy.right) / 8 else { return mixed }
        let louder = energy.left >= energy.right ? 0 : 1
        return (0..<count).map { stereo[2 * $0 + louder] }
    }

    private static func samples(_ buffer: CMSampleBuffer) -> [Float]? {
        guard let block = CMSampleBufferGetDataBuffer(buffer) else { return nil }
        let bytes = CMBlockBufferGetDataLength(block)
        var out = [Float](repeating: 0, count: bytes / MemoryLayout<Float>.size)
        let status = out.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!) }
        return status == kCMBlockBufferNoErr ? usable(out) : nil
    }

    /// 小数で保存した音声には、数でない値や桁の大きすぎる値が入っていることがある。そのままでは大きさを測れず、認識もできない
    static func usable(_ samples: [Float]) -> [Float] {
        samples.allSatisfy { abs($0) <= 100 } ? samples : samples.map { abs($0) <= 100 ? $0 : 0 }
    }
}
