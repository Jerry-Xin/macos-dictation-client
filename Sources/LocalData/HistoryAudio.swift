import Foundation

/// A narrow FLAC stream profile for MacAudioRecorder's canonical 16 kHz mono
/// Int16 PCM. This keeps plaintext off disk and does not depend on a Core Audio
/// codec service. The reader accepts only frames created here after AES-GCM
/// authentication. It is not an importer for arbitrary user audio files.
enum HistoryAudio {
    enum Failure: Error { case format }
    private static let maxPCMBytes = 10 * 1_024 * 1_024
    private static let block = 4096
    private static let stream = Array("fLaC".utf8) + [
        0x80, 0, 0, 34,               // final metadata block, STREAMINFO
        0x10, 0, 0x10, 0,            // fixed block size, except the last frame
        0, 0, 0, 0, 0, 0             // min/max frame sizes filled after encoding
    ]
    private static let format = UInt64(16_000) << 44 | UInt64(15) << 36

    static func header(pcmBytes: Int) -> Data {
        var header = Data("RIFF".utf8)
        withUnsafeBytes(of: UInt32(pcmBytes + 36).littleEndian) { header.append(contentsOf: $0) }
        header.append(contentsOf: "WAVEfmt ".utf8)
        header.append(contentsOf: [16,0,0,0, 1,0, 1,0, 0x80,0x3e,0,0, 0,0x7d,0,0, 2,0, 16,0])
        header.append(contentsOf: "data".utf8)
        withUnsafeBytes(of: UInt32(pcmBytes).littleEndian) { header.append(contentsOf: $0) }
        return header
    }

    static func flac(_ wav: Data) throws -> Data {
        let count = wav.count - 44
        guard count > 0, count <= maxPCMBytes, count.isMultiple(of: 2),
              wav.prefix(44) == header(pcmBytes: count) else { throw Failure.format }
        var output = stream
        withUnsafeBytes(of: (format | UInt64(count / 2)).bigEndian) { output.append(contentsOf: $0) }
        output.append(contentsOf: repeatElement(0, count: 16)) // optional MD5 unavailable
        output.reserveCapacity(wav.count)
        var minFrame = Int.max, maxFrame = 0
        wav.withUnsafeBytes { raw in
            for offset in stride(from: 0, to: count / 2, by: block) {
                let length = min(block, count / 2 - offset)
                let samples = (offset..<(offset + length)).map {
                    Int(raw.loadUnaligned(fromByteOffset: 44 + $0 * 2, as: Int16.self))
                }
                let start = output.count
                output.append(contentsOf: frameHeader(number: offset / block, count: length))
                encode(samples, into: &output)
                let checksum = crc16(output[start...])
                output.append(UInt8(checksum >> 8))
                output.append(UInt8(truncatingIfNeeded: checksum))
                minFrame = min(minFrame, output.count - start)
                maxFrame = max(maxFrame, output.count - start)
            }
        }
        withUnsafeBytes(of: UInt32(minFrame).bigEndian) { output.replaceSubrange(12..<15, with: $0.dropFirst()) }
        withUnsafeBytes(of: UInt32(maxFrame).bigEndian) { output.replaceSubrange(15..<18, with: $0.dropFirst()) }
        return Data(output)
    }

    static func wav(_ flac: Data) throws -> Data {
        guard flac.count >= 42, flac.starts(with: stream.prefix(12)) else { throw Failure.format }
        let bits = flac.withUnsafeBytes { UInt64(bigEndian: $0.loadUnaligned(fromByteOffset: 18, as: UInt64.self)) }
        let count = Int(bits & ((1 << 36) - 1))
        guard bits == format | UInt64(count), count > 0, count <= maxPCMBytes / 2 else { throw Failure.format }
        var output = header(pcmBytes: count * 2)
        var reader = Reader(bytes: Array(flac))
        for offset in stride(from: 0, to: count, by: block) {
            let length = min(block, count - offset)
            let start = reader.pos
            let expected = frameHeader(number: offset / block, count: length)
            guard reader.bytes[start...].starts(with: expected) else { throw Failure.format }
            reader.pos += expected.count
            let samples = try reader.samples(count: length)
            let checksum = crc16(reader.bytes[start..<reader.pos])
            guard try reader.word() == checksum else { throw Failure.format }
            samples.withUnsafeBytes { output.append(contentsOf: $0) }
        }
        guard reader.pos == flac.count else { throw Failure.format }
        return output
    }

