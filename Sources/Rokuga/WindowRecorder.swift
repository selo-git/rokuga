import AppKit
import AVFoundation
import CoreImage
import ScreenCaptureKit

enum RokugaError: LocalizedError {
    case writerFailed(String)
    case noFrames
    case windowClosed
    case appQuit(String)

    var errorDescription: String? {
        switch self {
        case .writerFailed(let message):
            return "動画ファイルを書き出せませんでした: \(message)"
        case .noFrames:
            return "ウィンドウの映像が届きませんでした。ウィンドウが最小化されていないか確認してください。"
        case .windowClosed:
            return "録画中のウィンドウが閉じられたため、録画を終了しました。"
        case .appQuit(let name):
            return "\(name) が終了したため、録画を終了しました。"
        }
    }
}

struct RecordingOptions {
    var fps: Int = 30
    var recordAudio = true
    var muteAudio = true
    var recordMic = false
    /// 録画中のウィンドウが閉じられたら、同じアプリの新しいウィンドウに切り替えて録画を続ける
    var followWindows = true
}

/// ウィンドウを、前面に出ていなくても録画する。
/// 映像は ScreenCaptureKit のウィンドウ単位キャプチャ、音声は AppAudioTap で取り出したそのアプリの音とマイクの音を
/// AudioMixer で1本にまとめたもの。
final class WindowRecorder: NSObject, SCStreamOutput, SCStreamDelegate {
    let outputURL: URL
    let options: RecordingOptions
    let appPID: pid_t
    let appName: String
    /// ウィンドウが閉じられた・アプリが終了したなど、録画が外から止められたとき (保存は済んでいる)
    var onUnexpectedStop: ((Error) -> Void)?

    /// ウィンドウが消えてから、新しいウィンドウが現れるのを待つ時間
    static let windowWaitLimit: TimeInterval = 60

    // MARK: メインスレッドで扱う状態 (ストリームの付け替え)
    @MainActor private var window: SCWindow
    @MainActor private var stream: SCStream?
    @MainActor private var streamFailed = false
    @MainActor private var config = SCStreamConfiguration()
    @MainActor private var initialWindowIDs: Set<CGWindowID> = []
    @MainActor private var windowLostAt: Date?
    @MainActor private var monitorTask: Task<Void, Never>?
    @MainActor private var stopping = false
    @MainActor private var audioTap: AppAudioTap?
    @MainActor private var mic: MicCapture?
    /// アプリの音をスピーカーから鳴らしていないか (録画中に切り替えられる)
    @MainActor private(set) var isMuted: Bool

    // MARK: queue 上で扱う状態 (書き込み)
    private let queue = DispatchQueue(label: "rokuga.writer", qos: .userInteractive)
    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var audioInput: AVAssetWriterInput?
    /// アプリの音とマイクを両方録るときは、文字起こしで「相手」「自分」を分けられるよう、それぞれの音も別トラックに入れる
    private var speakerInputs: [AVAssetWriterInput] = []
    private var mixer: AudioMixer?
    private var appSource: AudioMixer.Source?
    private var micSource: AudioMixer.Source?
    private var mixTimer: DispatchSourceTimer?
    /// 動作確認用 (--debug-sck-audio): ScreenCaptureKit が取った音を2本目の音声トラックに入れ、時刻合わせの基準にする
    private let debugSCKAudio = CommandLine.arguments.contains("--debug-sck-audio")
    private var debugAudioInput: AVAssetWriterInput?
    private var sessionStart: CMTime?
    /// 画面に変化がないとフレームが届かないので、停止時に最後のフレームを停止時刻でもう一度書き込む
    private var lastVideoFrame: CMSampleBuffer?
    private var finished = false
    private var frameCount = 0
    private var lastFrameAt: Date?

    /// 各音源は届くまでに少し遅れるので、この分だけ遅らせてまとめる
    private static let mixDelay = CMTime(value: 400, timescale: 1000)

    @MainActor
    init(window: SCWindow, outputURL: URL, options: RecordingOptions) {
        self.window = window
        self.outputURL = outputURL
        self.options = options
        appPID = window.owningApplication?.processID ?? 0
        appName = window.owningApplication?.applicationName ?? "アプリ"
        isMuted = options.muteAudio
    }

    /// アプリの音を録っているか
    @MainActor var recordsAppAudio: Bool { audioTap != nil }

    @MainActor
    func setMuted(_ muted: Bool) throws {
        guard let audioTap else { return }
        try audioTap.setMute(muted)
        isMuted = muted
    }

