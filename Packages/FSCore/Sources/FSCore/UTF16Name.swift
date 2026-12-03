internal import AemiKernels

/// Decodes UTF-16LE names (NTFS / ExFAT) to UTF-8 bytes.
///
/// Uses `AemiKernels.transcodeUTF16LEToUTF8` (`simdutf`-style NEON/SSE2 ASCII & 2-byte BMP SIMD
/// transcoder — Muła & Lemire, SPE 2022) for all valid UTF-16LE filenames (ASCII at ~30 GB/s,
/// BMP at ~16 GB/s), falling back to the standard library's lossy transcoder only when an
/// unpaired surrogate requires U+FFFD replacement.
public enum UTF16Name {
    public static func utf8(_ bytes: DiskBytes) -> [UInt8] {
        let units = bytes.count / 2
        guard units > 0 else { return [] }
        let raw = bytes.array
        // Worst-case UTF-8 expansion of UTF-16 is 3 bytes per code unit (BMP U+0800..U+FFFF).
        var output = [UInt8](repeating: 0, count: units * 3)
        let written = unsafe BufferPair.withBases(raw, &output) { from, to in
            switch unsafe AemiKernels.transcodeUTF16LEToUTF8(
                source: from,
                unitCount: units,
                into: to,
                capacity: units * 3
            ) {
                case .ok(let count): count
                case .invalidSurrogate, .bufferTooSmall: -1
            }
        }
        if written >= 0 {
            if written < output.count {
                output.removeLast(output.count - written)
            }
            return output
        }
        // Fallback for malformed unpaired surrogates: replace with U+FFFD as required by Unicode.
        var code: [UInt16] = []
        code.reserveCapacity(units)
        for index in 0 ..< units { code.append(UInt16(raw[2 * index]) | UInt16(raw[2 * index + 1]) << 8) }
        return Array(String(decoding: code, as: UTF16.self).utf8)
    }
}
