import AppKit
import ScreenCaptureKit
import SwiftUI
import UniformTypeIdentifiers
import UserNotifications

struct WindowItem: Identifiable {
    let window: SCWindow
    let appName: String
    let title: String
    let icon: NSImage?

    var id: CGWindowID { window.windowID }
    /// false: 最小化中・別のデスクトップにある・隠されている
    var isOnScreen: Bool { window.isOnScreen }
}

/// 選んだウィンドウが、隠したまま録画できるかどうかの案内
enum OcclusionNote {
    case chromiumNeedsRelaunch(String)
    case chromiumReady(String)
    case general
}

enum RecordingState: Equatable {
    case idle
    case starting
    case recording(since: Date)
    case stopping
}

/// 一覧に出すウィンドウ。小さすぎるものや、タイトルのない画面外のウィンドウ(アプリ内部のもの)は除く
func shareableWindows() async throws -> [SCWindow] {
    let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
    let myPID = ProcessInfo.processInfo.processIdentifier
    return content.windows.filter { window in
        guard window.windowLayer == 0, let app = window.owningApplication, app.processID != myPID,
              window.frame.width >= 120, window.frame.height >= 80 else { return false }
        return window.isOnScreen || !(window.title ?? "").isEmpty
    }
}

@MainActor
final class AppModel: ObservableObject {
    @Published var windows: [WindowItem] = []
    @Published var thumbnails: [CGWindowID: NSImage] = [:]
    @Published var selectedID: CGWindowID?
    @Published var state: RecordingState = .idle
    @Published var recordingTitle = ""
    @Published var elapsed: TimeInterval = 0
    @Published var appLevel: Float?
    @Published var micLevel: Float?
    @Published var recordingAppName = ""
    /// 録画中の映像 (動画に書き込んだフレームを縮小したもの)
    @Published var preview: CGImage?
    @Published var waitingForWindow = false
    /// 録画中のアプリの音を録っているか (「スピーカーでも聞く」の切り替えを出すかどうか)
    @Published var recordingAppAudio = false
    @Published var warning: String?
    @Published var errorMessage: String?
    @Published var needsPermission = false
    @Published var lastSaved: URL?
    @Published var relaunching = false

    @AppStorage("fps") var fps = 30
    @AppStorage("recordAudio") var recordAudio = true
    @AppStorage("muteAudio") var muteAudio = true
    @AppStorage("recordMic") var recordMic = false
    @AppStorage("followWindows") var followWindows = true
    @AppStorage("autoTranscribe") var autoTranscribe = true
    @AppStorage("language") var language = "ja"

    // 文字起こし (1本ずつ順番に処理する)
    // (変わるたびにメニューバーと Dock の表示も更新する)
    @Published var transcribing: URL? { didSet { updateTranscriptionIndicators() } }
    @Published var transcriptionProgress: Double = 0 { didSet { updateTranscriptionIndicators() } }
    @Published var transcriptionQueue: [URL] = [] { didSet { updateTranscriptionIndicators() } }
    @Published var lastTranscript: URL? { didSet { updateTranscriptionIndicators() } }
    @Published var transcriptionError: String? { didSet { updateTranscriptionIndicators() } }
    /// 文字起こし用のモデルをダウンロード中 (初回のみ)
    @Published var downloadingModel = false { didSet { updateTranscriptionIndicators() } }
    private let transcriptionStatusItem = TranscriptionStatusItem()
    private var transcriptionTask: Task<Void, Never>?

    let saveFolder = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Movies/Rokuga", isDirectory: true)

    private var recorder: WindowRecorder?
    private var requestedPermission = false
    private var timer: Timer?
    private var previewTimer: Timer?
    private var renderingPreview = false
    private let statusItem = RecordingStatusItem()

    var isRecording: Bool { state != .idle }

