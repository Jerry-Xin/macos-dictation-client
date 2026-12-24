import AppleProvider
import CryptoKit
import Darwin
import DictationContracts
import Foundation
import XCTest
@testable import ZipformerProvider

final class ZipformerOfflineSpeechTests: XCTestCase {
    private static let sampleTokensTxt = """
    <blk> 0
    <sos/eos> 1
    <unk> 2
    \u{2581}姜 10
    \u{2581}平 11
    \u{2581}孔 12
    \u{2581}誉 13
    \u{2581}乾 14
    \u{2581}赵 15
    \u{2581}锡 16
    \u{2581}霖 17
    \u{2581}Hey 20
    Type 21
    \u{2581}Git 22
    Hub 23
    \u{2581}cc 24
    \u{2581}sandbox 25
    \u{2581}Q 26
    wen 27
    \u{2581}3 28
    \u{2581}8 29
    \u{2581}C 30
    \u{2581}c 31
    la 32
    u 33
    de 34
    o 35
    \u{2581}co 36
    """

    // MARK: - Helpers

    private static func makePCM16WAV(sampleRate: UInt32, channels: UInt16, samples: [Int16]) -> Data {
        let dataByteCount = UInt32(samples.count * MemoryLayout<Int16>.size)
        let blockAlign = channels * 2
        let byteRate = sampleRate * UInt32(blockAlign)
        var out = Data()
        out.append(contentsOf: "RIFF".utf8)
        appendLE32(&out, 36 + dataByteCount)
        out.append(contentsOf: "WAVEfmt ".utf8)
        appendLE32(&out, 16)
        appendLE16(&out, 1) // PCM
        appendLE16(&out, channels)
        appendLE32(&out, sampleRate)
        appendLE32(&out, byteRate)
        appendLE16(&out, blockAlign)
        appendLE16(&out, 16) // bitsPerSample
        out.append(contentsOf: "data".utf8)
        appendLE32(&out, dataByteCount)
        for sample in samples {
            let u = UInt16(bitPattern: sample)
            appendLE16(&out, u)
        }
        return out
    }

