import AppKit

// アプリの中から起動する: `Koebumi --read-material <ファイル>` で、会議の質問に答える資料を 1 つ読む（Meeting/Cue/MaterialProcess.swift）。
// 設定・履歴・モデルの置き場所に触らないよう、何よりも先に分ける
if CommandLine.arguments.dropFirst().first == MaterialProcess.flag { MaterialProcess.run(CommandLine.arguments) }

// 開発用: `Koebumi --meeting-window-report <会議のフォルダ>` で、会議の画面の記録をまとめる（App/MeetingWindowReportCommand.swift）。
// 記録を読むだけなので、モデルの場所を移す前に終える
if CommandLine.arguments.contains("--meeting-window-report") {
    MainActor.assumeIsolated { exit(CLI.meetingWindowReport(CommandLine.arguments)) }
}

// 開発用: `Koebumi --meeting-window-tree <pid> <秒>` で、動いているアプリの木を読んでまとめる（同じファイル）
if CommandLine.arguments.contains("--meeting-window-tree") {
    MainActor.assumeIsolated { exit(CLI.meetingWindowTree(CommandLine.arguments)) }
}

// 開発用: `Koebumi --edge-demo [秒数]` で、録音中のつまみと窓を試す（App/EdgeDemo.swift）。ファイルに触らないように、モデルの置き場を決めるより先に始める
if CommandLine.arguments.contains("--edge-demo") {
    MainActor.assumeIsolated {
        NSApplication.shared.setActivationPolicy(.accessory)
        EdgeDemo.start(CommandLine.arguments)
        NSApplication.shared.run()
    }
}

// この Mac のモデルを Application Support に置く。古い版が Caches に置いたモデルは、ここで移す（Speech/LocalModelLocation.swift）。
// CLI でも設定画面と同じモデルを使うよう、どのコマンドよりも先に呼ぶ
LocalModelLocation.activate()

// `Koebumi --transcribe <音声ファイル>` / `Koebumi --polish <テキスト>` で、メニューバーアプリを起動せずに認識と整形だけを試せる。
if CommandLine.arguments.contains("--transcribe") || CommandLine.arguments.contains("--polish") {
    Task { @MainActor in
        let code = await CLI.run(CommandLine.arguments)
        exit(code)
    }
    dispatchMain()
}

// `Koebumi --transcribe-file <音声・動画ファイル> --srt <出力>` で、ファイルの書き起こしの画面と同じ処理を動かす
if CommandLine.arguments.contains("--transcribe-file") {
    Task { @MainActor in exit(await CLI.transcribeFile(CommandLine.arguments)) }
    dispatchMain()
}

// 開発用: `Koebumi --meeting-transcribe --mic <音声> --system <音声>` で、音声ファイルを会議の録音と同じ経路で書き起こす（App/MeetingCommand.swift）
if CommandLine.arguments.contains("--meeting-transcribe") {
    Task { @MainActor in exit(await CLI.transcribeMeeting(CommandLine.arguments)) }
    dispatchMain()
}

// 開発用: `Koebumi --echo-reduce --mic <音声> --system <音声> --out <wav>` で、マイクに回り込んだ相手の声を除く（App/EchoReduceCommand.swift）
if CommandLine.arguments.contains("--echo-reduce") {
    Task { @MainActor in exit(await CLI.echoReduce(CommandLine.arguments)) }
    dispatchMain()
}

// `Koebumi --download-model <モデル>` で、この Mac のモデルを取ってきて読み込めることを確かめる（設定画面のダウンロードと同じ）
if CommandLine.arguments.contains("--download-model") {
    Task { @MainActor in exit(await CLI.downloadModel(CommandLine.arguments)) }
    dispatchMain()
}

// `Koebumi --dictionary list|add|remove|skill` で、エージェントが辞書を読み書きする（App/DictionaryCommand.swift）
if CommandLine.arguments.contains("--dictionary") {
    MainActor.assumeIsolated { exit(DictionaryCommand.run(CommandLine.arguments)) }
}

// 開発用: `Koebumi --eval <cases.json>` / `--read-context` / `--detect-agent` / `--context-demo <テキスト>`（App/Eval.swift）
if ["--eval", "--read-context", "--detect-agent", "--context-demo", "--stt-terms-test"].contains(where: CommandLine.arguments.contains) {
    Task { @MainActor in exit(await Eval.run(CommandLine.arguments)) }
    dispatchMain()
}

// 開発用: `Koebumi --minutes <書き起こしの JSON>` / `--minutes-eval <フォルダ>`（App/MinutesCommand.swift）
if CommandLine.arguments.contains("--minutes") || CommandLine.arguments.contains("--minutes-eval") {
    Task { @MainActor in exit(await MinutesCommand.run(CommandLine.arguments)) }
    dispatchMain()
}

// 開発用: `Koebumi --meeting-cue-eval --cases <json> --materials <ファイルかフォルダ>…` で、会議の質問への答えを採点する（App/MeetingCueCommand.swift）
if CommandLine.arguments.contains("--meeting-cue-eval") {
    Task { @MainActor in exit(await MeetingCueCommand.run(CommandLine.arguments)) }
    dispatchMain()
}

if CommandLine.arguments.contains("--snapshot") {
    MainActor.assumeIsolated {
        NSApplication.shared.setActivationPolicy(.prohibited)
        Task { @MainActor in exit(await Snapshot.run(CommandLine.arguments)) }
        NSApplication.shared.run()
    }
}

// ここまでに当てはまらない `--…` は、`--help` か打ち間違い。アプリとして起動すると、使っているアプリの設定やスキルに触るので、使い方だけを出す
if CommandLine.arguments.dropFirst().contains(where: { $0.hasPrefix("--") }) {
    print(CLI.usage)
    exit(CommandLine.arguments.contains("--help") ? 0 : 1)
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
