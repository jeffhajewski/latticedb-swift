import Foundation

public typealias NodeID = UInt64
public typealias EdgeID = UInt64

/// 16-byte slice handle into an immutable, BLAKE3 content-addressed blob stored in the `BLOBS` B+Tree.
public struct Span: Sendable, Equatable, Hashable, Codable {
    public let blobID: UInt64
    public let offset: UInt32
    public let length: UInt32

    public init(blobID: UInt64, offset: UInt32 = 0, length: UInt32) {
        self.blobID = blobID
        self.offset = offset
        self.length = length
    }

    /// Derive a sub-slice `[subOffset .. subOffset + subLength)` within this span without copying bytes.
    public func slice(offset subOffset: UInt32, length subLength: UInt32) -> Span {
        precondition(UInt64(subOffset) + UInt64(subLength) <= UInt64(length), "Span.slice exceeds parent span bounds")
        return Span(blobID: blobID, offset: offset + subOffset, length: subLength)
    }
}

/// Statistics returned by `Database.blobsGC()`.
public struct BlobsGCStats: Sendable, Equatable {
    public let chunksCompacted: UInt64
    public let bytesReclaimed: UInt64

    public init(chunksCompacted: UInt64, bytesReclaimed: UInt64) {
        self.chunksCompacted = chunksCompacted
        self.bytesReclaimed = bytesReclaimed
    }
}

/// Dynamically-typed property value stored on nodes, edges, query parameters, and result cells.
public enum PropertyValue: Sendable, Equatable {
    case null
    case bool(Bool)
    case int(Int64)
    case float(Double)
    case string(String)
    case bytes(Data)
    case vector([Float])
    case list([PropertyValue])
    case map([String: PropertyValue])
    case span(Span)

    public var boolValue: Bool? {
        if case let .bool(v) = self { return v }
        return nil
    }

    public var intValue: Int64? {
        if case let .int(v) = self { return v }
        return nil
    }

    public var doubleValue: Double? {
        switch self {
        case let .float(v): return v
        case let .int(v): return Double(v)
        default: return nil
        }
    }

    public var stringValue: String? {
        if case let .string(v) = self { return v }
        return nil
    }

    public var bytesValue: Data? {
        if case let .bytes(v) = self { return v }
        return nil
    }

    public var vectorValue: [Float]? {
        if case let .vector(v) = self { return v }
        return nil
    }

    public var listValue: [PropertyValue]? {
        if case let .list(v) = self { return v }
        return nil
    }

    public var mapValue: [String: PropertyValue]? {
        if case let .map(v) = self { return v }
        return nil
    }

    public var spanValue: Span? {
        if case let .span(v) = self { return v }
        return nil
    }
}

extension PropertyValue: ExpressibleByNilLiteral {
    public init(nilLiteral: ()) { self = .null }
}

extension PropertyValue: ExpressibleByBooleanLiteral {
    public init(booleanLiteral value: Bool) { self = .bool(value) }
}

extension PropertyValue: ExpressibleByIntegerLiteral {
    public init(integerLiteral value: Int64) { self = .int(value) }
}

extension PropertyValue: ExpressibleByFloatLiteral {
    public init(floatLiteral value: Double) { self = .float(value) }
}

extension PropertyValue: ExpressibleByStringLiteral {
    public init(stringLiteral value: String) { self = .string(value) }
}

extension PropertyValue: ExpressibleByArrayLiteral {
    public init(arrayLiteral elements: PropertyValue...) { self = .list(elements) }
}

extension PropertyValue: ExpressibleByDictionaryLiteral {
    public init(dictionaryLiteral elements: (String, PropertyValue)...) {
        var dict: [String: PropertyValue] = [:]
        for (k, v) in elements { dict[k] = v }
        self = .map(dict)
    }
}

/// Commit durability policy.
public enum SyncMode: UInt8, Sendable, Equatable {
    case `default` = 0
    case full = 1
    case normal = 2
}

/// Vector similarity distance metric.
public enum VectorMetric: UInt8, Sendable, Equatable {
    case `default` = 0
    case cosine = 1
    case euclidean = 2
    case dotProduct = 3
}

/// Built-in changefeed (`__lattice_changes`) retention policy.
public enum ChangefeedRetention: Sendable, Equatable {
    case `default`
    case all
    case last(UInt64)
    case ageMilliseconds(UInt64)
    case off

