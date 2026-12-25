import Foundation
import Testing
@testable import Koebumi

/// 会話で出た質問への答え：資料を別のプロセスで読む
@Suite struct MeetingCueProcessTests {
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("cue-process-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// 同じ命令を count 回くり返した 1 ページの PDF。くり返しなので、ファイルは小さいまま、展開すると大きくなる
    private func pdf(_ head: String, _ unit: String, count: Int) throws -> Data {
        var content = Data(head.utf8)
        let chunk = Data(String(repeating: unit, count: 10_000).utf8)
        for _ in 0..<(count / 10_000) { content.append(chunk) }
        // NSData の zlib は、頭の 2 バイトがない形で出る
        let stream = Data([0x78, 0x9C]) + (try (content as NSData).compressed(using: .zlib) as Data)
        let objects = [
            Data("<</Type/Catalog/Pages 2 0 R>>".utf8), Data("<</Type/Pages/Kids[3 0 R]/Count 1>>".utf8),
            Data("<</Type/Page/Parent 2 0 R/MediaBox[0 0 600 800]/Contents 4 0 R/Resources<</Font<</F1 5 0 R>>>>>>".utf8),
            Data("<</Length \(stream.count)/Filter/FlateDecode>>stream\n".utf8) + stream + Data("\nendstream".utf8),
            Data("<</Type/Font/Subtype/Type1/BaseFont/Helvetica>>".utf8),
        ]
        var file = Data("%PDF-1.4\n".utf8), offsets: [Int] = []
        for (index, object) in objects.enumerated() {
            offsets.append(file.count)
            file += Data("\(index + 1) 0 obj".utf8) + object + Data("endobj\n".utf8)
        }
        let table = file.count
        file += Data("xref\n0 6\n0000000000 65535 f \n".utf8)
        for offset in offsets { file += Data((String(repeating: "0", count: 10 - "\(offset)".count) + "\(offset) 00000 n \n").utf8) }
        return file + Data("trailer<</Size 6/Root 1 0 R>>\nstartxref\n\(table)\n%%EOF".utf8)
    }

    /// 同じプロセスで読むと 1 GB を超える、数十 KB の PDF
    private func heavy() throws -> Data { try pdf("BT /F1 6 Tf 10 700 Td [", "(a)", count: 10_000_000) }
    /// メモリは増えないが、読むのに 5 秒以上かかる PDF
    private func slow() throws -> Data { try pdf("BT /F1 1 Tf 1 TL 0 700 Td\n", "(" + String(repeating: "abcdefghi ", count: 8) + ") Tj T*\n", count: 500_000) }

    @MainActor @Test func 展開すると大きくなる資料だけを読めないとし残りで答える() async throws {
        let folder = try folder(), store = CueMaterialStore(file: nil)
        defer { try? FileManager.default.removeItem(at: folder) }
        let data = try heavy()
        #expect(data.count < 100_000)
        try data.write(to: folder.appendingPathComponent("heavy.pdf"))
        try "月額は 1,200 円。".write(to: folder.appendingPathComponent("good.md"), atomically: true, encoding: .utf8)
        store.add(["heavy.pdf", "good.md"].map { folder.appendingPathComponent($0) })
        let materials = try await store.load().get()
        #expect(materials.documents.map(\.title) == ["good.md"])
        #expect(store.states[store.items[0].id] == .problem(MaterialReader.Problem.tooHeavy.localizedDescription))
        #expect(store.unreadable?.contains("heavy.pdf") == true)
    }

    @Test func 時間のかかる資料は途中でやめる() async throws {
        let folder = try folder(), file = folder.appendingPathComponent("slow.pdf")
        defer { try? FileManager.default.removeItem(at: folder) }
        try slow().write(to: file)
        let start = ContinuousClock.now
        #expect(await MaterialProcess.read(file, timeLimit: 0.5) == .failure(.tooHeavy))
        #expect(start.elapsed < 4)
    }

    /// アプリが落ちたときに、読むだけのプロセスを残さない
    @Test func 頼んだアプリがいなくなったら読むのをやめる() async throws {
        let folder = try folder(), file = folder.appendingPathComponent("slow.pdf")
        defer { try? FileManager.default.removeItem(at: folder) }
        try slow().write(to: file)
        let app = try #require(MaterialProcess.executable)
        // 間に挟んだシェルは、すぐに終わる
        let output = try await CommandLineTool.run(URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "\"$0\" --read-material \"$1\" >/dev/null 2>&1 & echo $!", app.path, file.path],
                                                   environment: ProcessInfo.processInfo.environment, timeout: 10)
        let id = try #require(Int32(String(decoding: output.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)))
        let start = ContinuousClock.now
        while kill(id, 0) == 0, start.elapsed < 3 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(kill(id, 0) != 0, "最後まで読むと 5 秒以上かかる")
        if kill(id, 0) == 0 { kill(id, SIGKILL) }
    }
}
