import Combine
import DictationContracts
import Foundation
import OSLog

/// Manages on-demand downloading, multi-stream HTTP range acceleration, `.tar.bz2` extraction,
/// cryptographic SHA-256 verification, and clean one-click deletion for the Zipformer offline pack.
@MainActor public final class ZipformerModelManager: ObservableObject {
    public typealias ProgressHandler = @Sendable (_ downloadedBytes: Int64, _ totalBytes: Int64) -> Void
    public typealias ArchiveFetcher = @Sendable (
        _ url: URL,
        _ destinationFile: URL,
        _ approximateBytes: Int64,
        _ onProgress: @escaping ProgressHandler
    ) async throws -> Void

    public static let shared = ZipformerModelManager()

    @Published public private(set) var state: ZipformerPackState
    nonisolated public let descriptor: ZipformerModelDescriptor
    nonisolated public let rootDirectory: URL?

    private let fetcher: ArchiveFetcher
    private let gate: NetworkGate
    private let onUnloadRuntime: @Sendable () async -> Void
    private let logger = Logger(subsystem: "com.jerryxin.voicedraft", category: "zipformer-model")
    private var downloadTask: Task<Void, Never>?

    public init(
        descriptor: ZipformerModelDescriptor = .bilingualZhEnPunctInt8,
        rootDirectory: URL? = ZipformerModelStore.defaultRootDirectory(),
        gate: NetworkGate = .shared,
        fetcher: ArchiveFetcher? = nil,
        onUnloadRuntime: (@Sendable () async -> Void)? = nil
    ) {
        self.descriptor = descriptor
        self.rootDirectory = rootDirectory
        self.gate = gate
        self.fetcher = fetcher ?? Self.defaultArchiveFetcher
        self.onUnloadRuntime = onUnloadRuntime ?? { await ZipformerRuntime.shared.unloadNow() }
        if ZipformerModelStore.isInstalled(descriptor: descriptor, in: rootDirectory) {
            self.state = .installed(bytesOnDisk: ZipformerModelStore.installedBytes(descriptor: descriptor, in: rootDirectory))
        } else {
            self.state = .notInstalled
        }
    }

    public var isInstalled: Bool {
        ZipformerModelStore.isInstalled(descriptor: descriptor, in: rootDirectory)
    }

    public var modelDirectory: URL? {
        ZipformerModelStore.modelDirectory(for: descriptor, in: rootDirectory)
    }

    public func refreshState() {
        guard !state.isBusy else { return }
        if ZipformerModelStore.isInstalled(descriptor: descriptor, in: rootDirectory) {
            let bytes = ZipformerModelStore.installedBytes(descriptor: descriptor, in: rootDirectory)
            if state != .installed(bytesOnDisk: bytes) {
                state = .installed(bytesOnDisk: bytes)
            }
        } else if case .installed = state {
            state = .notInstalled
        }
    }