    var rawPair: (UInt8, UInt64) {
        switch self {
        case .default: return (0, 0)
        case .all: return (1, 0)
        case let .last(count): return (2, count)
        case let .ageMilliseconds(ms): return (3, ms)
        case .off: return (4, 0)
        }
    }
}

/// Options for opening or deserializing a LatticeDB database.
public struct OpenOptions: Sendable, Equatable {
    public var create: Bool
    public var readOnly: Bool
    public var cacheSizeMB: UInt32
    public var pageSize: UInt32
    public var enableVectors: Bool
    public var vectorDimensions: UInt16
    public var enableWAL: Bool
    public var enableAdjacencyCache: Bool
    public var lock: Bool
    public var syncMode: SyncMode
    public var fullFsync: Bool?
    public var vectorMetric: VectorMetric
    public var vectorM: UInt16
    public var vectorEfConstruction: UInt16
    public var changefeedRetention: ChangefeedRetention
    public var encryptionKey: String?

    public init(
        create: Bool = false,
        readOnly: Bool = false,
        cacheSizeMB: UInt32 = 100,
        pageSize: UInt32 = 4096,
        enableVectors: Bool = false,
        vectorDimensions: UInt16 = 128,
        enableWAL: Bool = true,
        enableAdjacencyCache: Bool = false,
        lock: Bool = true,
        syncMode: SyncMode = .default,
        fullFsync: Bool? = nil,
        vectorMetric: VectorMetric = .default,
        vectorM: UInt16 = 0,
        vectorEfConstruction: UInt16 = 0,
        changefeedRetention: ChangefeedRetention = .default,
        encryptionKey: String? = nil
    ) {
        self.create = create
        self.readOnly = readOnly
        self.cacheSizeMB = cacheSizeMB
        self.pageSize = pageSize
        self.enableVectors = enableVectors
        self.vectorDimensions = vectorDimensions
        self.enableWAL = enableWAL
        self.enableAdjacencyCache = enableAdjacencyCache
        self.lock = lock
        self.syncMode = syncMode
        self.fullFsync = fullFsync
        self.vectorMetric = vectorMetric
        self.vectorM = vectorM
        self.vectorEfConstruction = vectorEfConstruction
        self.changefeedRetention = changefeedRetention
        self.encryptionKey = encryptionKey
    }
}

/// A hydrated graph node.
public struct Node: Sendable, Equatable {
    public let id: NodeID
    public var labels: [String]
    public var properties: [String: PropertyValue]

    public init(id: NodeID, labels: [String] = [], properties: [String: PropertyValue] = [:]) {
        self.id = id
        self.labels = labels
        self.properties = properties
    }
}

/// A hydrated graph relationship.
public struct Edge: Sendable, Equatable {
    public let id: EdgeID
    public let sourceID: NodeID
    public let targetID: NodeID
    public let type: String
    public var properties: [String: PropertyValue]

    public init(
        id: EdgeID,
        sourceID: NodeID,
        targetID: NodeID,
        type: String,
        properties: [String: PropertyValue] = [:]
    ) {
        self.id = id
        self.sourceID = sourceID
        self.targetID = targetID
        self.type = type
        self.properties = properties
    }
}

/// Specification for creating a labeled, property-bearing node inside `Transaction.batchInsertNodes(_:)`.
public struct NodeSpec: Sendable, Equatable {
    public var labels: [String]
    public var properties: [String: PropertyValue]

    public init(labels: [String] = [], properties: [String: PropertyValue] = [:]) {
        self.labels = labels
        self.properties = properties
    }
}

public typealias BatchNodeSpec = NodeSpec

/// Specification for creating a typed, property-bearing relationship inside `Transaction.batchInsertEdges(_:)`.
public struct EdgeSpec: Sendable, Equatable {
    public var sourceID: NodeID
    public var targetID: NodeID
    public var type: String
    public var properties: [String: PropertyValue]

    public init(
        from sourceID: NodeID,
        to targetID: NodeID,
        type: String,
        properties: [String: PropertyValue] = [:]
    ) {
        self.sourceID = sourceID
        self.targetID = targetID
        self.type = type
        self.properties = properties
    }
}

public typealias BatchEdgeSpec = EdgeSpec

/// Result returned by `Transaction.upsertNodeByKey`.
public struct UpsertNodeResult: Sendable, Equatable {
    public let nodeID: NodeID
    public let created: Bool

    public init(nodeID: NodeID, created: Bool) {
        self.nodeID = nodeID
        self.created = created
    }
}

