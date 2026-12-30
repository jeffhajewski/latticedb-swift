import CLattice
import Foundation

/// Embedded single-file property graph, HNSW vector, BM25 full-text, and GraphRAG database.
public final class Database: @unchecked Sendable {
    public let path: String
    public let options: OpenOptions
    private let lock = NSLock()
    private var handle: OpaquePointer?

    /// Returns the native LatticeDB engine version string.
    public static var version: String {
        guard let ptr = lattice_version() else { return "0.25.0" }
        return String(cString: ptr)
    }

    private init(path: String, options: OpenOptions, handle: OpaquePointer) {
        self.path = path
        self.options = options
        self.handle = handle
    }

    /// Opens a database at `path` (or `":memory:"` for an ephemeral in-memory database).
    public static func open(path: String, options: OpenOptions = OpenOptions()) throws -> Database {
        var cOpts = makeOpenOptionsV5(options)
        var dbPtr: OpaquePointer?
        let rc: lattice_error
        if let key = options.encryptionKey {
            let keyBytes = Array(key.utf8)
            var sentinel: UInt8 = 0
            rc = path.withCString { cPath in
                withUnsafePointer(to: &cOpts) { optsPtr in
                    if keyBytes.isEmpty {
                        return withUnsafePointer(to: &sentinel) { keyPtr in
                            lattice_open_encrypted(cPath, keyPtr, 0, optsPtr, &dbPtr)
                        }
                    }
                    return keyBytes.withUnsafeBufferPointer { keyBuf in
                        lattice_open_encrypted(cPath, keyBuf.baseAddress, keyBuf.count, optsPtr, &dbPtr)
                    }
                }
            }
        } else {
            rc = path.withCString { cPath in
                withUnsafePointer(to: &cOpts) { optsPtr in
                    lattice_open_v5(cPath, optsPtr, &dbPtr)
                }
            }
        }
        try checkLatticeError(rc)
        guard let handle = dbPtr else {
            throw LatticeError.engine(code: .generic, message: "lattice_open_v5 returned nil handle")
        }
        return Database(path: path, options: options, handle: handle)
    }

    /// Opens a new writable in-memory database.
    public static func inMemory(options: OpenOptions = OpenOptions()) throws -> Database {
        var memOpts = options
        memOpts.create = true
        memOpts.readOnly = false
        return try open(path: ":memory:", options: memOpts)
    }

