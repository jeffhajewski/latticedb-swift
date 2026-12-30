import CLattice
import Foundation

final class CValueArena {
    private var deallocators: [() -> Void] = []

    deinit {
        for fn in deallocators.reversed() {
            fn()
        }
    }

    func allocCString(_ string: String) -> UnsafePointer<CChar> {
        let utf8 = Array(string.utf8CString)
        let buf = UnsafeMutablePointer<CChar>.allocate(capacity: utf8.count)
        buf.initialize(from: utf8, count: utf8.count)
        let count = utf8.count
        deallocators.append {
            buf.deinitialize(count: count)
            buf.deallocate()
        }
        return UnsafePointer(buf)
    }

    func allocUTF8Bytes(_ string: String) -> (UnsafePointer<CChar>?, Int) {
        let bytes = Array(string.utf8)
        guard !bytes.isEmpty else { return (nil, 0) }
        let buf = UnsafeMutablePointer<CChar>.allocate(capacity: bytes.count)
        for (i, b) in bytes.enumerated() {
            buf[i] = CChar(bitPattern: b)
        }
        let count = bytes.count
        deallocators.append {
            buf.deinitialize(count: count)
            buf.deallocate()
        }
        return (UnsafePointer(buf), count)
    }

    func allocBytes(_ data: Data) -> (UnsafePointer<UInt8>?, Int) {
        guard !data.isEmpty else { return (nil, 0) }
        let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: data.count)
        data.copyBytes(to: buf, count: data.count)
        let count = data.count
        deallocators.append {
            buf.deinitialize(count: count)
            buf.deallocate()
        }
        return (UnsafePointer(buf), count)
    }

    func allocFloats(_ floats: [Float]) -> (UnsafePointer<Float>?, UInt32) {
        guard !floats.isEmpty else { return (nil, 0) }
        let buf = UnsafeMutablePointer<Float>.allocate(capacity: floats.count)
        buf.initialize(from: floats, count: floats.count)
        let count = floats.count
        deallocators.append {
            buf.deinitialize(count: count)
            buf.deallocate()
        }
        return (UnsafePointer(buf), UInt32(count))
    }

    func allocBuffer<T>(_ elements: [T]) -> UnsafePointer<T>? {
        guard !elements.isEmpty else { return nil }
        let buf = UnsafeMutablePointer<T>.allocate(capacity: elements.count)
        buf.initialize(from: elements, count: elements.count)
        let count = elements.count
        deallocators.append {
            buf.deinitialize(count: count)
            buf.deallocate()
        }
        return UnsafePointer(buf)
    }

    func allocPropertyEntries(_ properties: [String: PropertyValue]) -> (UnsafePointer<lattice_property_entry>?, UInt32) {
        guard !properties.isEmpty else { return (nil, 0) }
        var entries: [lattice_property_entry] = []
        entries.reserveCapacity(properties.count)
        for (key, value) in properties {
            entries.append(
                lattice_property_entry(
                    key: allocCString(key),
                    value: makeValue(value)
                )
            )
        }
        return (allocBuffer(entries), UInt32(entries.count))
    }

    func makeValue(_ value: PropertyValue) -> lattice_value {
        var cVal = lattice_value()
        switch value {
        case .null:
            cVal.type = LATTICE_VALUE_NULL
        case let .bool(b):
            cVal.type = LATTICE_VALUE_BOOL
            cVal.data.bool_val = b
        case let .int(i):
            cVal.type = LATTICE_VALUE_INT
            cVal.data.int_val = i
        case let .float(f):
            cVal.type = LATTICE_VALUE_FLOAT
            cVal.data.float_val = f
        case let .string(s):
            cVal.type = LATTICE_VALUE_STRING
            let (ptr, len) = allocUTF8Bytes(s)
            cVal.data.string_val.ptr = ptr
            cVal.data.string_val.len = len
        case let .bytes(d):
            cVal.type = LATTICE_VALUE_BYTES
            let (ptr, len) = allocBytes(d)
            cVal.data.bytes_val.ptr = ptr
            cVal.data.bytes_val.len = len
        case let .vector(vec):
            cVal.type = LATTICE_VALUE_VECTOR
            let (ptr, dims) = allocFloats(vec)
            cVal.data.vector_val.ptr = ptr
            cVal.data.vector_val.dimensions = dims
        case let .list(items):
            cVal.type = LATTICE_VALUE_LIST
            let listPtr = UnsafeMutablePointer<lattice_list>.allocate(capacity: 1)
            if items.isEmpty {
                listPtr.initialize(to: lattice_list(items: nil, len: 0))
                deallocators.append {
                    listPtr.deinitialize(count: 1)
                    listPtr.deallocate()
                }
            } else {
                let itemsBuf = UnsafeMutablePointer<lattice_value>.allocate(capacity: items.count)
                for (idx, item) in items.enumerated() {
                    itemsBuf[idx] = makeValue(item)
                }
                let count = items.count
                listPtr.initialize(to: lattice_list(items: itemsBuf, len: count))
                deallocators.append {
                    listPtr.deinitialize(count: 1)
                    listPtr.deallocate()
                    itemsBuf.deinitialize(count: count)
                    itemsBuf.deallocate()
                }
            }
            cVal.data.list_val = listPtr
        case let .map(entries):
            cVal.type = LATTICE_VALUE_MAP
            let mapPtr = UnsafeMutablePointer<lattice_map>.allocate(capacity: 1)
            if entries.isEmpty {
                mapPtr.initialize(to: lattice_map(entries: nil, len: 0))
                deallocators.append {
                    mapPtr.deinitialize(count: 1)
                    mapPtr.deallocate()
                }
            } else {
                let entryBuf = UnsafeMutablePointer<lattice_map_entry>.allocate(capacity: entries.count)
                var idx = 0
                for (k, v) in entries {
                    let (kPtr, kLen) = allocUTF8Bytes(k)
                    entryBuf[idx] = lattice_map_entry(key: kPtr, key_len: kLen, value: makeValue(v))
                    idx += 1
                }
                let count = entries.count
                mapPtr.initialize(to: lattice_map(entries: entryBuf, len: count))
                deallocators.append {
                    mapPtr.deinitialize(count: 1)
                    mapPtr.deallocate()
                    entryBuf.deinitialize(count: count)
                    entryBuf.deallocate()
                }
            }
            cVal.data.map_val = mapPtr
        case let .span(sp):
            cVal.type = LATTICE_VALUE_SPAN
            cVal.data.span_val = lattice_span(
                blob_id: sp.blobID,
                offset: sp.offset,
                length: sp.length
            )
        }
        return cVal
    }
}