/// Options for SQL:2011 functional temporal relationship supersession (`Transaction.assertTemporalEdge`).
public struct TemporalEdgeOptions: Sendable, Equatable {
    public var sourceID: NodeID
    public var targetID: NodeID
    public var type: String
    public var validFromMilliseconds: Int64
    public var properties: [String: PropertyValue]
    public var supersedeActive: Bool
    public var coalesceSameTarget: Bool
    public var validFromKey: String
    public var validToKey: String

    public init(
        from sourceID: NodeID,
        to targetID: NodeID,
        type: String,
        validFromMilliseconds: Int64,
        properties: [String: PropertyValue] = [:],
        supersedeActive: Bool = true,
        coalesceSameTarget: Bool = true,
        validFromKey: String = "valid_from",
        validToKey: String = "valid_to"
    ) {
        self.sourceID = sourceID
        self.targetID = targetID
        self.type = type
        self.validFromMilliseconds = validFromMilliseconds
        self.properties = properties
        self.supersedeActive = supersedeActive
        self.coalesceSameTarget = coalesceSameTarget
        self.validFromKey = validFromKey
        self.validToKey = validToKey
    }
}

/// Result returned by `Transaction.assertTemporalEdge`.
public struct TemporalEdgeResult: Sendable, Equatable {
    public let edgeID: EdgeID
    public let supersededCount: UInt32

    public init(edgeID: EdgeID, supersededCount: UInt32) {
        self.edgeID = edgeID
        self.supersededCount = supersededCount
    }
}

/// Deletion mode for transitive provenance closure invalidation (`Transaction.forgetClosure`).
public enum ForgetMode: UInt32, Sendable, Equatable {
    case hardDelete = 0
    case tombstone = 1
}

/// Options for transitive provenance cascade invalidation (`Transaction.forgetClosure`).
public struct ForgetClosureOptions: Sendable, Equatable {
    public var mode: ForgetMode
    public var childEdgeTypes: [String]?
    public var provenanceEdgeTypes: [String]?
    public var preserveProperty: String?
    public var removeLabels: [String]
    public var timestampMilliseconds: Int64?

    public init(
        mode: ForgetMode = .tombstone,
        childEdgeTypes: [String]? = nil,
        provenanceEdgeTypes: [String]? = nil,
        preserveProperty: String? = nil,
        removeLabels: [String] = [],
        timestampMilliseconds: Int64? = nil
    ) {
        self.mode = mode
        self.childEdgeTypes = childEdgeTypes
        self.provenanceEdgeTypes = provenanceEdgeTypes
        self.preserveProperty = preserveProperty
        self.removeLabels = removeLabels
        self.timestampMilliseconds = timestampMilliseconds
    }
}

/// Summary statistics returned by `Transaction.forgetClosure`.
public struct ForgetClosureStats: Sendable, Equatable {
    public let rootsProcessed: UInt32
    public let derivedAffected: UInt32

    public init(rootsProcessed: UInt32, derivedAffected: UInt32) {
        self.rootsProcessed = rootsProcessed
        self.derivedAffected = derivedAffected
    }
}

/// Metadata and active hardware execution backend for a local GGUF embedding model.
public struct LocalEmbedModelInfo: Sendable, Equatable {
    public let dimensions: UInt32
    public let backend: String
    public let path: String

    public init(dimensions: UInt32, backend: String, path: String) {
        self.dimensions = dimensions
        self.backend = backend
        self.path = path
    }
}

/// Materialized result of a Cypher query.
public struct QueryResult: Sendable, Equatable, Sequence {
    public let columns: [String]
    public let rows: [[String: PropertyValue]]

    public init(columns: [String], rows: [[String: PropertyValue]]) {
        self.columns = columns
        self.rows = rows
    }

    public var count: Int { rows.count }
    public var isEmpty: Bool { rows.isEmpty }

    public func makeIterator() -> IndexingIterator<[[String: PropertyValue]]> {
        rows.makeIterator()
    }
}

/// Vector k-NN search hit.
public struct VectorSearchResult: Sendable, Equatable {
    public let nodeID: NodeID
    public let distance: Float
}

/// Full-text BM25 / fuzzy search hit.
public struct FTSSearchResult: Sendable, Equatable {
    public let nodeID: NodeID
    public let score: Float
}

/// Durable stream record.
public struct StreamRecord: Sendable, Equatable {
    public let sequence: UInt64
    public let kind: String
    public let payload: PropertyValue
}

/// Changefeed retention and sequence window status.
public struct ChangefeedStatus: Sendable, Equatable {
    public let retention: String
    public let oldestSequence: UInt64?
    public let lastSequence: UInt64
}