    private static let previewContext = CIContext(options: [.cacheIntermediates: false])

    /// 動画に書き込んだいちばん新しいフレームを縮小した画像 (録画中のプレビュー用)。どのスレッドからでも呼べる
    func previewImage(maxSize: CGFloat) -> CGImage? {
        guard let pixelBuffer = queue.sync(execute: { lastVideoFrame.flatMap(CMSampleBufferGetImageBuffer) }) else {
            return nil
        }
        let image = CIImage(cvPixelBuffer: pixelBuffer)
        let scale = min(1, maxSize / max(image.extent.width, image.extent.height))
        let scaled = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        return Self.previewContext.createCGImage(scaled, from: scaled.extent)
    }

    /// 録画する映像のサイズ。追従するときは、あとで大きいウィンドウに切り替わっても粗くならないよう、
    /// ウィンドウの縦横比のまま画面いっぱいの大きさにする。長辺は 2560 まで
    @MainActor
    private func videoSize() -> (Int, Int) {
        let frame = window.frame
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let cocoaFrame = CGRect(x: frame.minX, y: primaryHeight - frame.maxY, width: frame.width, height: frame.height)
        let screen = NSScreen.screens.max {
            $0.frame.intersection(cocoaFrame).width * $0.frame.intersection(cocoaFrame).height
                < $1.frame.intersection(cocoaFrame).width * $1.frame.intersection(cocoaFrame).height
        } ?? NSScreen.main
        let scale = screen?.backingScaleFactor ?? 2
        var width = frame.width * scale
        var height = frame.height * scale
        if options.followWindows, let screen {
            let fit = min(screen.frame.width / frame.width, screen.frame.height / frame.height)
            width *= max(fit, 1)
            height *= max(fit, 1)
        }
        let limit = min(1, 2560 / max(width, height))
        width *= limit
        height *= limit
        return (max(2, Int(width) / 2 * 2), max(2, Int(height) / 2 * 2))
    }

    @MainActor
    func start() async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
        initialWindowIDs = Set(content.windows.map(\.windowID))
        let (width, height) = videoSize()

