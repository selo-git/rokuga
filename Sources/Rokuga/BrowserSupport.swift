import AppKit

/// Chrome などの Chromium 系ブラウザは、ウィンドウが他のウィンドウに完全に隠れると描画を止める。
/// 起動オプションでこれを無効にできるので、その設定で起動し直す手伝いをする。
enum OcclusionWorkaround {
    static let flag = "--disable-backgrounding-occluded-windows"

    private static let chromiumBundleIDs: Set<String> = [
        "com.google.Chrome", "com.google.Chrome.beta", "com.google.Chrome.dev", "com.google.Chrome.canary",
        "org.chromium.Chromium", "com.microsoft.edgemac", "com.brave.Browser", "com.vivaldi.Vivaldi",
        "company.thebrowser.Browser", "com.operasoftware.Opera",
    ]

    static func isChromium(_ bundleID: String?) -> Bool {
        bundleID.map { chromiumBundleIDs.contains($0) } ?? false
    }

    /// 起動中のプロセスに、描画を止めない設定が付いているか
    static func isEnabled(pid: pid_t) -> Bool {
        processArguments(pid).contains(flag)
    }

    /// sysctl(KERN_PROCARGS2) で起動時の引数を読む。形式: argc, 実行ファイルのパス, 区切りの \0, argv...
    private static func processArguments(_ pid: pid_t) -> [String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return [] }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > 4 else { return [] }
        let argc = buffer.withUnsafeBytes { Int($0.load(as: Int32.self)) }
        var i = 4
        while i < size, buffer[i] != 0 { i += 1 }
        while i < size, buffer[i] == 0 { i += 1 }
        var arguments: [String] = []
        while arguments.count < argc, i < size {
            let start = i
            while i < size, buffer[i] != 0 { i += 1 }
            arguments.append(String(decoding: buffer[start..<i], as: UTF8.self))
            i += 1
        }
        return arguments
    }

    /// ブラウザを終了し、タブを復元しつつ、隠れても描画を止めない設定で起動し直す
    @MainActor
    static func relaunch(_ app: NSRunningApplication) async throws {
        guard let url = app.bundleURL else { return }
        app.terminate()
        for _ in 0..<80 where !app.isTerminated {
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        guard app.isTerminated else {
            throw NSError(domain: "Rokuga", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "\(app.localizedName ?? "ブラウザ") を終了できませんでした。手動で終了してから、もう一度お試しください。",
            ])
        }
        let config = NSWorkspace.OpenConfiguration()
        config.arguments = [flag, "--restore-last-session"]
        try await NSWorkspace.shared.openApplication(at: url, configuration: config)
    }
}