/// WAL checkpoint mode.
public enum CheckpointMode: Int32, Sendable, Equatable {
    case passive = 0
    case full = 1
    case truncate = 2
}

/// WAL checkpoint execution statistics.
public struct CheckpointStats: Sendable, Equatable {
    public let pagesFlushed: UInt32
    public let durationNanoseconds: UInt64
    public let checkpointLSN: UInt64
    public let walTruncated: Bool
}

/// Online hot backup execution statistics.
public struct BackupStats: Sendable, Equatable {
    public let bytesCopied: UInt64
    public let pagesCopied: UInt32
    public let pagesFlushed: UInt32
    public let durationNanoseconds: UInt64
}

/// Summary of mutations applied by `Database.mergeFork(_:)` or reported by `Database.diff(from:)`.
public struct MergeStats: Codable, Sendable, Equatable {
    public let nodesAdded: UInt64
    public let nodesModified: UInt64
    public let nodesDeleted: UInt64
    public let edgesAdded: UInt64
    public let edgesModified: UInt64
    public let edgesDeleted: UInt64

    enum CodingKeys: String, CodingKey {
        case nodesAdded = "nodes_added"
        case nodesModified = "nodes_modified"
        case nodesDeleted = "nodes_deleted"
        case edgesAdded = "edges_added"
        case edgesModified = "edges_modified"
        case edgesDeleted = "edges_deleted"
    }
}

/// Structured graph delta between a branch/fork database and a base database.
public struct GraphDiff: Sendable, Equatable {
    public let isEmpty: Bool
    public let summary: MergeStats
    public let raw: [String: PropertyValue]
}

/// Seed node with optional personalization weight for Personalized PageRank.
public struct PPRSeed: Sendable, Equatable {
    public let nodeID: NodeID
    public let weight: Double

    public init(nodeID: NodeID, weight: Double = 1.0) {
        self.nodeID = nodeID
        self.weight = weight
    }
}

/// Options for Forward-Push Local Personalized PageRank.
public struct PPROptions: Sendable, Equatable {
    public var damping: Double
    public var epsilon: Double
    public var maxHops: UInt16
    public var maxResults: UInt32
    public var penalizeHubs: Bool

    public init(
        damping: Double = 0.85,
        epsilon: Double = 1e-4,
        maxHops: UInt16 = 3,
        maxResults: UInt32 = 50,
        penalizeHubs: Bool = false
    ) {
        self.damping = damping
        self.epsilon = epsilon
        self.maxHops = maxHops
        self.maxResults = maxResults
        self.penalizeHubs = penalizeHubs
    }
}

/// Ranked node produced by Forward-Push Local Personalized PageRank.
public struct PPRNode: Sendable, Equatable {
    public let nodeID: NodeID
    public let score: Double
    public let hop: UInt16
    public let isSeed: Bool
}

/// Options for one-call hybrid BM25 + HNSW Vector + RRF + Local PPR GraphRAG context retrieval.
public struct ContextOptions: Sendable, Equatable {
    public var query: String?
    public var queryVector: [Float]?
    public var seeds: [NodeID]
    public var ftsLabel: String?
    public var ftsProperty: String?
    public var vectorLabel: String?
    public var vectorProperty: String?
    public var useHashEmbed: Bool
    public var useLocalEmbed: Bool
    public var embedModel: String?
    public var useLocalRerank: Bool
    public var rerankModel: String?
    public var rerankProperty: String?
    public var damping: Double
    public var epsilon: Double
    public var maxHops: UInt16
    public var maxNodes: UInt32
    public var maxTokens: UInt32
    public var penalizeHubs: Bool
    public var activeOnly: Bool
    public var asOfMilliseconds: Int64?
    public var recencyHalfLifeMilliseconds: UInt64
    public var referenceTimeMilliseconds: Int64?
    public var recencyProperty: String?
    public var importanceProperty: String?
    public var importanceWeight: Double
    public var windowStartMilliseconds: Int64?
    public var windowEndMilliseconds: Int64?
    public var windowStrict: Bool
    public var filterProperty: String?
    public var filterValue: PropertyValue?