func withLatticeValue<R>(_ value: PropertyValue, _ body: (UnsafePointer<lattice_value>) throws -> R) rethrows -> R {
    let arena = CValueArena()
    var cVal = arena.makeValue(value)
    return try withExtendedLifetime(arena) {
        try withUnsafePointer(to: &cVal, body)
    }
}

func decodeLatticeValue(_ cVal: lattice_value) -> PropertyValue {
    switch cVal.type {
    case LATTICE_VALUE_NULL:
        return .null
    case LATTICE_VALUE_BOOL:
        return .bool(cVal.data.bool_val)
    case LATTICE_VALUE_INT:
        return .int(cVal.data.int_val)
    case LATTICE_VALUE_FLOAT:
        return .float(cVal.data.float_val)
    case LATTICE_VALUE_STRING:
        let len = cVal.data.string_val.len
        guard let ptr = cVal.data.string_val.ptr, len > 0 else { return .string("") }
        let raw = UnsafeBufferPointer(start: UnsafeRawPointer(ptr).assumingMemoryBound(to: UInt8.self), count: len)
        return .string(String(decoding: raw, as: UTF8.self))
    case LATTICE_VALUE_BYTES:
        let len = cVal.data.bytes_val.len
        guard let ptr = cVal.data.bytes_val.ptr, len > 0 else { return .bytes(Data()) }
        return .bytes(Data(bytes: ptr, count: len))
    case LATTICE_VALUE_VECTOR:
        let dims = Int(cVal.data.vector_val.dimensions)
        guard let ptr = cVal.data.vector_val.ptr, dims > 0 else { return .vector([]) }
        return .vector(Array(UnsafeBufferPointer(start: ptr, count: dims)))
    case LATTICE_VALUE_LIST:
        guard let listPtr = cVal.data.list_val else { return .list([]) }
        let len = listPtr.pointee.len
        guard let items = listPtr.pointee.items, len > 0 else { return .list([]) }
        var out: [PropertyValue] = []
        out.reserveCapacity(len)
        for i in 0 ..< len {
            out.append(decodeLatticeValue(items[i]))
        }
        return .list(out)
    case LATTICE_VALUE_MAP:
        guard let mapPtr = cVal.data.map_val else { return .map([:]) }
        let len = mapPtr.pointee.len
        guard let entries = mapPtr.pointee.entries, len > 0 else { return .map([:]) }
        var out: [String: PropertyValue] = [:]
        out.reserveCapacity(len)
        for i in 0 ..< len {
            let entry = entries[i]
            let key: String
            if let kPtr = entry.key, entry.key_len > 0 {
                let raw = UnsafeBufferPointer(
                    start: UnsafeRawPointer(kPtr).assumingMemoryBound(to: UInt8.self),
                    count: entry.key_len
                )
                key = String(decoding: raw, as: UTF8.self)
            } else {
                key = ""
            }
            out[key] = decodeLatticeValue(entry.value)
        }
        return .map(out)
    case LATTICE_VALUE_SPAN:
        let sp = cVal.data.span_val
        return .span(Span(blobID: sp.blob_id, offset: sp.offset, length: sp.length))
    default:
        return .null
    }
}

