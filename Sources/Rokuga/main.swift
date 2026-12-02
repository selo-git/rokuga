import AppKit
import ScreenCaptureKit
import SwiftUI
import UserNotifications

// 動作確認用: Rokuga --list で録画できるウィンドウの一覧を出す
// Rokuga --record <ウィンドウID> <秒数> <出力.mp4> [--no-audio] [--no-mute] [--mic] [--no-follow] で、画面を出さずに録画する
// (--toggle-mute <秒>: その間隔でスピーカーのミュートを切り替える / --preview <png>: 終了前にプレビュー画像を書き出す)
let arguments = CommandLine.arguments
if arguments.count >= 2, arguments[1] == "--list" || arguments[1] == "--record" {
    Task { @MainActor in
        do {
            let windows = try await shareableWindows()
            if arguments[1] == "--list" {
                for w in windows {
                    print("\(w.windowID)\t\(w.isOnScreen ? "表示中" : "画面外")\t\(w.owningApplication?.applicationName ?? "?")\t\(w.title ?? "")")
                }
                exit(0)
            }
            guard arguments.count >= 5, let id = UInt32(arguments[2]), let seconds = Double(arguments[3]),
                  let window = windows.first(where: { $0.windowID == id }) else {
                print("ERROR: 使い方: Rokuga --record <ウィンドウID> <秒数> <出力.mp4>")
                exit(1)
            }
            let options = RecordingOptions(fps: 30,
                                           recordAudio: !arguments.contains("--no-audio"),
                                           muteAudio: !arguments.contains("--no-mute"),
                                           recordMic: arguments.contains("--mic"),
                                           followWindows: !arguments.contains("--no-follow"))
            let recorder = WindowRecorder(window: window, outputURL: URL(fileURLWithPath: arguments[4]), options: options)
            var stoppedBy: Error?
            recorder.onUnexpectedStop = { stoppedBy = $0 }
            try await recorder.start()
            func value(after flag: String) -> String? {
                arguments.firstIndex(of: flag).flatMap { $0 + 1 < arguments.count ? arguments[$0 + 1] : nil }
            }
            let toggleEvery = value(after: "--toggle-mute").flatMap(Int.init)
            var second = 0
            let end = Date().addingTimeInterval(seconds)
            while Date() < end, stoppedBy == nil {
                try await Task.sleep(nanoseconds: 1_000_000_000)
                second += 1
                if let toggleEvery, second % toggleEvery == 0 {
                    try recorder.setMuted(!recorder.isMuted)
                    print("muted=\(recorder.isMuted)")
                }
                let s = recorder.status
                print(String(format: "frames=%d app=%.4f mic=%.4f waiting=%@ window=%@", s.frames, s.appLevel ?? -1,
                             s.micLevel ?? -1, s.waitingSince == nil ? "no" : "yes", s.windowTitle))
            }
            if let path = value(after: "--preview"), let image = recorder.previewImage(maxSize: 960),
               let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) {
                try png.write(to: URL(fileURLWithPath: path))
                print("preview: \(path) \(image.width)x\(image.height)")
            }
            if let stoppedBy {
                print("STOPPED: \(stoppedBy.localizedDescription)")
            } else {
                try await recorder.stop()
            }
            print("saved: \(arguments[4])")
            exit(0)
        } catch {
            print("ERROR: \(error.localizedDescription)")
            exit(1)
        }
    }
    dispatchMain()
}

// 動作確認用: Rokuga --transcribe <動画> で文字起こしして、できた .txt を表示する
if arguments.count >= 3, arguments[1] == "--transcribe" {
    Task {
        do {
            if !ModelDownloader.isReady {
                try await ModelDownloader.downloadMissing { p in print(String(format: "download %.0f%%", p * 100)) }
            }
            let url = try await Transcriber.transcribe(video: URL(fileURLWithPath: arguments[2]), language: "ja") { p in
                print(String(format: "progress %.0f%%", p * 100))
            }
            print(url.path)
            print(try String(contentsOf: url, encoding: .utf8))
            exit(0)
        } catch {
            print("ERROR: \(error.localizedDescription)")
            exit(1)
        }
    }
    dispatchMain()
}

