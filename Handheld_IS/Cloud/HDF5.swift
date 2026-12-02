import Foundation

/// Random access to the bytes of a remote (or local) file.
nonisolated protocol ByteSource: Sendable {
    func read(_ offset: UInt64, _ length: Int) async throws -> Data
}

nonisolated enum HDF5Error: LocalizedError {
    case notHDF5, unsupported(String), corrupt(String), notFound(String)
    var errorDescription: String? {
        switch self {
        case .notHDF5: return "Not an HDF5/netCDF4 file"
        case .unsupported(let s): return "Unsupported HDF5 feature: \(s)"
        case .corrupt(let s): return "Malformed HDF5 file: \(s)"
        case .notFound(let s): return "HDF5 object not found: \(s)"
        }
    }
}

/// Little-endian cursor over a byte array.
nonisolated struct LE {
    let b: [UInt8]
    var p: Int
    init(_ b: [UInt8], at p: Int = 0) { self.b = b; self.p = p }
    init(_ d: Data) { self.init([UInt8](d)) }
    var remaining: Int { b.count - p }

    private func need(_ n: Int) throws { if n < 0 || p + n > b.count { throw HDF5Error.corrupt("truncated structure") } }
    mutating func uint(_ n: Int) throws -> UInt64 {
        try need(n)
        var v: UInt64 = 0
        for i in 0..<n { v |= UInt64(b[p + i]) << (8 * UInt64(i)) }
        p += n
        return v
    }
    mutating func u8() throws -> Int { Int(try uint(1)) }
    mutating func u16() throws -> Int { Int(try uint(2)) }
    mutating func u32() throws -> Int { Int(try uint(4)) }
    mutating func u64() throws -> UInt64 { try uint(8) }
    mutating func skip(_ n: Int) throws { try need(n); p += n }
    mutating func bytes(_ n: Int) throws -> [UInt8] { try need(n); defer { p += n }; return Array(b[p..<p + n]) }
}

/// Serves small reads from 64 KiB blocks, so walking HDF5 metadata costs a handful of HTTP requests.
actor BlockCache: ByteSource {
    private let src: ByteSource
    private let bs: UInt64 = 65_536
    private var blocks: [UInt64: Data] = [:]

    init(_ src: ByteSource) { self.src = src }

    func read(_ off: UInt64, _ len: Int) async throws -> Data {
        guard len > 0 else { return Data() }
        let first = off / bs, last = (off + UInt64(len) - 1) / bs
        let missing = (first...last).filter { blocks[$0] == nil }
        if let lo = missing.first, let hi = missing.last {
            let d = try await src.read(lo * bs, Int((hi - lo + 1) * bs))     // short at end of file
            for k in lo...hi {
                let s = Int((k - lo) * bs)
                blocks[k] = s < d.count ? d.subdata(in: s..<min(s + Int(bs), d.count)) : Data()
            }
        }
        var out = Data(capacity: len)
        for k in first...last { out.append(blocks[k] ?? Data()) }
        let s = Int(off - first * bs)
        guard s + len <= out.count else { throw HDF5Error.corrupt("read past end of file") }
        return out.subdata(in: s..<s + len)
    }
}

nonisolated struct HDF5Message: Sendable { let type: Int; let body: [UInt8] }

nonisolated struct HDF5Dataset: Sendable {
    enum Layout: Sendable {
        case compact([UInt8])
        case contiguous(addr: UInt64, size: UInt64)
        case chunked(btree: UInt64, chunk: [Int])
    }
    let dims: [Int]
    let elementSize: Int
    let isFloat: Bool
    let littleEndian: Bool
    let fill: [UInt8]?
    let layout: Layout
    let filters: [Int]          // filter ids in the order they were applied when writing
}

nonisolated struct ChunkRecord: Sendable { let offsets: [Int]; let addr: UInt64; let size: Int; let mask: UInt32 }

