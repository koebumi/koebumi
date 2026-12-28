import Foundation

/// 資料 1 つを、別のプロセスで読む（`Koebumi --read-material <ファイル>`）。
/// 小さなファイルでも、展開するとメモリを使い切ったり、読む部品が落ちたりすることがある。録音中のアプリの中で起きると録音を失うので、巻き込まれない所で読む。
/// 子プロセスは、画面も Dock のアイコンも出さず、設定・履歴に触らない
enum MaterialProcess {
    static let flag = "--read-material"
    /// 使ってよいメモリ（バイト）と時間（秒）。資料 1 つごと
    static let memoryLimit: UInt64 = 1_000_000_000
    static let timeLimit = 30.0
    /// 止めても終わらないときに、強制的に終わらせるまでの秒数
    private static let killsAfter = 0.5
    /// 同時に動かす数は、アプリ全体で 4 つまで。多いと、録音と書き起こしの邪魔になる
    static let gate = AsyncGate(4)
    /// メモリの上限を超えて、自分で終わったときの番号
    private static let tooHeavy: Int32 = 77

    private struct Output: Codable {
        var blocks: [MaterialDocument.Block] = []
        var problem: MaterialReader.Problem?
    }

    // MARK: 頼む側

    static func read(_ url: URL) async -> Result<[MaterialDocument.Block], MaterialReader.Problem> { await read(url, timeLimit: timeLimit) }

    /// timeLimit を変えるのは、テストだけ。順番を待つ時間は含めない
    static func read(_ url: URL, timeLimit: Double) async -> Result<[MaterialDocument.Block], MaterialReader.Problem> {
        guard let executable else { return .failure(.notStarted) }
        let run = await gate.run {
            try? await CommandLineTool.run(executable, arguments: [flag, url.path], environment: ProcessInfo.processInfo.environment, timeout: timeLimit, killsAfter: killsAfter)
        }
        guard let result = run ?? nil else { return .failure(.notStarted) }
        if result.timedOut { return .failure(.timedOut) }
        // 9 は、メモリが足りなくなった macOS に止められたとき
        if result.status == tooHeavy || result.status == SIGKILL { return .failure(.tooHeavy) }
        guard result.status == 0, let output = try? JSONDecoder().decode(Output.self, from: result.stdout) else { return .failure(.broken) }
        return output.problem.map { .failure($0) } ?? .success(output.blocks)
    }

    /// このアプリの実行ファイル。テストは、このコードが KoebumiTests.xctest の中に入って動くので、その隣にビルドしたものを使う
    static let executable: URL? = {
        let name = "Koebumi"
        var info = Dl_info()
        guard dladdr(#dsohandle, &info) != 0, let path = info.dli_fname else { return nil }
        let image = URL(fileURLWithPath: String(cString: path))
        if image.lastPathComponent == name { return image }
        guard let bundle = image.pathComponents.lastIndex(where: { $0.hasSuffix(".xctest") }) else { return nil }
        let built = URL(fileURLWithPath: NSString.path(withComponents: Array(image.pathComponents[..<bundle]))).appendingPathComponent(name)
        return FileManager.default.isExecutableFile(atPath: built.path) ? built : nil
    }()

    // MARK: 読む側

    /// 読んだ結果を標準出力に書いて終わる。設定やモデルの置き場所に触る処理より先に呼ぶ
    static func run(_ args: [String]) -> Never {
        // 部品が標準出力に書いても、結果に混ざらないようにする
        let out = FileHandle(fileDescriptor: dup(STDOUT_FILENO))
        dup2(STDERR_FILENO, STDOUT_FILENO)
        watch()
        var output = Output()
        do {
            guard let index = args.firstIndex(of: flag), index + 1 < args.count else { exit(1) }
            output.blocks = try autoreleasepool { try MaterialReader.blocks(URL(fileURLWithPath: args[index + 1])) }
        } catch {
            output.problem = error as? MaterialReader.Problem ?? .broken
        }
        guard let data = try? JSONEncoder().encode(output), (try? out.write(contentsOf: data)) != nil else { exit(1) }
        exit(0)
    }

    /// メモリを使いすぎるか、頼んだアプリがいなくなったら、すぐに終わる。
    /// macOS では setrlimit でメモリを制限できないので、自分で見張る。読む処理が止まっていても動くよう、別のスレッドにする
    private static func watch() {
        let thread = Thread {
            while true {
                var info = task_vm_info_data_t(), count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
                let status = withUnsafeMutablePointer(to: &info) {
                    $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
                }
                if status == KERN_SUCCESS, info.phys_footprint > memoryLimit { _exit(tooHeavy) }
                if getppid() == 1 { _exit(1) }
                usleep(20_000)
            }
        }
        thread.qualityOfService = .userInteractive
        thread.start()
    }
}

/// 同時に動かす数を決める順番待ち。待っている間に取り消されたものは、始めない
final class AsyncGate: Sendable {
    private struct State {
        var free: Int
        var waiting: [(id: UUID, enter: CheckedContinuation<Bool, Never>)] = []
    }
    private let state: Locked<State>

    init(_ width: Int) { state = Locked(State(free: width)) }

    /// 始める前に取り消されたら nil
    func run<T: Sendable>(_ body: @Sendable () async -> T) async -> T? {
        guard await enter() else { return nil }
        defer { leave() }
        return await body()
    }

    private func enter() async -> Bool {
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { enter in
                let answer = state.withLock { state -> Bool? in
                    if Task.isCancelled { return false }
                    guard state.free == 0 else { state.free -= 1; return true }
                    state.waiting.append((id, enter))
                    return nil
                }
                if let answer { enter.resume(returning: answer) }
            }
        } onCancel: {
            state.withLock { state in
                state.waiting.firstIndex { $0.id == id }.map { state.waiting.remove(at: $0).enter }
            }?.resume(returning: false)
        }
    }

    private func leave() {
        state.withLock { state -> CheckedContinuation<Bool, Never>? in
            guard state.waiting.isEmpty else { return state.waiting.removeFirst().enter }
            state.free += 1
            return nil
        }?.resume(returning: true)
    }
}
