import Foundation

/// 文字起こし用のモデルを、初めて使うときにダウンロードする。
/// 保存先は ~/.cache/whisper-cpp (Homebrew の whisper-cpp と同じ場所なので、手で入れたモデルもそのまま使える)
enum ModelDownloader {
    struct Model {
        let url: URL
        let path: String
    }

    static let models = [
        // 文字起こし本体 (約 1.6GB)
        Model(url: URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo.bin")!,
              path: Transcriber.modelPath),
        // 無音部分での誤認識を減らす VAD (約 1MB)
        Model(url: URL(string: "https://huggingface.co/ggml-org/whisper-vad/resolve/main/ggml-silero-v5.1.2.bin")!,
              path: Transcriber.vadModelPath),
    ]

    static var isReady: Bool {
        models.allSatisfy { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// 足りないモデルをダウンロードする
    /// - Parameter progress: 0〜1。バックグラウンドスレッドから呼ばれる
    static func downloadMissing(progress: @escaping (Double) -> Void) async throws {
        let missing = models.filter { !FileManager.default.fileExists(atPath: $0.path) }
        for (i, model) in missing.enumerated() {
            try await download(model) { p in progress((Double(i) + p) / Double(missing.count)) }
        }
    }

    private static func download(_ model: Model, progress: @escaping (Double) -> Void) async throws {
        let destination = URL(fileURLWithPath: model.path)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let delegate = Delegate(destination: destination, progress: progress)
        let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = session.downloadTask(with: model.url)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                delegate.continuation = continuation
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    private final class Delegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
        let destination: URL
        let progress: (Double) -> Void
        var continuation: CheckedContinuation<Void, Error>?
        private var moveError: Error?

        init(destination: URL, progress: @escaping (Double) -> Void) {
            self.destination = destination
            self.progress = progress
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                        totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
            guard totalBytesExpectedToWrite > 0 else { return }
            progress(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
        }

        /// 一時ファイルはこのメソッドを抜けると消えるので、ここで移す (途中までのファイルが残らないよう、完成してから置く)
        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
            if let response = downloadTask.response as? HTTPURLResponse, response.statusCode != 200 {
                moveError = DownloadError.http(response.statusCode)
                return
            }
            do {
                try? FileManager.default.removeItem(at: destination)
                try FileManager.default.moveItem(at: location, to: destination)
            } catch {
                moveError = error
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if let error = error as? URLError, error.code == .cancelled {
                continuation?.resume(throwing: CancellationError())
            } else if let error = error ?? moveError {
                continuation?.resume(throwing: error)
            } else {
                continuation?.resume()
            }
            continuation = nil
        }
    }

    enum DownloadError: LocalizedError {
        case http(Int)
        var errorDescription: String? {
            switch self {
            case .http(let code): return "モデルをダウンロードできませんでした (HTTP \(code))。"
            }
        }
    }
}
