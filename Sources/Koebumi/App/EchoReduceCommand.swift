import Foundation

extension CLI {
    /// 開発用: `--echo-reduce --mic <音声> --system <音声> --out <wav>`。会議の書き起こしと同じ処理で、マイクの音声から相手の声を除いて WAV に書く。
    /// 2 つの音声は、同じ時刻から始まるものとして扱う
    static func echoReduce(_ args: [String]) async -> Int32 {
        func value(_ flag: String) -> String? {
            guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
            return args[i + 1]
        }
        guard let mic = value("--mic"), let system = value("--system"), let out = value("--out") else {
            print("usage: Koebumi --echo-reduce --mic <audio> --system <audio> --out <wav>")
            return 2
        }
        if let problem = outputProblem(out) {
            print("ERROR: \(problem)")
            return 1
        }
        do {
            let started = Date()
            let microphone = try await AudioFileReader(URL(fileURLWithPath: mic)), others = try await AudioFileReader(URL(fileURLWithPath: system))
            let reducer = MeetingEchoReducer()
            var output: [Float] = [], waiting: [Float] = [], ended = false
            var spent: TimeInterval = 0
            while let samples = try autoreleasepool(invoking: { try microphone.next() }) {
                while waiting.count < samples.count, !ended {
                    if let more = try autoreleasepool(invoking: { try others.next() }) { waiting += more } else { ended = true }
                }
                let start = Date()
                output += reducer.process(microphone: samples, system: Array(waiting.prefix(samples.count)))
                spent += Date().timeIntervalSince(start)
                waiting.removeFirst(min(samples.count, waiting.count))
            }
            let start = Date()
            output += reducer.finish()
            spent += Date().timeIntervalSince(start)
            try WAV.encode(RecordedAudio(samples: output)).write(to: URL(fileURLWithPath: out))
            FileHandle.standardError.write(Data(String(format: "%.1fs for %.1fs of audio (%.1fs with reading and writing)\n",
                                                       spent, Double(output.count) / 16000, Date().timeIntervalSince(started)).utf8))
            return 0
        } catch {
            print("ERROR: \(error.localizedDescription)")
            return 1
        }
    }
}