    public init(
        query: String? = nil,
        queryVector: [Float]? = nil,
        seeds: [NodeID] = [],
        ftsLabel: String? = nil,
        ftsProperty: String? = nil,
        vectorLabel: String? = nil,
        vectorProperty: String? = nil,
        useHashEmbed: Bool = false,
        useLocalEmbed: Bool = false,
        embedModel: String? = nil,
        useLocalRerank: Bool = false,
        rerankModel: String? = nil,
        rerankProperty: String? = nil,
        damping: Double = 0.85,
        epsilon: Double = 1e-4,
        maxHops: UInt16 = 2,
        maxNodes: UInt32 = 25,
        maxTokens: UInt32 = 2000,
        penalizeHubs: Bool = true,
        activeOnly: Bool = false,
        asOfMilliseconds: Int64? = nil,
        recencyHalfLifeMilliseconds: UInt64 = 0,
        referenceTimeMilliseconds: Int64? = nil,
        recencyProperty: String? = nil,
        importanceProperty: String? = nil,
        importanceWeight: Double = 0.0,
        windowStartMilliseconds: Int64? = nil,
        windowEndMilliseconds: Int64? = nil,
        windowStrict: Bool = false,
        filterProperty: String? = nil,
        filterValue: PropertyValue? = nil
    ) {
        self.query = query
        self.queryVector = queryVector
        self.seeds = seeds
        self.ftsLabel = ftsLabel
        self.ftsProperty = ftsProperty
        self.vectorLabel = vectorLabel
        self.vectorProperty = vectorProperty
        self.useHashEmbed = useHashEmbed
        self.useLocalEmbed = useLocalEmbed
        self.embedModel = embedModel
        self.useLocalRerank = useLocalRerank
        self.rerankModel = rerankModel
        self.rerankProperty = rerankProperty
        self.damping = damping
        self.epsilon = epsilon
        self.maxHops = maxHops
        self.maxNodes = maxNodes
        self.maxTokens = maxTokens
        self.penalizeHubs = penalizeHubs
        self.activeOnly = activeOnly
        self.asOfMilliseconds = asOfMilliseconds
        self.recencyHalfLifeMilliseconds = recencyHalfLifeMilliseconds
        self.referenceTimeMilliseconds = referenceTimeMilliseconds
        self.recencyProperty = recencyProperty
        self.importanceProperty = importanceProperty
        self.importanceWeight = importanceWeight
        self.windowStartMilliseconds = windowStartMilliseconds
        self.windowEndMilliseconds = windowEndMilliseconds
        self.windowStrict = windowStrict
        self.filterProperty = filterProperty
        self.filterValue = filterValue
    }
}

/// Resolution tier matched by `Database.resolveEntity` / `Transaction.resolveEntity`.
public enum EntityMatchKind: UInt32, Sendable, Equatable {
    case none = 0
    case exact = 1
    case alias = 2
    case fuzzy = 3
    case semantic = 4
    case created = 5
}

/// Options for 4-tier lexical and semantic entity resolution.
public struct ResolveEntityOptions: Sendable, Equatable {
    public var nameProperty: String
    public var aliasesProperty: String?
    public var vectorProperty: String?
    public var queryVector: [Float]?
    public var maxEditDistance: UInt32
    public var maxVectorDistance: Float
    public var disableFuzzy: Bool
    public var useHashEmbed: Bool
    public var useLocalEmbed: Bool
    public var embedModel: String?
    public var createIfMissing: Bool?
    public var recordAlias: Bool?

    public init(
        nameProperty: String = "name",
        aliasesProperty: String? = "aliases",
        vectorProperty: String? = nil,
        queryVector: [Float]? = nil,
        maxEditDistance: UInt32 = 2,
        maxVectorDistance: Float = 0.15,
        disableFuzzy: Bool = false,
        useHashEmbed: Bool = false,
        useLocalEmbed: Bool = false,
        embedModel: String? = nil,
        createIfMissing: Bool? = nil,
        recordAlias: Bool? = nil
    ) {
        self.nameProperty = nameProperty
        self.aliasesProperty = aliasesProperty
        self.vectorProperty = vectorProperty
        self.queryVector = queryVector
        self.maxEditDistance = maxEditDistance
        self.maxVectorDistance = maxVectorDistance
        self.disableFuzzy = disableFuzzy
        self.useHashEmbed = useHashEmbed
        self.useLocalEmbed = useLocalEmbed
        self.embedModel = embedModel
        self.createIfMissing = createIfMissing
        self.recordAlias = recordAlias
    }
}

/// Result returned by `Database.resolveEntity` / `Transaction.resolveEntity`.
public struct ResolveEntityResult: Sendable, Equatable {
    public let found: Bool
    public let created: Bool
    public let nodeID: NodeID
    public let matchKind: EntityMatchKind
    public let confidence: Double