func makeOpenOptionsV5(_ options: OpenOptions) -> lattice_open_options_v5 {
    var cOpts = lattice_open_options_v5()
    cOpts.struct_size = MemoryLayout<lattice_open_options_v5>.size
    cOpts.create = options.create
    cOpts.read_only = options.readOnly
    cOpts.cache_size_mb = options.cacheSizeMB
    cOpts.page_size = options.pageSize
    cOpts.enable_vector = options.enableVectors
    cOpts.vector_dimensions = options.vectorDimensions
    cOpts.enable_wal = options.enableWAL
    cOpts.enable_adjacency_cache = options.enableAdjacencyCache
    cOpts.lock = options.lock
    cOpts.sync_mode = options.syncMode.rawValue
    if let full = options.fullFsync {
        cOpts.full_fsync = full ? 2 : 1
    } else {
        cOpts.full_fsync = 0
    }
    cOpts.vector_metric = options.vectorMetric.rawValue
    cOpts.vector_m = options.vectorM
    cOpts.vector_ef_construction = options.vectorEfConstruction
    let (retMode, retVal) = options.changefeedRetention.rawPair
    cOpts.changefeed_retention = retMode
    cOpts.changefeed_retention_value = retVal
    return cOpts
}

func jsonObjectToPropertyValue(_ any: Any) -> PropertyValue {
    if any is NSNull {
        return .null
    }
    if let num = any as? NSNumber {
        if CFGetTypeID(num) == CFBooleanGetTypeID() {
            return .bool(num.boolValue)
        }
        let objCType = String(cString: num.objCType)
        if objCType == "d" || objCType == "f" {
            return .float(num.doubleValue)
        }
        return .int(num.int64Value)
    }
    if let str = any as? String {
        return .string(str)
    }
    if let arr = any as? [Any] {
        return .list(arr.map(jsonObjectToPropertyValue))
    }
    if let dict = any as? [String: Any] {
        var out: [String: PropertyValue] = [:]
        out.reserveCapacity(dict.count)
        for (k, v) in dict {
            out[k] = jsonObjectToPropertyValue(v)
        }
        return .map(out)
    }
    return .null
}

// MARK: - LPR1 Packed Result Binary Decoder