    init() {
        statusItem.onStop = { [weak self] in self?.stopRecording() }
        statusItem.onToggleMute = { [weak self] in
            guard let self else { return }
            self.setMuted(!self.muteAudio)
        }
        statusItem.onOpenFolder = { [weak self] in self?.openSaveFolder() }
        transcriptionStatusItem.onCancel = { [weak self] in self?.cancelTranscription() }
        transcriptionStatusItem.onDismiss = { [weak self] in
            self?.lastTranscript = nil
            self?.transcriptionError = nil
        }
        // Rokuga を前面に出したら、Dock の「✓」は見たものとして消す (メニューバーの表示は開くか閉じるまで残す)
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil,
                                               queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.unseenTranscript = false
                self.updateDockBadge()
            }
        }
    }

    /// 文字起こしの状態を、メニューバー (TranscriptionStatusItem) と Dock アイコンのバッジに出す
    private func updateTranscriptionIndicators() {
        if let video = transcribing {
            let progress = transcriptionProgress
            transcriptionStatusItem.set(.working(progress: progress, file: video.lastPathComponent,
                                                 downloading: downloadingModel, waiting: transcriptionQueue.count))
        } else if let error = transcriptionError {
            transcriptionStatusItem.set(.failed(error.components(separatedBy: "\n").first ?? error))
        } else if let text = lastTranscript {
            transcriptionStatusItem.set(.done(text))
        } else {
            transcriptionStatusItem.set(.hidden)
        }
        updateDockBadge()
    }

    /// 完了の「✓」を、Rokuga を前面に出して見るまで残すための印
    private var unseenTranscript = false

    /// Dock アイコンのバッジ。録画中は「録画中」、それ以外は文字起こしの状態
    private func updateDockBadge() {
        guard let app = NSApp else { return }
        let label: String?
        if isRecording {
            label = "録画中"
        } else if transcribing != nil {
            label = "\(Int(transcriptionProgress * 100))%"
        } else if transcriptionError != nil {
            label = "!"
        } else if lastTranscript != nil, unseenTranscript {
            label = "✓"
        } else {
            label = nil
        }
        if app.dockTile.badgeLabel != label { app.dockTile.badgeLabel = label }
    }

    func refreshWindows() {
        Task { await reloadWindows() }
    }

    private func reloadWindows() async {
        do {
            let found = try await shareableWindows()
            needsPermission = false
            windows = found.map { window in
                let app = window.owningApplication
                let running = app.flatMap { NSRunningApplication(processIdentifier: $0.processID) }
                return WindowItem(window: window,
                                  appName: app?.applicationName ?? "不明なアプリ",
                                  title: window.title ?? "",
                                  icon: running?.icon)
            }
            .sorted { ($0.isOnScreen ? 0 : 1, $0.appName) < ($1.isOnScreen ? 0 : 1, $1.appName) }
            if let selectedID, !windows.contains(where: { $0.id == selectedID }), !isRecording {
                self.selectedID = nil
            }
            await loadThumbnails()
        } catch {
            needsPermission = true
            windows = []
            // 許可を求めるダイアログを出し、システム設定の一覧に Rokuga を載せる (起動ごとに1回)
            if !requestedPermission, !CGPreflightScreenCaptureAccess() {
                requestedPermission = true
                CGRequestScreenCaptureAccess()
            }
        }
    }

    private func loadThumbnails() async {
        for item in windows where item.isOnScreen {
            let config = SCStreamConfiguration()
            let scale = min(1, 480 / max(item.window.frame.width, 1))
            config.width = Int(item.window.frame.width * scale * 2)
            config.height = Int(item.window.frame.height * scale * 2)
            config.showsCursor = false
            config.ignoreShadowsSingleWindow = true
            if let image = try? await SCScreenshotManager.captureImage(
                contentFilter: SCContentFilter(desktopIndependentWindow: item.window), configuration: config) {
                thumbnails[item.id] = NSImage(cgImage: image, size: .zero)
            }
        }
    }

    func occlusionNote(for id: CGWindowID?) -> OcclusionNote? {
        guard let item = windows.first(where: { $0.id == id }), let app = item.window.owningApplication else { return nil }
        guard OcclusionWorkaround.isChromium(app.bundleIdentifier) else { return .general }
        return OcclusionWorkaround.isEnabled(pid: app.processID)
            ? .chromiumReady(item.appName) : .chromiumNeedsRelaunch(item.appName)
    }

    /// 選んだブラウザを、隠れても描画を止めない設定で起動し直し、同じウィンドウを選び直す
    func relaunchForRecording() {
        guard let item = windows.first(where: { $0.id == selectedID }),
              let pid = item.window.owningApplication?.processID,
              let app = NSRunningApplication(processIdentifier: pid) else { return }
        let alert = NSAlert()
        alert.messageText = "\(item.appName) を再起動しますか?"
        alert.informativeText = "\(item.appName) を一度終了し、隠れていても描画を止めない設定で起動し直します。開いていたタブは復元されます。\n\nこの設定は今回の起動中だけ有効で、次にふつうに起動したときは元に戻ります。"
        alert.addButton(withTitle: "再起動")
        alert.addButton(withTitle: "キャンセル")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        relaunching = true
        errorMessage = nil
        Task {
            do {
                try await OcclusionWorkaround.relaunch(app)
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                await reloadWindows()
                selectedID = windows.first { $0.appName == item.appName && $0.title == item.title }?.id
                    ?? windows.first { $0.appName == item.appName && $0.isOnScreen }?.id
            } catch {
                errorMessage = error.localizedDescription
            }
            relaunching = false
        }
    }

    func startRecording() {
        guard state == .idle, let item = windows.first(where: { $0.id == selectedID }) else { return }
        state = .starting
        errorMessage = nil
        warning = nil
        let options = RecordingOptions(fps: fps, recordAudio: recordAudio, muteAudio: muteAudio,
                                       recordMic: recordMic, followWindows: followWindows)
        let url = nextOutputURL(appName: item.appName)
        Task {
            do {
                try FileManager.default.createDirectory(at: saveFolder, withIntermediateDirectories: true)
                let recorder = WindowRecorder(window: item.window, outputURL: url, options: options)
                recorder.onUnexpectedStop = { [weak self] error in
                    Task { @MainActor in self?.recordingEndedUnexpectedly(error) }
                }
                try await recorder.start()
                self.recorder = recorder
                recordingTitle = item.title.isEmpty ? item.appName : "\(item.appName) — \(item.title)"
                recordingAppName = item.appName
                recordingAppAudio = recorder.recordsAppAudio
                let since = Date()
                state = .recording(since: since)
                elapsed = 0
                timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                    Task { @MainActor in self?.tick() }
                }
                previewTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
                    Task { @MainActor in self?.updatePreview() }
                }
                statusItem.show(canToggleMute: recordingAppAudio)
                tick()
                updateDockBadge()
                // 録画が始まったことを音と通知で知らせる (通知は録画するウィンドウの外に出るので映像には入らない)
                NSSound(named: "Tink")?.play()
                notify(title: "録画を開始しました", body: recordingTitle, file: nil)
            } catch {
                state = .idle
                errorMessage = "録画を開始できませんでした。\n\(error.localizedDescription)"
                if (error as NSError).domain == SCStreamErrorDomain, !CGPreflightScreenCaptureAccess() {
                    needsPermission = true
                }
            }
        }
    }

    func stopRecording() {
        guard case .recording = state, let recorder else { return }
        state = .stopping
        Task {
            do {
                let duration = elapsed
                try await recorder.stop()
                lastSaved = recorder.outputURL
                NSSound(named: "Glass")?.play()
                notify(title: "録画を保存しました(\(formatDuration(duration)))", body: recorder.outputURL.lastPathComponent,
                       file: recorder.outputURL, reveal: true)
                if autoTranscribe { transcribe([recorder.outputURL]) }
            } catch {
                errorMessage = error.localizedDescription
            }
            finishSession()
        }
    }

    /// アプリ終了時: 録画中なら書き終えてから終了する
    func stopForTermination() async {
        guard let recorder else { return }
        try? await recorder.stop()
        finishSession()
    }

    private func recordingEndedUnexpectedly(_ error: Error) {
        guard let recorder, state != .stopping else { return }
        lastSaved = FileManager.default.fileExists(atPath: recorder.outputURL.path) ? recorder.outputURL : nil
        errorMessage = error.localizedDescription + (lastSaved != nil ? "ここまでの録画は保存されています。" : "")
        NSSound(named: "Basso")?.play()
        notify(title: "録画が終了しました", body: errorMessage ?? "", file: lastSaved, reveal: true)
        if autoTranscribe, let lastSaved { transcribe([lastSaved]) }
        finishSession()
        refreshWindows()
    }

    private func finishSession() {
        timer?.invalidate()
        timer = nil
        previewTimer?.invalidate()
        previewTimer = nil
        preview = nil
        waitingForWindow = false
        recorder = nil
        state = .idle
        appLevel = nil
        micLevel = nil
        warning = nil
        statusItem.hide()
        updateDockBadge()
    }

    private func tick() {
        guard case .recording(let since) = state, let recorder else { return }
        elapsed = Date().timeIntervalSince(since)
        let status = recorder.status
        appLevel = status.appLevel
        micLevel = status.micLevel
        recordingTitle = status.windowTitle
        waitingForWindow = status.waitingSince != nil
        func silentFor(_ seconds: TimeInterval, since last: Date?) -> Bool {
            elapsed > seconds && (last.map { Date().timeIntervalSince($0) > seconds } ?? true)
        }
        if let lostAt = status.waitingSince {
            let left = max(0, Int(WindowRecorder.windowWaitLimit - Date().timeIntervalSince(lostAt)))
            warning = "録画中のウィンドウが閉じられました。\(recordingAppName) の新しいウィンドウが開くのを待っています(音声は録り続けています)。あと \(left) 秒で自動的に終了して保存します。"
        } else if status.frames == 0, elapsed > 3 {
            warning = "映像が届いていません。ウィンドウが最小化されていないか確認してください。"
        } else if status.appLevel != nil, silentFor(60, since: status.appLastSound) {
            warning = "1分以上 \(recordingAppName) の音が入っていません。無音の場面でなければ、システム設定 > プライバシーとセキュリティ > 画面収録とシステムオーディオ録音 で「システムオーディオ録音のみ」に Rokuga が許可されているか確認してください。"
        } else if status.micLevel != nil, silentFor(30, since: status.micLastSound) {
            warning = "マイクの音が入っていません。システム設定 > プライバシーとセキュリティ > マイク で Rokuga が許可されているか確認してください。"
        } else {
            warning = nil
        }
        statusItem.update(elapsed: elapsed, muted: muteAudio)
    }

    /// 録画中の映像を1秒に10回ほど取り出して表示する。Rokuga のウィンドウが見えていないときは何もしない
    private func updatePreview() {
        guard let recorder, !renderingPreview,
              NSApp.windows.contains(where: { $0.identifier?.rawValue == "main" && $0.occlusionState.contains(.visible) })
        else { return }
        renderingPreview = true
        Task.detached(priority: .userInitiated) {
            let image = recorder.previewImage(maxSize: 960)
            await MainActor.run {
                if self.recorder === recorder { self.preview = image }
                self.renderingPreview = false
            }
        }
    }

    /// 録画中でも、アプリの音をスピーカーから鳴らすかどうかを切り替えられる。次の録画の設定にも引き継ぐ
    func setMuted(_ muted: Bool) {
        if let recorder {
            do {
                try recorder.setMuted(muted)
            } catch {
                errorMessage = error.localizedDescription
                return
            }
        }
        muteAudio = muted
        statusItem.update(elapsed: elapsed, muted: muted)
    }

    // MARK: - 文字起こし

    static let transcribableTypes: [UTType] = [.movie, .audio, .audiovisualContent]

    func chooseFilesToTranscribe() {
        let panel = NSOpenPanel()
        panel.title = "文字起こしする動画を選択"
        panel.prompt = "文字起こし"
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = Self.transcribableTypes
        panel.directoryURL = saveFolder
        guard panel.runModal() == .OK else { return }
        transcribe(panel.urls)
    }

    /// 文字起こしの順番待ちに加える。結果は動画と同じフォルダに <動画名>.txt / .srt で保存する
    func transcribe(_ urls: [URL]) {
        let files = urls.filter { url in
            guard let type = UTType(filenameExtension: url.pathExtension) else { return false }
            return Self.transcribableTypes.contains { type.conforms(to: $0) }
        }
        guard !files.isEmpty else {
            transcriptionError = "文字起こしできるのは動画・音声ファイルだけです。"
            return
        }
        transcriptionError = nil
        transcriptionQueue += files
        startNextTranscription()
    }

    func cancelTranscription() {
        transcriptionQueue.removeAll()
        transcriptionTask?.cancel()
    }

    private func startNextTranscription() {
        guard transcribing == nil, !transcriptionQueue.isEmpty else { return }
        let video = transcriptionQueue.removeFirst()
        transcribing = video
        transcriptionProgress = 0
        let language = self.language
        transcriptionTask = Task {
            do {
                if !ModelDownloader.isReady {
                    guard confirmModelDownload() else {
                        transcriptionQueue.removeAll()
                        transcribing = nil
                        return
                    }
                    downloadingModel = true
                    defer { downloadingModel = false }
                    try await ModelDownloader.downloadMissing { progress in
                        Task { @MainActor in self.transcriptionProgress = progress }
                    }
                    transcriptionProgress = 0
                }
                let text = try await Transcriber.transcribe(video: video, language: language) { progress in
                    Task { @MainActor in self.transcriptionProgress = progress }
                }
                unseenTranscript = !NSApp.isActive
                lastTranscript = text
                // 通知を切っていても気づけるよう、音と Dock アイコンのバウンドでも知らせる
                NSSound(named: "Glass")?.play()
                NSApp.requestUserAttention(.informationalRequest)
                notify(title: "文字起こしが完了しました", body: text.lastPathComponent, file: text)
            } catch is CancellationError {
            } catch {
                transcriptionError = "\(video.lastPathComponent) を文字起こしできませんでした。\n\(error.localizedDescription)"
                notify(title: "文字起こしできませんでした", body: video.lastPathComponent, file: nil)
            }
            transcribing = nil
            startNextTranscription()
        }
    }

    /// 初めて文字起こしするときだけ、モデルのダウンロードを確認する
    private func confirmModelDownload() -> Bool {
        let alert = NSAlert()
        alert.messageText = "文字起こしの準備"
        alert.informativeText = "初めて文字起こしするときは、文字起こし用のモデル(約1.6GB)をダウンロードします。ダウンロードは1回だけです。文字起こしはすべてこの Mac の中で行い、音声を外部に送ることはありません。"
        alert.addButton(withTitle: "ダウンロード")
        alert.addButton(withTitle: "キャンセル")
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// 完了通知。クリックするとできたファイルを開く (AppDelegate で処理)
    /// - Parameter reveal: true ならクリックで Finder に表示 (動画用)、false ならファイルを開く
    private func notify(title: String, body: String, file: URL?, reveal: Bool = false) {
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            if let file { content.userInfo = ["file": file.path, "reveal": reveal] }
            center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }

    func openSaveFolder() {
        try? FileManager.default.createDirectory(at: saveFolder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(saveFolder)
    }

    private func nextOutputURL(appName: String) -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let safeName = appName.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        return saveFolder.appendingPathComponent("\(formatter.string(from: Date()))_\(safeName).mp4")
    }

    func openPermissionSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
    }
}

