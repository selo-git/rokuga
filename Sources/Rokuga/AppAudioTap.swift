import AppKit
import AudioToolbox
import AVFoundation
import CoreAudio
import CoreMedia
import Foundation

// Chrome のヘルパーや Safari の WebKit プロセスなど、アプリ本体の代わりに音を鳴らしている子プロセスを見つけるのに使う
@_silgen_name("responsibility_get_pid_responsible_for_pid")
private func responsibility_get_pid_responsible_for_pid(_ pid: pid_t) -> pid_t

/// そのプロセスを起動した「持ち主」のアプリのPID (Chrome のヘルパーなら Chrome 本体)
func responsiblePID(for pid: pid_t) -> pid_t {
    responsibility_get_pid_responsible_for_pid(pid)
}

enum AudioTapError: LocalizedError {
    case failed(String, OSStatus)

    var errorDescription: String? {
        switch self {
        case .failed(let step, let status):
            return "アプリの音を取り込めませんでした (\(step): \(status))"
        }
    }
}

private func check(_ status: OSStatus, _ step: String) throws {
    if status != noErr { throw AudioTapError.failed(step, status) }
}

private func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector,
                               mScope: kAudioObjectPropertyScopeGlobal,
                               mElement: kAudioObjectPropertyElementMain)
}

private func readValue<T: BitwiseCopyable>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ initial: T) -> T? {
    var addr = address(selector)
    var size = UInt32(MemoryLayout<T>.size)
    var value = initial
    return AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &value) == noErr ? value : nil
}

private func readString(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
    var addr = address(selector)
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    var value: Unmanaged<CFString>?
    guard AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &value) == noErr else { return nil }
    return value?.takeRetainedValue() as String?
}