func decodePackedResultHandle(_ packed: OpaquePointer) throws -> QueryResult {
    var dataPtr: UnsafePointer<UInt8>?
    var dataLen: Int = 0
    try checkLatticeError(lattice_packed_result_data(packed, &dataPtr, &dataLen))
    guard let base = dataPtr, dataLen >= 16 else {
        throw LatticeError.engine(code: .corruption, message: "Truncated packed query result header")
    }
    let buf = UnsafeBufferPointer(start: base, count: dataLen)
    var off = 0

    func readU32() throws -> UInt32 {
        guard off + 4 <= buf.count else {
            throw LatticeError.engine(code: .corruption, message: "Truncated packed u32")
        }
        let v = UInt32(buf[off])
            | (UInt32(buf[off + 1]) << 8)
            | (UInt32(buf[off + 2]) << 16)
            | (UInt32(buf[off + 3]) << 24)
        off += 4
        return v
    }

    func readU64() throws -> UInt64 {
        guard off + 8 <= buf.count else {
            throw LatticeError.engine(code: .corruption, message: "Truncated packed u64")
        }
        var v: UInt64 = 0
        for i in 0 ..< 8 {
            v |= UInt64(buf[off + i]) << (i * 8)
        }
        off += 8
        return v
    }

    let magic = try readU32()
    let version = try readU32()
    guard magic == 0x4C50_5231 && version == 1 else {
        throw LatticeError.engine(code: .corruption, message: "Invalid packed query result magic/version")
    }
    let colCount = Int(try readU32())
    let rowCount = Int(try readU32())

    var columns: [String] = []
    columns.reserveCapacity(colCount)
    for _ in 0 ..< colCount {
        let nameLen = Int(try readU32())
        guard nameLen >= 0 && off + nameLen <= buf.count else {
            throw LatticeError.engine(code: .corruption, message: "Truncated packed column name")
        }
        let slice = UnsafeBufferPointer(rebasing: buf[off ..< (off + nameLen)])
        columns.append(String(decoding: slice, as: UTF8.self))
        off += nameLen
    }

    func readCell() throws -> PropertyValue {
        guard off < buf.count else {
            throw LatticeError.engine(code: .corruption, message: "Truncated packed cell tag")
        }
        let tag = buf[off]
        off += 1
        switch tag {
        case 0:
            return .null
        case 1:
            guard off < buf.count else {
                throw LatticeError.engine(code: .corruption, message: "Truncated packed bool")
            }
            let b = buf[off] != 0
            off += 1
            return .bool(b)
        case 2:
            let bits = try readU64()
            return .int(Int64(bitPattern: bits))
        case 3:
            let bits = try readU64()
            return .float(Double(bitPattern: bits))
        case 4:
            let n = Int(try readU32())
            guard n >= 0 && off + n <= buf.count else {
                throw LatticeError.engine(code: .corruption, message: "Truncated packed string")
            }
            let slice = UnsafeBufferPointer(rebasing: buf[off ..< (off + n)])
            off += n
            return .string(String(decoding: slice, as: UTF8.self))
        case 5:
            let n = Int(try readU32())
            guard n >= 0 && off + n <= buf.count else {
                throw LatticeError.engine(code: .corruption, message: "Truncated packed bytes")
            }
            let data = n == 0 ? Data() : Data(bytes: base.advanced(by: off), count: n)
            off += n
            return .bytes(data)
        case 6:
            let dims = Int(try readU32())
            guard dims >= 0 && off + dims * 4 <= buf.count else {
                throw LatticeError.engine(code: .corruption, message: "Truncated packed vector")
            }
            var vec: [Float] = []
            vec.reserveCapacity(dims)
            for _ in 0 ..< dims {
                vec.append(Float(bitPattern: try readU32()))
            }
            return .vector(vec)
        case 7:
            let count = Int(try readU32())
            var items: [PropertyValue] = []
            items.reserveCapacity(count)
            for _ in 0 ..< count {
                items.append(try readCell())
            }
            return .list(items)
        case 8:
            let count = Int(try readU32())
            var map: [String: PropertyValue] = [:]
            map.reserveCapacity(count)
            for _ in 0 ..< count {
                let kLen = Int(try readU32())
                guard kLen >= 0 && off + kLen <= buf.count else {
                    throw LatticeError.engine(code: .corruption, message: "Truncated packed map key")
                }
                let kSlice = UnsafeBufferPointer(rebasing: buf[off ..< (off + kLen)])
                let key = String(decoding: kSlice, as: UTF8.self)
                off += kLen
                map[key] = try readCell()
            }
            return .map(map)
        default:
            throw LatticeError.engine(code: .corruption, message: "Unknown packed cell tag \(tag)")
        }
    }

    var rows: [[String: PropertyValue]] = []
    rows.reserveCapacity(rowCount)
    for _ in 0 ..< rowCount {
        var row: [String: PropertyValue] = [:]
        row.reserveCapacity(colCount)
        for col in columns {
            row[col] = try readCell()
        }
        rows.append(row)
    }

    return QueryResult(columns: columns, rows: rows)
}

