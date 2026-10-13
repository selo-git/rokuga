import Accelerate
import AVFoundation
import CoreMedia

/// 複数の音 (アプリの音・マイク) を、それぞれのホスト時刻に合わせて並べ、1本のステレオ (48kHz) にまとめる。
/// 各音源は届くまでに少し遅れがあるので、書き出す側は現在時刻より少し前までを render する。
final class AudioMixer {
    static let sampleRate = 48000.0
    static let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2)!

    final class Source {
        fileprivate var converter: AVAudioConverter?
        fileprivate var converterInput: AVAudioFormat?
        /// channels[c][0] が、ミキサーの書き出し済み位置 (emitted) のサンプル
        fileprivate var channels: [[Float]] = [[], []]
        /// 前回書いた末尾の位置。わずかなずれは詰めて、音が途切れたりプチッと鳴ったりしないようにする
        fileprivate var next: Int64?
        fileprivate var level: Float = 0
        fileprivate var lastSoundAt: Date?
    }

    private let lock = NSLock()
    private let origin: CMTime
    private var sources: [Source] = []
    /// origin からのサンプル位置。ここより前は書き出し済み
    private var emitted: Int64 = 0
    private var formatDescription: CMAudioFormatDescription?

    init(origin: CMTime) {
        self.origin = origin
        CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: Self.format.streamDescription,
                                       layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil,
                                       extensions: nil, formatDescriptionOut: &formatDescription)
    }

    func addSource() -> Source {
        lock.lock()
        defer { lock.unlock() }
        let source = Source()
        sources.append(source)
        return source
    }

    func position(of time: CMTime) -> Int64 {
        Int64(((time - origin).seconds * Self.sampleRate).rounded())
    }

    /// 直近の音量 (RMS) と、最後に無音でない音が来た時刻
    func level(of source: Source) -> (rms: Float, lastSound: Date?) {
        lock.lock()
        defer { lock.unlock() }
        return (source.level, source.lastSoundAt)
    }

    func add(_ buffer: AVAudioPCMBuffer, at pts: CMTime, to source: Source) {
        lock.lock()
        defer { lock.unlock() }
        guard let converted = convert(buffer, for: source), let data = converted.floatChannelData else { return }
        let frames = Int(converted.frameLength)
        guard frames > 0 else { return }
        let channelCount = Int(converted.format.channelCount)

        var rms: Float = 0
        vDSP_rmsqv(data[0], 1, &rms, vDSP_Length(frames))
        // メーター用に、短い音でも見えるよう半減期0.5秒でゆっくり下げる
        source.level = max(rms, source.level * powf(0.5, Float(frames) / Float(Self.sampleRate / 2)))
        if rms > 0.0005 { source.lastSoundAt = Date() }

        var start = position(of: pts)
        if let next = source.next, abs(start - next) < Int64(Self.sampleRate * 0.03) { start = next }
        source.next = start + Int64(frames)

        let skip = Int(max(0, emitted - start))
        let offset = Int(start + Int64(skip) - emitted)
        // 書き出し済みの範囲や、時刻がおかしく遠い先の音は捨てる
        guard skip < frames, offset < Int(Self.sampleRate * 30) else { return }
        let count = frames - skip
        for c in 0..<2 {
            // モノラルのマイクは左右両方に入れる
            let input = data[min(c, channelCount - 1)] + skip
            if source.channels[c].count < offset + count {
                source.channels[c].append(contentsOf: repeatElement(0, count: offset + count - source.channels[c].count))
            }
            source.channels[c].withUnsafeMutableBufferPointer { output in
                (output.baseAddress! + offset).update(from: input, count: count)
            }
        }
    }

    /// 48kHz の非インターリーブ (チャンネル数は元のまま) に変換する
    private func convert(_ buffer: AVAudioPCMBuffer, for source: Source) -> AVAudioPCMBuffer? {
        let inputFormat = buffer.format
        guard let outputFormat = AVAudioFormat(standardFormatWithSampleRate: Self.sampleRate,
                                               channels: inputFormat.channelCount) else { return nil }
        if inputFormat == outputFormat { return buffer }
        if source.converterInput != inputFormat {
            source.converter = AVAudioConverter(from: inputFormat, to: outputFormat)
            source.converterInput = inputFormat
        }
        guard let converter = source.converter else { return nil }
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * Self.sampleRate / inputFormat.sampleRate) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { return nil }
        var consumed = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if consumed {
                inputStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            inputStatus.pointee = .haveData
            return buffer
        }
        return status == .error ? nil : output
    }

    /// 書き出しの開始位置を決める。これより前に届いていた音は捨てる
    func begin(at time: CMTime) {
        lock.lock()
        defer { lock.unlock() }
        let start = position(of: time)
        let drop = Int(start - emitted)
        guard drop > 0 else { return }
        for source in sources {
            for c in 0..<2 { source.channels[c].removeFirst(min(drop, source.channels[c].count)) }
        }
        emitted = start
    }

    struct Rendered {
        /// すべての音源を足し合わせたもの
        let mix: CMSampleBuffer
        /// 音源ごとの音 (separately: true のとき。addSource した順)
        let sources: [CMSampleBuffer]
    }

    /// 書き出し済みの位置から time までを足し合わせて、AVAssetWriter に渡せる形で返す
    func render(upTo time: CMTime, separately: Bool = false) -> Rendered? {
        lock.lock()
        defer { lock.unlock() }
        let end = position(of: time)
        guard end > emitted else { return nil }
        let frames = Int(end - emitted)
        guard let mix = AVAudioPCMBuffer(pcmFormat: Self.format, frameCapacity: AVAudioFrameCount(frames)),
              let output = mix.floatChannelData else { return nil }
        mix.frameLength = AVAudioFrameCount(frames)
        var separate: [AVAudioPCMBuffer] = []
        for c in 0..<2 { output[c].initialize(repeating: 0, count: frames) }
        for source in sources {
            let own = separately ? AVAudioPCMBuffer(pcmFormat: Self.format, frameCapacity: AVAudioFrameCount(frames)) : nil
            own?.frameLength = AVAudioFrameCount(frames)
            for c in 0..<2 {
                own?.floatChannelData?[c].initialize(repeating: 0, count: frames)
                let n = min(frames, source.channels[c].count)
                guard n > 0 else { continue }
                source.channels[c].withUnsafeBufferPointer { input in
                    vDSP_vadd(input.baseAddress!, 1, output[c], 1, output[c], 1, vDSP_Length(n))
                    own?.floatChannelData?[c].update(from: input.baseAddress!, count: n)
                }
                source.channels[c].removeFirst(n)
            }
            if let own { separate.append(own) }
        }
        for c in 0..<2 {
            var low: Float = -1, high: Float = 1
            vDSP_vclip(output[c], 1, &low, &high, output[c], 1, vDSP_Length(frames))
        }
        let pts = origin + CMTime(value: emitted, timescale: CMTimeScale(Self.sampleRate))
        emitted = end
        guard let mixBuffer = makeSampleBuffer(mix, at: pts) else { return nil }
        return Rendered(mix: mixBuffer, sources: separate.compactMap { makeSampleBuffer($0, at: pts) })
    }

    private func makeSampleBuffer(_ buffer: AVAudioPCMBuffer, at pts: CMTime) -> CMSampleBuffer? {
        guard let formatDescription else { return nil }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(Self.sampleRate)),
                                        presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var sampleBuffer: CMSampleBuffer?
        guard CMSampleBufferCreate(allocator: kCFAllocatorDefault, dataBuffer: nil, dataReady: false,
                                   makeDataReadyCallback: nil, refcon: nil, formatDescription: formatDescription,
                                   sampleCount: CMItemCount(buffer.frameLength), sampleTimingEntryCount: 1,
                                   sampleTimingArray: &timing, sampleSizeEntryCount: 0, sampleSizeArray: nil,
                                   sampleBufferOut: &sampleBuffer) == noErr,
              let sampleBuffer,
              CMSampleBufferSetDataBufferFromAudioBufferList(sampleBuffer, blockBufferAllocator: kCFAllocatorDefault,
                                                             blockBufferMemoryAllocator: kCFAllocatorDefault,
                                                             flags: 0, bufferList: buffer.audioBufferList) == noErr
        else { return nil }
        return sampleBuffer
    }
}

