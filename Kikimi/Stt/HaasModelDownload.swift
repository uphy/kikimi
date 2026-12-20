import Foundation
import os

/// Errors thrown by `HaasModelDownload` while fetching `third-intelligence/Haas-ja-v1.5-CoreML`
/// from Hugging Face (`docs/design/51-haas-batch-decode.md` H7).
enum HaasModelDownloadError: LocalizedError {
    case cacheDirectoryUnavailable
    case invalidAPIResponse
    case noFilesFound(String)
    case httpError(statusCode: Int, path: String)
    case incompleteDownload(String)

    var errorDescription: String? {
        switch self {
        case .cacheDirectoryUnavailable:
            return "Caches ディレクトリを解決できませんでした"
        case .invalidAPIResponse:
            return "Hugging Face のモデル情報取得に失敗しました"
        case .noFilesFound(let folder):
            return "Hugging Face 上に \(folder) のファイルが見つかりませんでした"
        case .httpError(let statusCode, let path):
            return "\(path) のダウンロードに失敗しました（HTTP \(statusCode)）"
        case .incompleteDownload(let folder):
            return "\(folder) のダウンロードが不完全です（必須ファイルまたはサイズ不足）"
        }
    }
}

/// Non-isolated Hugging Face folder downloader for `Haas-ja-v1.5-CoreML`.
///
/// Mirrors `BatchModelDownload`'s non-isolated convention so progress callbacks can safely run off
/// the main actor and callers hop to `@MainActor` themselves.
enum HaasModelDownload {
    private static let logger = Logger(subsystem: "io.github.uphy.Kikimi", category: "HaasModelDownload")

    private struct HFModelSibling: Decodable {
        let rfilename: String
    }

    private struct HFModelInfo: Decodable {
        let siblings: [HFModelSibling]
    }

    static func download(
        variant: HaasVariant,
        session: URLSession = .shared,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) async throws {
        guard let destination = variant.cacheDirectory else {
            throw HaasModelDownloadError.cacheDirectoryUnavailable
        }
        let fm = FileManager.default
        let parent = destination.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)

        logger.info("listing \(HaasVariant.hfRepoId, privacy: .public)/\(variant.folderName, privacy: .public)")
        let rfilenames = try await listModelFiles(folderName: variant.folderName, session: session)
        guard !rfilenames.isEmpty else {
            throw HaasModelDownloadError.noFilesFound(variant.folderName)
        }