func throwPackedQueryError(_ rc: lattice_error, packed: OpaquePointer?) throws -> Never {
    let code = LatticeErrorCode(rawValue: rc.rawValue) ?? .generic
    guard let packed else {
        try checkLatticeError(rc)
        throw LatticeError.engine(code: code, message: "Query failed")
    }
    let rawStage = lattice_packed_result_error_stage(packed)
    let stage = QueryErrorStage(rawValue: Int32(rawStage.rawValue)) ?? .none
    let msg = lattice_packed_result_error_message(packed).map { String(cString: $0) }
        ?? lattice_error_message(rc).map { String(cString: $0) }
        ?? "Query failed"
    let diagCode = lattice_packed_result_error_code(packed).map { String(cString: $0) }

    var line: UInt32 = 0
    var col: UInt32 = 0
    var len: UInt32 = 0
    let hasLoc = lattice_packed_result_error_has_location(packed, &line, &col, &len)
    let loc = hasLoc ? QueryErrorLocation(line: line, column: col, length: len) : nil

    if stage == .none && diagCode == nil && loc == nil {
        throw LatticeError.engine(code: code, message: msg)
    }
    throw LatticeError.query(
        code: code,
        stage: stage,
        message: msg,
        diagnosticCode: diagCode,
        location: loc
    )
}

// MARK: - Shared PPR & GraphRAG Context Helpers

func runPPR(
    handle: OpaquePointer,
    isTxn: Bool,
    seeds: [PPRSeed],
    options: PPROptions
) throws -> [PPRNode] {
    let ids = seeds.map(\.nodeID)
    let weights = seeds.map(\.weight)
    var resPtr: OpaquePointer?
    let rc: lattice_error = ids.withUnsafeBufferPointer { idsBuf in
        weights.withUnsafeBufferPointer { weightsBuf in
            if isTxn {
                return lattice_graph_ppr_txn(
                    handle,
                    idsBuf.baseAddress,
                    weightsBuf.baseAddress,
                    seeds.count,
                    options.damping,
                    options.epsilon,
                    options.maxHops,
                    options.maxResults,
                    options.penalizeHubs,
                    &resPtr
                )
            } else {
                return lattice_graph_ppr(
                    handle,
                    idsBuf.baseAddress,
                    weightsBuf.baseAddress,
                    seeds.count,
                    options.damping,
                    options.epsilon,
                    options.maxHops,
                    options.maxResults,
                    options.penalizeHubs,
                    &resPtr
                )
            }
        }
    }
    try checkLatticeError(rc)
    guard let res = resPtr else { return [] }
    defer { lattice_ppr_result_free(res) }

    let count = lattice_ppr_result_count(res)
    var out: [PPRNode] = []
    out.reserveCapacity(Int(count))
    for i in 0 ..< count {
        var nid: lattice_node_id = 0
        var score: Double = 0
        var hop: UInt16 = 0
        var isSeed = false
        try checkLatticeError(lattice_ppr_result_get(res, i, &nid, &score, &hop, &isSeed))
        out.append(PPRNode(nodeID: nid, score: score, hop: hop, isSeed: isSeed))
    }
    return out
}