/// Minimal read-only HDF5 reader, just enough for the AVIRIS-3/-5 L2A netCDF4 products read over HTTP:
/// superblock v2/v3, object headers v1/v2, compact (link-message) groups, contiguous and chunked datasets
/// with a version-1 B-tree chunk index.
nonisolated struct HDF5File: Sendable {
    private static let undefined = UInt64.max
    let src: ByteSource
    let root: UInt64

    static func open(_ raw: ByteSource) async throws -> HDF5File {
        let src = BlockCache(raw)
        var r = LE(try await src.read(0, 48))
        guard r.b.count >= 48, r.b[0..<8].elementsEqual([0x89, 0x48, 0x44, 0x46, 0x0d, 0x0a, 0x1a, 0x0a]) else {
            throw HDF5Error.notHDF5
        }
        try r.skip(8)
        let version = try r.u8()
        guard version == 2 || version == 3 else { throw HDF5Error.unsupported("superblock v\(version)") }
        guard try r.u8() == 8, try r.u8() == 8 else { throw HDF5Error.unsupported("non-64-bit offsets") }
        try r.skip(1 + 8 + 8 + 8)                   // flags, base, extension, end-of-file
        return HDF5File(src: src, root: try r.u64())
    }

    // MARK: object headers

    func messages(at addr: UInt64) async throws -> [HDF5Message] {
        let pre = [UInt8](try await src.read(addr, 40))
        if pre[0..<4].elementsEqual(Array("OHDR".utf8)) { return try await messagesV2(addr, pre) }
        if pre[0] == 1 { return try await messagesV1(addr, pre) }
        throw HDF5Error.corrupt("no object header at \(addr)")
    }

    private func messagesV2(_ addr: UInt64, _ pre: [UInt8]) async throws -> [HDF5Message] {
        var r = LE(pre, at: 5)
        let flags = try r.u8()
        if flags & 0x20 != 0 { try r.skip(16) }
        if flags & 0x10 != 0 { try r.skip(4) }
        let chunk0 = Int(try r.uint(1 << (flags & 3)))
        var out: [HDF5Message] = [], conts: [(UInt64, Int)] = []
        let body = [UInt8](try await src.read(addr + UInt64(r.p), chunk0))
        try Self.parseV2(body, flags, &out, &conts)
        while !conts.isEmpty {
            let (a, n) = conts.removeFirst()
            let blk = [UInt8](try await src.read(a, n))
            guard n > 8, blk[0..<4].elementsEqual(Array("OCHK".utf8)) else { throw HDF5Error.corrupt("bad continuation") }
            try Self.parseV2(Array(blk[4..<(n - 4)]), flags, &out, &conts)
        }
        return out
    }

    private static func parseV2(_ b: [UInt8], _ flags: Int, _ out: inout [HDF5Message], _ conts: inout [(UInt64, Int)]) throws {
        var r = LE(b)
        let hsz = flags & 4 != 0 ? 6 : 4
        while r.remaining >= hsz {
            let t = try r.u8(), sz = try r.u16()
            try r.skip(hsz - 3)
            guard r.remaining >= sz else { break }
            let body = try r.bytes(sz)
            if t == 0x10 { var c = LE(body); conts.append((try c.u64(), Int(try c.u64()))) }
            else { out.append(HDF5Message(type: t, body: body)) }
        }
    }

    private func messagesV1(_ addr: UInt64, _ pre: [UInt8]) async throws -> [HDF5Message] {
        var r = LE(pre, at: 2)
        let count = try r.u16()
        try r.skip(4)
        var blocks = [(addr + 16, try r.u32())]
        var out: [HDF5Message] = [], seen = 0
        while !blocks.isEmpty && seen < count {
            let (a, n) = blocks.removeFirst()
            var m = LE(try await src.read(a, n))
            while m.remaining >= 8 && seen < count {
                let t = try m.u16(), sz = try m.u16()
                try m.skip(4)
                let body = try m.bytes(sz)
                seen += 1
                if t == 0x10 { var c = LE(body); blocks.append((try c.u64(), Int(try c.u64()))) }
                else { out.append(HDF5Message(type: t, body: body)) }
            }
        }
        return out
    }

    // MARK: groups

    func object(_ path: String) async throws -> UInt64 {
        var addr = root
        for name in path.split(separator: "/") { addr = try await link(String(name), in: addr, path: path) }
        return addr
    }

    private func link(_ name: String, in group: UInt64, path: String) async throws -> UInt64 {
        let msgs = try await messages(at: group)
        for m in msgs where m.type == 0x06 {
            var r = LE(m.body)
            try r.skip(1)
            let flags = try r.u8()
            var type = 0
            if flags & 0x08 != 0 { type = try r.u8() }
            if flags & 0x04 != 0 { try r.skip(8) }
            if flags & 0x10 != 0 { try r.skip(1) }
            let n = Int(try r.uint(1 << (flags & 3)))
            guard String(decoding: try r.bytes(n), as: UTF8.self) == name else { continue }
            guard type == 0 else { throw HDF5Error.unsupported("soft/external link \(path)") }
            return try r.u64()
        }
        if msgs.contains(where: { $0.type == 0x11 }) { throw HDF5Error.unsupported("old-style (symbol table) group") }
        if let li = msgs.first(where: { $0.type == 0x02 }) {
            var r = LE(li.body)
            try r.skip(1)
            if try r.u8() & 1 != 0 { try r.skip(8) }
            if try r.u64() != Self.undefined { throw HDF5Error.unsupported("dense link storage") }
        }
        throw HDF5Error.notFound(path)
    }

    // MARK: datasets

    func dataset(_ path: String) async throws -> HDF5Dataset {
        let msgs = try await messages(at: try await object(path))
        func body(_ t: Int) throws -> LE {
            guard let m = msgs.first(where: { $0.type == t }) else { throw HDF5Error.corrupt("\(path): no message \(t)") }
            return LE(m.body)
        }
        // dataspace
        var r = try body(0x01)
        let sv = try r.u8(), rank = try r.u8()
        try r.skip(sv == 1 ? 6 : 2)
        let dims = try (0..<rank).map { _ in Int(try r.u64()) }
        // datatype
        r = try body(0x03)
        let cls = try r.u8() & 0x0f, bits = try r.u8()
        try r.skip(2)
        let size = try r.u32()
        // fill value
        var fill: [UInt8]?
        if var f = try? body(0x05) {
            let v = try f.u8()
            if v == 1 || v == 2 {
                try f.skip(2)
                if try f.u8() != 0 || v == 1 { let n = try f.u32(); if n > 0 { fill = try f.bytes(n) } }
            } else if v == 3, try f.u8() & 0x20 != 0 {
                let n = try f.u32(); if n > 0 { fill = try f.bytes(n) }
            }
        }
        // layout
        r = try body(0x08)
        let lv = try r.u8()
        guard lv == 3 else { throw HDF5Error.unsupported("\(path): layout v\(lv)") }
        let layout: HDF5Dataset.Layout
        switch try r.u8() {
        case 0: layout = .compact(try r.bytes(try r.u16()))
        case 1: layout = .contiguous(addr: try r.u64(), size: try r.u64())
        case 2:
            let nd = try r.u8(), bt = try r.u64()
            let cd = try (0..<nd).map { _ in try r.u32() }
            layout = .chunked(btree: bt, chunk: Array(cd.dropLast()))   // last entry is the element size
        case let c: throw HDF5Error.unsupported("\(path): layout class \(c)")
        }
        // filter pipeline
        var filters: [Int] = []
        if var p = try? body(0x0B) {
            let v = try p.u8(), n = try p.u8()
            if v == 1 { try p.skip(6) }
            for _ in 0..<n {
                let id = try p.u16()
                let nameLen = (v == 1 || id >= 256) ? try p.u16() : 0
                try p.skip(2)
                let nv = try p.u16()
                if nameLen > 0 { try p.skip(v == 1 ? (nameLen + 7) / 8 * 8 : nameLen) }
                try p.skip(4 * nv + (v == 1 && nv % 2 == 1 ? 4 : 0))
                filters.append(id)
            }
        }
        return HDF5Dataset(dims: dims, elementSize: size, isFloat: cls == 1, littleEndian: bits & 1 == 0,
                           fill: fill, layout: layout, filters: filters)
    }

    /// First `count` elements of an uncompressed floating-point dataset, as Doubles.
    func floats(_ ds: HDF5Dataset, count: Int) async throws -> [Double] {
        guard ds.isFloat, ds.littleEndian, ds.elementSize == 4 || ds.elementSize == 8 else {
            throw HDF5Error.unsupported("non little-endian float data")
        }
        let n = count * ds.elementSize
        let bytes: [UInt8]
        switch ds.layout {
        case .contiguous(let a, let s):
            guard n <= Int(s) else { throw HDF5Error.corrupt("dataset smaller than expected") }
            bytes = [UInt8](try await src.read(a, n))
        case .compact(let b):
            guard n <= b.count else { throw HDF5Error.corrupt("dataset smaller than expected") }
            bytes = Array(b[0..<n])
        case .chunked: throw HDF5Error.unsupported("chunked coordinate variable")
        }
        var r = LE(bytes)
        return try (0..<count).map { _ in
            ds.elementSize == 4 ? Double(Float(bitPattern: UInt32(try r.u32()))) : Double(bitPattern: try r.u64())
        }
    }

    /// Every allocated chunk of a chunked dataset (walks the v1 B-tree; levels are fetched in parallel).
    func chunks(_ ds: HDF5Dataset) async throws -> [ChunkRecord] {
        guard case .chunked(let bt, _) = ds.layout else { throw HDF5Error.unsupported("dataset is not chunked") }
        return try await btree(bt, rank: ds.dims.count)
    }

    private func btree(_ addr: UInt64, rank: Int) async throws -> [ChunkRecord] {
        if addr == Self.undefined { return [] }
        var h = LE(try await src.read(addr, 24))
        guard h.b[0..<4].elementsEqual(Array("TREE".utf8)) else { throw HDF5Error.corrupt("bad B-tree node") }
        try h.skip(4)
        guard try h.u8() == 1 else { throw HDF5Error.corrupt("not a chunk B-tree") }
        let level = try h.u8(), entries = try h.u16()
        let keySize = 8 + 8 * (rank + 1)
        var r = LE(try await src.read(addr + 24, entries * (keySize + 8) + keySize))
        var recs: [ChunkRecord] = [], children: [UInt64] = []
        for _ in 0..<entries {
            let size = try r.u32(), mask = UInt32(try r.u32())
            let offs = try (0...rank).map { _ in Int(try r.u64()) }
            let child = try r.u64()
            if level == 0 { recs.append(ChunkRecord(offsets: offs, addr: child, size: size, mask: mask)) }
            else { children.append(child) }
        }
        if children.isEmpty { return recs }
        return try await withThrowingTaskGroup(of: [ChunkRecord].self) { g in
            for c in children { g.addTask { try await self.btree(c, rank: rank) } }
            var all: [ChunkRecord] = []
            for try await part in g { all += part }
            return all
        }
    }
}