    public init(
        found: Bool,
        created: Bool,
        nodeID: NodeID,
        matchKind: EntityMatchKind,
        confidence: Double
    ) {
        self.found = found
        self.created = created
        self.nodeID = nodeID
        self.matchKind = matchKind
        self.confidence = confidence
    }
}

/// Hydrated entity returned inside a GraphRAG `ContextResult`.
public struct ContextNode: Sendable, Equatable {
    public let id: NodeID
    public let score: Double
    public let hop: UInt16
    public let isSeed: Bool
    public let labels: [String]
    public let properties: [String: PropertyValue]
}

/// Induced connecting relationship returned inside a GraphRAG `ContextResult`.
public struct ContextEdge: Sendable, Equatable {
    public let id: EdgeID
    public let sourceID: NodeID
    public let targetID: NodeID
    public let type: String
    public let properties: [String: PropertyValue]
}

/// Token-budgeted GraphRAG subgraph context.
public struct ContextResult: Sendable, Equatable {
    public let nodes: [ContextNode]
    public let edges: [ContextEdge]
    public let text: String
    public let estimatedTokens: UInt32
    public let truncated: Bool
}

/// Options for incremental directory, codebase, and Markdown/Obsidian graph indexing (`Database.indexDirectory`).
public struct IndexOptions: Sendable, Equatable {
    public var maxFileBytes: Int
    public var chunkMaxChars: Int
    public var embedModel: String?
    public var hashEmbedDimensions: UInt16
    public var pruneDeleted: Bool
    public var respectGitignore: Bool
    public var useHashEmbed: Bool
    public var useLocalEmbed: Bool

    public init(
        maxFileBytes: Int = 0,
        chunkMaxChars: Int = 0,
        embedModel: String? = nil,
        hashEmbedDimensions: UInt16 = 0,
        pruneDeleted: Bool = true,
        respectGitignore: Bool = true,
        useHashEmbed: Bool = false,
        useLocalEmbed: Bool = false
    ) {
        self.maxFileBytes = maxFileBytes
        self.chunkMaxChars = chunkMaxChars
        self.embedModel = embedModel
        self.hashEmbedDimensions = hashEmbedDimensions
        self.pruneDeleted = pruneDeleted
        self.respectGitignore = respectGitignore
        self.useHashEmbed = useHashEmbed
        self.useLocalEmbed = useLocalEmbed
    }
}

/// Statistics returned by `Database.indexDirectory`.
public struct IndexStats: Sendable, Equatable {
    public let filesScanned: UInt64
    public let filesAdded: UInt64
    public let filesUpdated: UInt64
    public let filesUnchanged: UInt64
    public let filesDeleted: UInt64
    public let filesSkipped: UInt64
    public let sectionsCreated: UInt64
    public let symbolsCreated: UInt64
    public let linksCreated: UInt64
    public let embeddingsComputed: UInt64
    public let durationNanoseconds: UInt64
}

/// Options for multi-level Leiden community hierarchy materialization (`Database.refreshHierarchy`).
public struct HierarchyOptions: Sendable, Equatable {
    public var levels: UInt8
    public var baseResolution: Double
    public var resolutionScale: Double
    public var label: String?
    public var relationshipType: String?
    public var summaryMaxEntities: UInt32
    public var incremental: Bool

    public init(
        levels: UInt8 = 2,
        baseResolution: Double = 1.0,
        resolutionScale: Double = 0.35,
        label: String? = nil,
        relationshipType: String? = nil,
        summaryMaxEntities: UInt32 = 8,
        incremental: Bool = true
    ) {
        self.levels = levels
        self.baseResolution = baseResolution
        self.resolutionScale = resolutionScale
        self.label = label
        self.relationshipType = relationshipType
        self.summaryMaxEntities = summaryMaxEntities
        self.incremental = incremental
    }
}

/// Summary statistics returned by `Database.refreshHierarchy`.
public struct HierarchyStats: Sendable, Equatable {
    public let levelsBuilt: UInt32
    public let communitiesCreated: UInt32
    public let communitiesUpdated: UInt32
    public let communitiesUnchanged: UInt32
    public let communitiesRemoved: UInt32
    public let modularity: Double

