import Foundation

/// Geometry and layout of one AVIRIS-3/-5 L2A orthocorrected reflectance file (`*_RFL_ORT.nc`):
/// reflectance is (bands, northing, easting) float32 on a UTM grid, stored in shuffled+deflated chunks.
nonisolated struct SceneMeta: Codable, Sendable {
    let scene: String
    let bands: Int, height: Int, width: Int
    let wavelengths: [Double]
    let west: Double, north: Double         // UTM coordinates of the outer edge of pixel (0, 0)
    let pixelSize: Double
    let zone: Int, south: Bool
    let chunk: [Int]                        // chunk shape (bands, rows, cols)
    let fill: Float?
    let filters: [Int]
    let btree: UInt64

    static let version = 1

    static func load(_ f: HDF5File, scene: String, approxLat: Double, approxLon: Double) async throws -> SceneMeta {
        async let rfl = f.dataset("reflectance/reflectance")
        async let wlDS = f.dataset("reflectance/wavelength")
        async let eDS = f.dataset("easting")
        async let nDS = f.dataset("northing")
        let (r, w, e, n) = try await (rfl, wlDS, eDS, nDS)
        guard r.dims.count == 3, r.isFloat, r.elementSize == 4, r.littleEndian,
              case .chunked(let bt, let chunk) = r.layout, chunk.count == 3 else {
            throw HDF5Error.unsupported("reflectance is not a chunked float32 cube")
        }
        let wl = try await f.floats(w, count: r.dims[0])
        let es = try await f.floats(e, count: 2), ns = try await f.floats(n, count: 2)
        let ps = es[1] - es[0]
        guard ps > 0, abs((ns[0] - ns[1]) - ps) < 1e-3 * ps else { throw HDF5Error.unsupported("non-square or rotated grid") }
        var fill: Float?
        if let fb = r.fill, fb.count == 4 {
            var le = LE(fb)
            fill = Float(bitPattern: UInt32(try le.u32()))
        }
        let west = es[0] - ps / 2, north = ns[0] + ps / 2
        let (zone, south) = Self.findZone(lat: approxLat, lon: approxLon, west: west, north: north,
                                          w: Double(r.dims[2]) * ps, h: Double(r.dims[1]) * ps)
        return SceneMeta(scene: scene, bands: r.dims[0], height: r.dims[1], width: r.dims[2], wavelengths: wl,
                         west: west, north: north, pixelSize: ps, zone: zone, south: south,
                         chunk: chunk, fill: fill, filters: r.filters, btree: bt)
    }

    /// The CRS lives in attributes the minimal reader does not parse; the right UTM zone is the one in which the
    /// footprint (from CMR) lands on the grid. Adjacent zones are hundreds of km apart, so this is unambiguous.
    private static func findZone(lat: Double, lon: Double, west: Double, north: Double, w: Double, h: Double) -> (Int, Bool) {
        let z0 = UTM.zone(lon: lon)
        for south in [lat < 0, lat >= 0] {
            for z in [z0, z0 - 1, z0 + 1] where (1...60).contains(z) {
                let p = UTM.forward(lat: lat, lon: lon, zone: z, south: south)
                if p.e > west - w, p.e < west + 2 * w, p.n < north + h, p.n > north - 2 * h { return (z, south) }
            }
        }
        return (z0, lat < 0)
    }

    // MARK: geometry (pixel coordinates are fractional, edge-based: pixel (i, j) spans [i, i+1) x [j, j+1))

    func pixel(lat: Double, lon: Double) -> (x: Double, y: Double) {
        let p = UTM.forward(lat: lat, lon: lon, zone: zone, south: south)
        return ((p.e - west) / pixelSize, (north - p.n) / pixelSize)
    }

    func geo(x: Double, y: Double) -> (lat: Double, lon: Double) {
        UTM.inverse(e: west + x * pixelSize, n: north - y * pixelSize, zone: zone, south: south)
    }

    /// Compass bearing (clockwise from true north) of grid north at a pixel.
    func gridNorthBearing(x: Double, y: Double) -> Double {
        let a = geo(x: x, y: y), b = geo(x: x, y: y - 1000 / pixelSize)
        let dLon = (b.lon - a.lon) * cos(a.lat * .pi / 180)
        return atan2(dLon, b.lat - a.lat) * 180 / .pi
    }

    func contains(x: Int, y: Int) -> Bool { x >= 0 && y >= 0 && x < width && y < height }

    func tile(x: Int, y: Int) -> TileKey { TileKey(ty: y / chunk[1], tx: x / chunk[2]) }

    var tilePixels: Int { chunk[1] * chunk[2] }
}

nonisolated struct TileKey: Hashable, Codable, Sendable {
    let ty: Int, tx: Int
    var name: String { "tile_\(ty)_\(tx)" }
}

/// Where each compressed chunk lives in the file, grouped by spatial tile and sorted by band.
nonisolated struct ChunkIndex: Codable, Sendable {
    nonisolated struct Chunk: Codable, Sendable { let band: Int; let addr: UInt64; let size: Int; let mask: UInt32 }
    let tiles: [String: [Chunk]]

    static func load(_ f: HDF5File, meta: SceneMeta) async throws -> ChunkIndex {
        let ds = HDF5Dataset(dims: [meta.bands, meta.height, meta.width], elementSize: 4, isFloat: true, littleEndian: true,
                             fill: nil, layout: .chunked(btree: meta.btree, chunk: meta.chunk), filters: meta.filters)
        var tiles: [String: [Chunk]] = [:]
        for r in try await f.chunks(ds) {
            let k = TileKey(ty: r.offsets[1] / meta.chunk[1], tx: r.offsets[2] / meta.chunk[2])
            tiles[k.name, default: []].append(Chunk(band: r.offsets[0], addr: r.addr, size: r.size, mask: r.mask))
        }
        for k in tiles.keys { tiles[k]!.sort { $0.band < $1.band } }
        return ChunkIndex(tiles: tiles)
    }
}