private func readObjectList(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> [AudioObjectID] {
    var addr = address(selector)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(object, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
    var list = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    guard AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &list) == noErr else { return [] }
    return list
}

/// 指定したアプリ(と、その代わりに音を鳴らしている子プロセス)の音だけを Core Audio のプロセスタップで取り出す。
/// mute = true のときは、取り出した音をスピーカーからは鳴らさない。
final class AppAudioTap {
    let pid: pid_t
    let bundleID: String?
    private(set) var mute: Bool
    /// 取り出した音と、その先頭のホスト時刻 (ScreenCaptureKit の映像と同じ時計)。
    /// バッファはコールバックの中でだけ有効
    var onBuffer: ((AVAudioPCMBuffer, CMTime) -> Void)?

    private(set) var format = AudioStreamBasicDescription()
    private var audioFormat: AVAudioFormat?
    private var tapDescription: CATapDescription?
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var processListener: AudioObjectPropertyListenerBlock?
    private let queue = DispatchQueue(label: "rokuga.audio-tap", qos: .userInteractive)

    // タイムスタンプはサンプル数から連続的に作り、ホスト時刻と 40ms 以上ずれたら合わせ直す
    private var anchorHostTime: CMTime?
    private var anchorSampleTime: Double = 0

    init(pid: pid_t, bundleID: String?, mute: Bool) {
        self.pid = pid
        self.bundleID = bundleID
        self.mute = mute
    }

    /// 対象アプリに属する、音を出す(出したことのある)プロセスの一覧
    func matchingProcesses() -> [AudioObjectID] {
        let me = getpid()
        // 同じアプリを別に起動している場合 (Chrome を2つ起動しているなど)、そちらの子プロセスの音は混ぜない
        let otherInstances = Set((bundleID.map { NSRunningApplication.runningApplications(withBundleIdentifier: $0) } ?? [])
            .map(\.processIdentifier)).subtracting([pid])
        let all = readObjectList(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList)
        return all.filter { object in
            guard let p = readValue(object, kAudioProcessPropertyPID, pid_t(0)), p > 0, p != me else { return false }
            let responsible = responsiblePID(for: p)
            if p == pid || responsible == pid { return true }
            // ターミナルから起動された場合などは持ち主をたどれないので、バンドルIDで子プロセスを判定する
            if let bundleID, !otherInstances.contains(p), !otherInstances.contains(responsible),
               let b = readString(object, kAudioProcessPropertyBundleID), b.hasPrefix(bundleID + ".") {
                return true
            }
            return false
        }
    }

    func start() throws {
        let description = CATapDescription(stereoMixdownOfProcesses: matchingProcesses())
        description.uuid = UUID()
        description.name = "Rokuga"
        description.isPrivate = true
        description.muteBehavior = mute ? .muted : .unmuted
        tapDescription = description
        try check(AudioHardwareCreateProcessTap(description, &tapID), "タップの作成")

        guard let tapFormat = readValue(tapID, kAudioTapPropertyFormat, AudioStreamBasicDescription()),
              tapFormat.mSampleRate > 0, tapFormat.mBytesPerFrame > 0 else {
            stop()
            throw AudioTapError.failed("音声フォーマットの取得", -1)
        }
        format = tapFormat
        guard let audioFormat = AVAudioFormat(streamDescription: &format) else {
            stop()
            throw AudioTapError.failed("音声フォーマットの作成", -1)
        }
        self.audioFormat = audioFormat

        // タップだけを入力に持つ非公開の集約デバイスを作り、そこから音を受け取る
        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Rokuga Tap",
            kAudioAggregateDeviceUIDKey: "local.haru.rokuga.tap.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapUIDKey: description.uuid.uuidString,
                kAudioSubTapDriftCompensationKey: true,
            ]],
        ]
        do {
            try check(AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &aggregateID), "集約デバイスの作成")
            try check(AudioDeviceCreateIOProcIDWithBlock(&ioProcID, aggregateID, queue) { [weak self] _, input, inputTime, _, _ in
                self?.handle(input, inputTime)
            }, "音声の受け取り準備")
            try check(AudioDeviceStart(aggregateID, ioProcID), "音声の受け取り開始")
        } catch {
            stop()
            throw error
        }

        // 録画中に新しく音を出し始めた子プロセス (動画の再生開始など) もタップに加える
        var addr = address(kAudioHardwarePropertyProcessObjectList)
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.refreshProcesses() }
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, queue, listener) == noErr {
            processListener = listener
        }
    }

    private func refreshProcesses() {
        guard let description = tapDescription, tapID != kAudioObjectUnknown else { return }
        let processes = matchingProcesses()
        guard Set(processes) != Set(description.processes) else { return }
        description.processes = processes
        let status = apply(description)
        if status != noErr { NSLog("Rokuga: タップの対象プロセスを更新できませんでした: \(status)") }
    }

    /// 録画を止めずに、スピーカーから鳴らすかどうかを切り替える
    func setMute(_ mute: Bool) throws {
        try queue.sync {
            guard let description = tapDescription, tapID != kAudioObjectUnknown else { return }
            description.muteBehavior = mute ? .muted : .unmuted
            try check(apply(description), "ミュートの切り替え")
            self.mute = mute
        }
    }

    /// 作成済みのタップの設定 (対象プロセス・ミュート) を書き換える
    private func apply(_ description: CATapDescription) -> OSStatus {
        var addr = address(kAudioTapPropertyDescription)
        var value = Unmanaged.passUnretained(description).toOpaque()
        return AudioObjectSetPropertyData(tapID, &addr, 0, nil,
                                          UInt32(MemoryLayout<UnsafeMutableRawPointer>.size), &value)
    }

    private func handle(_ input: UnsafePointer<AudioBufferList>, _ inputTime: UnsafePointer<AudioTimeStamp>) {
        guard let audioFormat,
              let buffer = AVAudioPCMBuffer(pcmFormat: audioFormat, bufferListNoCopy: input, deallocator: nil),
              buffer.frameLength > 0 else { return }

        let time = inputTime.pointee
        let hostTime = time.mFlags.contains(.hostTimeValid)
            ? CMClockMakeHostTimeFromSystemUnits(time.mHostTime)
            : CMClockGetTime(CMClockGetHostTimeClock())
        let rate = CMTimeScale(format.mSampleRate)
        var pts = hostTime
        if time.mFlags.contains(.sampleTimeValid) {
            if let anchor = anchorHostTime {
                let predicted = anchor + CMTime(value: CMTimeValue(time.mSampleTime - anchorSampleTime), timescale: rate)
                if abs((predicted - hostTime).seconds) < 0.04 {
                    pts = predicted
                } else {
                    anchorHostTime = hostTime
                    anchorSampleTime = time.mSampleTime
                }
            } else {
                anchorHostTime = hostTime
                anchorSampleTime = time.mSampleTime
            }
        }
        onBuffer?(buffer, pts)
    }

    /// 停止するとタップが消え、ミュートしていたアプリの音は元どおりスピーカーから鳴る
    func stop() {
        if let processListener {
            var addr = address(kAudioHardwarePropertyProcessObjectList)
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, queue, processListener)
            self.processListener = nil
        }
        if aggregateID != kAudioObjectUnknown {
            if let ioProcID {
                AudioDeviceStop(aggregateID, ioProcID)
                AudioDeviceDestroyIOProcID(aggregateID, ioProcID)
                self.ioProcID = nil
            }
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
        // 進行中のコールバックが終わるのを待つ
        queue.sync {}
    }

    deinit { stop() }
}
