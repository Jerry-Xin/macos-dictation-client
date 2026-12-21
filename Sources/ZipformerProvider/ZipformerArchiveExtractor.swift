import Darwin
import Foundation

/// Cross-platform (macOS + iOS) streaming `.tar.bz2` extractor backed by system `libbz2` and a USTAR block parser.
/// Peak memory footprint stays under ~256 KB even for 170+ MB model archives, and only required filenames are written.
public enum ZipformerArchiveExtractor {
    private struct BzStream {
        var next_in: UnsafeMutablePointer<CChar>? = nil
        var avail_in: UInt32 = 0
        var total_in_lo32: UInt32 = 0
        var total_in_hi32: UInt32 = 0
        var next_out: UnsafeMutablePointer<CChar>? = nil
        var avail_out: UInt32 = 0
        var total_out_lo32: UInt32 = 0
        var total_out_hi32: UInt32 = 0
        var state: UnsafeMutableRawPointer? = nil
        var bzalloc: UnsafeMutableRawPointer? = nil
        var bzfree: UnsafeMutableRawPointer? = nil
        var opaque: UnsafeMutableRawPointer? = nil
    }

    private typealias BzInitFn = @convention(c) (UnsafeMutableRawPointer, Int32, Int32) -> Int32
    private typealias BzStepFn = @convention(c) (UnsafeMutableRawPointer) -> Int32
    private typealias BzEndFn = @convention(c) (UnsafeMutableRawPointer) -> Int32

    /// Streams `archiveURL` (`.tar.bz2`), writing only entries whose basename is in `wantedFilenames` into `destinationDirectory`.
    public static func extractRequiredFiles(
        from archiveURL: URL,
        wantedFilenames: Set<String>,
        to destinationDirectory: URL
    ) throws {
        guard let lib = dlopen("/usr/lib/libbz2.1.0.dylib", RTLD_LAZY) ?? dlopen("libbz2.dylib", RTLD_LAZY),
              let initSym = dlsym(lib, "BZ2_bzDecompressInit"),
              let stepSym = dlsym(lib, "BZ2_bzDecompress"),
              let endSym = dlsym(lib, "BZ2_bzDecompressEnd") else {
            throw ZipformerModelError.extractionFailed("系统 bzip2 解压库不可用")
        }
        let bzInit = unsafeBitCast(initSym, to: BzInitFn.self)
        let bzStep = unsafeBitCast(stepSym, to: BzStepFn.self)
        let bzEnd = unsafeBitCast(endSym, to: BzEndFn.self)

        try FileManager.default.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
        let reader = try FileHandle(forReadingFrom: archiveURL)
        defer { try? reader.close() }

        var bz = BzStream()
        let initRC = withUnsafeMutablePointer(to: &bz) { bzInit(UnsafeMutableRawPointer($0), 0, 0) }
        guard initRC == 0 else {
            throw ZipformerModelError.extractionFailed("bzip2 初始化失败 (\(initRC))")
        }
        defer {
            _ = withUnsafeMutablePointer(to: &bz) { bzEnd(UnsafeMutableRawPointer($0)) }
        }

        var tarConsumer = TarStreamConsumer(wantedFilenames: wantedFilenames, destinationDirectory: destinationDirectory)
        defer { tarConsumer.closeCurrent() }

        let outCap = 65_536
        let outBuf = UnsafeMutablePointer<CChar>.allocate(capacity: outCap)
        defer { outBuf.deallocate() }

        var streamEnded = false
        while !streamEnded {
            if Task.isCancelled { throw CancellationError() }
            let compressedChunk = try reader.read(upToCount: 65_536) ?? Data()
            if compressedChunk.isEmpty { break }

            try compressedChunk.withUnsafeBytes { rawIn in
                guard let baseIn = rawIn.bindMemory(to: CChar.self).baseAddress else { return }
                bz.next_in = UnsafeMutablePointer(mutating: baseIn)
                bz.avail_in = UInt32(compressedChunk.count)

                while bz.avail_in > 0 && !streamEnded {
                    bz.next_out = outBuf
                    bz.avail_out = UInt32(outCap)
                    let rc = withUnsafeMutablePointer(to: &bz) { bzStep(UnsafeMutableRawPointer($0)) }
                    let produced = outCap - Int(bz.avail_out)
                    if produced > 0 {
                        let data = Data(bytes: outBuf, count: produced)
                        try tarConsumer.consume(data)
                    }
                    if rc == 4 { // BZ_STREAM_END
                        streamEnded = true
                        break
                    }
                    if rc != 0 {
                        throw ZipformerModelError.extractionFailed("bzip2 数据流损坏 (\(rc))")
                    }
                }
            }
        }

        for wanted in wantedFilenames where !tarConsumer.extracted.contains(wanted) {
            throw ZipformerModelError.missingRequiredFile(filename: wanted)
        }
    }