        let staging = parent.appendingPathComponent(
            ".tmp-\(variant.folderName)-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }

        let folderPrefix = "\(variant.folderName)/"
        for (index, rfilename) in rfilenames.enumerated() {
            try Task.checkCancellation()
            let relative = rfilename.hasPrefix(folderPrefix)
                ? String(rfilename.dropFirst(folderPrefix.count))
                : rfilename
            let targetFile = staging.appendingPathComponent(relative)
            try fm.createDirectory(at: targetFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard let url = HaasVariant.downloadURL(for: rfilename) else {
                throw HaasModelDownloadError.invalidAPIResponse
            }

            try await downloadFile(
                from: url,
                to: targetFile,
                rfilename: rfilename,
                displayName: relative,
                fileIndex: index,
                totalFiles: rfilenames.count,
                configuration: session.configuration,
                onProgress: onProgress
            )
        }

        try Task.checkCancellation()
        guard HaasVariant.isDownloaded(at: staging) else {
            throw HaasModelDownloadError.incompleteDownload(variant.folderName)
        }

        if fm.fileExists(atPath: destination.path) {
            try fm.removeItem(at: destination)
        }
        try fm.moveItem(at: staging, to: destination)
        onProgress(1.0, "完了")
        logger.info("downloaded \(variant.folderName, privacy: .public) to \(destination.path, privacy: .public)")
    }

    private static func listModelFiles(folderName: String, session: URLSession) async throws -> [String] {
        guard let apiURL = URL(string: "https://huggingface.co/api/models/\(HaasVariant.hfRepoId)") else {
            throw HaasModelDownloadError.invalidAPIResponse
        }
        let (data, response) = try await session.data(from: apiURL)
        guard let http = response as? HTTPURLResponse else {
            throw HaasModelDownloadError.invalidAPIResponse
        }
        guard (200...299).contains(http.statusCode) else {
            throw HaasModelDownloadError.httpError(statusCode: http.statusCode, path: apiURL.path)
        }
        let info = try JSONDecoder().decode(HFModelInfo.self, from: data)
        return HaasVariant.filterModelFiles(from: info.siblings.map(\.rfilename), folderName: folderName)
    }

    private static func downloadFile(
        from url: URL,
        to destination: URL,
        rfilename: String,
        displayName: String,
        fileIndex: Int,
        totalFiles: Int,
        configuration: URLSessionConfiguration,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) async throws {
        let state = OSAllocatedUnfairLock<Double>(initialState: -1.0)
        let progressReporter: @Sendable (Int64, Int64) -> Void = { written, expected in
            let fileFraction = expected > 0 ? min(max(Double(written) / Double(expected), 0), 1) : 0
            let overall = (Double(fileIndex) + fileFraction) / Double(totalFiles)
            let shouldEmit = state.withLock { last in
                guard overall - last >= 0.005 || last < 0 || fileFraction >= 1 else { return false }
                last = overall
                return true
            }
            guard shouldEmit else { return }
            let sizeText = expected > 0
                ? " (\(formatMB(written))/\(formatMB(expected)))"
                : " (\(formatMB(written)))"
            onProgress(overall, "\(fileIndex + 1)/\(totalFiles) \(displayName)\(sizeText)")
        }

        progressReporter(0, 0)
        let delegate = FileDownloadDelegate(
            rfilename: rfilename,
            destination: destination,
            onProgress: progressReporter
        )
        let downloadSession = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { downloadSession.finishTasksAndInvalidate() }

        let task = downloadSession.downloadTask(with: url)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                delegate.setContinuation(continuation)
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    private static func formatMB(_ bytes: Int64) -> String {
        let mb = Double(bytes) / (1_024 * 1_024)
        return String(format: "%.1f MB", mb)
    }
}

/// Bridges `URLSessionDownloadDelegate` to `async`/`await` so large Core ML weights stream to disk
/// at full network speed while reporting byte-level progress.
private final class FileDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let rfilename: String
    private let destination: URL
    private let onProgress: @Sendable (Int64, Int64) -> Void
    private let lock = OSAllocatedUnfairLock<CheckedContinuation<Void, Error>?>(initialState: nil)
    private let finished = OSAllocatedUnfairLock<Bool>(initialState: false)

    init(
        rfilename: String,
        destination: URL,
        onProgress: @escaping @Sendable (Int64, Int64) -> Void
    ) {
        self.rfilename = rfilename
        self.destination = destination
        self.onProgress = onProgress
    }

    func setContinuation(_ continuation: CheckedContinuation<Void, Error>) {
        lock.withLock { $0 = continuation }
    }

    private func complete(with result: Result<Void, Error>) {
        let continuation: CheckedContinuation<Void, Error>? = finished.withLock { isDone in
            guard !isDone else { return nil }
            isDone = true
            return lock.withLock { cont in
                defer { cont = nil }
                return cont
            }
        }
        continuation?.resume(with: result)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        onProgress(totalBytesWritten, totalBytesExpectedToWrite)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        if let http = downloadTask.response as? HTTPURLResponse,
           !(200...299).contains(http.statusCode) {
            complete(with: .failure(HaasModelDownloadError.httpError(statusCode: http.statusCode, path: rfilename)))
            return
        }
        do {
            let fm = FileManager.default
            if fm.fileExists(atPath: destination.path) {
                try fm.removeItem(at: destination)
            }
            try fm.moveItem(at: location, to: destination)
            onProgress(downloadTask.countOfBytesReceived, downloadTask.countOfBytesExpectedToReceive)
            complete(with: .success(()))
        } catch {
            complete(with: .failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        complete(with: .failure(error))
    }
}
