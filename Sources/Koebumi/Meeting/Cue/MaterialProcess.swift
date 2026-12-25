import Foundation

/// 資料 1 つを、別のプロセスで読む（`Koebumi --read-material <ファイル>`）。
/// 小さなファイルでも、展開するとメモリを使い切ったり、読む部品が落ちたりすることがある。録音中のアプリの中で起きると録音を失うので、巻き込まれない所で読む。
/// 子プロセスは、画面も Dock のアイコンも出さず、設定・履歴に触らない
enum MaterialProcess {
    static let flag = "--read-material"
    /// 使ってよいメモリ（バイト）と時間（秒）。資料 1 つごと
    static let memoryLimit: UInt64 = 1_000_000_000
    static let timeLimit = 30.0
    /// メモリの上限を超えて、自分で終わったときの番号
    private static let tooHeavy: Int32 = 77

    private struct Output: Codable {
        var blocks: [MaterialDocument.Block] = []
        var problem: MaterialReader.Problem?
    }

    // MARK: 頼む側

    static func read(_ url: URL) async -> Result<[MaterialDocument.Block], MaterialReader.Problem> { await read(url, timeLimit: timeLimit) }

    /// timeLimit を変えるのは、テストだけ
    static func read(_ url: URL, timeLimit: Double) async -> Result<[MaterialDocument.Block], MaterialReader.Problem> {
        guard let executable, let result = try? await CommandLineTool.run(executable, arguments: [flag, url.path], environment: ProcessInfo.processInfo.environment, timeout: timeLimit)
        else { return .failure(.broken) }
        // 9 は、メモリが足りなくなった macOS に止められたとき
        if result.timedOut || result.status == tooHeavy || result.status == SIGKILL { return .failure(.tooHeavy) }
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
