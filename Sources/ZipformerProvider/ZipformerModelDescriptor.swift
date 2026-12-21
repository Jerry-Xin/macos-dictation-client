import CryptoKit
import DictationContracts
import Foundation

/// Metadata and cryptographic SHA-256 manifest for an on-demand `sherpa-onnx` Zipformer offline speech pack.
public struct ZipformerModelFile: Equatable, Sendable {
    public let filename: String
    public let sha256: String
    public let expectedBytes: Int64

    public init(filename: String, sha256: String, expectedBytes: Int64) {
        self.filename = filename
        self.sha256 = sha256.lowercased()
        self.expectedBytes = expectedBytes
    }
}

public struct ZipformerModelDescriptor: Equatable, Sendable {
    public let id: String
    public let displayName: String
    public let archiveURL: URL
    public let approximateDownloadBytes: Int64
    public let encoderFilename: String
    public let decoderFilename: String
    public let joinerFilename: String
    public let tokensFilename: String
    public let files: [ZipformerModelFile]

    public init(
        id: String,
        displayName: String,
        archiveURL: URL,
        approximateDownloadBytes: Int64,
        encoderFilename: String,
        decoderFilename: String,
        joinerFilename: String,
        tokensFilename: String,
        files: [ZipformerModelFile]
    ) {
        self.id = id
        self.displayName = displayName
        self.archiveURL = archiveURL
        self.approximateDownloadBytes = approximateDownloadBytes
        self.encoderFilename = encoderFilename
        self.decoderFilename = decoderFilename
        self.joinerFilename = joinerFilename
        self.tokensFilename = tokensFilename
        self.files = files
    }

    /// 2026-06 bilingual Chinese-English int8 quantized Zipformer Transducer with built-in punctuation.
    public static let bilingualZhEnPunctInt8 = ZipformerModelDescriptor(
        id: "zipformer-zh-en-punct-int8-2026-06-03",
        displayName: "Zipformer 中英双语离线增强包（int8 · 带标点）",
        archiveURL: URL(string: "https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/sherpa-onnx-x-asr-zipformer-transducer-zh-en-punct-int8-2026-06-03.tar.bz2")!,
        approximateDownloadBytes: 136_419_700,
        encoderFilename: "encoder-epoch-99-avg-1.int8.onnx",
        decoderFilename: "decoder-epoch-99-avg-1.onnx",
        joinerFilename: "joiner-epoch-99-avg-1.int8.onnx",
        tokensFilename: "tokens.txt",
        files: [
            ZipformerModelFile(
                filename: "encoder-epoch-99-avg-1.int8.onnx",
                sha256: "7f6aa62056efd8af9da13e0faa81cd3f284d2fb2e3b63de56fd2dfd3450910dc",
                expectedBytes: 161_015_713
            ),
            ZipformerModelFile(
                filename: "decoder-epoch-99-avg-1.onnx",
                sha256: "72f47405d3c1033bebccbef82f90071e7b4ba3e71b9c986f2b74244b25723aed",
                expectedBytes: 11_309_084
            ),
            ZipformerModelFile(
                filename: "joiner-epoch-99-avg-1.int8.onnx",
                sha256: "aedb7fa697b2ab43f20499826fff7c997eea7d67db77be97769aeeeb726e63b3",
                expectedBytes: 2_581_422
            ),
            ZipformerModelFile(
                filename: "tokens.txt",
                sha256: "b818a60878b9aae978cbb8ad594acbd403d76d1af2e31ef4197c84e2dbdba27c",
                expectedBytes: 58_806
            ),
        ]
    )
}

public enum ZipformerModelError: LocalizedError, Equatable, Sendable {
    case downloadFailed(String)
    case extractionFailed(String)
    case checksumMismatch(filename: String)
    case missingRequiredFile(filename: String)
    case runtimeUnavailable

    public var errorDescription: String? {
        switch self {
        case .downloadFailed(let detail):
            "下载离线语音包失败：\(detail)"
        case .extractionFailed(let detail):
            "解压离线语音包失败：\(detail)"
        case .checksumMismatch(let filename):
            "离线语音包完整性校验未通过（\(filename)），已清理损坏文件，请重新下载。"
        case .missingRequiredFile(let filename):
            "离线语音包缺少必要文件（\(filename)），请重新下载。"
        case .runtimeUnavailable:
            "当前构建未链接本地离线推理运行时。"
        }
    }
}

/// Disk layout, exclusion from iCloud backup, and streaming SHA-256 verification for Zipformer model packs.
public enum ZipformerModelStore {
    private static let verifiedMarker = ".verified-v1"

    public static func defaultRootDirectory() -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("HeyTypeModels", isDirectory: true)
    }

    public static func modelDirectory(
        for descriptor: ZipformerModelDescriptor = .bilingualZhEnPunctInt8,
        in rootDirectory: URL? = defaultRootDirectory()
    ) -> URL? {
        rootDirectory?.appendingPathComponent(descriptor.id, isDirectory: true)
    }

    /// Fast non-blocking check used during service routing: requires `.verified-v1` marker plus exact file sizes.
    public static func isInstalled(
        descriptor: ZipformerModelDescriptor = .bilingualZhEnPunctInt8,
        in rootDirectory: URL? = defaultRootDirectory()
    ) -> Bool {
        guard let dir = modelDirectory(for: descriptor, in: rootDirectory) else { return false }
        let fm = FileManager.default
        guard fm.fileExists(atPath: dir.appendingPathComponent(verifiedMarker).path) else { return false }
        for file in descriptor.files {
            let url = dir.appendingPathComponent(file.filename)
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true,
                  let size = values.fileSize,
                  Int64(size) == file.expectedBytes else {
                return false
            }
        }
        return true
    }

    /// Total bytes on disk for an installed model directory (`0` when not installed).
    public static func installedBytes(
        descriptor: ZipformerModelDescriptor = .bilingualZhEnPunctInt8,
        in rootDirectory: URL? = defaultRootDirectory()
    ) -> Int64 {
        guard isInstalled(descriptor: descriptor, in: rootDirectory),
              let dir = modelDirectory(for: descriptor, in: rootDirectory) else {
            return 0
        }
        var total: Int64 = 0
        for file in descriptor.files {
            let url = dir.appendingPathComponent(file.filename)
            if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
                total += Int64(size)
            }
        }
        return total
    }

    /// Verifies every required file's size and cryptographic SHA-256 in 256 KB streaming chunks (< 1 MB peak RAM).
    public static func verifyAndMarkDirectory(_ directory: URL, descriptor: ZipformerModelDescriptor) throws {
        let fm = FileManager.default
        for file in descriptor.files {
            let url = directory.appendingPathComponent(file.filename)
            guard fm.fileExists(atPath: url.path) else {
                throw ZipformerModelError.missingRequiredFile(filename: file.filename)
            }
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize.map(Int64.init) ?? -1
            if size != file.expectedBytes {
                throw ZipformerModelError.checksumMismatch(filename: file.filename)
            }
            let digest = try sha256Hex(of: url)
            if digest != file.sha256 {
                throw ZipformerModelError.checksumMismatch(filename: file.filename)
            }
        }
        var mutableDir = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutableDir.setResourceValues(values)
        try Data("ok".utf8).write(to: directory.appendingPathComponent(verifiedMarker), options: .atomic)
    }

    public static func markExcludedFromBackup(_ url: URL) {
        var mutable = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutable.setResourceValues(values)
    }

    public static func sha256Hex(of fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 262_144) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
