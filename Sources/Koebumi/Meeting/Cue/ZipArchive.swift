import Compression
import Foundation

/// docx と pptx の中身を読むための、小さな zip の読み取り。
/// 利用者が選んだファイルでも中身は信頼できないので、展開後の量と項目の数に上限を付け、書かれた大きさを信じずに数えながら展開する。ディスクには書かない
struct ZipArchive {
    enum Failure: Error { case broken, encrypted, tooLarge }

    private struct Entry {
        var method: Int
        var compressed: Int
        var offset: Int
        var isEncrypted: Bool
    }

    private let data: [UInt8]
    private var entries: [String: Entry] = [:]
    /// 残りの展開してよい量
    private var allowance: Int

    /// Office の文書は、多くても数百項目
    static let maxEntries = 10_000

    init(_ file: Data, maxExpanded: Int) throws {
        data = [UInt8](file)
        allowance = maxExpanded
        // 末尾の目次の位置。後ろに最大 65,535 バイトの注釈が付くことがある
        let last = data.count - 22
        guard last >= 0, let end = stride(from: last, through: max(0, last - 65_535), by: -1).first(where: { Self.number(data, $0, 4) == 0x0605_4b50 })
        else { throw Failure.broken }
        let count = Self.number(data, end + 10, 2) ?? 0
        guard count <= Self.maxEntries else { throw Failure.tooLarge }
        var at = Self.number(data, end + 16, 4) ?? 0
        for _ in 0..<count {
            guard Self.number(data, at, 4) == 0x0201_4b50, let flags = Self.number(data, at + 8, 2), let method = Self.number(data, at + 10, 2),
                  let compressed = Self.number(data, at + 20, 4), let nameLength = Self.number(data, at + 28, 2), let extra = Self.number(data, at + 30, 2),
                  let comment = Self.number(data, at + 32, 2), let offset = Self.number(data, at + 42, 4), at + 46 + nameLength <= data.count else { throw Failure.broken }
            let name = String(decoding: data[(at + 46)..<(at + 46 + nameLength)], as: UTF8.self)
            entries[name] = Entry(method: method, compressed: compressed, offset: offset, isEncrypted: flags & 1 != 0)
            at += 46 + nameLength + extra + comment
        }
    }

    /// 項目の中身。なければ nil
    mutating func read(_ name: String) throws -> Data? {
        guard let entry = entries[name] else { return nil }
        guard !entry.isEncrypted else { throw Failure.encrypted }
        guard Self.number(data, entry.offset, 4) == 0x0403_4b50, let nameLength = Self.number(data, entry.offset + 26, 2),
              let extra = Self.number(data, entry.offset + 28, 2) else { throw Failure.broken }
        let start = entry.offset + 30 + nameLength + extra
        guard start <= data.count, entry.compressed <= data.count - start else { throw Failure.broken }
        let body = data[start..<(start + entry.compressed)]
        let output: Data
        switch entry.method {
        case 0:
            guard body.count <= allowance else { throw Failure.tooLarge }
            output = Data(body)
        case 8: output = try inflate(body)
        default: throw Failure.broken
        }
        allowance -= output.count
        return output
    }

    private func inflate(_ body: ArraySlice<UInt8>) throws -> Data {
        guard !body.isEmpty else { return Data() }
        return try body.withUnsafeBufferPointer { source in
            let size = 65_536
            let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: size)
            defer { buffer.deallocate() }
            var stream = compression_stream(dst_ptr: buffer, dst_size: size, src_ptr: source.baseAddress!, src_size: source.count, state: nil)
            guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else { throw Failure.broken }
            defer { compression_stream_destroy(&stream) }
            (stream.src_ptr, stream.src_size) = (source.baseAddress!, source.count)
            var output = Data()
            while true {
                (stream.dst_ptr, stream.dst_size) = (buffer, size)
                let status = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                let written = size - stream.dst_size
                output.append(buffer, count: written)
                guard output.count <= allowance else { throw Failure.tooLarge }
                if status == COMPRESSION_STATUS_END { return output }
                // 途中で切れたデータでは、進まないまま OK が返る
                guard status == COMPRESSION_STATUS_OK, written > 0 else { throw Failure.broken }
            }
        }
    }

    /// リトルエンディアンの数。範囲の外なら nil
    private static func number(_ data: [UInt8], _ at: Int, _ size: Int) -> Int? {
        guard at >= 0, at <= data.count - size else { return nil }
        return (0..<size).reduce(0) { $0 | Int(data[at + $1]) << (8 * $1) }
    }
}