/// 録画中だけメニューバーに「● 00:12」を出し、そこから停止・音の切り替えなどをできるようにする
@MainActor
final class RecordingStatusItem: NSObject {
    var onStop: (() -> Void)?
    var onToggleMute: (() -> Void)?
    var onOpenFolder: (() -> Void)?
    private var item: NSStatusItem?
    private var muteItem: NSMenuItem?

    func show(canToggleMute: Bool) {
        guard item == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        func add(_ title: String, _ action: Selector) -> NSMenuItem {
            let menuItem = NSMenuItem(title: title, action: action, keyEquivalent: "")
            menuItem.target = self
            menu.addItem(menuItem)
            return menuItem
        }
        _ = add("録画を停止して保存", #selector(stopClicked))
        if canToggleMute {
            muteItem = add("スピーカーでも聞く", #selector(muteClicked))
        }
        menu.addItem(.separator())
        _ = add("Rokuga を表示", #selector(showClicked))
        _ = add("保存先フォルダを開く", #selector(folderClicked))
        item.menu = menu
        self.item = item
        update(elapsed: 0, muted: true)
    }

    func update(elapsed: TimeInterval, muted: Bool) {
        muteItem?.state = muted ? .off : .on
        guard let button = item?.button else { return }
        let text = NSMutableAttributedString(string: "● ", attributes: [.foregroundColor: NSColor.systemRed])
        text.append(NSAttributedString(string: formatDuration(elapsed), attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular),
        ]))
        button.attributedTitle = text
    }

    func hide() {
        if let item { NSStatusBar.system.removeStatusItem(item) }
        item = nil
        muteItem = nil
    }

    @objc private func stopClicked() { onStop?() }
    @objc private func muteClicked() { onToggleMute?() }
    @objc private func folderClicked() { onOpenFolder?() }

    @objc private func showClicked() {
        NSApp.activate(ignoringOtherApps: true)
        NSApp.windows.first { $0.identifier?.rawValue == "main" }?.makeKeyAndOrderFront(nil)
    }
}

func formatDuration(_ seconds: TimeInterval) -> String {
    let total = Int(seconds)
    let h = total / 3600, m = total / 60 % 60, s = total % 60
    return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
}

/// 文字起こしの状態をメニューバーに出す。通知を切っていても、ウィンドウを閉じていても分かるようにする
/// - 処理中: 「文字起こし 42%」
/// - 完了: 緑の「✓ 文字起こし完了」(開くか閉じるまで残る)
/// - 失敗: 「⚠ 文字起こし失敗」
@MainActor
final class TranscriptionStatusItem: NSObject {
    enum State: Equatable {
        case hidden
        case working(progress: Double, file: String, downloading: Bool, waiting: Int)
        case done(URL)
        case failed(String)
    }

    var onCancel: (() -> Void)?
    var onDismiss: (() -> Void)?
    private var item: NSStatusItem?
    private var state: State = .hidden

    func set(_ newState: State) {
        guard newState != state else { return }
        let kindChanged: Bool
        switch (state, newState) {
        case (.working, .working): kindChanged = false
        default: kindChanged = true
        }
        state = newState
        if case .hidden = newState {
            if let item { NSStatusBar.system.removeStatusItem(item) }
            item = nil
            return
        }
        if item == nil { item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength) }
        updateTitle()
        if kindChanged { item?.menu = makeMenu() } else { updateWorkingMenu() }
    }

    private func updateTitle() {
        guard let button = item?.button else { return }
        let font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        switch state {
        case .hidden:
            break
        case .working(let progress, _, let downloading, _):
            button.image = NSImage(systemSymbolName: "text.bubble", accessibilityDescription: "文字起こし中")
            button.imagePosition = .imageLeading
            button.attributedTitle = NSAttributedString(
                string: " \(downloading ? "準備中" : "文字起こし") \(Int(progress * 100))%", attributes: [.font: font])
        case .done:
            button.image = nil
            let text = NSMutableAttributedString(string: "✓ ", attributes: [.foregroundColor: NSColor.systemGreen, .font: font])
            text.append(NSAttributedString(string: "文字起こし完了", attributes: [.font: font]))
            button.attributedTitle = text
        case .failed:
            button.image = nil
            let text = NSMutableAttributedString(string: "⚠ ", attributes: [.foregroundColor: NSColor.systemOrange, .font: font])
            text.append(NSAttributedString(string: "文字起こし失敗", attributes: [.font: font]))
            button.attributedTitle = text
        }
    }

    private var infoItem: NSMenuItem?

    private func makeMenu() -> NSMenu {
        let menu = NSMenu()
        func add(_ title: String, _ action: Selector?) {
            let menuItem = NSMenuItem(title: title, action: action, keyEquivalent: "")
            menuItem.target = self
            menu.addItem(menuItem)
        }
        switch state {
        case .hidden:
            break
        case .working:
            let info = NSMenuItem(title: "", action: nil, keyEquivalent: "")
            info.isEnabled = false
            menu.addItem(info)
            infoItem = info
            updateWorkingMenu()
            add("中止", #selector(cancelClicked))
        case .done(let url):
            let info = NSMenuItem(title: url.lastPathComponent, action: nil, keyEquivalent: "")
            info.isEnabled = false
            menu.addItem(info)
            add("開く", #selector(openClicked))
            add("Finder で表示", #selector(revealClicked))
        case .failed(let message):
            let info = NSMenuItem(title: message, action: nil, keyEquivalent: "")
            info.isEnabled = false
            menu.addItem(info)
        }
        menu.addItem(.separator())
        add("Rokuga を表示", #selector(showClicked))
        if case .working = state {} else { add("閉じる", #selector(dismissClicked)) }
        return menu
    }

    private func updateWorkingMenu() {
        guard case .working(_, let file, let downloading, let waiting) = state else { return }
        infoItem?.title = (downloading ? "モデルをダウンロード中(初回のみ): " : "文字起こし中: ") + file
            + (waiting > 0 ? "(ほか \(waiting) 件待ち)" : "")
    }

    @objc private func cancelClicked() { onCancel?() }
    @objc private func dismissClicked() { onDismiss?() }

    @objc private func openClicked() {
        if case .done(let url) = state { NSWorkspace.shared.open(url) }
        onDismiss?()
    }

    @objc private func revealClicked() {
        if case .done(let url) = state { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        onDismiss?()
    }

    @objc private func showClicked() {
        NSApp.activate(ignoringOtherApps: true)
        NSApp.windows.first { $0.identifier?.rawValue == "main" }?.makeKeyAndOrderFront(nil)
    }
}