/// A fully decoded spatial tile: all bands for a chunk[1] x chunk[2] block, reflectance x 1e4 as Int16
/// (Nodata.value where the file has its fill value), laid out [band][row][col].
nonisolated struct Tile: Sendable {
    let key: TileKey
    let values: [Int16]
    let bands: Int, rows: Int, cols: Int

    func spectrum(x: Int, y: Int) -> [Int16] {
        let px = rows * cols, o = (y % rows) * cols + (x % cols)
        return (0..<bands).map { values[$0 * px + o] }
    }
}

nonisolated enum TileLoader {
    static let nodata: Int16 = -32768

    /// Downloads the compressed chunks of a tile. Chunks of one tile are adjacent in the file, so this coalesces
    /// them into a few large range requests (fetched in parallel). Returns the chunk bytes concatenated in band order.
    static func fetch(_ chunks: [ChunkIndex.Chunk], from src: ByteSource,
                      progress: (@Sendable (Int64, Int64) -> Void)? = nil) async throws -> Data {
        let maxPart = 4 << 20
        // Byte ranges: consecutive chunks (by address) are merged up to maxPart.
        var parts: [(start: UInt64, len: Int)] = []
        for c in chunks.sorted(by: { $0.addr < $1.addr }) {
            if let last = parts.last, last.start + UInt64(last.len) == c.addr, last.len + c.size <= maxPart {
                parts[parts.count - 1].len += c.size
            } else {
                parts.append((c.addr, c.size))
            }
        }
        let total = Int64(parts.reduce(0) { $0 + $1.len })
        let done = Counter()
        let pieces = try await withThrowingTaskGroup(of: (Int, Data).self) { g in
            for (i, p) in parts.enumerated() {
                g.addTask {
                    let d = try await src.read(p.start, p.len)
                    guard d.count == p.len else { throw HDF5Error.corrupt("short read (\(d.count) of \(p.len) bytes)") }
                    progress?(await done.add(Int64(p.len)), total)
                    return (i, d)
                }
            }
            var out = [Data?](repeating: nil, count: parts.count)
            for try await (i, d) in g { out[i] = d }
            return out.map { $0! }
        }
        // Re-slice the parts into chunks, in band order.
        var out = Data(capacity: Int(total))
        for c in chunks {
            guard let pi = parts.lastIndex(where: { $0.start <= c.addr }) else { throw HDF5Error.corrupt("chunk outside parts") }
            let o = Int(c.addr - parts[pi].start)
            out.append(pieces[pi].subdata(in: o..<o + c.size))
        }
        return out
    }

    /// Decodes a tile from the concatenated compressed chunks returned by `fetch` (chunks decoded in parallel).
    static func decode(_ blob: Data, chunks: [ChunkIndex.Chunk], meta: SceneMeta, key: TileKey) throws -> Tile {
        let px = meta.tilePixels, cb = meta.chunk[0]
        var starts: [Int] = [], o = 0
        for c in chunks { starts.append(o); o += c.size }
        guard o == blob.count else { throw HDF5Error.corrupt("tile cache size mismatch") }
        var values = [Int16](repeating: nodata, count: meta.bands * px)
        let fail = FailBox()
        let raw = [UInt8](blob)
        raw.withUnsafeBufferPointer { src in
            values.withUnsafeMutableBufferPointer { dst in
                // Each chunk writes a disjoint band range of `values`, so the parallel writes never overlap.
                let ptrs = Pointers(src: src.baseAddress!, dst: dst.baseAddress!)
                DispatchQueue.concurrentPerform(iterations: chunks.count) { i in
                    let c = chunks[i]
                    let nb = min(cb, meta.bands - c.band)
                    guard nb > 0 else { return }
                    let input = UnsafeBufferPointer(start: ptrs.src + starts[i], count: c.size)
                    let out = UnsafeMutableBufferPointer(start: ptrs.dst + c.band * px, count: nb * px)
                    do {
                        try ChunkDecoder.decodeFloat32(input, filters: meta.filters, mask: c.mask, elements: cb * px,
                                                       fill: meta.fill, into: out)
                    } catch { fail.set(error) }
                }
            }
        }
        if let e = fail.error { throw e }
        return Tile(key: key, values: values, bands: meta.bands, rows: meta.chunk[1], cols: meta.chunk[2])
    }
}

private actor Counter {
    var n: Int64 = 0
    func add(_ k: Int64) -> Int64 { n += k; return n }
}

private nonisolated struct Pointers: @unchecked Sendable {
    let src: UnsafePointer<UInt8>
    let dst: UnsafeMutablePointer<Int16>
}

private nonisolated final class FailBox: @unchecked Sendable {
    private let lock = NSLock()
    private var e: Error?
    var error: Error? { lock.withLock { e } }
    func set(_ x: Error) { lock.withLock { if e == nil { e = x } } }
}
