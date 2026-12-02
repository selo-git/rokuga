import SwiftUI

struct ContentView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if model.needsPermission {
                permissionView
            } else if model.isRecording {
                recordingView
            } else {
                windowGrid
            }
            if !model.isRecording, !model.needsPermission {
                occlusionNoteView
            }
            transcriptionBar
            Divider()
            footer
        }
        .frame(minWidth: 640, minHeight: 460)
        .onAppear { model.refreshWindows() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if !model.isRecording { model.refreshWindows() }
        }
    }

    private var header: some View {
        HStack {
            Text(model.isRecording ? "録画中" : "録画するウィンドウを選んでください")
                .font(.headline)
            Spacer()
            Button {
                model.chooseFilesToTranscribe()
            } label: {
                Label("文字起こし…", systemImage: "text.bubble")
            }
            .help("録画した動画を選んで文字起こしします (動画を Dock の Rokuga にドロップしても可)")
            Button {
                model.openSaveFolder()
            } label: {
                Label("保存先を開く", systemImage: "folder")
            }
            .help(model.saveFolder.path)
            if !model.isRecording {
                Button {
                    model.refreshWindows()
                } label: {
                    Label("更新", systemImage: "arrow.clockwise")
                }
            }
        }
        .padding(12)
    }

    private var windowGrid: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 190), spacing: 12)], spacing: 12) {
                ForEach(model.windows) { item in
                    WindowCard(item: item, thumbnail: model.thumbnails[item.id],
                               selected: model.selectedID == item.id)
                        .onTapGesture(count: 2) {
                            model.selectedID = item.id
                            model.startRecording()
                        }
                        .onTapGesture { model.selectedID = item.id }
                }
            }
            .padding(12)
            if model.windows.isEmpty {
                Text("録画できるウィンドウが見つかりません")
                    .foregroundStyle(.secondary)
                    .padding(40)
            }
        }
    }

    private var permissionView: some View {
        VStack(spacing: 12) {
            Image(systemName: "lock.shield").font(.system(size: 40)).foregroundStyle(.secondary)
            Text("画面収録の許可が必要です").font(.title3)
            Text("システム設定 > プライバシーとセキュリティ > 画面収録とシステムオーディオ録音 で Rokuga を許可し、Rokuga を再起動してください。")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 420)
            HStack {
                Button("システム設定を開く") { model.openPermissionSettings() }
                Button("もう一度確認") { model.refreshWindows() }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }

    private var recordingView: some View {
        VStack(spacing: 10) {
            previewView
            Text(model.recordingTitle)
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(.secondary)
            HStack(alignment: .center, spacing: 16) {
                Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
                    if let level = model.appLevel {
                        GridRow {
                            Image(systemName: model.muteAudio ? "speaker.slash" : "speaker.wave.2")
                                .foregroundStyle(.secondary)
                                .frame(width: 18)
                            Text("\(model.recordingAppName) の音").font(.callout).lineLimit(1)
                            AudioMeter(level: level).frame(width: 160, height: 8)
                        }
                    }
                    if let level = model.micLevel {
                        GridRow {
                            Image(systemName: "mic").foregroundStyle(.secondary).frame(width: 18)
                            Text("マイク").font(.callout)
                            AudioMeter(level: level).frame(width: 160, height: 8)
                        }
                    }
                }
                Spacer()
                if model.recordingAppAudio {
                    Picker("", selection: Binding(get: { model.muteAudio }, set: { model.setMuted($0) })) {
                        Label("録画だけ(スピーカーは無音)", systemImage: "speaker.slash").tag(true)
                        Label("スピーカーでも聞く", systemImage: "speaker.wave.2").tag(false)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    .help("録画を止めずに切り替えられます。どちらでも録画には音が入ります")
                }
            }
            if model.recordMic, model.recordingAppAudio, !model.muteAudio {
                Text("スピーカーで聞きながら録ると、マイクが相手の声も拾って二重に聞こえることがあります。イヤホンの使用がおすすめです。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let warning = model.warning {
                Label(warning, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Text("このウィンドウを閉じても録画は続きます(メニューバーの ● から停止・音の切り替えができます)。録画中のウィンドウは他のウィンドウの後ろや別のデスクトップに置いておけますが、最小化や ⌘H で隠すと映像が止まります。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(12)
    }

    /// 動画に書き込んでいる映像そのもの (縮小版)
    private var previewView: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8).fill(Color.black)
            if let preview = model.preview {
                Image(decorative: preview, scale: 1)
                    .resizable()
                    .scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .opacity(model.waitingForWindow ? 0.35 : 1)
            } else {
                Text("映像を待っています…").foregroundStyle(.white.opacity(0.7))
            }
            if model.waitingForWindow {
                Text("ウィンドウが閉じられました\n新しいウィンドウを待っています")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.white)
                    .padding(10)
                    .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .frame(minHeight: 180, maxHeight: .infinity)
        .overlay(alignment: .topLeading) {
            HStack(spacing: 6) {
                Circle().fill(.red).frame(width: 10, height: 10)
                Text("REC  \(formatDuration(model.elapsed))")
                    .font(.system(.callout, design: .rounded).monospacedDigit().weight(.semibold))
                    .foregroundStyle(.white)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(.black.opacity(0.6), in: Capsule())
            .padding(8)
        }
    }

    /// 文字起こしの進み具合・結果
    @ViewBuilder
    private var transcriptionBar: some View {
        if let video = model.transcribing {
            HStack(spacing: 10) {
                ProgressView(value: model.transcriptionProgress).frame(width: 120)
                Text((model.downloadingModel ? "文字起こしの準備中(モデルをダウンロード中・初回のみ) " : "文字起こし中 ")
                     + "\(Int(model.transcriptionProgress * 100))%: \(video.lastPathComponent)"
                     + (model.transcriptionQueue.isEmpty ? "" : "(ほか \(model.transcriptionQueue.count) 件待ち)"))
                    .font(.callout)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Button("中止") { model.cancelTranscription() }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color.accentColor.opacity(0.08))
        } else if let error = model.transcriptionError {
            HStack(alignment: .top) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text(error).font(.callout).textSelection(.enabled)
                Spacer()
                Button("閉じる") { model.transcriptionError = nil }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        } else if let text = model.lastTranscript {
            HStack(spacing: 10) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                Text("文字起こしが完了しました: \(text.lastPathComponent)")
                    .font(.callout)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Button("開く") { NSWorkspace.shared.open(text) }
                Button("Finder で表示") { NSWorkspace.shared.activateFileViewerSelecting([text]) }
                Button {
                    model.lastTranscript = nil
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.borderless)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
    }

    @ViewBuilder
    private var occlusionNoteView: some View {
        switch model.occlusionNote(for: model.selectedID) {
        case .chromiumNeedsRelaunch(let name):
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text("\(name) は、ウィンドウが他のウィンドウに完全に隠れると描画を止めるため、隠したまま録画すると映像が止まります。録画の前に、隠れても描画を続ける設定で起動し直してください(開いているタブは復元されます)。")
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button(model.relaunching ? "再起動中…" : "\(name) を再起動") { model.relaunchForRecording() }
                    .disabled(model.relaunching)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color.orange.opacity(0.1))
        case .chromiumReady(let name):
            Label("\(name) は、隠れていても描画を続ける設定で起動しています", systemImage: "checkmark.circle.fill")
                .font(.callout)
                .foregroundStyle(.green)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
        case .general:
            Label("アプリによっては(Safari など)、ウィンドウが完全に隠れると描画を止めます。その場合は、ウィンドウの端を少しだけ画面に見せておくと録画が止まりません。", systemImage: "info.circle")
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
        case nil:
            EmptyView()
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if model.recordMic, model.recordAudio, !model.muteAudio, !model.isRecording {
                Text("スピーカーで聞きながら録ると、マイクが相手の声も拾って二重に聞こえることがあります。イヤホンの使用がおすすめです。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let error = model.errorMessage {
                Text(error).foregroundStyle(.red).font(.callout).textSelection(.enabled)
            }
            HStack(alignment: .center, spacing: 16) {
                // 次の録画の設定。録画中の音の切り替えは録画中の画面で行う
                if !model.isRecording {
                    recordingSettings
                }
                Spacer()
                if let saved = model.lastSaved, !model.isRecording {
                    Button("保存した動画を表示") { NSWorkspace.shared.activateFileViewerSelecting([saved]) }
                }
                recordButton
            }
        }
        .padding(12)
    }

    private var recordingSettings: some View {
        HStack(alignment: .center, spacing: 16) {
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 4) {
                GridRow {
                    Toggle("アプリの音も録る(そのアプリの音だけ)", isOn: $model.recordAudio)
                    Toggle("マイクも録る(自分の声)", isOn: $model.recordMic)
                        .help(MicCapture.deviceName.map { "使うマイク: \($0)" } ?? "")
                }
                GridRow {
                    Toggle("アプリの音はスピーカーから出さない", isOn: $model.muteAudio)
                        .disabled(!model.recordAudio)
                    Toggle("ウィンドウが作り直されたら追いかける", isOn: $model.followWindows)
                        .help("Zoom の待機室→ミーティングのように、録画中のウィンドウが閉じて同じアプリの新しいウィンドウが開いたら、そちらに切り替えて録画を続けます")
                }
                GridRow {
                    Toggle("録画後に自動で文字起こし", isOn: $model.autoTranscribe)
                        .help("アプリの音とマイクを両方録った動画は、発言ごとに「自分」「相手」を付けます")
                    Picker("言語", selection: $model.language) {
                        Text("日本語").tag("ja")
                        Text("英語").tag("en")
                        Text("自動判定").tag("auto")
                    }
                    .fixedSize()
                }
            }
            Picker("", selection: $model.fps) {
                Text("30fps").tag(30)
                Text("60fps").tag(60)
            }
            .pickerStyle(.segmented)
            .frame(width: 130)
        }
    }

    @ViewBuilder
    private var recordButton: some View {
        switch model.state {
        case .idle:
            Button {
                model.startRecording()
            } label: {
                Label("録画開始", systemImage: "record.circle").frame(minWidth: 90)
            }
            .controlSize(.large)
            .buttonStyle(.borderedProminent)
            .disabled(model.selectedID == nil)
            .keyboardShortcut(.defaultAction)
        case .starting:
            ProgressView().controlSize(.small).frame(minWidth: 110)
        case .recording:
            Button {
                model.stopRecording()
            } label: {
                Label("停止して保存", systemImage: "stop.fill").frame(minWidth: 90)
            }
            .controlSize(.large)
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .keyboardShortcut(.defaultAction)
        case .stopping:
            HStack {
                ProgressView().controlSize(.small)
                Text("保存中…")
            }
            .frame(minWidth: 110)
        }
    }
}

struct WindowCard: View {
    let item: WindowItem
    let thumbnail: NSImage?
    let selected: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack {
                RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.12))
                if let thumbnail {
                    Image(nsImage: thumbnail).resizable().scaledToFit().padding(4)
                } else {
                    VStack(spacing: 4) {
                        Image(systemName: "macwindow").font(.title)
                        if !item.isOnScreen {
                            Text("最小化中 / 別のデスクトップ").font(.caption2)
                        }
                    }
                    .foregroundStyle(.secondary)
                }
            }
            .frame(height: 110)
            HStack(spacing: 6) {
                if let icon = item.icon {
                    Image(nsImage: icon).resizable().frame(width: 16, height: 16)
                }
                Text(item.appName).font(.callout.weight(.medium)).lineLimit(1)
            }
            Text(item.title.isEmpty ? "(タイトルなし)" : item.title)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 10).fill(selected ? Color.accentColor.opacity(0.18) : Color.clear))
        .overlay(RoundedRectangle(cornerRadius: 10)
            .stroke(selected ? Color.accentColor : Color.secondary.opacity(0.25), lineWidth: selected ? 2 : 1))
        .contentShape(Rectangle())
    }
}

struct AudioMeter: View {
    let level: Float

    var body: some View {
        // RMS を dB にして -60dB〜0dB を 0〜1 に
        let db = 20 * log10(max(level, 0.000_001))
        let fraction = CGFloat(min(max((db + 60) / 60, 0), 1))
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.2))
                Capsule().fill(fraction > 0.9 ? Color.orange : Color.green)
                    .frame(width: geo.size.width * fraction)
            }
        }
        .animation(.linear(duration: 0.2), value: fraction)
    }
}