func runRetrieveContext(
    handle: OpaquePointer,
    isTxn: Bool,
    options: ContextOptions
) throws -> ContextResult {
    let arena = CValueArena()
    return try withExtendedLifetime(arena) {
        var cOpts = lattice_context_options_v4()
        cOpts.struct_size = MemoryLayout<lattice_context_options_v4>.size
        if let q = options.query, !q.isEmpty {
            let (ptr, len) = arena.allocUTF8Bytes(q)
            cOpts.query_text = ptr
            cOpts.query_text_len = len
        }
        if let fl = options.ftsLabel, !fl.isEmpty {
            cOpts.fts_label = arena.allocCString(fl)
        }
        if let fp = options.ftsProperty, !fp.isEmpty {
            cOpts.fts_property = arena.allocCString(fp)
        }
        if let vec = options.queryVector, !vec.isEmpty {
            let (ptr, dims) = arena.allocFloats(vec)
            cOpts.query_vector = ptr
            cOpts.query_vector_dims = dims
        }
        if let vl = options.vectorLabel, !vl.isEmpty {
            cOpts.vector_label = arena.allocCString(vl)
        }
        if let vp = options.vectorProperty, !vp.isEmpty {
            cOpts.vector_property = arena.allocCString(vp)
        }
        cOpts.damping = options.damping
        cOpts.epsilon = options.epsilon
        cOpts.max_hops = options.maxHops
        cOpts.max_nodes = options.maxNodes
        cOpts.max_tokens = options.maxTokens
        cOpts.penalize_hubs = options.penalizeHubs
        cOpts.use_hash_embed = options.useHashEmbed
        cOpts.active_only = options.activeOnly
        if let asOf = options.asOfMilliseconds {
            cOpts.has_as_of_ms = true
            cOpts.as_of_ms = asOf
        }
        cOpts.recency_half_life_ms = options.recencyHalfLifeMilliseconds
        if let refTime = options.referenceTimeMilliseconds {
            cOpts.has_reference_time_ms = true
            cOpts.reference_time_ms = refTime
        }
        if let rp = options.recencyProperty, !rp.isEmpty {
            cOpts.recency_property = arena.allocCString(rp)
        }
        if let ip = options.importanceProperty, !ip.isEmpty {
            cOpts.importance_property = arena.allocCString(ip)
        }
        cOpts.importance_weight = options.importanceWeight
        cOpts.use_local_embed = options.useLocalEmbed
        if let em = options.embedModel, !em.isEmpty {
            cOpts.embed_model = arena.allocCString(em)
        }
        cOpts.use_local_rerank = options.useLocalRerank
        if let rm = options.rerankModel, !rm.isEmpty {
            cOpts.rerank_model = arena.allocCString(rm)
        }
        if let rprop = options.rerankProperty, !rprop.isEmpty {
            cOpts.rerank_property = arena.allocCString(rprop)
        }
        if let ws = options.windowStartMilliseconds {
            cOpts.has_window_start = true
            cOpts.window_start_ms = ws
        }
        if let we = options.windowEndMilliseconds {
            cOpts.has_window_end = true
            cOpts.window_end_ms = we
        }
        cOpts.window_strict = options.windowStrict
        if let fprop = options.filterProperty, !fprop.isEmpty {
            cOpts.filter_property = arena.allocCString(fprop)
            cOpts.filter_value = arena.makeValue(options.filterValue ?? .null)
        }

        var resPtr: OpaquePointer?
        let rc: lattice_error = options.seeds.withUnsafeBufferPointer { seedsBuf in
            cOpts.seed_node_ids = seedsBuf.baseAddress
            cOpts.seed_count = seedsBuf.count
            return withUnsafePointer(to: &cOpts) { optsPtr in
                if isTxn {
                    return lattice_retrieve_context_txn_v4(handle, optsPtr, &resPtr)
                } else {
                    return lattice_retrieve_context_v4(handle, optsPtr, &resPtr)
                }
            }
        }
        try checkLatticeError(rc)
        guard let res = resPtr else {
            return ContextResult(nodes: [], edges: [], text: "", estimatedTokens: 0, truncated: false)
        }
        defer { lattice_context_result_free(res) }

        var jsonPtr: UnsafePointer<CChar>?
        var jsonLen: Int = 0
        try checkLatticeError(lattice_context_result_json(res, &jsonPtr, &jsonLen))

        var parsedDict: [String: Any] = [:]
        if let jPtr = jsonPtr, jsonLen > 0 {
            let data = Data(bytes: jPtr, count: jsonLen)
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                parsedDict = obj
            }
        }

        let rawNodes = (parsedDict["nodes"] as? [[String: Any]]) ?? []
        let nodes: [ContextNode] = rawNodes.map { item in
            let id = (item["id"] as? NSNumber)?.uint64Value ?? 0
            let score = (item["score"] as? NSNumber)?.doubleValue ?? 0
            let hop = (item["hop"] as? NSNumber)?.uint16Value ?? 0
            let isSeed = (item["is_seed"] as? Bool) ?? false
            let labels = (item["labels"] as? [String]) ?? []
            var props: [String: PropertyValue] = [:]
            if let pDict = item["properties"] as? [String: Any] {
                for (k, v) in pDict {
                    props[k] = jsonObjectToPropertyValue(v)
                }
            }
            return ContextNode(id: id, score: score, hop: hop, isSeed: isSeed, labels: labels, properties: props)
        }

        let rawEdges = (parsedDict["edges"] as? [[String: Any]]) ?? []
        let edges: [ContextEdge] = rawEdges.map { item in
            let id = (item["id"] as? NSNumber)?.uint64Value ?? 0
            let src = (item["source"] as? NSNumber)?.uint64Value ?? 0
            let tgt = (item["target"] as? NSNumber)?.uint64Value ?? 0
            let typ = (item["type"] as? String) ?? ""
            var props: [String: PropertyValue] = [:]
            if let pDict = item["properties"] as? [String: Any] {
                for (k, v) in pDict {
                    props[k] = jsonObjectToPropertyValue(v)
                }
            }
            return ContextEdge(id: id, sourceID: src, targetID: tgt, type: typ, properties: props)
        }

        var estTokens: UInt32 = 0
        var truncated = false
        try checkLatticeError(lattice_context_result_stats(res, &estTokens, &truncated))
        let text = (parsedDict["text"] as? String) ?? ""

        return ContextResult(
            nodes: nodes,
            edges: edges,
            text: text,
            estimatedTokens: estTokens,
            truncated: truncated
        )
    }
}