        let hasAudio = options.recordAudio || options.recordMic
        if options.recordMic { try await MicCapture.ensurePermission() }
        let mixer = AudioMixer(origin: CMClockGetTime(CMClockGetHostTimeClock()))
        do {
            if options.recordAudio, let app = window.owningApplication {
                let source = mixer.addSource()
                appSource = source
                let tap = AppAudioTap(pid: app.processID, bundleID: app.bundleIdentifier, mute: options.muteAudio)
                tap.onBuffer = { buffer, pts in mixer.add(buffer, at: pts, to: source) }
                try tap.start()
                audioTap = tap
            }
            if options.recordMic {
                let source = mixer.addSource()
                micSource = source
                let mic = MicCapture()
                try mic.start { buffer, pts in mixer.add(buffer, at: pts, to: source) }
                self.mic = mic
            }
            if hasAudio { self.mixer = mixer }
            try setUpWriter(width: width, height: height, hasAudio: hasAudio,
                            separateSpeakers: options.recordAudio && options.recordMic && audioTap != nil)

            config.width = width
            config.height = height
            config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(options.fps))
            config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            config.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
            config.showsCursor = false
            config.capturesAudio = debugSCKAudio
            config.queueDepth = 8
            config.ignoreShadowsSingleWindow = true
            config.scalesToFit = true
            config.preservesAspectRatio = true
            try await startStream(on: window)
        } catch {
            stopAudioSources()
            writer?.cancelWriting()
            try? FileManager.default.removeItem(at: outputURL)
            throw error
        }

        if hasAudio { startMixTimer() }
        monitorTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, !self.stopping else { return }
                await self.checkWindow()
            }
        }
    }

    @MainActor
    private func startStream(on window: SCWindow) async throws {
        let stream = SCStream(filter: SCContentFilter(desktopIndependentWindow: window), configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        if debugSCKAudio { try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue) }
        try await stream.startCapture()
        self.stream = stream
        streamFailed = false
    }

    private func setUpWriter(width: Int, height: Int, hasAudio: Bool, separateSpeakers: Bool) throws {
        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        let fps = options.fps
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: Int(min(Double(width * height * fps) * 0.1, 12_000_000)),
                AVVideoExpectedSourceFrameRateKey: fps,
                AVVideoMaxKeyFrameIntervalKey: fps * 2,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
            ],
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
        ])
        video.expectsMediaDataInRealTime = true
        writer.add(video)

        if hasAudio {
            let audio = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: AudioMixer.sampleRate,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 192_000,
            ])
            audio.expectsMediaDataInRealTime = true
            writer.add(audio)
            audioInput = audio
        }
        if separateSpeakers {
            // 「相手」(アプリの音)、「自分」(マイク) の順。ふだんの再生ではミックスした音声だけが鳴るよう無効にしておく
            for _ in 0..<2 {
                let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: AudioMixer.sampleRate,
                    AVNumberOfChannelsKey: 2,
                    AVEncoderBitRateKey: 96_000,
                ])
                input.expectsMediaDataInRealTime = true
                input.marksOutputTrackAsEnabled = false
                writer.add(input)
                speakerInputs.append(input)
            }
            let marker = AVMutableMetadataItem()
            marker.identifier = .commonIdentifierDescription
            marker.value = SpeakerTracks.marker as NSString
            writer.metadata = [marker]
        }
        if debugSCKAudio {
            let audio = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 2,
            ])
            audio.expectsMediaDataInRealTime = true
            writer.add(audio)
            debugAudioInput = audio
        }

        guard writer.startWriting() else {
            throw RokugaError.writerFailed(writer.error?.localizedDescription ?? "不明なエラー")
        }
        self.writer = writer
        videoInput = video
    }

    // MARK: - ウィンドウの追従

    /// 1秒ごとに呼ばれる。録画中のウィンドウが消えていたら、同じアプリの新しいウィンドウに切り替える
    @MainActor
    private func checkWindow() async {
        guard !stopping else { return }
        guard let app = NSRunningApplication(processIdentifier: appPID), !app.isTerminated else {
            await stopAndReport(RokugaError.appQuit(appName))
            return
        }
        guard let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false),
              !stopping else { return }

        if let current = content.windows.first(where: { $0.windowID == window.windowID }) {
            windowLostAt = nil
            // ウィンドウはあるのに映像が止まった (スリープ復帰など) ときは取り直す
            if streamFailed || stream == nil {
                if let old = stream { try? await old.stopCapture() }
                stream = nil
                do { try await startStream(on: current) } catch { NSLog("Rokuga: 録画を再開できませんでした: \(error)") }
            }
            return
        }

        // ウィンドウが消えた
        if let old = stream {
            stream = nil
            try? await old.stopCapture()
        }
        if windowLostAt == nil { windowLostAt = Date() }

        if options.followWindows, let next = replacementWindow(in: content.windows) {
            do {
                try await startStream(on: next)
                window = next
                windowLostAt = nil
            } catch {
                NSLog("Rokuga: 新しいウィンドウに切り替えられませんでした: \(error)")
            }
            return
        }
        if !options.followWindows || Date().timeIntervalSince(windowLostAt ?? Date()) > Self.windowWaitLimit {
            await stopAndReport(RokugaError.windowClosed)
        }
    }

    /// 録画を始めたあとに現れた、同じアプリ (またはその子プロセス) のウィンドウのうち、いちばん大きいもの。
    /// 録画開始時からあったウィンドウ (Zoom のホーム画面など) には切り替えない
    @MainActor
    private func replacementWindow(in windows: [SCWindow]) -> SCWindow? {
        windows.filter { candidate in
            guard candidate.windowLayer == 0, candidate.isOnScreen,
                  candidate.frame.width >= 320, candidate.frame.height >= 240,
                  !initialWindowIDs.contains(candidate.windowID),
                  let owner = candidate.owningApplication?.processID else { return false }
            return owner == appPID || responsiblePID(for: owner) == appPID
        }
        .max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
    }

    @MainActor
    private func stopAndReport(_ error: Error) async {
        guard !stopping else { return }
        do {
            try await stop()
            onUnexpectedStop?(error)
        } catch {
            onUnexpectedStop?(error)
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor in
            guard self.stream === stream else { return }
            self.streamFailed = true
            await self.checkWindow()
        }
    }

    // MARK: - 書き込み (queue 上)

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        if type == .audio {
            if let debugAudioInput, let sessionStart, debugAudioInput.isReadyForMoreMediaData,
               sampleBuffer.presentationTimeStamp >= sessionStart {
                debugAudioInput.append(sampleBuffer)
            }
            return
        }
        guard type == .screen, !finished, sampleBuffer.isValid,
              let writer, let videoInput,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let rawStatus = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: rawStatus) == .complete
        else { return }

        let pts = sampleBuffer.presentationTimeStamp
        if sessionStart == nil {
            writer.startSession(atSourceTime: pts)
            sessionStart = pts
            mixer?.begin(at: pts)
        }
        // 切り替え直後などに時刻が前後したフレームは捨てる
        if let last = lastVideoFrame, pts <= last.presentationTimeStamp { return }
        if videoInput.isReadyForMoreMediaData, videoInput.append(sampleBuffer) {
            frameCount += 1
            lastFrameAt = Date()
            lastVideoFrame = sampleBuffer
        }
    }

    private func startMixTimer() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100))
        timer.setEventHandler { [weak self] in
            self?.writeMixedAudio(upTo: CMClockGetTime(CMClockGetHostTimeClock()) - Self.mixDelay)
        }
        timer.resume()
        mixTimer = timer
    }

    private func writeMixedAudio(upTo time: CMTime) {
        guard !finished, sessionStart != nil, let mixer, let audioInput,
              let rendered = mixer.render(upTo: time, separately: !speakerInputs.isEmpty) else { return }
        if audioInput.isReadyForMoreMediaData {
            audioInput.append(rendered.mix)
        }
        for (input, buffer) in zip(speakerInputs, rendered.sources) where input.isReadyForMoreMediaData {
            input.append(buffer)
        }
    }

    // MARK: - 状態

    struct Status {
        var frames: Int
        var lastFrameAt: Date?
        var appLevel: Float?
        var appLastSound: Date?
        var micLevel: Float?
        var micLastSound: Date?
        var windowTitle: String
        /// ウィンドウが消えて、新しいウィンドウを待っている
        var waitingSince: Date?
    }

    @MainActor
    var status: Status {
        let app = appSource.flatMap { source in mixer.map { $0.level(of: source) } }
        let mic = micSource.flatMap { source in mixer.map { $0.level(of: source) } }
        let title = window.title.flatMap { $0.isEmpty ? nil : "\(appName) — \($0)" } ?? appName
        let (frames, lastFrameAt) = queue.sync { (frameCount, self.lastFrameAt) }
        return Status(frames: frames, lastFrameAt: lastFrameAt,
                      appLevel: app?.rms, appLastSound: app?.lastSound,
                      micLevel: mic?.rms, micLastSound: mic?.lastSound,
                      windowTitle: title, waitingSince: windowLostAt)
    }

    // MARK: - 停止

    @MainActor
    private func stopAudioSources() {
        audioTap?.stop()
        audioTap = nil
        mic?.stop()
        mic = nil
    }

    /// 録画を止めて mp4 を書き終える。映像が1枚も届かなかったときはファイルを消してエラーを投げる
    @MainActor
    func stop() async throws {
        guard !stopping else { return }
        stopping = true
        monitorTask?.cancel()
        if let stream {
            self.stream = nil
            try? await stream.stopCapture()
        }
        stopAudioSources()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                mixTimer?.cancel()
                mixTimer = nil
                guard !finished, let writer else { return continuation.resume() }
                guard sessionStart != nil else {
                    finished = true
                    writer.cancelWriting()
                    try? FileManager.default.removeItem(at: outputURL)
                    return continuation.resume(throwing: RokugaError.noFrames)
                }
                let end = CMClockGetTime(CMClockGetHostTimeClock())
                // 残りの音をすべて書き出す
                writeMixedAudio(upTo: end)
                finished = true
                // 最後のフレームを停止した時刻まで表示し続ける
                if let last = lastVideoFrame, let videoInput, videoInput.isReadyForMoreMediaData,
                   end > last.presentationTimeStamp + CMTime(value: 1, timescale: CMTimeScale(options.fps)) {
                    var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: end, decodeTimeStamp: .invalid)
                    var copy: CMSampleBuffer?
                    if CMSampleBufferCreateCopyWithNewTiming(allocator: kCFAllocatorDefault, sampleBuffer: last,
                                                             sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                                             sampleBufferOut: &copy) == noErr, let copy {
                        videoInput.append(copy)
                    }
                }
                lastVideoFrame = nil
                writer.endSession(atSourceTime: end)
                videoInput?.markAsFinished()
                audioInput?.markAsFinished()
                speakerInputs.forEach { $0.markAsFinished() }
                debugAudioInput?.markAsFinished()
                writer.finishWriting {
                    if writer.status == .completed {
                        continuation.resume()
                    } else {
                        continuation.resume(throwing: RokugaError.writerFailed(writer.error?.localizedDescription ?? "不明なエラー"))
                    }
                }
            }
        }
    }
}
