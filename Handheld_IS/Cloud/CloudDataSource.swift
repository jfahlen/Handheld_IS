import UIKit

/// Replaces the home server: finds AVIRIS-3/-5 scenes in CMR, reads reflectance straight out of the DAAC's cloud
/// copies of the netCDF files with HTTP range requests, and keeps decoded tiles in memory and their compressed
/// bytes on disk, so revisiting an area works offline.
actor CloudDataSource {
    struct Progress: Sendable { let done: Int64; let total: Int64 }

    private struct Opened { let meta: SceneMeta; let index: ChunkIndex }

    private var opened: [String: Opened] = [:]
    private var opening: [String: Task<Opened, Error>] = [:]
    private var tiles: [String: Tile] = [:]               // "<scene>/<tile>", LRU in `tileOrder`
    private var tileOrder: [String] = []
    private var loading: [String: Task<Tile, Error>] = [:]
    private var browse: [String: UIImage] = [:]
    private let memTiles = 6                               // ~ 6 x 55 MB (AVIRIS-5) of Int16
    private let dir: URL

    var onProgress: (@Sendable (Progress?) -> Void)?
    func setProgressHandler(_ h: (@Sendable (Progress?) -> Void)?) { onProgress = h }

    init() {
        dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("aviris")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    // MARK: scenes

    func meta(_ g: Granule) async throws -> SceneMeta { try await open(g).meta }

    private func open(_ g: Granule) async throws -> Opened {
        if let o = opened[g.id] { return o }
        if let t = opening[g.id] { return try await t.value }
        let sceneDir = dir.appendingPathComponent(g.id)
        let metaURL = sceneDir.appendingPathComponent("meta.json"), indexURL = sceneDir.appendingPathComponent("index.json")
        let t = Task<Opened, Error> {
            if let m = try? JSONDecoder().decode(SceneMeta.self, from: Data(contentsOf: metaURL)),
               let i = try? JSONDecoder().decode(ChunkIndex.self, from: Data(contentsOf: indexURL)) {
                return Opened(meta: m, index: i)
            }
            let f = try await HDF5File.open(RemoteFile(url: g.dataURL))
            let c = g.centroid
            let m = try await SceneMeta.load(f, scene: g.id, approxLat: c.lat, approxLon: c.lon)
            let i = try await ChunkIndex.load(f, meta: m)
            try? FileManager.default.createDirectory(at: sceneDir, withIntermediateDirectories: true)
            try? JSONEncoder().encode(m).write(to: metaURL)
            try? JSONEncoder().encode(i).write(to: indexURL)
            return Opened(meta: m, index: i)
        }
        opening[g.id] = t
        defer { opening[g.id] = nil }
        let o = try await t.value
        opened[g.id] = o
        return o
    }

    // MARK: tiles

    func tile(_ g: Granule, _ key: TileKey) async throws -> Tile {
        let k = "\(g.id)/\(key.name)"
        if let t = tiles[k] { touch(k); return t }
        if let t = loading[k] { return try await t.value }
        let o = try await open(g)
        let file = dir.appendingPathComponent(g.id).appendingPathComponent(key.name + ".bin")
        let report = onProgress
        let t = Task<Tile, Error> {
            guard let chunks = o.index.tiles[key.name], !chunks.isEmpty else {
                // Nothing stored for this tile: the file's fill value everywhere.
                return Tile(key: key, values: [Int16](repeating: Nodata.value, count: o.meta.bands * o.meta.tilePixels),
                            bands: o.meta.bands, rows: o.meta.chunk[1], cols: o.meta.chunk[2])
            }
            var blob = try? Data(contentsOf: file)
            if blob?.count != chunks.reduce(0, { $0 + $1.size }) {
                blob = try await TileLoader.fetch(chunks, from: RemoteFile(url: g.dataURL)) { done, total in
                    report?(Progress(done: done, total: total))
                }
                report?(nil)
                try? blob!.write(to: file, options: .atomic)
            }
            let b = blob!
            return try await Task.detached(priority: .userInitiated) {
                try TileLoader.decode(b, chunks: chunks, meta: o.meta, key: key)
            }.value
        }
        loading[k] = t
        defer { loading[k] = nil }
        let tile = try await t.value
        tiles[k] = tile
        touch(k)
        return tile
    }

    private func touch(_ k: String) {
        tileOrder.removeAll { $0 == k }
        tileOrder.append(k)
        while tileOrder.count > memTiles { tiles[tileOrder.removeFirst()] = nil }
    }

    func spectrum(_ g: Granule, x: Int, y: Int) async throws -> [Int16] {
        let m = try await meta(g)
        guard m.contains(x: x, y: y) else { return [] }
        return try await tile(g, m.tile(x: x, y: y)).spectrum(x: x, y: y)
    }

    /// Spectrum if its tile is already decoded in memory (never touches the network).
    func cachedSpectrum(_ g: Granule, x: Int, y: Int) -> [Int16]? {
        guard let m = opened[g.id]?.meta, m.contains(x: x, y: y) else { return nil }
        return tiles["\(g.id)/\(m.tile(x: x, y: y).name)"]?.spectrum(x: x, y: y)
    }

    // MARK: browse image (public, ~350 KB, same pixel grid as the reflectance)

    func browseImage(_ g: Granule) async -> UIImage? {
        if let b = browse[g.id] { return b }
        let file = dir.appendingPathComponent(g.id).appendingPathComponent("browse.jpg")
        var img = (try? Data(contentsOf: file)).flatMap(UIImage.init(data:))
        if img == nil, let u = g.browseURL, let (d, r) = try? await Earthdata.shared.session.data(from: u),
           (r as? HTTPURLResponse)?.statusCode == 200, let i = UIImage(data: d) {
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? d.write(to: file)
            img = i
        }
        if let img { browse[g.id] = img }
        return img
    }

    // MARK: cache management

    func diskUsage() -> Int64 {
        let e = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey])
        var n: Int64 = 0
        while let u = e?.nextObject() as? URL { n += Int64((try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        return n
    }

    func clearDisk() {
        try? FileManager.default.removeItem(at: dir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tiles.removeAll(); tileOrder.removeAll()
    }
}
