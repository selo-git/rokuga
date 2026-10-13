import AVFoundation
import Foundation

enum TranscriptionError: LocalizedError {
    case toolNotFound(String)
    case modelNotFound(String)
    case toolFailed(String, Int32, String)
    case noAudio

    var errorDescription: String? {
        switch self {
        case .toolNotFound(let name):
            return "\(name) が見つかりません。ターミナルで `brew install \(name == "whisper-cli" ? "whisper-cpp" : name)` を実行してインストールしてください。"
        case .modelNotFound(let path):
            return "文字起こしのモデルが見つかりません: \(path)"
        case .toolFailed(let name, let status, let output):
            return "\(name) が失敗しました (終了コード \(status))\n\(output)"
        case .noAudio:
            return "この動画には音声が入っていません。"
        }
    }
}

/// 録画した動画の、自分(マイク)と相手(アプリの音)の音声トラックの目印。WindowRecorder が動画に書き込む
enum SpeakerTracks {
    static let marker = "Rokuga tracks: mix,app,mic"
}

/// 動画の音声を whisper.cpp で文字起こしし、動画と同じフォルダに <動画名>.txt / .srt を作る。
/// 自分と相手の音声トラックが別にある動画 (アプリの音とマイクを両方録ったもの) は、発言ごとに「自分」「相手」を付ける
enum Transcriber {
    static var modelPath: String {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cache/whisper-cpp/ggml-large-v3-turbo.bin").path
    }

    static var vadModelPath: String {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cache/whisper-cpp/ggml-silero-v5.1.2.bin").path
    }

    struct Segment {
        var start: Double
        var end: Double
        var text: String
        var speaker: String?
    }

    /// - Parameters:
    ///   - language: whisper の言語 ("ja" / "en" / "auto")
    ///   - progress: 0〜1。バックグラウンドスレッドから呼ばれる
    /// - Returns: 作った .txt
    static func transcribe(video: URL, language: String, progress: ((Double) -> Void)? = nil) async throws -> URL {
        guard let ffmpeg = Shell.find("ffmpeg") else { throw TranscriptionError.toolNotFound("ffmpeg") }
        guard let whisper = Shell.find("whisper-cli") else { throw TranscriptionError.toolNotFound("whisper-cli") }
        guard FileManager.default.fileExists(atPath: modelPath) else { throw TranscriptionError.modelNotFound(modelPath) }

        let asset = AVURLAsset(url: video)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        guard !audioTracks.isEmpty else { throw TranscriptionError.noAudio }
        let hasSpeakers = audioTracks.count >= 3 ? try await hasSpeakerMarker(asset) : false
        let duration = try await asset.load(.duration).seconds

        let work = FileManager.default.temporaryDirectory.appendingPathComponent("rokuga-asr-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }

        // 1. 文字起こし用に 16kHz モノラルの wav を取り出す (自分・相手があるときは別々に)
        let parts: [(speaker: String?, track: Int)] = hasSpeakers ? [("相手", 1), ("自分", 2)] : [(nil, 0)]
        var args = ["-nostdin", "-hide_banner", "-loglevel", "error", "-y", "-i", video.path]
        for (i, part) in parts.enumerated() {
            args += ["-map", "0:a:\(part.track)", "-ac", "1", "-ar", "16000", "-c:a", "pcm_s16le",
                     work.appendingPathComponent("\(i).wav").path]
        }
        _ = try await Shell.run(ffmpeg, args)

        // 2. whisper-cli で文字起こし
        var segments: [Segment] = []
        for (i, part) in parts.enumerated() {
            let base = work.appendingPathComponent("\(i)")
            var wargs = ["-m", modelPath, "-f", base.appendingPathExtension("wav").path, "-l", language,
                         "-osrt", "-of", base.path, "-np", "-pp"]
            if FileManager.default.fileExists(atPath: vadModelPath) { wargs += ["--vad", "-vm", vadModelPath] }
            _ = try await Shell.run(whisper, wargs) { line in
                // "whisper_print_progress_callback: progress =  62%"
                guard let progress, let range = line.range(of: "progress =") else { return }
                let number = line[range.upperBound...].trimmingCharacters(in: CharacterSet(charactersIn: " %"))
                if let percent = Double(number) { progress((Double(i) + percent / 100) / Double(parts.count)) }
            }
            let srt = (try? String(contentsOf: base.appendingPathExtension("srt"), encoding: .utf8)) ?? ""
            segments += parseSRT(srt).map { Segment(start: $0.start, end: $0.end, text: $0.text, speaker: part.speaker) }
        }
        if hasSpeakers { segments = removeEchoes(segments) }
        segments.sort { $0.start < $1.start }

        // 3. 動画の隣に .srt / .txt を書く
        let stem = video.deletingPathExtension()
        let srtURL = stem.appendingPathExtension("srt")
        let txtURL = stem.appendingPathExtension("txt")
        let srt = segments.enumerated().map { i, s in
            "\(i + 1)\n\(srtTime(s.start)) --> \(srtTime(s.end))\n\(s.speaker.map { "\($0): " } ?? "")\(s.text)\n"
        }.joined(separator: "\n")
        try srt.write(to: srtURL, atomically: true, encoding: .utf8)

        let values = try? video.resourceValues(forKeys: [.creationDateKey])
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ja_JP")
        formatter.dateFormat = "yyyy年M月d日(E) HH:mm:ss"
        var header = [
            "日時: \(formatter.string(from: values?.creationDate ?? Date()))",
            "長さ: \(timestamp(duration))",
            "動画: \(video.lastPathComponent)",
        ]
        if hasSpeakers { header.append("話者: 自分 = マイクの音 / 相手 = 録画したアプリの音") }
        let lines = segments.map { "[\(timestamp($0.start))] \($0.speaker.map { "\($0): " } ?? "")\($0.text)" }
        let body = lines.isEmpty ? "(音声が検出されませんでした)" : lines.joined(separator: "\n")
        try (header.joined(separator: "\n") + "\n\n" + body + "\n").write(to: txtURL, atomically: true, encoding: .utf8)
        return txtURL
    }

    /// 書き出し方によって形式 (QuickTime / iTunes など) が変わるので、すべてのメタデータから目印を探す
    private static func hasSpeakerMarker(_ asset: AVURLAsset) async throws -> Bool {
        for format in try await asset.load(.availableMetadataFormats) {
            for item in try await asset.loadMetadata(for: format) {
                if let value = try? await item.load(.stringValue), value.contains(SpeakerTracks.marker) { return true }
            }
        }
        return false
    }

    /// スピーカーで聞きながら録ると、マイクが相手の声も拾う。
    /// 「自分」の行の中身の大半が、同じ時間帯の「相手」の発言と重なっていたら、相手の声の拾い込みとみなして取り除く
    /// (whisper の区切り方はトラックごとに違うので、時間が重なる相手の発言をまとめて比べる)
    static func removeEchoes(_ segments: [Segment]) -> [Segment] {
        let others = segments.filter { $0.speaker == "相手" }
        return segments.filter { segment in
            guard segment.speaker == "自分" else { return true }
            let mine = bigrams(segment.text)
            guard !mine.isEmpty else { return true }
            let overlapping = others.filter { $0.end > segment.start - 1 && $0.start < segment.end + 1 }
            let theirs = overlapping.reduce(into: Set<String>()) { $0.formUnion(bigrams($1.text)) }
            return Double(mine.intersection(theirs).count) / Double(mine.count) < 0.6
        }
    }

    /// 2文字ずつの組 (句読点・空白は除く)
    static func bigrams(_ s: String) -> Set<String> {
        let chars = Array(s.filter { !$0.isWhitespace && !$0.isPunctuation })
        guard chars.count >= 2 else { return Set(chars.map(String.init)) }
        return Set((0..<chars.count - 1).map { String(chars[$0...$0 + 1]) })
    }

    static func parseSRT(_ srt: String) -> [(start: Double, end: Double, text: String)] {
        srt.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n\n").compactMap { block in
            let lines = block.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
            guard let timeIndex = lines.firstIndex(where: { $0.contains("-->") }) else { return nil }
            let times = lines[timeIndex].components(separatedBy: "-->").map { $0.trimmingCharacters(in: .whitespaces) }
            let text = lines[(timeIndex + 1)...].joined(separator: " ").trimmingCharacters(in: .whitespaces)
            guard times.count == 2, !text.isEmpty, let start = seconds(fromSRT: times[0]),
                  let end = seconds(fromSRT: times[1]) else { return nil }
            return (start, end, text)
        }
    }

