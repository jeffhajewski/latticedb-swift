import CLattice
import Foundation

/// HTTP embedding API wire format.
public enum EmbeddingAPIFormat: Int32, Sendable, Equatable {
    case ollama = 0
    case openAI = 1
}

/// Built-in deterministic hash embedder and HTTP embedding client helpers.
public enum Embedding {
    /// Generates a deterministic normalized float vector using LatticeDB's zero-dependency hash embedder.
    public static func hashEmbed(_ text: String, dimensions: UInt16 = 128) throws -> [Float] {
        let bytes = Array(text.utf8)
        var vecPtr: UnsafeMutablePointer<Float>?
        var dimsOut: UInt32 = 0
        try bytes.withUnsafeBytes { raw in
            try checkLatticeError(
                lattice_hash_embed(
                    raw.baseAddress?.assumingMemoryBound(to: CChar.self),
                    bytes.count,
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

///Declarative pipeline that automatically embeds one or more text properties into a scoped HNSW vector index.
public final class AutoEmbedder: @unchecked Sendable {
    public typealias EmbedFunction = @Sendable (String) throws -> [Float]

    public let database: Database
    public let label: String
    public let sourceProperties: [String]
    public let vectorProperty: String
    public let dimensions: UInt16
    public let consumer: String
    public let separator: String
    private let embedder: EmbedFunction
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
        embedder: EmbedFunction? = nil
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

    /// Processes all pending backfill and changefeed mutations up to the current sequence head.
    @discardableResult
    public func syncOnce(batchSize: Int = 100) throws -> Int {
        var embeddedCount = 0

        if !backfilled, try database.getStreamOffset(stream: "__lattice_changes", consumer: consumer) == nil {
            let status = try database.changefeedStatus()
            let headSeq = status.lastSequence
            let rows = try database.query("MATCH (n:\(label)) RETURN id(n) AS id")
            for row in rows {
                guard let nid = row["id"]?.intValue.map({ NodeID(bitPattern: $0) }) else { continue }
                if try syncNode(id: nid) {
                    embeddedCount += 1
                }
            }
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

            for nid in touchedNodeIDs.sorted() {
                if try syncNode(id: nid) {
                    embeddedCount += 1
                }
            }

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

    private func syncNode(id: NodeID) throws -> Bool {
        let state: (hasLabel: Bool, combinedText: String)? = try database.read { txn in
            guard try txn.nodeExists(id: id) else { return nil }
            let labels = try txn.getLabels(nodeID: id)
            guard labels.contains(label) else { return (false, "") }
            var parts: [String] = []
            for prop in sourceProperties {
                if let text = try txn.getProperty(nodeID: id, key: prop)?.stringValue,
                   !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                {
                    parts.append(text)
                }
            }
            return (true, parts.joined(separator: separator))
        }

        guard let state, state.hasLabel else { return false }
        if state.combinedText.isEmpty {
            try database.write { txn in
                try txn.removeVector(nodeID: id, key: vectorProperty)
            }
            return false
        }

        let vector = try embedder(state.combinedText)
        try database.write { txn in
            try txn.setVector(nodeID: id, key: vectorProperty, vector: vector)
        }
        return true
    }
}
