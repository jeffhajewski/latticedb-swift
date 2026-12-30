import CLattice
import Foundation

/// HTTP embedding API wire format.
public enum EmbeddingAPIFormat: Int32, Sendable, Equatable {
    case ollama = 0
    case openAI = 1
}

/// Built-in deterministic hash embedder, native GGUF BERT embedder, and HTTP embedding client helpers.
public enum Embedding {
    /// Generates a deterministic normalized float vector using LatticeDB's zero-dependency hash embedder.
    public static func hashEmbed(_ text: String, dimensions: UInt16 = 128) throws -> [Float] {
        var vecPtr: UnsafeMutablePointer<Float>?
        var dimsOut: UInt32 = 0
        let utf8Count = text.utf8.count
        try text.withCString { cText in
            try checkLatticeError(
                lattice_hash_embed(
                    cText,
                    utf8Count,
                    dimensions,
                    &vecPtr,
                    &dimsOut
                )
            )
        }
        guard let ptr = vecPtr, dimsOut > 0 else { return [] }
        defer { lattice_hash_embed_free(ptr, dimsOut) }
        return Array(UnsafeBufferPointer(start: ptr, count: Int(dimsOut)))
    }

    /// Generates a neural embedding locally using LatticeDB's built-in GGUF BERT execution engine
    /// (Apple Accelerate AMX + Apple Metal GPU on macOS/iOS, SIMD on other platforms).
    ///
    /// `model` may be `nil` (uses `$LATTICE_EMBED_MODEL` or `"bge-small"`), a built-in preset alias
    /// (`"bge-small"`, `"minilm"`, `"bge-small-f16"`), a local `.gguf` path, an `"hf://..."` URI, or an HTTPS URL.
    public static func localEmbed(_ text: String, model: String? = nil) throws -> [Float] {
        var vecPtr: UnsafeMutablePointer<Float>?
        var dimsOut: UInt32 = 0
        let utf8Count = text.utf8.count
        try text.withCString { cText in
            if let model {
                try model.withCString { cModel in
                    try checkLatticeError(
                        lattice_local_embed(cText, utf8Count, cModel, &vecPtr, &dimsOut)
                    )
                }
            } else {
                try checkLatticeError(
                    lattice_local_embed(cText, utf8Count, nil, &vecPtr, &dimsOut)
                )
            }
        }
        guard let ptr = vecPtr, dimsOut > 0 else { return [] }
        defer { lattice_hash_embed_free(ptr, dimsOut) }
        return Array(UnsafeBufferPointer(start: ptr, count: Int(dimsOut)))
    }

    /// Embeds `texts` in a single batched forward pass (dispatching Apple Metal GPU or multi-core SIMD on batches).
    public static func localEmbedBatch(_ texts: [String], model: String? = nil) throws -> [[Float]] {
        guard !texts.isEmpty else { return [] }
        let arena = CValueArena()
        return try withExtendedLifetime(arena) {
            let cTexts: [UnsafePointer<CChar>?] = texts.map { Optional(arena.allocCString($0)) }
            let cLens: [Int] = texts.map { $0.utf8.count }
            let cModel: UnsafePointer<CChar>? = model.map { arena.allocCString($0) }

            var flatPtr: UnsafeMutablePointer<Float>?
            var dimsOut: UInt32 = 0
            try cTexts.withUnsafeBufferPointer { textsBuf in
                try cLens.withUnsafeBufferPointer { lensBuf in
                    try checkLatticeError(
                        lattice_local_embed_batch(
                            textsBuf.baseAddress,
                            lensBuf.baseAddress,
                            texts.count,
                            cModel,
                            &flatPtr,
                            &dimsOut
                        )
                    )
                }
            }
            let dim = Int(dimsOut)
            guard let ptr = flatPtr, dim > 0 else {
                return Array(repeating: [], count: texts.count)
            }
            defer { lattice_hash_embed_free(ptr, UInt32(texts.count) * dimsOut) }

            var out: [[Float]] = []
            out.reserveCapacity(texts.count)
            for idx in 0 ..< texts.count {
                let rowStart = ptr.advanced(by: idx * dim)
                out.append(Array(UnsafeBufferPointer(start: rowStart, count: dim)))
            }
            return out
        }
    }

