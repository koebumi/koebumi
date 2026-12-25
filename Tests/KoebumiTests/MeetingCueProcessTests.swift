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
        await store.add(["heavy.pdf", "good.md"].map { folder.appendingPathComponent($0) }).value
        let materials = try await store.load().get()
        #expect(materials.documents.map(\.title) == ["good.md"])
        #expect(store.states[store.items[0].id] == .problem(MaterialReader.Problem.tooHeavy.localizedDescription))
        #expect(store.unreadable?.contains("heavy.pdf") == true)
    }

    @Test func 時間のかかる資料は途中でやめる() async throws {
        let folder = try folder(), file = folder.appendingPathComponent("slow.pdf")
        defer { try? FileManager.default.removeItem(at: folder) }
        try slow().write(to: file)
        // 最後まで読めば、読めた中身が返る
        #expect(await MaterialProcess.read(file, timeLimit: 0.5) == .failure(.timedOut))
    }

    /// 名前に tag を含むファイルを読んでいる子プロセスの数
    private func children(_ tag: String) async -> Int {
        let output = try? await CommandLineTool.run(URL(fileURLWithPath: "/usr/bin/pgrep"), arguments: ["-f", "read-material.*\(tag)"], environment: [:], timeout: 10)
        return output.map { String(decoding: $0.stdout, as: UTF8.self).split(separator: "\n").count } ?? 0
    }

    /// 前は、何度オンオフしても、始めた子プロセスが全部最後まで動いた
    @MainActor @Test func 読み込みを取り消したら子プロセスも止め同時に4つより多く動かさない() async throws {
        let folder = try folder(), data = try slow(), tag = folder.lastPathComponent
        defer { try? FileManager.default.removeItem(at: folder) }
        // 別々の一覧から読んでも、合わせて 4 つまで
        let stores = (0..<2).map { _ in CueMaterialStore(file: nil) }
        for (index, store) in stores.enumerated() {
            let urls = (0..<4).map { folder.appendingPathComponent("\(index)-\($0).pdf") }
            for url in urls { try data.write(to: url) }
            await store.add(urls).value
        }
        let tasks = stores.map { store in Task { await store.load() } }
        var most = 0
        let start = ContinuousClock.now
        while start.elapsed < 10, most == 0 || start.elapsed < 1.5 {
            most = max(most, await children(tag))
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect((1...4).contains(most), "\(most)")
        for task in tasks { task.cancel() }
        let cancelled = ContinuousClock.now
        while await children(tag) > 0, cancelled.elapsed < 10 { try await Task.sleep(for: .milliseconds(50)) }
        // 待っていた 4 つも、後から始まらない
        try await Task.sleep(for: .milliseconds(300))
        #expect(await children(tag) == 0 && stores.allSatisfy { !$0.isReading })
    }

    /// 子プロセス 1 つが、共有の列のスレッドを 2 つ使う。上限の 64 を使い切ると、同じ列で待つ時間切れは動かない
    @Test func 共有の列がふさがっても時間切れで止める() async throws {
        let start = ContinuousClock.now
        let timedOut = try await withThrowingTaskGroup(of: Bool.self) { group in
            for _ in 0..<40 { group.addTask { try await CommandLineTool.run(URL(fileURLWithPath: "/bin/sleep"), arguments: ["40"], environment: [:], timeout: 1).timedOut } }
            return try await group.reduce(into: 0) { $0 += $1 ? 1 : 0 }
        }
        #expect(timedOut == 40 && start.elapsed < 30, "\(timedOut) \(start.elapsed)")
    }

    @Test func 止めても終わらなければ強制的に終わらせる() async throws {
        let start = ContinuousClock.now
        let output = try await CommandLineTool.run(URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "trap '' TERM; for i in $(seq 300); do sleep 0.1; done"],
                                                   environment: ["PATH": "/usr/bin:/bin"], timeout: 0.5, killsAfter: 0.3)
        #expect(output.timedOut && output.status == SIGKILL && start.elapsed < 20)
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