    private static func frameHeader(number: Int, count: Int) -> [UInt8] {
        // Fixed-block frame, explicit block length, explicit 16 kHz sample rate.
        var bytes: [UInt8] = [0xff, 0xf8, 0x75, 0x08]
        if number < 128 { bytes.append(UInt8(number)) }
        else { bytes += [UInt8(0xc0 | number >> 6), UInt8(0x80 | number & 63)] }
        bytes += [UInt8((count - 1) >> 8), UInt8(truncatingIfNeeded: count - 1)]
        var crc: UInt8 = 0
        for byte in bytes {
            crc ^= byte
            for _ in 0..<8 { crc = crc << 1 ^ (crc & 128 == 0 ? 0 : 7) }
        }
        bytes.append(crc)
        return bytes
    }

    private static let table: [UInt16] = (0..<256).map {
        var v = UInt16($0) << 8
        for _ in 0..<8 { v = v << 1 ^ (v & 0x8000 == 0 ? 0 : 0x8005) }
        return v
    }

    private static func crc16(_ bytes: ArraySlice<UInt8>) -> UInt16 {
        bytes.reduce(0) { $0 << 8 ^ table[Int($0 >> 8) ^ Int($1)] }
    }

    /// Pick the smaller of verbatim and a first-order predictor with one Rice
    /// partition. Silence uses a constant subframe.
    private static func encode(_ values: [Int], into out: inout [UInt8]) {
        func appendSample(_ sample: Int) {
            out.append(UInt8(truncatingIfNeeded: sample >> 8))
            out.append(UInt8(truncatingIfNeeded: sample))
        }
        if values.allSatisfy({ $0 == values[0] }) {
            out.append(0)
            appendSample(values[0])
            return
        }
        let residuals = zip(values.dropFirst(), values).map { current, previous in
            let delta = current - previous
            return delta >= 0 ? 2 * delta : -2 * delta - 1
        }
        let mean = residuals.reduce(0, +) / residuals.count
        let k = min(14, max(0, Int.bitWidth - mean.leadingZeroBitCount - 1))
        let bits = 16 + 10 + residuals.reduce(0) { $0 + ($1 >> k) + 1 + k }
        guard bits < values.count * 16 else {
            out.append(2)
            for value in values { appendSample(value) }
            return
        }
        out.append(0x12)
        appendSample(values[0])
        var pending = 0, used = 0
        func emit(_ value: Int, bits: Int) {
            pending = pending << bits | value
            used += bits
            while used >= 8 {
                used -= 8
                out.append(UInt8(truncatingIfNeeded: pending >> used))
            }
        }
        emit(k, bits: 10) // method 0, partition order 0, 4-bit parameter
        for residual in residuals {
            var quotient = residual >> k
            while quotient > 32 {
                emit(0, bits: 32)
                quotient -= 32
            }
            emit((1 << k) | residual & ((1 << k) - 1), bits: quotient + k + 1)
        }
        if used > 0 { out.append(UInt8(truncatingIfNeeded: pending << (8 - used))) }
    }

    private struct Reader {
        let bytes: [UInt8]
        var pos = 42
        var bit = 0

        mutating func word() throws -> UInt16 {
            guard pos + 2 <= bytes.count else { throw Failure.format }
            defer { pos += 2 }
            return UInt16(bytes[pos]) << 8 | UInt16(bytes[pos + 1])
        }

        mutating func take(_ count: Int) throws -> Int {
            var remaining = count, value = 0
            while remaining > 0 {
                guard pos < bytes.count else { throw Failure.format }
                let n = min(remaining, 8 - bit)
                bit += n
                value = value << n | (Int(bytes[pos]) >> (8 - bit)) & ((1 << n) - 1)
                if bit == 8 { bit = 0; pos += 1 }
                remaining -= n
            }
            return value
        }

        mutating func samples(count: Int) throws -> [Int16] {
            switch try take(8) {
            case 0:
                return [Int16](repeating: Int16(bitPattern: try word()), count: count)
            case 2:
                return try (0..<count).map { _ in Int16(bitPattern: try word()) }
            case 0x12:
                var result = [Int16(bitPattern: try word())]
                let k = try take(10)
                guard k <= 14 else { throw Failure.format }
                for i in 1..<count {
                    var quotient = 0
                    while try take(1) == 0 { quotient += 1 }
                    let residual = quotient << k | (try take(k))
                    let delta = residual.isMultiple(of: 2) ? residual / 2 : -1 - residual / 2
                    guard let value = Int16(exactly: Int(result[i-1]) + delta) else { throw Failure.format }
                    result.append(value)
                }
                if bit > 0 { bit = 0; pos += 1 }
                return result
            default: throw Failure.format
            }
        }
    }
}