    /// Inspects or pre-pulls a local GGUF embedding model and reports its dimensions, active hardware backend,
    /// and resolved `.gguf` file path.
    public static func localModelInfo(
        model: String? = nil,
        pullIfMissing: Bool = false
    ) throws -> LocalEmbedModelInfo {
        var dims: UInt32 = 0
        var backendPtr: UnsafeMutablePointer<CChar>?
        var pathPtr: UnsafeMutablePointer<CChar>?

        if let model {
            try model.withCString { cModel in
                try checkLatticeError(
                    lattice_local_embed_info(cModel, pullIfMissing, &dims, &backendPtr, &pathPtr)
                )
            }
        } else {
            try checkLatticeError(
                lattice_local_embed_info(nil, pullIfMissing, &dims, &backendPtr, &pathPtr)
            )
        }
        defer {
            if let b = backendPtr { lattice_free_string(b) }
            if let p = pathPtr { lattice_free_string(p) }
        }
        let backend = backendPtr.map { String(cString: $0) } ?? ""
        let path = pathPtr.map { String(cString: $0) } ?? ""
        return LocalEmbedModelInfo(dimensions: dims, backend: backend, path: path)
    }

    /// Scores candidate `documents` against `query` in `[0.0, 1.0]` locally using LatticeDB's
    /// built-in GGUF cross-encoder sequence-classification engine (Apple Accelerate AMX + Metal GPU + SIMD),
    /// falling back automatically to bi-encoder cosine similarity on bi-encoder `.gguf` models.
    public static func localRerank(
        _ query: String,
        documents: [String],
        model: String? = nil
    ) throws -> [Float] {
        guard !documents.isEmpty else { return [] }
        let arena = CValueArena()
        return try withExtendedLifetime(arena) {
            let (qPtr, qLen) = arena.allocUTF8Bytes(query)
            let cDocs: [UnsafePointer<CChar>?] = documents.map { Optional(arena.allocCString($0)) }
            let cLens: [Int] = documents.map { $0.utf8.count }
            let cModel: UnsafePointer<CChar>? = model.map { arena.allocCString($0) }

            var scores = Array(repeating: Float(0), count: documents.count)
            try cDocs.withUnsafeBufferPointer { docsBuf in
                try cLens.withUnsafeBufferPointer { lensBuf in
                    try scores.withUnsafeMutableBufferPointer { scoresBuf in
                        try checkLatticeError(
                            lattice_local_rerank(
                                qPtr,
                                qLen,
                                docsBuf.baseAddress,
                                lensBuf.baseAddress,
                                documents.count,
                                cModel,
                                scoresBuf.baseAddress
                            )
                        )
                    }
                }
            }
            return scores
        }
    }
}

/// Zero-dependency local neural embedder powered by LatticeDB's built-in GGUF BERT engine
/// (Apple Accelerate AMX + Apple Metal GPU on macOS/iOS, SIMD on other platforms).
public struct LocalEmbedder: Sendable, Equatable {
    public let model: String?
    public let dimensions: UInt16
    public let backend: String
    public let modelPath: String

    public init(model: String? = nil, pullIfMissing: Bool = true) throws {
        let info = try Embedding.localModelInfo(model: model, pullIfMissing: pullIfMissing)
        self.model = model
        self.dimensions = UInt16(clamping: info.dimensions)
        self.backend = info.backend
        self.modelPath = info.path
    }

    public func embed(_ text: String) throws -> [Float] {
        try Embedding.localEmbed(text, model: model)
    }

    public func embedBatch(_ texts: [String]) throws -> [[Float]] {
        try Embedding.localEmbedBatch(texts, model: model)
    }
}

/// Native HTTP embedding client supporting Ollama and OpenAI-compatible endpoints.
public final class EmbeddingClient: @unchecked Sendable {
    private let lock = NSLock()
    private var handle: OpaquePointer?

    public init(
        endpoint: String,
        model: String = "nomic-embed-text",
        apiFormat: EmbeddingAPIFormat = .ollama,
        apiKey: String? = nil,
        timeoutMilliseconds: UInt32 = 0
    ) throws {
        let arena = CValueArena()
        var clientPtr: OpaquePointer?
        try withExtendedLifetime(arena) {
            var cfg = lattice_embedding_config()
            cfg.endpoint = arena.allocCString(endpoint)
            cfg.model = arena.allocCString(model)
            cfg.api_format = lattice_embedding_api_format(UInt32(bitPattern: apiFormat.rawValue))
            if let key = apiKey {
                cfg.api_key = arena.allocCString(key)
            }
            cfg.timeout_ms = timeoutMilliseconds
            try withUnsafePointer(to: &cfg) { cfgPtr in
                try checkLatticeError(lattice_embedding_client_create(cfgPtr, &clientPtr))
            }
        }
        guard let h = clientPtr else {
            throw LatticeError.engine(code: .generic, message: "Failed to create embedding client")
        }
        self.handle = h
    }