    static func seconds(fromSRT s: String) -> Double? {
        // "HH:MM:SS,mmm"
        let parts = s.replacingOccurrences(of: ",", with: ".").split(separator: ":")
        guard parts.count == 3, let h = Double(parts[0]), let m = Double(parts[1]), let sec = Double(parts[2]) else {
            return nil
        }
        return h * 3600 + m * 60 + sec
    }

    static func timestamp(_ seconds: Double) -> String {
        let t = Int(seconds.isFinite ? seconds : 0)
        return String(format: "%02d:%02d:%02d", t / 3600, t / 60 % 60, t % 60)
    }

    static func srtTime(_ seconds: Double) -> String {
        let ms = Int((seconds * 1000).rounded())
        return String(format: "%02d:%02d:%02d,%03d", ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60, ms % 1000)
    }
}

enum Shell {
    static func find(_ name: String) -> String? {
        ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"]
            .map { "\($0)/\(name)" }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// コマンドを実行して出力を返す。Task がキャンセルされたらコマンドも止める
    /// - Parameter onLine: 出力を1行ずつ受け取る (進み具合の表示用)。バックグラウンドスレッドから呼ばれる
    static func run(_ path: String, _ args: [String], onLine: ((String) -> Void)? = nil) async throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        try process.run()
                    } catch {
                        continuation.resume(throwing: error)
                        return
                    }
                    var data = Data()
                    var pending = Data()
                    let handle = pipe.fileHandleForReading
                    while true {
                        let chunk = handle.availableData
                        if chunk.isEmpty { break }
                        data.append(chunk)
                        guard let onLine else { continue }
                        pending.append(chunk)
                        while let end = pending.firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) {
                            let line = String(decoding: pending[pending.startIndex..<end], as: UTF8.self)
                            pending.removeSubrange(pending.startIndex...end)
                            if !line.isEmpty { onLine(line) }
                        }
                    }
                    process.waitUntilExit()
                    let output = String(decoding: data, as: UTF8.self)
                    if process.terminationReason == .uncaughtSignal {
                        continuation.resume(throwing: CancellationError())
                    } else if process.terminationStatus == 0 {
                        continuation.resume(returning: output)
                    } else {
                        continuation.resume(throwing: TranscriptionError.toolFailed(
                            (path as NSString).lastPathComponent, process.terminationStatus, String(output.suffix(1000))))
                    }
                }
            }
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
    }
}