    /// Starts an asynchronous download + extraction + SHA-256 verification transaction.
    public func startDownload() {
        guard !state.isBusy else { return }
        do {
            try gate.check()
        } catch {
            state = .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            return
        }
        guard let rootDirectory, let finalDir = modelDirectory else {
            state = .failed("无法访问本地模型存储目录。")
            return
        }
        let descriptor = self.descriptor
        let fetcher = self.fetcher
        let gate = self.gate
        state = .downloading(downloadedBytes: 0, totalBytes: descriptor.approximateDownloadBytes)

        downloadTask = Task { [weak self] in
            let fm = FileManager.default
            let stagingRoot = rootDirectory.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
            let archiveFile = stagingRoot.appendingPathComponent("pack.tar.bz2")
            let unpackDir = stagingRoot.appendingPathComponent("unpacked", isDirectory: true)
            defer {
                try? fm.removeItem(at: stagingRoot)
            }

            do {
                try fm.createDirectory(at: unpackDir, withIntermediateDirectories: true)
                ZipformerModelStore.markExcludedFromBackup(rootDirectory)
                ZipformerModelStore.markExcludedFromBackup(stagingRoot)

                let throttle = ProgressThrottle(minInterval: 0.12)
                let reportProgress: @MainActor @Sendable (Int64, Int64) -> Void = { [weak self] done, total in
                    guard let self, case .downloading = self.state else { return }
                    self.state = .downloading(downloadedBytes: done, totalBytes: max(done, total))
                }
                try await gate.run {
                    try await fetcher(descriptor.archiveURL, archiveFile, descriptor.approximateDownloadBytes) { done, total in
                        guard throttle.shouldEmit(done: done, total: total) else { return }
                        Task { @MainActor in
                            reportProgress(done, total)
                        }
                    }
                }
                try Task.checkCancellation()

                await MainActor.run { [weak self] in self?.state = .extracting }
                let wanted = Set(descriptor.files.map(\.filename))
                try await Task.detached(priority: .utility) {
                    try ZipformerArchiveExtractor.extractRequiredFiles(
                        from: archiveFile,
                        wantedFilenames: wanted,
                        to: unpackDir
                    )
                }.value
                try? fm.removeItem(at: archiveFile)
                try Task.checkCancellation()

                await MainActor.run { [weak self] in self?.state = .verifying }
                try await Task.detached(priority: .utility) {
                    try ZipformerModelStore.verifyAndMarkDirectory(unpackDir, descriptor: descriptor)
                }.value
                try Task.checkCancellation()

                await self?.onUnloadRuntime()
                if fm.fileExists(atPath: finalDir.path) {
                    try fm.removeItem(at: finalDir)
                }
                try fm.createDirectory(at: finalDir.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.moveItem(at: unpackDir, to: finalDir)
                ZipformerModelStore.markExcludedFromBackup(finalDir)

                let bytes = ZipformerModelStore.installedBytes(descriptor: descriptor, in: rootDirectory)
                self?.logger.notice("installed Zipformer offline pack id=\(descriptor.id, privacy: .public) bytes=\(bytes, privacy: .public)")
                self?.downloadTask = nil
                self?.state = .installed(bytesOnDisk: bytes)
            } catch is CancellationError {
                self?.logger.notice("cancelled Zipformer pack download")
                self?.downloadTask = nil
                self?.state = ZipformerModelStore.isInstalled(descriptor: descriptor, in: rootDirectory)
                    ? .installed(bytesOnDisk: ZipformerModelStore.installedBytes(descriptor: descriptor, in: rootDirectory))
                    : .notInstalled
            } catch {
                self?.logger.error("Zipformer pack install failed: \(error.localizedDescription, privacy: .public)")
                self?.downloadTask = nil
                self?.state = .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            }
        }
    }

    public func cancelDownload() {
        downloadTask?.cancel()
        downloadTask = nil
        if ZipformerModelStore.isInstalled(descriptor: descriptor, in: rootDirectory) {
            state = .installed(bytesOnDisk: ZipformerModelStore.installedBytes(descriptor: descriptor, in: rootDirectory))
        } else {
            state = .notInstalled
        }
    }

    /// Unloads any active ONNX recognizer from memory immediately and removes the model files from disk.
    public func deleteModel() async {
        downloadTask?.cancel()
        downloadTask = nil
        await onUnloadRuntime()
        if let dir = modelDirectory {
            try? FileManager.default.removeItem(at: dir)
        }
        state = .notInstalled
        logger.notice("deleted Zipformer offline pack id=\(self.descriptor.id, privacy: .public)")
    }

    /// Verifies and atomically installs an already-extracted directory of model files (for local import / tests).
    public func installExtractedDirectory(from sourceDirectory: URL) async throws {
        guard let rootDirectory, let finalDir = modelDirectory else {
            throw ZipformerModelError.extractionFailed("无法访问本地模型存储目录")
        }
        state = .verifying
        let descriptor = self.descriptor
        let stagingDir = rootDirectory.appendingPathComponent(".import-\(UUID().uuidString)", isDirectory: true)
        let fm = FileManager.default
        defer { try? fm.removeItem(at: stagingDir) }
        do {
            try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
            for file in descriptor.files {
                let src = sourceDirectory.appendingPathComponent(file.filename)
                guard fm.fileExists(atPath: src.path) else {
                    throw ZipformerModelError.missingRequiredFile(filename: file.filename)
                }
                try fm.copyItem(at: src, to: stagingDir.appendingPathComponent(file.filename))
            }
            try await Task.detached(priority: .utility) {
                try ZipformerModelStore.verifyAndMarkDirectory(stagingDir, descriptor: descriptor)
            }.value
            await onUnloadRuntime()
            if fm.fileExists(atPath: finalDir.path) {
                try fm.removeItem(at: finalDir)
            }
            try fm.moveItem(at: stagingDir, to: finalDir)
            ZipformerModelStore.markExcludedFromBackup(rootDirectory)
            ZipformerModelStore.markExcludedFromBackup(finalDir)
            let bytes = ZipformerModelStore.installedBytes(descriptor: descriptor, in: rootDirectory)
            state = .installed(bytesOnDisk: bytes)
        } catch {
            state = .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            throw error
        }
    }

    // MARK: - Parallel HTTP Range + Single-Stream Fallback Downloader

    private static let defaultArchiveFetcher: ArchiveFetcher = { url, destinationFile, approximateBytes, onProgress in
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 45
        config.timeoutIntervalForResource = 1800
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        // Probe HEAD to resolve CDN redirect, exact Content-Length, and byte-range capability.
        var headReq = URLRequest(url: url)
        headReq.httpMethod = "HEAD"
        var resolvedURL = url
        var totalBytes: Int64 = approximateBytes
        var supportsRanges = false

        if let (_, resp) = try? await session.data(for: headReq),
           let http = resp as? HTTPURLResponse,
           (200..<400).contains(http.statusCode) {
            resolvedURL = http.url ?? url
            if http.expectedContentLength > 0 {
                totalBytes = http.expectedContentLength
            }
            let acceptRanges = http.value(forHTTPHeaderField: "Accept-Ranges")?.lowercased() ?? ""
            supportsRanges = acceptRanges.contains("bytes") && totalBytes > 4 * 1024 * 1024
        }

        if supportsRanges {
            do {
                try await downloadInParallelRanges(
                    session: session,
                    url: resolvedURL,
                    totalBytes: totalBytes,
                    segments: 8,
                    destinationFile: destinationFile,
                    onProgress: onProgress
                )
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try? FileManager.default.removeItem(at: destinationFile)
            }
        }

        try await downloadSingleStream(
            session: session,
            url: url,
            fallbackTotalBytes: totalBytes,
            destinationFile: destinationFile,
            onProgress: onProgress
        )
    }

    private static func downloadInParallelRanges(
        session: URLSession,
        url: URL,
        totalBytes: Int64,
        segments: Int,
        destinationFile: URL,
        onProgress: @escaping ProgressHandler
    ) async throws {
        let partSize = (totalBytes + Int64(segments) - 1) / Int64(segments)
        let partDir = destinationFile.deletingLastPathComponent()
            .appendingPathComponent("parts-\(UUID().uuidString)", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: partDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: partDir) }

        actor ProgressTracker {
            var perPart: [Int: Int64] = [:]
            let total: Int64
            let handler: ProgressHandler
            init(total: Int64, handler: @escaping ProgressHandler) {
                self.total = total
                self.handler = handler
            }
            func update(part: Int, bytes: Int64) {
                perPart[part] = bytes
                let sum = perPart.values.reduce(0, +)
                handler(sum, total)
            }
        }

        let tracker = ProgressTracker(total: totalBytes, handler: onProgress)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for idx in 0..<segments {
                let start = Int64(idx) * partSize
                let end = min(totalBytes - 1, Int64(idx + 1) * partSize - 1)
                if start > end { continue }
                let expectedLen = end - start + 1
                let partFile = partDir.appendingPathComponent(String(format: "part_%02d.bin", idx))

                group.addTask {
                    var lastErr: Error?
                    for attempt in 0..<3 {
                        try Task.checkCancellation()
                        do {
                            var req = URLRequest(url: url)
                            req.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
                            let (bytes, resp) = try await session.bytes(for: req)
                            guard let http = resp as? HTTPURLResponse, http.statusCode == 206 else {
                                throw ZipformerModelError.downloadFailed("服务器不支持分段并发下载")
                            }
                            fm.createFile(atPath: partFile.path, contents: nil)
                            let handle = try FileHandle(forWritingTo: partFile)
                            defer { try? handle.close() }

                            var buffer = Data()
                            buffer.reserveCapacity(131_072)
                            var received: Int64 = 0
                            for try await byte in bytes {
                                buffer.append(byte)
                                if buffer.count >= 131_072 {
                                    try handle.write(contentsOf: buffer)
                                    received += Int64(buffer.count)
                                    buffer.removeAll(keepingCapacity: true)
                                    await tracker.update(part: idx, bytes: received)
                                }
                            }
                            if !buffer.isEmpty {
                                try handle.write(contentsOf: buffer)
                                received += Int64(buffer.count)
                                buffer.removeAll()
                                await tracker.update(part: idx, bytes: received)
                            }
                            guard received == expectedLen else {
                                throw ZipformerModelError.downloadFailed("分段数据长度不完整")
                            }
                            return
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            lastErr = error
                            await tracker.update(part: idx, bytes: 0)
                            if attempt < 2 {
                                try? await Task.sleep(nanoseconds: 400_000_000)
                            }
                        }
                    }
                    throw lastErr ?? ZipformerModelError.downloadFailed("网络中断")
                }
            }
            try await group.waitForAll()
        }