    deinit {
        close()
    }

    public func close() {
        lock.lock()
        defer { lock.unlock() }
        if let h = handle {
            lattice_embedding_client_free(h)
            handle = nil
        }
    }

    public func embed(_ text: String) throws -> [Float] {
        lock.lock()
        guard let h = handle else {
            lock.unlock()
            throw LatticeError.engine(code: .invalidArgument, message: "EmbeddingClient is closed")
        }
        lock.unlock()

        let bytes = Array(text.utf8)
        var vecPtr: UnsafeMutablePointer<Float>?
        var dimsOut: UInt32 = 0
        try bytes.withUnsafeBytes { raw in
            try checkLatticeError(
                lattice_embedding_client_embed(
                    h,
                    raw.baseAddress?.assumingMemoryBound(to: CChar.self),
                    bytes.count,
                    &vecPtr,
                    &dimsOut
                )
            )
        }
        guard let ptr = vecPtr, dimsOut > 0 else { return [] }
        defer { lattice_hash_embed_free(ptr, dimsOut) }
        return Array(UnsafeBufferPointer(start: ptr, count: Int(dimsOut)))
    }
}

/// Declarative pipeline that automatically embeds one or more text properties into a scoped HNSW vector index.
public final class AutoEmbedder: @unchecked Sendable {
    public typealias EmbedFunction = @Sendable (String) throws -> [Float]
    public typealias BatchEmbedFunction = @Sendable ([String]) throws -> [[Float]]

    public let database: Database
    public let label: String
    public let sourceProperties: [String]
    public let vectorProperty: String
    public let dimensions: UInt16
    public let consumer: String
    public let separator: String
    private let embedder: EmbedFunction
    private let batchEmbedder: BatchEmbedFunction?
    private var backfilled = false
    private let lock = NSLock()
    private var backgroundTask: Task<Void, Never>?

    public init(
        database: Database,
        label: String,
        sourceProperties: [String],
        vectorProperty: String = "embedding",
        dimensions: UInt16 = 128,
        metric: VectorMetric = .cosine,
        consumer: String? = nil,
        separator: String = "\n\n",
        ensureIndex: Bool = true,
        embedder: EmbedFunction? = nil,
        batchEmbedder: BatchEmbedFunction? = nil
    ) throws {
        self.database = database
        self.label = label
        self.sourceProperties = sourceProperties
        self.vectorProperty = vectorProperty
        self.dimensions = dimensions
        self.consumer = consumer ?? "auto_embed:\(label).\(vectorProperty)"
        self.separator = separator
        let dims = dimensions
        self.embedder = embedder ?? { text in
            try Embedding.hashEmbed(text, dimensions: dims)
        }
        self.batchEmbedder = batchEmbedder

        if ensureIndex {
            if !(try database.hasNodeVectorIndex(label: label, property: vectorProperty)) {
                try database.createNodeVectorIndex(
                    label: label,
                    property: vectorProperty,
                    dimensions: dimensions,
                    metric: metric
                )
            }
        }
    }

    /// Creates a declarative `AutoEmbedder` backed by a native GGUF `LocalEmbedder` (Metal GPU + Accelerate AMX).
    public convenience init(
        database: Database,
        label: String,
        sourceProperties: [String],
        localEmbedder: LocalEmbedder,
        vectorProperty: String = "embedding",
        metric: VectorMetric = .cosine,
        consumer: String? = nil,
        separator: String = "\n\n",
        ensureIndex: Bool = true
    ) throws {
        try self.init(
            database: database,
            label: label,
            sourceProperties: sourceProperties,
            vectorProperty: vectorProperty,
            dimensions: localEmbedder.dimensions,
            metric: metric,
            consumer: consumer,
            separator: separator,
            ensureIndex: ensureIndex,
            embedder: { text in try localEmbedder.embed(text) },
            batchEmbedder: { texts in try localEmbedder.embedBatch(texts) }
        )
    }