enum MicError: LocalizedError {
    case permissionDenied
    case noInputDevice

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "マイクの使用が許可されていません。システム設定 > プライバシーとセキュリティ > マイク で Rokuga を許可してください。"
        case .noInputDevice:
            return "マイク(入力デバイス)が見つかりません。"
        }
    }
}

/// 既定の入力デバイス (マイク) の音を取る。録音中にイヤホンの抜き差しなどで入力が変わったら、取り直す
final class MicCapture {
    private let engine = AVAudioEngine()
    private var onBuffer: ((AVAudioPCMBuffer, CMTime) -> Void)?
    private var observer: NSObjectProtocol?

    static var deviceName: String? {
        AVCaptureDevice.default(for: .audio)?.localizedName
    }

    static func ensurePermission() async throws {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return
        case .notDetermined:
            if await AVCaptureDevice.requestAccess(for: .audio) { return }
            throw MicError.permissionDenied
        default:
            throw MicError.permissionDenied
        }
    }

    func start(_ onBuffer: @escaping (AVAudioPCMBuffer, CMTime) -> Void) throws {
        self.onBuffer = onBuffer
        try startEngine()
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
                                                          object: engine, queue: .main) { [weak self] _ in
            guard let self, self.onBuffer != nil else { return }
            self.engine.inputNode.removeTap(onBus: 0)
            self.engine.stop()
            do { try self.startEngine() } catch { NSLog("Rokuga: マイクを取り直せませんでした: \(error)") }
        }
    }

    private func startEngine() throws {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw MicError.noInputDevice }
        input.installTap(onBus: 0, bufferSize: 2048, format: format) { [weak self] buffer, when in
            let pts = when.isHostTimeValid
                ? CMClockMakeHostTimeFromSystemUnits(when.hostTime)
                : CMClockGetTime(CMClockGetHostTimeClock())
            self?.onBuffer?(buffer, pts)
        }
        engine.prepare()
        try engine.start()
    }

    func stop() {
        onBuffer = nil
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }
}
