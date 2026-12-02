import Foundation
import Compression

/// Undoes the HDF5 filter pipeline (deflate, byte shuffle) for one chunk.
nonisolated enum ChunkDecoder {
    static let deflate = 1, shuffle = 2

    /// The L2A products write -0.01 into the deep water-vapour bands they mask out. The files are bit-groomed
    /// (low mantissa bits zeroed), so compare with the low byte ignored.
    static let maskedBand = Float(-0.01).bitPattern & 0xffff_ff00

    /// Decodes a float32 chunk of `elements` values and writes the first `out.count` of them as reflectance x 1e4
    /// in Int16 (`Nodata.value` for the fill value, masked bands, NaN or anything out of range).
    static func decodeFloat32(_ src: UnsafeBufferPointer<UInt8>, filters: [Int], mask: UInt32, elements: Int,
                              fill: Float?, into out: UnsafeMutableBufferPointer<Int16>) throws {
        let n = elements * 4
        var buf = [UInt8](repeating: 0, count: n)
        let active = filters.enumerated().filter { mask & (1 << UInt32($0.offset)) == 0 }.map(\.element)
        for f in active { guard f == deflate || f == shuffle else { throw HDF5Error.unsupported("filter \(f)") } }
        // Pipeline is applied in order when writing (shuffle, then deflate), so undo it in reverse.
        if active.contains(deflate) {
            try buf.withUnsafeMutableBufferPointer { try inflate(src, into: $0) }
        } else {
            guard src.count >= n else { throw HDF5Error.corrupt("short uncompressed chunk") }
            for i in 0..<n { buf[i] = src[i] }
        }
        let shuffled = active.contains(shuffle)

        let count = min(out.count, elements)
        let fillBits = fill?.bitPattern
        buf.withUnsafeBufferPointer { b in
            let p = b.baseAddress!
            for i in 0..<count {
                let bits: UInt32 = shuffled
                    ? UInt32(p[i]) | UInt32(p[elements + i]) << 8 | UInt32(p[2 * elements + i]) << 16 | UInt32(p[3 * elements + i]) << 24
                    : UInt32(p[4 * i]) | UInt32(p[4 * i + 1]) << 8 | UInt32(p[4 * i + 2]) << 16 | UInt32(p[4 * i + 3]) << 24
                if bits == fillBits || bits & 0xffff_ff00 == maskedBand { out[i] = Nodata.value; continue }
                let v = Float(bitPattern: bits) * 10_000
                out[i] = v.isFinite && v > -32767 && v < 32767 ? Int16(v.rounded()) : Nodata.value
            }
        }
    }

    /// HDF5 "deflate" chunks are zlib streams; Apple's COMPRESSION_ZLIB decodes the raw deflate data inside them.
    private static func inflate(_ src: UnsafeBufferPointer<UInt8>, into dst: UnsafeMutableBufferPointer<UInt8>) throws {
        guard src.count > 6, src[0] & 0x0f == 8 else { throw HDF5Error.corrupt("chunk is not a zlib stream") }
        let scratch = UnsafeMutableRawPointer.allocate(byteCount: compression_decode_scratch_buffer_size(COMPRESSION_ZLIB),
                                                       alignment: 16)
        defer { scratch.deallocate() }
        let got = compression_decode_buffer(dst.baseAddress!, dst.count, src.baseAddress! + 2, src.count - 2,
                                            scratch, COMPRESSION_ZLIB)
        guard got == dst.count else { throw HDF5Error.corrupt("inflate produced \(got) of \(dst.count) bytes") }
    }
}