    /// Processes all pending backfill and changefeed mutations up to the current sequence head.
    @discardableResult
    public func syncOnce(batchSize: Int = 100) throws -> Int {
        var embeddedCount = 0

        if !backfilled, try database.getStreamOffset(stream: "__lattice_changes", consumer: consumer) == nil {
            let status = try database.changefeedStatus()
            let headSeq = status.lastSequence
            let rows = try database.query("MATCH (n:\(label)) RETURN id(n) AS id")
            let ids = rows.compactMap { $0["id"]?.intValue.map { NodeID(bitPattern: $0) } }
            embeddedCount += try syncNodes(ids: ids)
            try database.write { txn in
                try txn.setStreamOffset(stream: "__lattice_changes", consumer: consumer, sequence: headSeq)
            }
            backfilled = true
        }

        let sourceSet = Set(sourceProperties)
        while true {
            let cursor = (try database.getStreamOffset(stream: "__lattice_changes", consumer: consumer)) ?? 0
            let records = try database.readChanges(afterSequence: cursor, limit: batchSize, timeoutMilliseconds: 0)
            if records.isEmpty { break }

            var touchedNodeIDs: Set<NodeID> = []
            for rec in records {
                guard rec.kind.hasPrefix("node."), let map = rec.payload.mapValue else { continue }
                if rec.kind.contains("vector") {
                    continue
                }
                if rec.kind == "node.property_set" || rec.kind == "node.property_remove"
                    || rec.kind == "node.property.set" || rec.kind == "node.property.remove"
                {
                    guard let key = map["key"]?.stringValue, sourceSet.contains(key) else {
                        continue
                    }
                }
                if let rawID = map["node_id"]?.intValue ?? map["id"]?.intValue {
                    touchedNodeIDs.insert(NodeID(bitPattern: rawID))
                }
            }

            embeddedCount += try syncNodes(ids: touchedNodeIDs.sorted())

            if let lastSeq = records.last?.sequence {
                try database.write { txn in
                    try txn.setStreamOffset(stream: "__lattice_changes", consumer: consumer, sequence: lastSeq)
                }
            }
            if records.count < batchSize { break }
        }

        return embeddedCount
    }

    /// Starts a background Swift Concurrency task that continuously syncs new changefeed commits.
    public func start(pollIntervalMilliseconds: UInt64 = 150) {
        lock.lock()
        defer { lock.unlock() }
        guard backgroundTask == nil else { return }
        backgroundTask = Task.detached { [weak self] in
            while !Task.isCancelled {
                guard let self, self.database.isOpen else { break }
                _ = try? self.syncOnce()
                try? await Task.sleep(nanoseconds: pollIntervalMilliseconds * 1_000_000)
            }
        }
    }

    /// Stops the background sync task if running.
    public func stop() {
        lock.lock()
        let task = backgroundTask
        backgroundTask = nil
        lock.unlock()
        task?.cancel()
    }

    private func syncNodes(ids: [NodeID]) throws -> Int {
        guard !ids.isEmpty else { return 0 }

        var toRemove: [NodeID] = []
        var toEmbed: [(id: NodeID, text: String)] = []

        try database.read { txn in
            for id in ids {
                guard try txn.nodeExists(id: id) else { continue }
                let labels = try txn.getLabels(nodeID: id)
                guard labels.contains(label) else { continue }
                var parts: [String] = []
                for prop in sourceProperties {
                    guard let propVal = try txn.getProperty(nodeID: id, key: prop) else { continue }
                    let resolvedText: String?
                    switch propVal {
                    case let .string(s):
                        resolvedText = s
                    case let .span(sp):
                        resolvedText = try? txn.readSpanText(sp)
                    default:
                        resolvedText = nil
                    }
                    if let text = resolvedText,
                       !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    {
                        parts.append(text)
                    }
                }
                let combined = parts.joined(separator: separator)
                if combined.isEmpty {
                    toRemove.append(id)
                } else {
                    toEmbed.append((id, combined))
                }
            }
        }

        let vectors: [[Float]]
        if toEmbed.isEmpty {
            vectors = []
        } else if let batchFn = batchEmbedder {
            vectors = try batchFn(toEmbed.map(\.text))
        } else {
            vectors = try toEmbed.map { try embedder($0.text) }
        }

        if !toRemove.isEmpty || !toEmbed.isEmpty {
            try database.write { txn in
                for id in toRemove {
                    try txn.removeVector(nodeID: id, key: vectorProperty)
                }
                for (idx, item) in toEmbed.enumerated() where idx < vectors.count {
                    try txn.setVector(nodeID: item.id, key: vectorProperty, vector: vectors[idx])
                }
            }
        }

        return toEmbed.count
    }
}