    public init(
        levelsBuilt: UInt32,
        communitiesCreated: UInt32,
        communitiesUpdated: UInt32,
        communitiesUnchanged: UInt32,
        communitiesRemoved: UInt32,
        modularity: Double
    ) {
        self.levelsBuilt = levelsBuilt
        self.communitiesCreated = communitiesCreated
        self.communitiesUpdated = communitiesUpdated
        self.communitiesUnchanged = communitiesUnchanged
        self.communitiesRemoved = communitiesRemoved
        self.modularity = modularity
    }
}

/// Verified metadata of an `LSD1` binary snapshot delta (`Database.snapshotInspectDelta`).
public struct SnapshotDeltaInfo: Sendable, Equatable {
    public let isEncrypted: Bool
    public let isBootstrap: Bool
    public let headerSize: UInt32
    public let blockSize: UInt32
    public let baseBlocks: UInt32
    public let targetBlocks: UInt32
    public let changedBlocks: UInt32
    public let unchangedBlocks: UInt32
    public let databaseIDHex: String
    public let deltaBytes: UInt64
    public let targetFileBytes: UInt64
    public let expectedTargetCRC32C: UInt32
    public let deltaCRC32C: UInt32
    public let savingsRatio: Double

    public init(
        isEncrypted: Bool,
        isBootstrap: Bool,
        headerSize: UInt32,
        blockSize: UInt32,
        baseBlocks: UInt32,
        targetBlocks: UInt32,
        changedBlocks: UInt32,
        unchangedBlocks: UInt32,
        databaseIDHex: String,
        deltaBytes: UInt64,
        targetFileBytes: UInt64,
        expectedTargetCRC32C: UInt32,
        deltaCRC32C: UInt32,
        savingsRatio: Double
    ) {
        self.isEncrypted = isEncrypted
        self.isBootstrap = isBootstrap
        self.headerSize = headerSize
        self.blockSize = blockSize
        self.baseBlocks = baseBlocks
        self.targetBlocks = targetBlocks
        self.changedBlocks = changedBlocks
        self.unchangedBlocks = unchangedBlocks
        self.databaseIDHex = databaseIDHex
        self.deltaBytes = deltaBytes
        self.targetFileBytes = targetFileBytes
        self.expectedTargetCRC32C = expectedTargetCRC32C
        self.deltaCRC32C = deltaCRC32C
        self.savingsRatio = savingsRatio
    }
}

/// Microsecond latency histogram summary inside `DatabaseMetrics`.
public struct LatencyHistogramMetrics: Codable, Sendable, Equatable {
    public let count: UInt64
    public let sumUs: Double
    public let avgUs: Double
    public let p50Us: Double
    public let p95Us: Double
    public let p99Us: Double
    public let maxUs: Double

    enum CodingKeys: String, CodingKey {
        case count
        case sumUs = "sum_us"
        case avgUs = "avg_us"
        case p50Us = "p50_us"
        case p95Us = "p95_us"
        case p99Us = "p99_us"
        case maxUs = "max_us"
    }
}

/// Entry captured in the bounded Slow-Query Flight Recorder.
public struct SlowQueryEntry: Codable, Sendable, Equatable {
    public let id: UInt64
    public let timestampMs: Int64
    public let durationUs: Double
    public let rowsReturned: UInt64
    public let cacheHit: Bool
    public let writes: Bool
    public let failed: Bool
    public let errorStage: String
    public let cypher: String

    enum CodingKeys: String, CodingKey {
        case id
        case timestampMs = "timestamp_ms"
        case durationUs = "duration_us"
        case rowsReturned = "rows_returned"
        case cacheHit = "cache_hit"
        case writes
        case failed
        case errorStage = "error_stage"
        case cypher
    }
}

/// Durable stream consumer lag entry inside `DatabaseMetrics`.
public struct StreamConsumerLag: Codable, Sendable, Equatable {
    public let stream: String
    public let consumer: String
    public let offset: UInt64
    public let lastSequence: UInt64
    public let lag: UInt64

    enum CodingKeys: String, CodingKey {
        case stream
        case consumer
        case offset
        case lastSequence = "last_sequence"
        case lag
    }
}

/// Structured observability snapshot returned by `Database.metrics()`.
public struct DatabaseMetrics: Codable, Sendable, Equatable {
    public struct GraphMetrics: Codable, Sendable, Equatable {
        public let nodes: UInt64
        public let edges: UInt64
    }