    private struct TarStreamConsumer {
        private enum Phase {
            case header
            case payload(remainingPayload: Int64, padding: Int)
            case finished
        }

        let wantedFilenames: Set<String>
        let destinationDirectory: URL
        private(set) var extracted: Set<String> = []

        private var phase: Phase = .header
        private var headerBuffer = Data()
        private var activeHandle: FileHandle?

        init(wantedFilenames: Set<String>, destinationDirectory: URL) {
            self.wantedFilenames = wantedFilenames
            self.destinationDirectory = destinationDirectory
        }

        mutating func closeCurrent() {
            try? activeHandle?.close()
            activeHandle = nil
        }

        mutating func consume(_ chunk: Data) throws {
            var offset = 0
            let total = chunk.count
            while offset < total {
                switch phase {
                case .finished:
                    return
                case .header:
                    let needed = 512 - headerBuffer.count
                    let take = min(needed, total - offset)
                    headerBuffer.append(chunk.subdata(in: offset..<(offset + take)))
                    offset += take
                    if headerBuffer.count == 512 {
                        try processHeaderBlock(headerBuffer)
                        headerBuffer.removeAll(keepingCapacity: true)
                    }
                case .payload(var remainingPayload, var padding):
                    if remainingPayload > 0 {
                        let take = Int(min(remainingPayload, Int64(total - offset)))
                        if let handle = activeHandle {
                            try handle.write(contentsOf: chunk.subdata(in: offset..<(offset + take)))
                        }
                        offset += take
                        remainingPayload -= Int64(take)
                        if remainingPayload == 0 {
                            closeCurrent()
                        }
                    } else if padding > 0 {
                        let take = min(padding, total - offset)
                        offset += take
                        padding -= take
                    }
                    if remainingPayload == 0 && padding == 0 {
                        phase = .header
                    } else {
                        phase = .payload(remainingPayload: remainingPayload, padding: padding)
                    }
                }
            }
        }

        private mutating func processHeaderBlock(_ block: Data) throws {
            if block.allSatisfy({ $0 == 0 }) {
                phase = .finished
                return
            }
            let name = readCString(block, range: 0..<100)
            let prefix = readCString(block, range: 345..<500)
            let fullPath = prefix.isEmpty ? name : "\(prefix)/\(name)"
            let sizeText = readCString(block, range: 124..<136).trimmingCharacters(in: .whitespacesAndNewlines)
            let fileSize = Int64(sizeText, radix: 8) ?? 0
            let typeFlag = block[156]
            let isRegularFile = (typeFlag == 0 || typeFlag == UInt8(ascii: "0"))

            let basename = URL(fileURLWithPath: fullPath).lastPathComponent
            if isRegularFile, fileSize >= 0, wantedFilenames.contains(basename), !basename.isEmpty {
                let outURL = destinationDirectory.appendingPathComponent(basename)
                FileManager.default.createFile(atPath: outURL.path, contents: nil)
                activeHandle = try FileHandle(forWritingTo: outURL)
                extracted.insert(basename)
            } else {
                activeHandle = nil
            }

            let remainder = Int(fileSize % 512)
            let padding = remainder == 0 ? 0 : (512 - remainder)
            if fileSize == 0 && padding == 0 {
                closeCurrent()
                phase = .header
            } else {
                phase = .payload(remainingPayload: fileSize, padding: padding)
            }
        }

        private func readCString(_ block: Data, range: Range<Int>) -> String {
            let slice = block.subdata(in: range)
            let trimmed = slice.prefix { $0 != 0 }
            return String(data: trimmed, encoding: .utf8) ?? ""
        }
    }
}
