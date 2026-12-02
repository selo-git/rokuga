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
            return "\(name) が見つかりません。Rokuga を入れ直してください。"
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
        guard let whisper = whisperPath else { throw TranscriptionError.toolNotFound("whisper-cli") }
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
        for (i, part) in parts.enumerated() {
            try await extractWAV(asset: asset, track: audioTracks[part.track], to: work.appendingPathComponent("\(i).wav"))
        }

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

    /// アプリに同梱した whisper-cli。なければ Homebrew のもの (swift run で動かしたとき用)
    static var whisperPath: String? {
        if let bundled = Bundle.main.path(forAuxiliaryExecutable: "whisper-cli"),
           FileManager.default.isExecutableFile(atPath: bundled) { return bundled }
        return Shell.find("whisper-cli")
    }

    /// 音声トラックを 16kHz モノラル 16bit の wav に書き出す (whisper の入力形式)。
    /// AVAssetReader の変換は音質が落ちて認識精度が下がるので、元の形式のまま読み、AVAudioConverter (最高品質) で変換する
    static func extractWAV(asset: AVURLAsset, track: AVAssetTrack, to url: URL) async throws {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ])
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? TranscriptionError.noAudio }

        let outFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)!
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        try file.write(contentsOf: wavHeader(dataSize: 0))
        var dataSize = 0

        var converter: AVAudioConverter?
        var pending: AVAudioPCMBuffer?  // 変換器に渡す次の入力
        var inputDone = false

        func nextInput() throws -> AVAudioPCMBuffer? {
            while let sample = output.copyNextSampleBuffer() {
                try Task.checkCancellation()
                guard let desc = CMSampleBufferGetFormatDescription(sample),
                      let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc) else { continue }
                var streamDesc = asbd.pointee
                guard let format = AVAudioFormat(streamDescription: &streamDesc) else { continue }
                let frames = AVAudioFrameCount(CMSampleBufferGetNumSamples(sample))
                guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { continue }
                buffer.frameLength = frames
                let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
                    sample, at: 0, frameCount: Int32(frames), into: buffer.mutableAudioBufferList)
                guard status == noErr else { continue }
                return buffer
            }
            if reader.status == .failed { throw reader.error ?? TranscriptionError.noAudio }
            return nil
        }

        pending = try nextInput()
        guard let first = pending else { return }
        converter = AVAudioConverter(from: first.format, to: outFormat)
        guard let converter else { throw TranscriptionError.noAudio }
        converter.downmix = true
        converter.sampleRateConverterAlgorithm = AVSampleRateConverterAlgorithm_Mastering
        converter.sampleRateConverterQuality = AVAudioQuality.max.rawValue

        let outBuffer = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: 16000)!
        var readError: Error?
        while true {
            try Task.checkCancellation()
            var error: NSError?
            let status = converter.convert(to: outBuffer, error: &error) { _, inputStatus in
                if pending == nil, !inputDone {
                    do { pending = try nextInput() } catch { readError = error }
                    if pending == nil { inputDone = true }
                }
                if let buffer = pending {
                    pending = nil
                    inputStatus.pointee = .haveData
                    return buffer
                }
                inputStatus.pointee = .endOfStream
                return nil
            }
            if let readError { throw readError }
            if status == .error { throw error ?? TranscriptionError.noAudio }
            if outBuffer.frameLength > 0 {
                let bytes = Int(outBuffer.frameLength) * 2
                try file.write(contentsOf: Data(bytes: outBuffer.int16ChannelData![0], count: bytes))
                dataSize += bytes
            }
            if status == .endOfStream { break }
        }
        try file.seek(toOffset: 0)
        try file.write(contentsOf: wavHeader(dataSize: dataSize))
    }

    private static func wavHeader(dataSize: Int) -> Data {
        var d = Data()
        func u32(_ v: Int) { withUnsafeBytes(of: UInt32(v).littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: Int) { withUnsafeBytes(of: UInt16(v).littleEndian) { d.append(contentsOf: $0) } }
        d.append(contentsOf: Array("RIFF".utf8)); u32(36 + dataSize)
        d.append(contentsOf: Array("WAVEfmt ".utf8)); u32(16)
        u16(1); u16(1); u32(16000); u32(16000 * 2); u16(2); u16(16)
        d.append(contentsOf: Array("data".utf8)); u32(dataSize)
        return d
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