    /// Opens an in-memory database from bytes previously produced by `serialize()`.
    public static func deserialize(_ data: Data, options: OpenOptions = OpenOptions()) throws -> Database {
        var cOpts = makeOpenOptionsV5(options)
        var dbPtr: OpaquePointer?
        let rc = data.withUnsafeBytes { rawBuf in
            withUnsafePointer(to: &cOpts) { optsPtr in
                lattice_deserialize_v5(
                    rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self),
                    data.count,
                    optsPtr,
                    &dbPtr
                )
            }
        }
        try checkLatticeError(rc)
        guard let handle = dbPtr else {
            throw LatticeError.engine(code: .corruption, message: "Failed to deserialize database")
        }
        return Database(path: "<deserialized>", options: options, handle: handle)
    }

    deinit {
        if let h = handle {
            _ = lattice_close(h)
            handle = nil
        }
    }

    public var isOpen: Bool {
        lock.lock()
        defer { lock.unlock() }
        return handle != nil
    }

    func requireHandle() throws -> OpaquePointer {
        lock.lock()
        defer { lock.unlock() }
        guard let h = handle else {
            throw LatticeError.databaseClosed
        }
        return h
    }

    /// Closes the database handle and flushes pending WAL state.
    public func close() throws {
        lock.lock()
        guard let h = handle else {
            lock.unlock()
            return
        }
        let rc = lattice_close(h)
        if rc == LATTICE_OK || rc == LATTICE_ERROR_IO {
            handle = nil
        }
        lock.unlock()
        try checkLatticeError(rc)
    }

    /// Serializes the entire database into a standalone single-file byte buffer.
    public func serialize() throws -> Data {
        let h = try requireHandle()
        var bytesPtr: UnsafeMutablePointer<UInt8>?
        var byteLen: Int = 0
        try checkLatticeError(lattice_serialize(h, &bytesPtr, &byteLen))
        guard let ptr = bytesPtr else { return Data() }
        defer { lattice_free_bytes(ptr, byteLen) }
        return Data(bytes: ptr, count: byteLen)
    }

    // MARK: - Transactions & Closure Scopes

    public func beginTransaction(readOnly: Bool = true) throws -> Transaction {
        let h = try requireHandle()
        let mode = readOnly ? LATTICE_TXN_READ_ONLY : LATTICE_TXN_READ_WRITE
        var txnPtr: OpaquePointer?
        try checkLatticeError(lattice_begin(h, mode, &txnPtr))
        guard let txn = txnPtr else {
            throw LatticeError.engine(code: .generic, message: "lattice_begin returned nil")
        }
        return Transaction(database: self, handle: txn, isReadOnly: readOnly)
    }

    public func read<R>(_ body: (Transaction) throws -> R) throws -> R {
        let txn = try beginTransaction(readOnly: true)
        defer { try? txn.rollback() }
        return try body(txn)
    }

    @discardableResult
    public func write<R>(_ body: (Transaction) throws -> R) throws -> R {
        let txn = try beginTransaction(readOnly: false)
        do {
            let result = try body(txn)
            try txn.commit()
            return result
        } catch {
            try? txn.rollback()
            throw error
        }
    }

    // MARK: - One-Call Packed Cypher Execution

    @discardableResult
    public func query(
        _ cypher: String,
        parameters: [String: PropertyValue] = [:]
    ) throws -> QueryResult {
        let h = try requireHandle()
        let arena = CValueArena()
        return try withExtendedLifetime(arena) {
            let (cypherPtr, cypherLen) = arena.allocUTF8Bytes(cypher)
            var cParams: [lattice_query_param] = []
            cParams.reserveCapacity(parameters.count)
            for (name, val) in parameters {
                cParams.append(
                    lattice_query_param(
                        name: arena.allocCString(name),
                        value: arena.makeValue(val)
                    )
                )
            }

            var packedPtr: OpaquePointer?
            let rc = cParams.withUnsafeBufferPointer { paramBuf in
                lattice_database_query_packed(
                    h,
                    cypherPtr,
                    cypherLen,
                    paramBuf.baseAddress,
                    paramBuf.count,
                    &packedPtr
                )
            }
            defer {
                if let p = packedPtr {
                    lattice_packed_result_free(p)
                }
            }
            if rc != LATTICE_OK {
                try throwPackedQueryError(rc, packed: packedPtr)
            }
            guard let packed = packedPtr else {
                return QueryResult(columns: [], rows: [])
            }
            return try decodePackedResultHandle(packed)
        }
    }

    // MARK: - Index DDL & Search

    public func createNodePropertyIndex(label: String, property: String) throws {
        let h = try requireHandle()
        try label.withCString { cLabel in
            try property.withCString { cProp in
                try checkLatticeError(lattice_node_property_index_create(h, cLabel, cProp))
            }
        }
    }

    public func dropNodePropertyIndex(label: String, property: String) throws {
        let h = try requireHandle()
        try label.withCString { cLabel in
            try property.withCString { cProp in
                try checkLatticeError(lattice_node_property_index_drop(h, cLabel, cProp))
            }
        }
    }

    public func createNodeFTSIndex(
        label: String,
        property: String,
        options: FTSIndexOptions? = nil
    ) throws {
        let h = try requireHandle()
        try label.withCString { cLabel in
            try property.withCString { cProp in
                if let options {
                    var cOpts = lattice_fts_index_options(
                        use_stemming: options.stemming,
                        split_identifiers: options.splitIdentifiers,
                        trigrams: options.trigrams,
                        remove_stop_words: options.stopWords,
                        remove_accents: options.removeAccents
                    )
                    try checkLatticeError(
                        lattice_node_fts_index_create_with_options(h, cLabel, cProp, &cOpts)
                    )
                } else {
                    try checkLatticeError(lattice_node_fts_index_create(h, cLabel, cProp))
                }
            }
        }
    }

    public func createEdgeFTSIndex(
        edgeType: String,
        property: String,
        options: FTSIndexOptions? = nil
    ) throws {
        let h = try requireHandle()
        try edgeType.withCString { cType in
            try property.withCString { cProp in
                if let options {
                    var cOpts = lattice_fts_index_options(
                        use_stemming: options.stemming,
                        split_identifiers: options.splitIdentifiers,
                        trigrams: options.trigrams,
                        remove_stop_words: options.stopWords,
                        remove_accents: options.removeAccents
                    )
                    try checkLatticeError(
                        lattice_edge_fts_index_create_with_options(h, cType, cProp, &cOpts)
                    )
                } else {
                    try checkLatticeError(lattice_edge_fts_index_create(h, cType, cProp))
                }
            }
        }
    }

    public func dropNodeFTSIndex(label: String, property: String) throws {
        let h = try requireHandle()
        try label.withCString { cLabel in
            try property.withCString { cProp in
                try checkLatticeError(lattice_node_fts_index_drop(h, cLabel, cProp))
            }
        }
    }

    public func hasNodeFTSIndex(label: String, property: String) throws -> Bool {
        let h = try requireHandle()
        var exists = false
        try label.withCString { cLabel in
            try property.withCString { cProp in
                try checkLatticeError(lattice_node_fts_index_exists(h, cLabel, cProp, &exists))
            }
        }
        return exists
    }

    public func createNodeVectorIndex(
        label: String,
        property: String,
        dimensions: UInt16,
        metric: VectorMetric = .cosine,
        m: UInt16 = 0,
        efConstruction: UInt16 = 0
    ) throws {
        let h = try requireHandle()
        try label.withCString { cLabel in
            try property.withCString { cProp in
                try checkLatticeError(
                    lattice_node_vector_index_create(
                        h,
                        cLabel,
                        cProp,
                        dimensions,
                        metric.rawValue,
                        m,
                        efConstruction
                    )
                )
            }
        }
    }

    public func dropNodeVectorIndex(label: String, property: String) throws {
        let h = try requireHandle()
        try label.withCString { cLabel in
            try property.withCString { cProp in
                try checkLatticeError(lattice_node_vector_index_drop(h, cLabel, cProp))
            }
        }
    }

    public func hasNodeVectorIndex(label: String, property: String) throws -> Bool {
        let h = try requireHandle()
        var exists = false
        try label.withCString { cLabel in
            try property.withCString { cProp in
                try checkLatticeError(lattice_node_vector_index_exists(h, cLabel, cProp, &exists))
            }
        }
        return exists
    }

    public func vectorSearch(
        _ queryVector: [Float],
        k: UInt32 = 10,
        efSearch: UInt16 = 0
    ) throws -> [VectorSearchResult] {
        let h = try requireHandle()
        var resPtr: OpaquePointer?
        try queryVector.withUnsafeBufferPointer { vecBuf in
            try checkLatticeError(
                lattice_vector_search(
                    h,
                    vecBuf.baseAddress,
                    UInt32(vecBuf.count),
                    k,
                    efSearch,
                    &resPtr
                )
            )
        }
        return try decodeVectorResult(resPtr)
    }

    public func vectorSearchIndex(
        label: String,
        property: String,
        queryVector: [Float],
        k: UInt32 = 10,
        efSearch: UInt16 = 0
    ) throws -> [VectorSearchResult] {
        let h = try requireHandle()
        var resPtr: OpaquePointer?
        try label.withCString { cLabel in
            try property.withCString { cProp in
                try queryVector.withUnsafeBufferPointer { vecBuf in
                    try checkLatticeError(
                        lattice_vector_search_index(
                            h,
                            cLabel,
                            cProp,
                            vecBuf.baseAddress,
                            UInt32(vecBuf.count),
                            k,
                            efSearch,
                            &resPtr
                        )
                    )
                }
            }
        }
        return try decodeVectorResult(resPtr)
    }

    /// Runs a pre-filtered HNSW vector similarity search pushing `filterProperty == filterValue`
    /// directly into HNSW traversal so multi-tenant or scoped queries never suffer top-K post-filter starvation.
    public func vectorSearchFiltered(
        queryVector: [Float],
        filterProperty: String,
        filterValue: PropertyValue,
        label: String? = nil,
        vectorProperty: String? = nil,
        k: UInt32 = 10,
        efSearch: UInt16 = 0
    ) throws -> [VectorSearchResult] {
        let h = try requireHandle()
        let arena = CValueArena()
        return try withExtendedLifetime(arena) {
            let cLabel = (label?.isEmpty == false) ? arena.allocCString(label!) : nil
            let cVecProp = (vectorProperty?.isEmpty == false) ? arena.allocCString(vectorProperty!) : nil
            let cFilterProp = arena.allocCString(filterProperty)
            var cFilterVal = arena.makeValue(filterValue)
            var resPtr: OpaquePointer?
            try queryVector.withUnsafeBufferPointer { vecBuf in
                try withUnsafePointer(to: &cFilterVal) { valPtr in
                    try checkLatticeError(
                        lattice_vector_search_filtered(
                            h,
                            cLabel,
                            cVecProp,
                            vecBuf.baseAddress,
                            UInt32(vecBuf.count),
                            k,
                            efSearch,
                            cFilterProp,
                            valPtr,
                            &resPtr
                        )
                    )
                }
            }
            return try decodeVectorResult(resPtr)
        }
    }

    func decodeVectorResult(_ resPtr: OpaquePointer?) throws -> [VectorSearchResult] {
        guard let res = resPtr else { return [] }
        defer { lattice_vector_result_free(res) }
        let count = lattice_vector_result_count(res)
        var out: [VectorSearchResult] = []
        out.reserveCapacity(Int(count))
        for i in 0 ..< count {
            var nid: lattice_node_id = 0
            var dist: Float = 0
            try checkLatticeError(lattice_vector_result_get(res, i, &nid, &dist))
            out.append(VectorSearchResult(nodeID: nid, distance: dist))
        }
        return out
    }

    public func ftsSearch(
        label: String,
        property: String,
        query: String,
        limit: UInt32 = 10
    ) throws -> [FTSSearchResult] {
        let h = try requireHandle()
        let qBytes = Array(query.utf8)
        var resPtr: OpaquePointer?
        try label.withCString { cLabel in
            try property.withCString { cProp in
                try qBytes.withUnsafeBytes { qRaw in
                    try checkLatticeError(
                        lattice_fts_search(
                            h,
                            cLabel,
                            cProp,
                            qRaw.baseAddress?.assumingMemoryBound(to: CChar.self),
                            qBytes.count,
                            limit,
                            &resPtr
                        )
                    )
                }
            }
        }
        return try decodeFTSResult(resPtr)
    }

    public func ftsSearchFuzzy(
        label: String,
        property: String,
        query: String,
        limit: UInt32 = 10,
        maxDistance: UInt32 = 0,
        minTermLength: UInt32 = 0
    ) throws -> [FTSSearchResult] {
        let h = try requireHandle()
        let qBytes = Array(query.utf8)
        var resPtr: OpaquePointer?
        try label.withCString { cLabel in
            try property.withCString { cProp in
                try qBytes.withUnsafeBytes { qRaw in
                    try checkLatticeError(
                        lattice_fts_search_fuzzy(
                            h,
                            cLabel,
                            cProp,
                            qRaw.baseAddress?.assumingMemoryBound(to: CChar.self),
                            qBytes.count,
                            limit,
                            maxDistance,
                            minTermLength,
                            &resPtr
                        )
                    )
                }
            }
        }
        return try decodeFTSResult(resPtr)
    }

    /// Runs a pre-filtered BM25 full-text search pushing `filterProperty == filterValue`
    /// directly into posting-list TopK evaluation.
    public func ftsSearchFiltered(
        label: String,
        property: String,
        query: String,
        filterProperty: String,
        filterValue: PropertyValue,
        limit: UInt32 = 10
    ) throws -> [FTSSearchResult] {
        let h = try requireHandle()
        let arena = CValueArena()
        return try withExtendedLifetime(arena) {
            let cLabel = arena.allocCString(label)
            let cProp = arena.allocCString(property)
            let cQuery = arena.allocCString(query)
            let cFilterProp = arena.allocCString(filterProperty)
            var cFilterVal = arena.makeValue(filterValue)
            var resPtr: OpaquePointer?
            try withUnsafePointer(to: &cFilterVal) { valPtr in
                try checkLatticeError(
                    lattice_fts_search_filtered(
                        h,
                        cLabel,
                        cProp,
                        cQuery,
                        limit,
                        cFilterProp,
                        valPtr,
                        &resPtr
                    )
                )
            }
            return try decodeFTSResult(resPtr)
        }
    }

    func decodeFTSResult(_ resPtr: OpaquePointer?) throws -> [FTSSearchResult] {
        guard let res = resPtr else { return [] }
        defer { lattice_fts_result_free(res) }
        let count = lattice_fts_result_count(res)
        var out: [FTSSearchResult] = []
        out.reserveCapacity(Int(count))
        for i in 0 ..< count {
            var nid: lattice_node_id = 0
            var score: Float = 0
            try checkLatticeError(lattice_fts_result_get(res, i, &nid, &score))
            out.append(FTSSearchResult(nodeID: nid, score: score))
        }
        return out
    }

    // MARK: - Personalized PageRank & GraphRAG Context Retrieval

    public func personalizedPageRank(
        seeds: [NodeID],
        options: PPROptions = PPROptions()
    ) throws -> [PPRNode] {
        try personalizedPageRank(seeds: seeds.map { PPRSeed(nodeID: $0) }, options: options)
    }

    public func personalizedPageRank(
        seeds: [PPRSeed],
        options: PPROptions = PPROptions()
    ) throws -> [PPRNode] {
        let h = try requireHandle()
        return try runPPR(handle: h, isTxn: false, seeds: seeds, options: options)
    }

    public func retrieveContext(options: ContextOptions) throws -> ContextResult {
        let h = try requireHandle()
        return try runRetrieveContext(handle: h, isTxn: false, options: options)
    }

    /// Resolves an entity surface form across exact/folded, alias, fuzzy, and semantic vector tiers,
    /// automatically opening a read-write or read-only transaction based on `options`.
    @discardableResult
    public func resolveEntity(
        label: String,
        name: String,
        options: ResolveEntityOptions = ResolveEntityOptions()
    ) throws -> ResolveEntityResult {
        let shouldMutate = (options.createIfMissing ?? true) || (options.recordAlias ?? true)
        if shouldMutate {
            return try write { txn in
                try txn.resolveEntity(label: label, name: name, options: options)
            }
        } else {
            return try read { txn in
                try txn.resolveEntity(label: label, name: name, options: options)
            }
        }
    }

    /// Incrementally indexes a local directory, codebase, or Markdown/Obsidian vault into a knowledge graph
    /// (`:Document`, `:Section`, `:Symbol`, `:HAS_SECTION`, `:NEXT_SECTION`, `:LINKS_TO`, `:DEFINES`, `:DEFINED_IN`,
    /// `:IMPORTS`, `:MENTIONS`) with O(1) SHA-256 unchanged-file skipping.
    @discardableResult
    public func indexDirectory(
        _ directoryPath: String,
        options: IndexOptions = IndexOptions()
    ) throws -> IndexStats {
        let h = try requireHandle()
        let arena = CValueArena()
        return try withExtendedLifetime(arena) {
            var cOpts = lattice_index_options()
            cOpts.struct_size = MemoryLayout<lattice_index_options>.size
            cOpts.max_file_bytes = max(0, options.maxFileBytes)
            cOpts.chunk_max_chars = max(0, options.chunkMaxChars)
            if let em = options.embedModel, !em.isEmpty {
                cOpts.embed_model = arena.allocCString(em)
            }
            cOpts.hash_embed_dims = options.hashEmbedDimensions
            cOpts.disable_prune_deleted = !options.pruneDeleted
            cOpts.disable_gitignore = !options.respectGitignore
            cOpts.use_hash_embed = options.useHashEmbed
            cOpts.use_local_embed = options.useLocalEmbed || (options.embedModel?.isEmpty == false)

            var cStats = lattice_index_stats()
            let rc = directoryPath.withCString { cDir in
                withUnsafePointer(to: &cOpts) { optsPtr in
                    lattice_index_directory(h, cDir, optsPtr, &cStats)
                }
            }
            try checkLatticeError(rc)
            return IndexStats(
                filesScanned: cStats.files_scanned,
                filesAdded: cStats.files_added,
                filesUpdated: cStats.files_updated,
                filesUnchanged: cStats.files_unchanged,
                filesDeleted: cStats.files_deleted,
                filesSkipped: cStats.files_skipped,
                sectionsCreated: cStats.sections_created,
                symbolsCreated: cStats.symbols_created,
                linksCreated: cStats.links_created,
                embeddingsComputed: cStats.embeddings_computed,
                durationNanoseconds: cStats.duration_ns
            )
        }
    }

    // MARK: - Durable Streams & Changefeed

    public func readStream(
        _ stream: String,
        afterSequence: UInt64 = 0,
        limit: Int = 100,
        timeoutMilliseconds: UInt32 = 0
    ) throws -> [StreamRecord] {
        let h = try requireHandle()
        let sBytes = Array(stream.utf8)
        var batchPtr: OpaquePointer?
        let rc = sBytes.withUnsafeBytes { sRaw in
            lattice_stream_read(
                h,
                sRaw.baseAddress?.assumingMemoryBound(to: CChar.self),
                sBytes.count,
                afterSequence,
                limit,
                timeoutMilliseconds,
                &batchPtr
            )
        }
        try checkLatticeError(rc, isChangefeedRead: stream == "__lattice_changes")
        guard let batch = batchPtr else { return [] }
        defer { lattice_stream_batch_free(batch) }

        let count = lattice_stream_batch_count(batch)
        var out: [StreamRecord] = []
        out.reserveCapacity(count)
        for i in 0 ..< count {
            var seq: UInt64 = 0
            var kindPtr: UnsafePointer<CChar>?
            var kindLen: Int = 0
            var payloadPtr: UnsafePointer<lattice_value>?
            try checkLatticeError(
                lattice_stream_batch_get(batch, i, &seq, &kindPtr, &kindLen, &payloadPtr)
            )
            let kind: String
            if let kPtr = kindPtr, kindLen > 0 {
                let raw = UnsafeBufferPointer(
                    start: UnsafeRawPointer(kPtr).assumingMemoryBound(to: UInt8.self),
                    count: kindLen
                )
                kind = String(decoding: raw, as: UTF8.self)
            } else {
                kind = ""
            }
            let payload = payloadPtr.map { decodeLatticeValue($0.pointee) } ?? .null
            out.append(StreamRecord(sequence: seq, kind: kind, payload: payload))
        }
        return out
    }

    public func readChanges(
        afterSequence: UInt64 = 0,
        limit: Int = 100,
        timeoutMilliseconds: UInt32 = 0
    ) throws -> [StreamRecord] {
        try readStream(
            "__lattice_changes",
            afterSequence: afterSequence,
            limit: limit,
            timeoutMilliseconds: timeoutMilliseconds
        )
    }

    public func getStreamOffset(stream: String, consumer: String) throws -> UInt64? {
        let h = try requireHandle()
        let sBytes = Array(stream.utf8)
        let cBytes = Array(consumer.utf8)
        var exists = false
        var seq: UInt64 = 0
        try sBytes.withUnsafeBytes { sRaw in
            try cBytes.withUnsafeBytes { cRaw in
                try checkLatticeError(
                    lattice_stream_get_offset(
                        h,
                        sRaw.baseAddress?.assumingMemoryBound(to: CChar.self),
                        sBytes.count,
                        cRaw.baseAddress?.assumingMemoryBound(to: CChar.self),
                        cBytes.count,
                        &exists,
                        &seq
                    )
                )
            }
        }
        return exists ? seq : nil
    }

    public func changefeedStatus() throws -> ChangefeedStatus {
        let h = try requireHandle()
        var mode: UInt8 = 0
        var val: UInt64 = 0
        var oldest: UInt64 = 0
        var last: UInt64 = 0
        try checkLatticeError(lattice_changefeed_status(h, &mode, &val, &oldest, &last))
        let retentionText: String
        switch mode {
        case 4: retentionText = "off"
        case 2: retentionText = "last:\(val)"
        case 3: retentionText = "age:\(val)ms"
        default: retentionText = "all"
        }
        return ChangefeedStatus(
            retention: retentionText,
            oldestSequence: oldest == 0 ? nil : oldest,
            lastSequence: last
        )
    }

    @discardableResult
    public func trimChangefeed() throws -> UInt64 {
        let h = try requireHandle()
        var removed: UInt64 = 0
        try checkLatticeError(lattice_changefeed_trim(h, &removed))
        return removed
    }

    // MARK: - Checkpoints, Hot Backups & Copy-on-Write Fork / Diff / Merge

    @discardableResult
    public func checkpoint(mode: CheckpointMode = .truncate) throws -> CheckpointStats {
        let h = try requireHandle()
        var stats = lattice_checkpoint_stats()
        let cMode = lattice_checkpoint_mode(UInt32(bitPattern: mode.rawValue))
        try checkLatticeError(lattice_checkpoint(h, cMode, &stats))
        return CheckpointStats(
            pagesFlushed: stats.pages_flushed,
            durationNanoseconds: stats.duration_ns,
            checkpointLSN: stats.checkpoint_lsn,
            walTruncated: stats.wal_truncated
        )
    }

    public func setAutoCheckpoint(maxWALFrames: UInt64, minIntervalMilliseconds: UInt64 = 0) throws {
        let h = try requireHandle()
        try checkLatticeError(lattice_set_auto_checkpoint(h, maxWALFrames, minIntervalMilliseconds))
    }

    @discardableResult
    public func backup(to destinationPath: String) throws -> BackupStats {
        let h = try requireHandle()
        var stats = lattice_backup_stats()
        try destinationPath.withCString { cDest in
            try checkLatticeError(lattice_database_backup(h, cDest, &stats))
        }
        return BackupStats(
            bytesCopied: stats.bytes_copied,
            pagesCopied: stats.pages_copied,
            pagesFlushed: stats.pages_flushed,
            durationNanoseconds: stats.duration_ns
        )
    }

    /// Creates an instant Copy-on-Write writable in-memory fork of this database.
    public func fork() throws -> Database {
        let h = try requireHandle()
        var forkPtr: OpaquePointer?
        try checkLatticeError(lattice_database_fork(h, &forkPtr))
        guard let fh = forkPtr else {
            throw LatticeError.engine(code: .generic, message: "lattice_database_fork returned nil")
        }
        var forkOpts = options
        forkOpts.create = false
        forkOpts.readOnly = false
        return Database(path: ":memory:", options: forkOpts, handle: fh)
    }

    /// Returns the raw JSON delta of this database relative to `base`.
    public func diffJSON(from base: Database) throws -> Data {
        let branchH = try requireHandle()
        let baseH = try base.requireHandle()
        var jsonPtr: UnsafeMutablePointer<CChar>?
        var jsonLen: Int = 0
        try checkLatticeError(lattice_database_diff_json(branchH, baseH, &jsonPtr, &jsonLen))
        guard let ptr = jsonPtr else { return Data("{}".utf8) }
        defer { lattice_free_string(ptr) }
        return Data(bytes: ptr, count: jsonLen)
    }

    /// Computes a structured delta of this database relative to `base`.
    public func diff(from base: Database) throws -> GraphDiff {
        let data = try diffJSON(from: base)
        let any = try JSONSerialization.jsonObject(with: data)
        let propMap = jsonObjectToPropertyValue(any).mapValue ?? [:]
        let isEmpty = propMap["is_empty"]?.boolValue ?? true
        let sumMap = propMap["summary"]?.mapValue ?? [:]
        let summary = MergeStats(
            nodesAdded: UInt64(sumMap["nodes_added"]?.intValue ?? 0),
            nodesModified: UInt64(sumMap["nodes_modified"]?.intValue ?? 0),
            nodesDeleted: UInt64(sumMap["nodes_deleted"]?.intValue ?? 0),
            edgesAdded: UInt64(sumMap["edges_added"]?.intValue ?? 0),
            edgesModified: UInt64(sumMap["edges_modified"]?.intValue ?? 0),
            edgesDeleted: UInt64(sumMap["edges_deleted"]?.intValue ?? 0)
        )
        return GraphDiff(isEmpty: isEmpty, summary: summary, raw: propMap)
    }

    /// Atomically merges committed mutations from `fork` into this database.
    @discardableResult
    public func mergeFork(_ fork: Database) throws -> MergeStats {
        let targetH = try requireHandle()
        let forkH = try fork.requireHandle()
        var stats = lattice_merge_stats()
        try checkLatticeError(lattice_database_merge_fork(targetH, forkH, &stats))
        return MergeStats(
            nodesAdded: stats.nodes_added,
            nodesModified: stats.nodes_modified,
            nodesDeleted: stats.nodes_deleted,
            edgesAdded: stats.edges_added,
            edgesModified: stats.edges_modified,
            edgesDeleted: stats.edges_deleted
        )
    }

    // MARK: - Engine Observability, Prometheus Export & Slow-Query Flight Recorder

    /// Returns the raw JSON observability snapshot for this database.
    public func metricsJSON() throws -> Data {
        let h = try requireHandle()
        var jsonPtr: UnsafeMutablePointer<CChar>?
        var jsonLen: Int = 0
        try checkLatticeError(lattice_database_metrics_json(h, &jsonPtr, &jsonLen))
        guard let ptr = jsonPtr else { return Data("{}".utf8) }
        defer { lattice_free_string(ptr) }
        return Data(bytes: ptr, count: jsonLen)
    }

    /// Returns a strongly-typed observability snapshot for this database.
    public func metrics() throws -> DatabaseMetrics {
        let data = try metricsJSON()
        return try JSONDecoder().decode(DatabaseMetrics.self, from: data)
    }

    /// Exports engine telemetry in Prometheus / OpenMetrics text exposition format (0.0.4).
    public func metricsPrometheus() throws -> String {
        let h = try requireHandle()
        var textPtr: UnsafeMutablePointer<CChar>?
        var textLen: Int = 0
        try checkLatticeError(lattice_database_metrics_prometheus(h, &textPtr, &textLen))
        guard let ptr = textPtr else { return "" }
        defer { lattice_free_string(ptr) }
        let raw = UnsafeBufferPointer(
            start: UnsafeRawPointer(ptr).assumingMemoryBound(to: UInt8.self),
            count: textLen
        )
        return String(decoding: raw, as: UTF8.self)
    }

    /// Resets cumulative counters, latency histograms, and recorded slow queries.
    public func resetMetrics() throws {
        let h = try requireHandle()
        try checkLatticeError(lattice_database_metrics_reset(h))
    }

    /// Configures the slow-query flight recorder threshold in microseconds (`0` captures all queries).
    public func setSlowQueryThresholdMicros(_ thresholdMicroseconds: UInt64) throws {
        let h = try requireHandle()
        try checkLatticeError(lattice_database_set_slow_query_threshold_us(h, thresholdMicroseconds))
    }

    /// Clears all entries currently held in the slow-query flight recorder.
    public func clearSlowQueries() throws {
        let h = try requireHandle()
        try checkLatticeError(lattice_database_clear_slow_queries(h))
    }

    public func cacheClear() throws {
        let h = try requireHandle()
        try checkLatticeError(lattice_query_cache_clear(h))
    }

    public func cacheStats() throws -> (entries: UInt32, hits: UInt64, misses: UInt64) {
        let h = try requireHandle()
        var entries: UInt32 = 0
        var hits: UInt64 = 0
        var misses: UInt64 = 0
        try checkLatticeError(lattice_query_cache_stats(h, &entries, &hits, &misses))
        return (entries, hits, misses)
    }

    // MARK: - Global GraphRAG Multi-Level Leiden Community Hierarchy

    /// Materializes or incrementally refreshes the multi-level Leiden `:Community` hierarchy.
    /// Unchanged communities preserve custom summaries and `dirty = false`; `retrieveContext`
    /// automatically blends Global `:Community` themes with Local PPR neighborhoods.
    @discardableResult
    public func refreshHierarchy(options: HierarchyOptions = HierarchyOptions()) throws -> HierarchyStats {
        let h = try requireHandle()
        let arena = CValueArena()
        return try withExtendedLifetime(arena) {
            var cOpts = lattice_hierarchy_options()
            cOpts.struct_size = MemoryLayout<lattice_hierarchy_options>.size
            cOpts.levels = options.levels
            cOpts.base_resolution = options.baseResolution
            cOpts.resolution_scale = options.resolutionScale
            if let lbl = options.label, !lbl.isEmpty {
                cOpts.label = arena.allocCString(lbl)
            }
            if let rel = options.relationshipType, !rel.isEmpty {
                cOpts.relationship_type = arena.allocCString(rel)
            }
            cOpts.summary_max_entities = options.summaryMaxEntities
            cOpts.disable_incremental = !options.incremental

            var cStats = lattice_hierarchy_stats()
            try withUnsafePointer(to: &cOpts) { optsPtr in
                try checkLatticeError(lattice_refresh_hierarchy(h, optsPtr, &cStats))
            }
            return HierarchyStats(
                levelsBuilt: cStats.levels_built,
                communitiesCreated: cStats.communities_created,
                communitiesUpdated: cStats.communities_updated,
                communitiesUnchanged: cStats.communities_unchanged,
                communitiesRemoved: cStats.communities_removed,
                modularity: cStats.modularity
            )
        }
    }

    /// Attaches a custom (e.g. LLM-generated) thematic summary to a `:Community` node,
    /// clearing `dirty = false` and recording `summarized_at`.
    public func setCommunitySummary(communityNodeID: NodeID, summary: String) throws {
        let h = try requireHandle()
        let utf8 = Array(summary.utf8)
        try utf8.withUnsafeBytes { raw in
            let ptr = utf8.isEmpty ? nil : raw.baseAddress?.assumingMemoryBound(to: CChar.self)
            try checkLatticeError(
                lattice_set_community_summary(h, communityNodeID, ptr, utf8.count)
            )
        }
    }

    // MARK: - Incremental Encrypted & Plaintext Snapshot Page Deltas (LSM1 / LSD1)

    /// Exports an `LSM1` block-digest manifest for this database (preserving zero-knowledge `LENC`
    /// ciphertext blocks when encrypted at rest).
    public func snapshotManifest() throws -> Data {
        let h = try requireHandle()
        var outPtr: UnsafeMutablePointer<UInt8>?
        var outLen: Int = 0
        try checkLatticeError(lattice_database_snapshot_manifest(h, &outPtr, &outLen))
        guard let ptr = outPtr, outLen > 0 else { return Data() }
        defer { lattice_free_bytes(ptr, outLen) }
        return Data(bytes: ptr, count: outLen)
    }

    /// Exports an `LSD1` incremental binary delta for this database relative to `baseManifest`
    /// (pass `nil` for a self-contained bootstrap delta).
    public func snapshotDiff(baseManifest: Data? = nil) throws -> Data {
        let h = try requireHandle()
        var outPtr: UnsafeMutablePointer<UInt8>?
        var outLen: Int = 0
        if let base = baseManifest, !base.isEmpty {
            try base.withUnsafeBytes { baseRaw in
                let basePtr = baseRaw.baseAddress?.assumingMemoryBound(to: UInt8.self)
                try checkLatticeError(
                    lattice_database_snapshot_diff(h, basePtr, base.count, &outPtr, &outLen)
                )
            }
        } else {
            try checkLatticeError(
                lattice_database_snapshot_diff(h, nil, 0, &outPtr, &outLen)
            )
        }
        guard let ptr = outPtr, outLen > 0 else { return Data() }
        defer { lattice_free_bytes(ptr, outLen) }
        return Data(bytes: ptr, count: outLen)
    }

    /// Builds an `LSM1` block-digest manifest from `.ltdb` or `LENC` vault bytes without requiring the encryption key.
    public static func snapshotManifestBytes(_ databaseBytes: Data) throws -> Data {
        var outPtr: UnsafeMutablePointer<UInt8>?
        var outLen: Int = 0
        try databaseBytes.withUnsafeBytes { raw in
            let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self)
            try checkLatticeError(
                lattice_snapshot_manifest_bytes(ptr, databaseBytes.count, &outPtr, &outLen)
            )
        }
        guard let ptr = outPtr, outLen > 0 else { return Data() }
        defer { lattice_free_bytes(ptr, outLen) }
        return Data(bytes: ptr, count: outLen)
    }

    /// Computes an `LSD1` binary delta between `baseManifest` (`nil` for bootstrap) and `targetBytes`.
    public static func snapshotDiffBytes(targetBytes: Data, baseManifest: Data? = nil) throws -> Data {
        var outPtr: UnsafeMutablePointer<UInt8>?
        var outLen: Int = 0
        try targetBytes.withUnsafeBytes { targetRaw in
            let targetPtr = targetRaw.baseAddress?.assumingMemoryBound(to: UInt8.self)
            if let base = baseManifest, !base.isEmpty {
                try base.withUnsafeBytes { baseRaw in
                    let basePtr = baseRaw.baseAddress?.assumingMemoryBound(to: UInt8.self)
                    try checkLatticeError(
                        lattice_snapshot_diff_bytes(basePtr, base.count, targetPtr, targetBytes.count, &outPtr, &outLen)
                    )
                }
            } else {
                try checkLatticeError(
                    lattice_snapshot_diff_bytes(nil, 0, targetPtr, targetBytes.count, &outPtr, &outLen)
                )
            }
        }
        guard let ptr = outPtr, outLen > 0 else { return Data() }
        defer { lattice_free_bytes(ptr, outLen) }
        return Data(bytes: ptr, count: outLen)
    }

    /// Applies an `LSD1` binary delta onto `baseBytes` (`nil` for bootstrap deltas) and verifies the target `CRC32C` byte-for-byte.
    public static func snapshotApplyBytes(deltaBytes: Data, baseBytes: Data? = nil) throws -> Data {
        var outPtr: UnsafeMutablePointer<UInt8>?
        var outLen: Int = 0
        try deltaBytes.withUnsafeBytes { deltaRaw in
            let deltaPtr = deltaRaw.baseAddress?.assumingMemoryBound(to: UInt8.self)
            if let base = baseBytes, !base.isEmpty {
                try base.withUnsafeBytes { baseRaw in
                    let basePtr = baseRaw.baseAddress?.assumingMemoryBound(to: UInt8.self)
                    try checkLatticeError(
                        lattice_snapshot_apply_bytes(basePtr, base.count, deltaPtr, deltaBytes.count, &outPtr, &outLen)
                    )
                }
            } else {
                try checkLatticeError(
                    lattice_snapshot_apply_bytes(nil, 0, deltaPtr, deltaBytes.count, &outPtr, &outLen)
                )
            }
        }
        guard let ptr = outPtr, outLen > 0 else { return Data() }
        defer { lattice_free_bytes(ptr, outLen) }
        return Data(bytes: ptr, count: outLen)
    }

    /// Inspects and verifies an `LSD1` binary delta buffer.
    public static func snapshotInspectDelta(_ deltaBytes: Data) throws -> SnapshotDeltaInfo {
        var cInfo = lattice_snapshot_delta_info()
        try deltaBytes.withUnsafeBytes { raw in
            let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self)
            try checkLatticeError(lattice_snapshot_inspect_delta(ptr, deltaBytes.count, &cInfo))
        }
        let idHex = withUnsafeBytes(of: cInfo.db_id) { raw in
            raw.map { String(format: "%02x", $0) }.joined()
        }
        return SnapshotDeltaInfo(
            isEncrypted: cInfo.is_encrypted,
            isBootstrap: cInfo.is_bootstrap,
            headerSize: cInfo.header_size,
            blockSize: cInfo.block_size,
            baseBlocks: cInfo.base_blocks,
            targetBlocks: cInfo.target_blocks,
            changedBlocks: cInfo.changed_blocks,
            unchangedBlocks: cInfo.unchanged_blocks,
            databaseIDHex: idHex,
            deltaBytes: cInfo.delta_bytes,
            targetFileBytes: cInfo.target_file_bytes,
            expectedTargetCRC32C: cInfo.expected_target_crc32c,
            deltaCRC32C: cInfo.delta_crc32c,
            savingsRatio: cInfo.savings_ratio
        )
    }

    // MARK: - Content-Addressed Blobs & Zero-Copy Spans

    /// Streams `[offset .. offset + maxLength)` of `span` from a committed snapshot without loading untouched chunks.
    public func readSpan(_ span: Span, offset: UInt32 = 0, maxLength: UInt32? = nil) throws -> Data {
        let h = try requireHandle()
        let clampedMax: UInt32
        if let maxLen = maxLength {
            clampedMax = maxLen
        } else {
            clampedMax = offset < span.length ? (span.length - offset) : 0
        }
        guard clampedMax > 0 else { return Data() }
        var out = Data(count: Int(clampedMax))
        var bytesRead: Int = 0
        let cSpan = lattice_span(blob_id: span.blobID, offset: span.offset, length: span.length)
        try out.withUnsafeMutableBytes { raw in
            let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self)
            try checkLatticeError(
                lattice_span_read(h, nil, cSpan, offset, clampedMax, ptr, &bytesRead, nil)
            )
        }
        if bytesRead < out.count {
            out.removeSubrange(bytesRead ..< out.count)
        }
        return out
    }

    /// Streams `[offset .. offset + maxLength)` of `span` decoded as UTF-8 text.
    public func readSpanText(_ span: Span, offset: UInt32 = 0, maxLength: UInt32? = nil) throws -> String {
        let data = try readSpan(span, offset: offset, maxLength: maxLength)
        return String(decoding: data, as: UTF8.self)
    }

    /// Repacks fragmented (`< 50%` live) packed small-blob chunks without rewriting any graph node or edge records.
    @discardableResult
    public func blobsGC() throws -> BlobsGCStats {
        let h = try requireHandle()
        var compacted: UInt64 = 0
        var reclaimed: UInt64 = 0
        try checkLatticeError(lattice_blobs_gc(h, &compacted, &reclaimed))
        return BlobsGCStats(chunksCompacted: compacted, bytesReclaimed: reclaimed)
    }
}

/// Embedded `lattice` CLI runner (`info`, `query`, `models`, `embed`, `mcp`, `studio`, etc.).
public enum LatticeCLI {
    /// Executes the embedded `lattice` CLI with `arguments` (excluding `argv[0]`) and returns its exit code.
    @discardableResult
    public static func run(arguments: [String], programName: String = "lattice") -> Int32 {
        let arena = CValueArena()
        return withExtendedLifetime(arena) {
            var cArgs: [UnsafePointer<CChar>?] = []
            cArgs.reserveCapacity(arguments.count + 1)
            cArgs.append(arena.allocCString(programName))
            for arg in arguments {
                cArgs.append(arena.allocCString(arg))
            }
            return cArgs.withUnsafeBufferPointer { buf in
                lattice_cli_run(Int32(buf.count), buf.baseAddress)
            }
        }
    }
}