func runResolveEntity(
    txnHandle: OpaquePointer,
    isReadOnly: Bool,
    label: String,
    name: String,
    options: ResolveEntityOptions
) throws -> ResolveEntityResult {
    let effectiveCreate = options.createIfMissing ?? !isReadOnly
    let effectiveRecord = options.recordAlias ?? !isReadOnly
    if isReadOnly && effectiveCreate {
        throw LatticeError.engine(
            code: .readOnly,
            message: "Cannot resolveEntity with createIfMissing=true in a read-only transaction"
        )
    }

    let arena = CValueArena()
    return try withExtendedLifetime(arena) {
        var cOpts = lattice_resolve_entity_options()
        cOpts.struct_size = MemoryLayout<lattice_resolve_entity_options>.size
        cOpts.label = arena.allocCString(label)
        cOpts.name = arena.allocCString(name)
        cOpts.name_len = name.utf8.count
        cOpts.name_property = arena.allocCString(options.nameProperty)
        if let aliasesProp = options.aliasesProperty {
            cOpts.aliases_property = arena.allocCString(aliasesProp)
        } else {
            cOpts.aliases_property = arena.allocCString("")
        }
        if let vectorProp = options.vectorProperty, !vectorProp.isEmpty {
            cOpts.vector_property = arena.allocCString(vectorProp)
        }

        if let qVec = options.queryVector, !qVec.isEmpty {
            let (ptr, dims) = arena.allocFloats(qVec)
            cOpts.query_vector = ptr
            cOpts.query_vector_dims = dims
        } else if options.useLocalEmbed, !name.isEmpty {
            let embedded = try Embedding.localEmbed(name, model: options.embedModel)
            if !embedded.isEmpty {
                let (ptr, dims) = arena.allocFloats(embedded)
                cOpts.query_vector = ptr
                cOpts.query_vector_dims = dims
            }
        }

        if options.disableFuzzy || options.maxEditDistance == 0 {
            cOpts.disable_fuzzy = true
            cOpts.max_edit_distance = 0
        } else {
            cOpts.disable_fuzzy = false
            cOpts.max_edit_distance = options.maxEditDistance
        }

        cOpts.max_vector_distance = options.maxVectorDistance
        cOpts.use_hash_embed = options.useHashEmbed
        cOpts.create_if_missing = effectiveCreate
        cOpts.record_alias = effectiveRecord

        var cOut = lattice_resolve_entity_result()
        let rc = withUnsafePointer(to: &cOpts) { optsPtr in
            lattice_resolve_entity(txnHandle, optsPtr, &cOut)
        }
        try checkLatticeError(rc)

        let matchKind = EntityMatchKind(rawValue: cOut.match_kind.rawValue) ?? .none
        return ResolveEntityResult(
            found: cOut.found,
            created: cOut.created,
            nodeID: cOut.node_id,
            matchKind: matchKind,
            confidence: cOut.confidence
        )
    }
}