// 動作確認用: Rokuga --render-recording <プレビュー用の画像> <出力.png> [--idle] で、録画中 (--idle なら待機中) の画面をPNGに書き出す
if arguments.count >= 4, arguments[1] == "--render-recording" {
    MainActor.assumeIsolated {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        let model = AppModel()
        model.transcribing = URL(fileURLWithPath: "/tmp/2026-10-13_10-00-00_zoom.us.mp4")
        model.transcriptionProgress = 0.42
        model.transcriptionQueue = [URL(fileURLWithPath: "/tmp/a.mp4")]
        if arguments.contains("--idle") {
            model.transcribing = nil
            model.lastTranscript = URL(fileURLWithPath: "/tmp/2026-10-13_10-00-00_zoom.us.txt")
        } else {
            model.state = .recording(since: Date())
        }
        model.elapsed = 754
        model.recordingTitle = "zoom.us — Zoom ミーティング"
        model.recordingAppName = "zoom.us"
        model.recordingAppAudio = true
        model.appLevel = 0.05
        model.micLevel = 0.01
        model.preview = NSImage(contentsOfFile: arguments[2])?.cgImage(forProposedRect: nil, context: nil, hints: nil)
        let hosting = NSHostingController(rootView: ContentView(model: model))
        let window = NSWindow(contentViewController: hosting)
        window.styleMask = [.titled, .closable, .resizable]
        window.setContentSize(NSSize(width: 820, height: 600))
        window.orderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(1))
        if let view = window.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            view.cacheDisplay(in: view.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: arguments[3]))
        }
    }
    exit(0)
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, UNUserNotificationCenterDelegate {
    let model = AppModel()
    private var window: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = self
        setUpMenu()
        showWindow()
    }

    private func showWindow() {
        if window == nil {
            let hosting = NSHostingController(rootView: ContentView(model: model))
            let window = NSWindow(contentViewController: hosting)
            window.identifier = NSUserInterfaceItemIdentifier("main")
            window.title = "Rokuga"
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.setContentSize(NSSize(width: 820, height: 600))
            window.isReleasedWhenClosed = false
            window.setFrameAutosaveName("RokugaMain")
            self.window = window
        }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWindow()
        return true
    }

    // 録画中はウィンドウを閉じても録画を続ける。録画していなければ閉じたら終了
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !model.isRecording
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard model.isRecording else { return .terminateNow }
        Task {
            await model.stopForTermination()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    private func setUpMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Rokuga について", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Rokuga を隠す", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "Rokuga を終了", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)

        let fileItem = NSMenuItem()
        let fileMenu = NSMenu(title: "ファイル")
        fileMenu.addItem(withTitle: "保存先フォルダを開く", action: #selector(openSaveFolder), keyEquivalent: "o")
        fileMenu.addItem(withTitle: "動画を文字起こし…", action: #selector(chooseFilesToTranscribe), keyEquivalent: "t")
        fileMenu.addItem(withTitle: "ウィンドウを閉じる", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileItem.submenu = fileMenu
        main.addItem(fileItem)

        NSApp.mainMenu = main
    }

    @objc private func openSaveFolder() {
        model.openSaveFolder()
    }

    @objc private func chooseFilesToTranscribe() {
        model.chooseFilesToTranscribe()
    }

    /// Dock アイコンへのドロップや「このアプリケーションで開く」で渡された動画を文字起こしする
    func application(_ application: NSApplication, open urls: [URL]) {
        showWindow()
        model.transcribe(urls)
    }

    // 録画中でも通知を出し、クリックされたら文字起こしのファイルを開く
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        if let path = info["file"] as? String {
            let url = URL(fileURLWithPath: path)
            if info["reveal"] as? Bool == true {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } else {
                NSWorkspace.shared.open(url)
            }
        }
        completionHandler()
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.regular)
    app.run()
}