    private static func appendLE16(_ data: inout Data, _ value: UInt16) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
    }

    private static func appendLE32(_ data: inout Data, _ value: UInt32) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 24) & 0xFF))
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Builds a valid USTAR `.tar.bz2` archive in memory using system `libbz2` (`BZ2_bzBuffToBuffCompress`).
    private static func makeTarBz2Archive(entries: [(path: String, payload: Data)]) throws -> Data {
        var tar = Data()
        for entry in entries {
            var header = Data(repeating: 0, count: 512)
            let nameBytes = Array(entry.path.utf8.prefix(99))
            header.replaceSubrange(0..<nameBytes.count, with: nameBytes)
            let modeBytes = Array("0000644\0".utf8)
            header.replaceSubrange(100..<(100 + modeBytes.count), with: modeBytes)
            let sizeOctal = String(format: "%011o\0", entry.payload.count)
            let sizeBytes = Array(sizeOctal.utf8)
            header.replaceSubrange(124..<(124 + sizeBytes.count), with: sizeBytes)
            let mtimeBytes = Array("00000000000\0".utf8)
            header.replaceSubrange(136..<(136 + mtimeBytes.count), with: mtimeBytes)
            header.replaceSubrange(148..<156, with: Array(repeating: UInt8(ascii: " "), count: 8))
            header[156] = UInt8(ascii: "0")
            let magicBytes = Array("ustar\000".utf8)
            header.replaceSubrange(257..<(257 + magicBytes.count), with: magicBytes)
            let checksum = header.reduce(0) { $0 + Int($1) }
            let chkBytes = Array(String(format: "%06o\0 ", checksum).utf8)
            header.replaceSubrange(148..<(148 + chkBytes.count), with: chkBytes)

            tar.append(header)
            tar.append(entry.payload)
            let rem = entry.payload.count % 512
            if rem != 0 {
                tar.append(Data(repeating: 0, count: 512 - rem))
            }
        }
        tar.append(Data(repeating: 0, count: 1024)) // End-of-archive markers

        typealias BzBufCompressFn = @convention(c) (
            UnsafeMutablePointer<CChar>,
            UnsafeMutablePointer<UInt32>,
            UnsafeMutablePointer<CChar>,
            UInt32,
            Int32,
            Int32,
            Int32
        ) -> Int32

        guard let lib = dlopen("/usr/lib/libbz2.1.0.dylib", RTLD_LAZY) ?? dlopen("libbz2.dylib", RTLD_LAZY),
              let sym = dlsym(lib, "BZ2_bzBuffToBuffCompress") else {
            throw XCTSkip("libbz2 unavailable")
        }
        let compress = unsafeBitCast(sym, to: BzBufCompressFn.self)
        var destLen = UInt32(tar.count + tar.count / 50 + 1024)
        var dest = Data(count: Int(destLen))
        let rc: Int32 = tar.withUnsafeBytes { rawSrc in
            dest.withUnsafeMutableBytes { rawDst in
                let srcPtr = UnsafeMutablePointer(mutating: rawSrc.bindMemory(to: CChar.self).baseAddress!)
                let dstPtr = rawDst.bindMemory(to: CChar.self).baseAddress!
                return compress(dstPtr, &destLen, srcPtr, UInt32(tar.count), 1, 0, 30)
            }
        }
        XCTAssertEqual(rc, 0)
        dest.count = Int(destLen)
        return dest
    }

    private static func makeFixtureDescriptor() -> (descriptor: ZipformerModelDescriptor, files: [String: Data]) {
        let enc = Data("FAKE-ENCODER-INT8-PAYLOAD".utf8)
        let dec = Data("FAKE-DECODER-PAYLOAD".utf8)
        let joiner = Data("FAKE-JOINER-INT8-PAYLOAD".utf8)
        let tokens = Data(sampleTokensTxt.utf8)
        let files: [String: Data] = [
            "encoder.int8.onnx": enc,
            "decoder.onnx": dec,
            "joiner.int8.onnx": joiner,
            "tokens.txt": tokens,
        ]
        let descriptor = ZipformerModelDescriptor(
            id: "test-zipformer-pack",
            displayName: "Test Zipformer Pack",
            archiveURL: URL(string: "https://example.invalid/test-zipformer-pack.tar.bz2")!,
            approximateDownloadBytes: 1024,
            encoderFilename: "encoder.int8.onnx",
            decoderFilename: "decoder.onnx",
            joinerFilename: "joiner.int8.onnx",
            tokensFilename: "tokens.txt",
            files: [
                .init(filename: "encoder.int8.onnx", sha256: sha256Hex(enc), expectedBytes: Int64(enc.count)),
                .init(filename: "decoder.onnx", sha256: sha256Hex(dec), expectedBytes: Int64(dec.count)),
                .init(filename: "joiner.int8.onnx", sha256: sha256Hex(joiner), expectedBytes: Int64(joiner.count)),
                .init(filename: "tokens.txt", sha256: sha256Hex(tokens), expectedBytes: Int64(tokens.count)),
            ]
        )
        return (descriptor, files)
    }

    // MARK: - Tests

    func testHotwordCompilerEncodesCJKAndEnglishSubwordsAndSkipsOOV() {
        let compiler = ZipformerHotwordCompiler(tokensText: Self.sampleTokensTxt)

        // X-ASR prefixes every individual Chinese character & digit with SentencePiece "▁".
        XCTAssertEqual(compiler.encodeTerm("姜平"), ["\u{2581}姜", "\u{2581}平"])
        XCTAssertEqual(compiler.encodeTerm("孔誉乾"), ["\u{2581}孔", "\u{2581}誉", "\u{2581}乾"])
        XCTAssertEqual(compiler.encodeTerm("HeyType"), ["\u{2581}Hey", "Type"])
        XCTAssertEqual(compiler.encodeTerm("cc-sandbox"), ["\u{2581}cc", "\u{2581}sandbox"])
        XCTAssertEqual(compiler.encodeTerm("Qwen 3 8"), ["\u{2581}Q", "wen", "\u{2581}3", "\u{2581}8"])

        // Rare OOV character ("忻") returns nil instead of emitting <unk> or crashing.
        XCTAssertNil(compiler.encodeTerm("忻役"))

        let compiled = compiler.compileHotwordsFileContent(
            vocabulary: ["姜平", "忻役", "HeyType", "heytype", "GitHub"],
            score: 3.5
        )
        XCTAssertEqual(compiled.compiledCount, 3)
        XCTAssertEqual(
            compiled.content,
            """
            \u{2581}姜 \u{2581}平 :3.5
            \u{2581}Hey Type :3.5
            \u{2581}Git Hub :3.5
            """
        )
    }

    func testZipformerPolishNormalizesBPESpacesAcronymsPinyinHomophonesAndModes() {
        let dict = ["HeyType", "赵锡霖", "孔誉乾", "忻役", "cc-sandbox", "codex.mlamp.cn"]

        // 1. CJK trailing space cleanup + BPE acronym merging + 3-char Pinyin homophone + English alias.
        let raw = "嗯， 找一下招熙琳和孔玉前， 看下 I O S 和 M A C O S 版 hi type 的 C E O 汇报。 "
        let polished = ZipformerPolish.apply(raw, mode: .dictate, vocabulary: dict)
        XCTAssertTrue(polished.changed)
        XCTAssertEqual(
            polished.text,
            "找一下赵锡霖和孔誉乾，看下 iOS 和 macOS 版 HeyType 的 CEO 汇报。"
        )

        // 2. Context-guarded 2-char OOV homophone ("忻役" vs common word "心意").
        let nameCtx = ZipformerPolish.apply("问一下心意是谁，认识心意吗？", mode: .dictate, vocabulary: dict)
        XCTAssertEqual(nameCtx.text, "问一下忻役是谁，认识忻役吗？")

        let everydayCtx = ZipformerPolish.apply("这是一点小心意，请收下。", mode: .dictate, vocabulary: dict)
        XCTAssertEqual(everydayCtx.text, "这是一点小心意，请收下。")

        // 3. Hyphenated & spoken-dot technical terms + Verbatim filler preservation.
        let verbatim = ZipformerPolish.apply(
            "嗯，打开 cc sandbox 里的 codex 点 mlamp 点 cn",
            mode: .verbatim,
            vocabulary: dict
        )
        XCTAssertEqual(verbatim.text, "嗯，打开 cc-sandbox 里的 codex.mlamp.cn")
    }

    func testEnglishCaseVariantHotwordsAndPhoneticSkeletonDictionaryCorrection() {
        // 1. Capitalized multi-word English hotwords emit exact, lowercase, and mixed-case BPE subword paths.
        let compiler = ZipformerHotwordCompiler(tokensText: Self.sampleTokensTxt)
        let compiled = compiler.compileHotwordsFileContent(vocabulary: ["Claude Code"])
        XCTAssertEqual(compiled.compiledCount, 1)
        let lines = compiled.content.components(separatedBy: "\n")
        XCTAssertTrue(lines.contains("\u{2581}C la u de \u{2581}C o de :4.0"))
        XCTAssertTrue(lines.contains("\u{2581}c la u de \u{2581}co de :4.0"))
        XCTAssertTrue(lines.contains("\u{2581}C la u de \u{2581}co de :4.0"))

        // 2. Phonetic skeleton matching rescues near-homophone English dictionary phrases/compounds/dotted files
        //    without corrupting standalone common English words like "Cloud".
        XCTAssertEqual(ZipformerPolish.englishPhoneticSkeleton("Claude"), ZipformerPolish.englishPhoneticSkeleton("Cloud"))
        XCTAssertEqual(ZipformerPolish.englishPhoneticSkeleton("Qwen"), ZipformerPolish.englishPhoneticSkeleton("Queen"))

        let dict = [
            "Claude Code", "Claude", "claude.md", "Openclaw", "Typeless",
            "Qwen Omni", "qwen 3.8 flash", "Orca", "Codex", "HeyType",
        ]

        let claudeSentence = ZipformerPolish.apply(
            "可以可以，Cloud Code 是我最喜欢的开发工具，Orka 和 Kodeks 也不错。",
            mode: .dictate,
            vocabulary: dict
        )
        XCTAssertEqual(
            claudeSentence.text,
            "可以可以，Claude Code 是我最喜欢的开发工具，Orca 和 Codex 也不错。"
        )

        // Standalone common word "Cloud" (not followed by "Code") must NEVER be overwritten with "Claude".
        let standaloneCloud = ZipformerPolish.apply(
            "看一下 HeyType Cloud 的每周额度。",
            mode: .dictate,
            vocabulary: dict
        )
        XCTAssertEqual(standaloneCloud.text, "看一下 HeyType Cloud 的每周额度。")

        // Dotted homophones ("cloud 点 md"), compound splits ("Open Cloud", "Type less"), and "Queen Omni".
        let techSentence = ZipformerPolish.apply(
            "打开 cloud 点 md，对比 Open Cloud、Type less、Queen Omni 和 Queen 3.8 flash。",
            mode: .dictate,
            vocabulary: dict
        )
        XCTAssertEqual(
            techSentence.text,
            "打开 claude.md，对比 Openclaw、Typeless、Qwen Omni 和 qwen 3.8 flash。"
        )
    }

    func testWAVDecoderParses16BitMonoAndStereoDownmix() throws {
        let monoWAV = Self.makePCM16WAV(sampleRate: 16_000, channels: 1, samples: [0, 16_384, -16_384, 32_767])
        let mono = try ZipformerWAVDecoder.decodeMonoSamples(from: monoWAV)
        XCTAssertEqual(mono.sampleRate, 16_000)
        XCTAssertEqual(mono.samples.count, 4)
        XCTAssertEqual(mono.samples[0], 0.0, accuracy: 1e-5)
        XCTAssertEqual(mono.samples[1], 0.5, accuracy: 1e-4)
        XCTAssertEqual(mono.samples[2], -0.5, accuracy: 1e-4)

        let stereoWAV = Self.makePCM16WAV(sampleRate: 16_000, channels: 2, samples: [16_384, 0, -16_384, -16_384])
        let stereo = try ZipformerWAVDecoder.decodeMonoSamples(from: stereoWAV)
        XCTAssertEqual(stereo.sampleRate, 16_000)
        XCTAssertEqual(stereo.samples.count, 2)
        XCTAssertEqual(stereo.samples[0], 0.25, accuracy: 1e-4)
        XCTAssertEqual(stereo.samples[1], -0.5, accuracy: 1e-4)
    }

    @MainActor
    func testModelManagerStreamingExtractVerifyCorruptRejectCancelAndDelete() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("heytype-zf-mgr-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (descriptor, files) = Self.makeFixtureDescriptor()
        let archiveBytes = try Self.makeTarBz2Archive(entries: [
            ("nested-dir/README.md", Data("ignored extra file".utf8)),
            ("nested-dir/encoder.int8.onnx", files["encoder.int8.onnx"]!),
            ("nested-dir/decoder.onnx", files["decoder.onnx"]!),
            ("nested-dir/joiner.int8.onnx", files["joiner.int8.onnx"]!),
            ("nested-dir/tokens.txt", files["tokens.txt"]!),
        ])

        actor UnloadCounter {
            var count = 0
            func bump() { count += 1 }
            func value() -> Int { count }
        }

        // 1. Corrupted SHA-256 archive is rejected and cleaned up.
        var tamperedFiles = files
        tamperedFiles["encoder.int8.onnx"] = Data("CORRUPTED-ENCODER-BYTES!!".utf8)
        let badArchive = try Self.makeTarBz2Archive(entries: tamperedFiles.map { ("dir/\($0.key)", $0.value) })

        let badManager = ZipformerModelManager(
            descriptor: descriptor,
            rootDirectory: root,
            fetcher: { _, dest, _, onProgress in
                onProgress(Int64(badArchive.count), Int64(badArchive.count))
                try badArchive.write(to: dest)
            },
            onUnloadRuntime: {}
        )
        badManager.startDownload()
        for _ in 0..<200 {
            if case .failed = badManager.state { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        if case .failed(let msg) = badManager.state {
            XCTAssertTrue(msg.contains("校验") || msg.contains("encoder.int8.onnx"), "Unexpected failure message: \(msg)")
        } else {
            XCTFail("Expected .failed state on SHA-256 mismatch, got \(badManager.state)")
        }
        XCTAssertFalse(ZipformerModelStore.isInstalled(descriptor: descriptor, in: root))

        // 2. Cancellation resets cleanly to .notInstalled.
        let cancelManager = ZipformerModelManager(
            descriptor: descriptor,
            rootDirectory: root,
            fetcher: { _, _, total, onProgress in
                onProgress(128, total)
                try await Task.sleep(nanoseconds: 5_000_000_000)
            },
            onUnloadRuntime: {}
        )
        cancelManager.startDownload()
        try? await Task.sleep(nanoseconds: 30_000_000)
        cancelManager.cancelDownload()
        XCTAssertEqual(cancelManager.state, .notInstalled)
        XCTAssertFalse(ZipformerModelStore.isInstalled(descriptor: descriptor, in: root))

        // 3. Valid archive installs, excludes from backup, reports exact disk bytes, and deletes cleanly.
        let unloads = UnloadCounter()
        let goodManager = ZipformerModelManager(
            descriptor: descriptor,
            rootDirectory: root,
            fetcher: { _, dest, _, onProgress in
                onProgress(Int64(archiveBytes.count / 2), Int64(archiveBytes.count))
                try archiveBytes.write(to: dest)
                onProgress(Int64(archiveBytes.count), Int64(archiveBytes.count))
            },
            onUnloadRuntime: { await unloads.bump() }
        )
        XCTAssertEqual(goodManager.state, .notInstalled)
        goodManager.startDownload()
        for _ in 0..<200 {
            if case .installed = goodManager.state { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }

        let expectedBytes = descriptor.files.reduce(Int64(0)) { $0 + $1.expectedBytes }
        XCTAssertEqual(goodManager.state, .installed(bytesOnDisk: expectedBytes))
        XCTAssertTrue(goodManager.isInstalled)

        let installedDir = try XCTUnwrap(goodManager.modelDirectory)
        XCTAssertFalse(FileManager.default.fileExists(atPath: installedDir.appendingPathComponent("README.md").path))
        let resValues = try installedDir.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(resValues.isExcludedFromBackup, true)

        await goodManager.deleteModel()
        XCTAssertEqual(goodManager.state, .notInstalled)
        XCTAssertFalse(goodManager.isInstalled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: installedDir.path))
        let unloadCalls = await unloads.value()
        XCTAssertGreaterThanOrEqual(unloadCalls, 2) // 1 before atomic install swap + 1 on deleteModel
    }

    func testRuntimeLazyLoadHotwordUpdateIdleAutoUnloadAndManualUnload() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("heytype-zf-rt-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (descriptor, files) = Self.makeFixtureDescriptor()
        let modelDir = root.appendingPathComponent(descriptor.id, isDirectory: true)
        try FileManager.default.createDirectory(at: modelDir, withIntermediateDirectories: true)
        for (name, data) in files {
            try data.write(to: modelDir.appendingPathComponent(name))
        }
        try ZipformerModelStore.verifyAndMarkDirectory(modelDir, descriptor: descriptor)

        final class MockEngineState: @unchecked Sendable {
            private let lock = NSLock()
            var createdCount = 0
            var hotwordUpdates: [String] = []
            var lastInitialHotwords = ""

            func noteCreated(hotwordsPath: String) {
                let content = hotwordsPath.isEmpty ? "" : ((try? String(contentsOfFile: hotwordsPath, encoding: .utf8)) ?? "")
                lock.withLock {
                    createdCount += 1
                    lastInitialHotwords = content
                }
            }

            func noteHotwordUpdate(hotwordsPath: String) {
                let content = hotwordsPath.isEmpty ? "" : ((try? String(contentsOfFile: hotwordsPath, encoding: .utf8)) ?? "")
                lock.withLock {
                    hotwordUpdates.append(content)
                }
            }

            func snapshot() -> (created: Int, initialHW: String, updates: [String]) {
                lock.withLock { (createdCount, lastInitialHotwords, hotwordUpdates) }
            }
        }

        final class MockEngineHandle: ZipformerRuntime.EngineHandle, @unchecked Sendable {
            let state: MockEngineState
            init(state: MockEngineState) { self.state = state }
            func updateHotwords(filePath: String, score: Float) {
                state.noteHotwordUpdate(hotwordsPath: filePath)
            }
            func decode(samples: [Float], sampleRate: Int) throws -> String {
                "嗯，找一下招熙琳看 I O S 方案。"
            }
        }

        let state = MockEngineState()
        let runtime = ZipformerRuntime(
            descriptor: descriptor,
            rootDirectory: root,
            idleTimeoutSeconds: 0.08
        ) { _, _, hwPath, _ in
            state.noteCreated(hotwordsPath: hwPath)
            return MockEngineHandle(state: state)
        }

        // 0 MB idle RAM before first offline call: recognizer is NOT loaded.
        let initiallyLoaded = await runtime.isLoaded
        XCTAssertFalse(initiallyLoaded)
        XCTAssertEqual(state.snapshot().created, 0)

        let wav = Self.makePCM16WAV(sampleRate: 16_000, channels: 1, samples: Array(repeating: 1200, count: 1600))
        let provider = ZipformerSpeechProvider(
            backend: SystemZipformerBackend(descriptor: descriptor, rootDirectory: root, runtime: runtime)
        )

        // First call lazy-loads the engine with initial hotwords and runs ZipformerPolish.
        let req1 = ProviderRequest(audio: AudioRecording(wav: wav, duration: 0.1, hasSpeech: true),
                                   mode: .dictate,
                                   vocabulary: ["姜平", "赵锡霖"])
        let out1 = try await provider.process(req1, apiKey: ZipformerSpeechProvider.sentinelCredential)
        XCTAssertEqual(out1, "找一下赵锡霖看 iOS 方案。")
        XCTAssertEqual(req1.trace.models, ["zipformer-zh-en-int8", "zipformer-dict-polish"])
        let loadedAfterFirst = await runtime.isLoaded
        XCTAssertTrue(loadedAfterFirst)
        XCTAssertEqual(state.snapshot().created, 1)
        XCTAssertTrue(state.snapshot().initialHW.contains("\u{2581}姜 \u{2581}平 :4.0"))

        // Second call before idle timeout reuses the loaded engine and dynamically updates hotwords.
        let req2 = ProviderRequest(audio: AudioRecording(wav: wav, duration: 0.1, hasSpeech: true),
                                   mode: .dictate,
                                   vocabulary: ["HeyType", "赵锡霖"])
        _ = try await provider.process(req2, apiKey: ZipformerSpeechProvider.sentinelCredential)
        let snap2 = state.snapshot()
        XCTAssertEqual(snap2.created, 1)
        XCTAssertEqual(snap2.updates.count, 1)
        XCTAssertTrue(snap2.updates[0].contains("\u{2581}Hey Type :4.0"))

        // After idle timeout (80 ms), recognizer auto-unloads to free RAM & battery.
        for _ in 0..<40 {
            if await !runtime.isLoaded { break }
            try? await Task.sleep(nanoseconds: 15_000_000)
        }
        let loadedAfterIdle = await runtime.isLoaded
        XCTAssertFalse(loadedAfterIdle)

        // Next call reloads cleanly, and explicit unloadNow() frees immediately.
        _ = try await provider.process(req2, apiKey: ZipformerSpeechProvider.sentinelCredential)
        XCTAssertEqual(state.snapshot().created, 2)
        await runtime.unloadNow(reason: "unit_test")
        let loadedAfterManualUnload = await runtime.isLoaded
        XCTAssertFalse(loadedAfterManualUnload)
    }

    func testZipformerSpeechProviderThrowsNotInstalledAndUnsupportedModes() async {
        struct UninstalledBackend: ZipformerBackend {
            func isModelInstalled() -> Bool { false }
            func transcribe(wav: Data, vocabulary: [String]) async throws -> String { "" }
        }

        let provider = ZipformerSpeechProvider(backend: UninstalledBackend())
        let wav = Self.makePCM16WAV(sampleRate: 16_000, channels: 1, samples: [100, -100])
        let clip = AudioRecording(wav: wav, duration: 0.1, hasSpeech: true)

        do {
            _ = try await provider.process(ProviderRequest(audio: clip, mode: .dictate), apiKey: "")
            XCTFail("Expected offlineModelNotInstalled")
        } catch let error as DictationError {
            XCTAssertEqual(error, .offlineModelNotInstalled)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        for unsupported in [DictationMode.translate, .rewrite, .ask] {
            do {
                _ = try await provider.process(ProviderRequest(audio: clip, mode: unsupported, selectedText: "原文"), apiKey: "")
                XCTFail("Expected offlineUnsupportedMode for \(unsupported)")
            } catch let error as DictationError {
                XCTAssertEqual(error, .offlineUnsupportedMode)
            } catch {
                XCTFail("Unexpected error: \(error)")
            }
        }
    }

    func testNativeSherpaOnnxEngineSmokeWhenModelInstalledLocally() async throws {
        let descriptor = ZipformerModelDescriptor.bilingualZhEnPunctInt8
        guard ZipformerModelStore.isInstalled(descriptor: descriptor) else {
            // Clean CI runners do not bundle the 130 MB on-demand speech pack; skip gracefully.
            return
        }
        let runtime = ZipformerRuntime(descriptor: descriptor, idleTimeoutSeconds: 0.2)
        let provider = ZipformerSpeechProvider(backend: SystemZipformerBackend(descriptor: descriptor, runtime: runtime))
        // 0.5 seconds of quiet 16 kHz audio exercises full C++ ONNX graph initialization, hotword compilation,
        // stream decoding, dynamic hotword update, and deterministic teardown.
        let samples = (0..<8_000).map { Int16(sin(Double($0) * 0.05) * 400) }
        let wav = Self.makePCM16WAV(sampleRate: 16_000, channels: 1, samples: samples)
        let clip = AudioRecording(wav: wav, duration: 0.5, hasSpeech: true)

        let req1 = ProviderRequest(audio: clip, mode: .dictate, vocabulary: ["HeyType", "赵锡霖"])
        _ = try await provider.process(req1, apiKey: ZipformerSpeechProvider.sentinelCredential)
        XCTAssertEqual(req1.trace.models.first, "zipformer-zh-en-int8")
        let loaded = await runtime.isLoaded
        XCTAssertTrue(loaded)

        let req2 = ProviderRequest(audio: clip, mode: .verbatim, vocabulary: ["HeyType", "孔誉乾", "忻役"])
        _ = try await provider.process(req2, apiKey: ZipformerSpeechProvider.sentinelCredential)

        // Regression test for >30s recordings (e.g. 46.5s @ 16 kHz = 744,000 samples) which previously
        // overflowed non-streaming Zipformer2's exported positional embedding table and threw an Ort::Exception.
        let longSamples = (0..<744_000).map { Int16(sin(Double($0) * 0.05) * 400) }
        let longWav = Self.makePCM16WAV(sampleRate: 16_000, channels: 1, samples: longSamples)
        _ = try await runtime.transcribe(wav: longWav, vocabulary: ["HeyType"])

        await runtime.unloadNow(reason: "smoke_done")
        let unloaded = await runtime.isLoaded
        XCTAssertFalse(unloaded)
    }

    func testZipformerAudioChunkerSplitsLongWaveformsAtSilenceValleys() {
        let sr = 16_000
        // 46.3 seconds with a quiet pause around 21.0s..21.2s and 41.0s..41.2s
        var samples = [Float](repeating: 0.25, count: Int(46.3 * Double(sr)))
        for idx in (21 * sr)..<Int(21.2 * Double(sr)) { samples[idx] = 0.0001 }
        for idx in (41 * sr)..<Int(41.2 * Double(sr)) { samples[idx] = 0.0001 }

        let chunks = ZipformerAudioChunker.split(samples: samples, sampleRate: sr)
        XCTAssertGreaterThanOrEqual(chunks.count, 2)
        XCTAssertTrue(chunks.allSatisfy { $0.count <= 24 * sr })
        XCTAssertEqual(chunks.reduce(0) { $0 + $1.count }, samples.count)
        // First cut lands right inside the 21.0s..21.2s silence valley
        XCTAssertTrue((21 * sr...Int(21.2 * Double(sr))).contains(chunks[0].count))
    }

    func testOfflineScratchDirectoryFallsBackWhenPreferredTmpDirIsInvalidOrDeleted() throws {
        let base = URL(fileURLWithPath: "/tmp").appendingPathComponent("heytype-scratch-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        // Create a regular file at `blocker`, making `blocker/sub` impossible to create as a directory.
        let blocker = base.appendingPathComponent("not-a-directory")
        try Data("x".utf8).write(to: blocker)
        let brokenTmp = blocker.appendingPathComponent("sub", isDirectory: true)

        let written = try OfflineScratchDirectory.writeAtomic(
            Data("hotwords".utf8),
            filename: "heytype-zf-hw-test.txt",
            preferred: brokenTmp,
            fallbackRoot: base
        )
        defer { try? FileManager.default.removeItem(at: written) }
        XCTAssertEqual(try String(contentsOf: written, encoding: .utf8), "hotwords")
    }
}