        fm.createFile(atPath: destinationFile.path, contents: nil)
        let outHandle = try FileHandle(forWritingTo: destinationFile)
        defer { try? outHandle.close() }
        for idx in 0..<segments {
            let partFile = partDir.appendingPathComponent(String(format: "part_%02d.bin", idx))
            guard fm.fileExists(atPath: partFile.path) else { continue }
            let inHandle = try FileHandle(forReadingFrom: partFile)
            defer { try? inHandle.close() }
            while true {
                let chunk = try inHandle.read(upToCount: 262_144) ?? Data()
                if chunk.isEmpty { break }
                try outHandle.write(contentsOf: chunk)
            }
            try? fm.removeItem(at: partFile)
        }
        onProgress(totalBytes, totalBytes)
    }

    private static func downloadSingleStream(
        session: URLSession,
        url: URL,
        fallbackTotalBytes: Int64,
        destinationFile: URL,
        onProgress: @escaping ProgressHandler
    ) async throws {
        let (bytes, resp) = try await session.bytes(from: url)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            throw ZipformerModelError.downloadFailed("HTTP \(status)")
        }
        let total = http.expectedContentLength > 0 ? http.expectedContentLength : fallbackTotalBytes
        FileManager.default.createFile(atPath: destinationFile.path, contents: nil)
        let handle = try FileHandle(forWritingTo: destinationFile)
        defer { try? handle.close() }

        var buffer = Data()
        buffer.reserveCapacity(131_072)
        var received: Int64 = 0
        for try await byte in bytes {
            try Task.checkCancellation()
            buffer.append(byte)
            if buffer.count >= 131_072 {
                try handle.write(contentsOf: buffer)
                received += Int64(buffer.count)
                buffer.removeAll(keepingCapacity: true)
                onProgress(received, max(received, total))
            }
        }
        if !buffer.isEmpty {
            try handle.write(contentsOf: buffer)
            received += Int64(buffer.count)
            buffer.removeAll()
        }
        onProgress(received, max(received, total))
    }
}

private final class ProgressThrottle: @unchecked Sendable {
    private let lock = NSLock()
    private let minInterval: TimeInterval
    private var lastReportTime: TimeInterval = 0

    init(minInterval: TimeInterval) {
        self.minInterval = minInterval
    }

    func shouldEmit(done: Int64, total: Int64) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        return lock.withLock {
            if done >= total || now - lastReportTime >= minInterval {
                lastReportTime = now
                return true
            }
            return false
        }
    }
}