    public struct QueryMetrics: Codable, Sendable, Equatable {
        public let total: UInt64
        public let readTotal: UInt64
        public let writeTotal: UInt64
        public let failedTotal: UInt64
        public let preparedTotal: UInt64
        public let slowTotal: UInt64
        public let slowThresholdUs: UInt64
        public let cacheEntries: UInt32
        public let cacheHitsTotal: UInt64
        public let cacheMissesTotal: UInt64
        public let vectorIndexes: UInt64
        public let vectorSearchesTotal: UInt64
        public let ftsSearchesTotal: UInt64
        public let pprRunsTotal: UInt64
        public let contextRetrievalsTotal: UInt64

        enum CodingKeys: String, CodingKey {
            case total
            case readTotal = "read_total"
            case writeTotal = "write_total"
            case failedTotal = "failed_total"
            case preparedTotal = "prepared_total"
            case slowTotal = "slow_total"
            case slowThresholdUs = "slow_threshold_us"
            case cacheEntries = "cache_entries"
            case cacheHitsTotal = "cache_hits_total"
            case cacheMissesTotal = "cache_misses_total"
            case vectorIndexes = "vector_indexes"
            case vectorSearchesTotal = "vector_searches_total"
            case ftsSearchesTotal = "fts_searches_total"
            case pprRunsTotal = "ppr_runs_total"
            case contextRetrievalsTotal = "context_retrievals_total"
        }
    }

    public struct Latencies: Codable, Sendable, Equatable {
        public let query: LatencyHistogramMetrics
        public let commit: LatencyHistogramMetrics
        public let checkpoint: LatencyHistogramMetrics
        public let vectorSearch: LatencyHistogramMetrics
        public let ftsSearch: LatencyHistogramMetrics
        public let ppr: LatencyHistogramMetrics
        public let contextRetrieval: LatencyHistogramMetrics

        enum CodingKeys: String, CodingKey {
            case query
            case commit
            case checkpoint
            case vectorSearch = "vector_search"
            case ftsSearch = "fts_search"
            case ppr
            case contextRetrieval = "context_retrieval"
        }
    }

    public struct StreamsMetrics: Codable, Sendable, Equatable {
        public let changefeedRetention: String
        public let changefeedOldestSequence: UInt64
        public let changefeedLastSequence: UInt64
        public let consumers: [StreamConsumerLag]

        enum CodingKeys: String, CodingKey {
            case changefeedRetention = "changefeed_retention"
            case changefeedOldestSequence = "changefeed_oldest_sequence"
            case changefeedLastSequence = "changefeed_last_sequence"
            case consumers
        }
    }

    public let version: String
    public let path: String
    public let readOnly: Bool
    public let uptimeMs: UInt64
    public let timestampMs: Int64
    public let graph: GraphMetrics
    public let storage: [String: Double]
    public let bufferPool: [String: Double]
    public let queries: QueryMetrics
    public let latencies: Latencies
    public let streams: StreamsMetrics
    public let slowQueries: [SlowQueryEntry]

    enum CodingKeys: String, CodingKey {
        case version
        case path
        case readOnly = "read_only"
        case uptimeMs = "uptime_ms"
        case timestampMs = "timestamp_ms"
        case graph
        case storage
        case bufferPool = "buffer_pool"
        case queries
        case latencies
        case streams
        case slowQueries = "slow_queries"
    }
}

/// Tokenization, Porter stemming, identifier splitting, and 3-byte trigram options
/// when declaring a full-text search index.
public struct FTSIndexOptions: Sendable, Equatable {
    /// Enable Porter stemming (default: `true`).
    public var stemming: Bool
    /// Split `snake_case`, `camelCase`, `ACRONYMWord`, and multi-letter/digit tokens (default: `true`).
    public var splitIdentifiers: Bool
    /// Index 3-byte positionless substring trigrams + plain-term fallback (default: `false`).
    public var trigrams: Bool
    /// Filter common English stop words (default: `true`).
    public var stopWords: Bool
    /// Fold Latin accents, e.g. `café` -> `cafe` (default: `true`).
    public var removeAccents: Bool

    public init(
        stemming: Bool = true,
        splitIdentifiers: Bool = true,
        trigrams: Bool = false,
        stopWords: Bool = true,
        removeAccents: Bool = true
    ) {
        self.stemming = stemming
        self.splitIdentifiers = splitIdentifiers
        self.trigrams = trigrams
        self.stopWords = stopWords
        self.removeAccents = removeAccents
    }

    /// Default analyzer profile (Porter stemming + `snake_case`/`camelCase` sub-tokens).
    public static let `default` = FTSIndexOptions()

    /// Code-search preset enabling 3-byte substring trigrams alongside identifier sub-tokens and stemming.
    public static let code = FTSIndexOptions(trigrams: true)
}
