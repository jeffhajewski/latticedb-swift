import CLattice
import Foundation

/// An ACID snapshot-isolated read-only or read-write transaction.
public final class Transaction {
    unowned let database: Database
    private var handle: OpaquePointer?
    public let isReadOnly: Bool

    init(database: Database, handle: OpaquePointer, isReadOnly: Bool) {
        self.database = database
        self.handle = handle
        self.isReadOnly = isReadOnly
    }

    deinit {
        if let h = handle {
            _ = lattice_rollback(h)
            handle = nil
        }
    }

    private func requireOpen() throws -> OpaquePointer {
        guard let h = handle else {
            throw LatticeError.transactionClosed
        }
        return h
    }

    /// Commit all changes made in this transaction.
    public func commit() throws {
        let h = try requireOpen()
        handle = nil
        try checkLatticeError(lattice_commit(h))
    }

    /// Roll back this transaction, discarding uncommitted mutations.
    public func rollback() throws {
        guard let h = handle else { return }
        handle = nil
        try checkLatticeError(lattice_rollback(h))
    }

    // MARK: - Nodes

    @discardableResult
    public func createNode(
        labels: [String] = [],
        properties: [String: PropertyValue] = [:]
    ) throws -> Node {
        let h = try requireOpen()
        var nodeID: lattice_node_id = 0
        if labels.count == 1 {
            try labels[0].withCString { cLabel in
                try checkLatticeError(lattice_node_create(h, cLabel, &nodeID))
            }
        } else {
            try checkLatticeError(lattice_node_create(h, nil, &nodeID))
            for lbl in labels {
                try addLabel(nodeID: nodeID, label: lbl)
            }
        }
        var storedProps: [String: PropertyValue] = [:]
        for (k, v) in properties {
            try setProperty(nodeID: nodeID, key: k, value: v)
            if v != .null {
                storedProps[k] = v
            }
        }
        return Node(id: nodeID, labels: labels, properties: storedProps)
    }

    /// Creates multiple labeled, property-bearing nodes in a single high-throughput FFI round-trip.
    @discardableResult
    public func batchInsertNodes(_ nodes: [NodeSpec]) throws -> [NodeID] {
        let h = try requireOpen()
        guard !nodes.isEmpty else { return [] }

        let arena = CValueArena()
        return try withExtendedLifetime(arena) {
            var cSpecs: [lattice_node_spec] = []
            cSpecs.reserveCapacity(nodes.count)

            for spec in nodes {
                let cLabelsPtr: UnsafePointer<UnsafePointer<CChar>?>?
                if spec.labels.isEmpty {
                    cLabelsPtr = nil
                } else {
                    let cLabelList: [UnsafePointer<CChar>?] = spec.labels.map { Optional(arena.allocCString($0)) }
                    cLabelsPtr = arena.allocBuffer(cLabelList)
                }
                let (cPropsPtr, propCount) = arena.allocPropertyEntries(spec.properties)
                cSpecs.append(
                    lattice_node_spec(
                        labels: cLabelsPtr,
                        label_count: UInt32(spec.labels.count),
                        properties: cPropsPtr,
                        property_count: propCount
                    )
                )
            }

            var outIDs = Array(repeating: lattice_node_id(0), count: nodes.count)
            var createdCount: UInt32 = 0
            let rc = cSpecs.withUnsafeBufferPointer { specsBuf in
                outIDs.withUnsafeMutableBufferPointer { idsBuf in
                    lattice_batch_insert_nodes(
                        h,
                        specsBuf.baseAddress,
                        UInt32(specsBuf.count),
                        idsBuf.baseAddress,
                        &createdCount
                    )
                }
            }
            try checkLatticeError(rc)
            return Array(outIDs.prefix(Int(createdCount)))
        }
    }

    public func nodeExists(id: NodeID) throws -> Bool {
        let h = try requireOpen()
        var exists = false
        try checkLatticeError(lattice_node_exists(h, id, &exists))
        return exists
    }

    public func getNode(id: NodeID) throws -> Node? {
        guard try nodeExists(id: id) else { return nil }
        let labels = try getLabels(nodeID: id)
        let props = try getProperties(nodeID: id)
        return Node(id: id, labels: labels, properties: props)
    }

    public func deleteNode(id: NodeID, detach: Bool = false) throws {
        let h = try requireOpen()
        if detach {
            try checkLatticeError(lattice_node_detach_delete(h, id))
        } else {
            try checkLatticeError(lattice_node_delete(h, id))
        }
    }

    public func addLabel(nodeID: NodeID, label: String) throws {
        let h = try requireOpen()
        try label.withCString { cLbl in
            try checkLatticeError(lattice_node_add_label(h, nodeID, cLbl))
        }
    }

    public func removeLabel(nodeID: NodeID, label: String) throws {
        let h = try requireOpen()
        try label.withCString { cLbl in
            try checkLatticeError(lattice_node_remove_label(h, nodeID, cLbl))
        }
    }

    public func getLabels(nodeID: NodeID) throws -> [String] {
        let h = try requireOpen()
        var labelsPtr: UnsafeMutablePointer<CChar>?
        try checkLatticeError(lattice_node_get_labels(h, nodeID, &labelsPtr))
        guard let ptr = labelsPtr else { return [] }
        defer { lattice_free_string(ptr) }
        let raw = String(cString: ptr)
        return raw.isEmpty ? [] : raw.split(separator: ",").map(String.init)
    }

    // MARK: - Properties

    public func setProperty(nodeID: NodeID, key: String, value: PropertyValue) throws {
        let h = try requireOpen()
        try key.withCString { cKey in
            try withLatticeValue(value) { valPtr in
                try checkLatticeError(lattice_node_set_property(h, nodeID, cKey, valPtr))
            }
        }
    }

    public func getProperty(nodeID: NodeID, key: String) throws -> PropertyValue? {
        let h = try requireOpen()
        var cVal = lattice_value()
        let rc = key.withCString { cKey in
            lattice_node_get_property(h, nodeID, cKey, &cVal)
        }
        if rc == LATTICE_ERROR_NOT_FOUND {
            return nil
        }
        try checkLatticeError(rc)
        defer { lattice_value_free(&cVal) }
        return decodeLatticeValue(cVal)
    }

    public func getProperties(nodeID: NodeID) throws -> [String: PropertyValue] {
        let h = try requireOpen()
        var cVal = lattice_value()
        try checkLatticeError(lattice_node_get_properties(h, nodeID, &cVal))
        defer { lattice_value_free(&cVal) }
        return decodeLatticeValue(cVal).mapValue ?? [:]
    }

    // MARK: - Vectors

    public func setVector(nodeID: NodeID, key: String = "embedding", vector: [Float]) throws {
        let h = try requireOpen()
        try key.withCString { cKey in
            try vector.withUnsafeBufferPointer { vecBuf in
                try checkLatticeError(
                    lattice_node_set_vector(h, nodeID, cKey, vecBuf.baseAddress, UInt32(vecBuf.count))
                )
            }
        }
    }

    public func getVector(nodeID: NodeID, key: String = "embedding") throws -> [Float]? {
        let h = try requireOpen()
        var vecPtr: UnsafeMutablePointer<Float>?
        var dims: UInt32 = 0
        try key.withCString { cKey in
            try checkLatticeError(lattice_node_get_vector(h, nodeID, cKey, &vecPtr, &dims))
        }
        guard let ptr = vecPtr, dims > 0 else { return nil }
        defer { lattice_free_vector(ptr, dims) }
        return Array(UnsafeBufferPointer(start: ptr, count: Int(dims)))
    }

    public func removeVector(nodeID: NodeID, key: String = "embedding") throws {
        let h = try requireOpen()
        try key.withCString { cKey in
            try checkLatticeError(lattice_node_remove_vector(h, nodeID, cKey))
        }
    }

    // MARK: - Edges

    @discardableResult
    public func createEdge(
        from sourceID: NodeID,
        to targetID: NodeID,
        type: String,
        properties: [String: PropertyValue] = [:]
    ) throws -> Edge {
        let h = try requireOpen()
        var edgeID: lattice_edge_id = 0
        try type.withCString { cType in
            try checkLatticeError(lattice_edge_create(h, sourceID, targetID, cType, &edgeID))
        }
        var storedProps: [String: PropertyValue] = [:]
        for (k, v) in properties {
            try setEdgeProperty(edgeID: edgeID, key: k, value: v)
            if v != .null {
                storedProps[k] = v
            }
        }
        return Edge(id: edgeID, sourceID: sourceID, targetID: targetID, type: type, properties: storedProps)
    }

    /// Creates multiple typed, property-bearing relationships in a single high-throughput FFI round-trip.
    @discardableResult
    public func batchInsertEdges(_ edges: [EdgeSpec]) throws -> [EdgeID] {
        let h = try requireOpen()
        guard !edges.isEmpty else { return [] }

        let arena = CValueArena()
        return try withExtendedLifetime(arena) {
            var cSpecs: [lattice_edge_spec] = []
            cSpecs.reserveCapacity(edges.count)

            for spec in edges {
                let (cPropsPtr, propCount) = arena.allocPropertyEntries(spec.properties)
                cSpecs.append(
                    lattice_edge_spec(
                        source: spec.sourceID,
                        target: spec.targetID,
                        edge_type: arena.allocCString(spec.type),
                        properties: cPropsPtr,
                        property_count: propCount
                    )
                )
            }

            var outIDs = Array(repeating: lattice_edge_id(0), count: edges.count)
            var createdCount: UInt32 = 0
            let rc = cSpecs.withUnsafeBufferPointer { specsBuf in
                outIDs.withUnsafeMutableBufferPointer { idsBuf in
                    lattice_batch_insert_edges(
                        h,
                        specsBuf.baseAddress,
                        UInt32(specsBuf.count),
                        idsBuf.baseAddress,
                        &createdCount
                    )
                }
            }
            try checkLatticeError(rc)
            return Array(outIDs.prefix(Int(createdCount)))
        }
    }

    public func deleteEdge(from sourceID: NodeID, to targetID: NodeID, type: String) throws {
        let h = try requireOpen()
        try type.withCString { cType in
            try checkLatticeError(lattice_edge_delete(h, sourceID, targetID, cType))
        }
    }

    public func setEdgeProperty(edgeID: EdgeID, key: String, value: PropertyValue) throws {
        let h = try requireOpen()
        try key.withCString { cKey in
            try withLatticeValue(value) { valPtr in
                try checkLatticeError(lattice_edge_set_property(h, edgeID, cKey, valPtr))
            }
        }
    }

    public func getEdgeProperty(edgeID: EdgeID, key: String) throws -> PropertyValue? {
        let h = try requireOpen()
        var cVal = lattice_value()
        let rc = key.withCString { cKey in
            lattice_edge_get_property(h, edgeID, cKey, &cVal)
        }
        if rc == LATTICE_ERROR_NOT_FOUND {
            return nil
        }
        try checkLatticeError(rc)
        defer { lattice_value_free(&cVal) }
        return decodeLatticeValue(cVal)
    }

    public func getEdgeProperties(edgeID: EdgeID) throws -> [String: PropertyValue] {
        let h = try requireOpen()
        var cVal = lattice_value()
        try checkLatticeError(lattice_edge_get_properties(h, edgeID, &cVal))
        defer { lattice_value_free(&cVal) }
        return decodeLatticeValue(cVal).mapValue ?? [:]
    }

    public func outgoingEdges(nodeID: NodeID) throws -> [Edge] {
        let h = try requireOpen()
        var resPtr: OpaquePointer?
        try checkLatticeError(lattice_edge_get_outgoing(h, nodeID, &resPtr))
        return try decodeEdgeResults(resPtr)
    }

    public func incomingEdges(nodeID: NodeID) throws -> [Edge] {
        let h = try requireOpen()
        var resPtr: OpaquePointer?
        try checkLatticeError(lattice_edge_get_incoming(h, nodeID, &resPtr))
        return try decodeEdgeResults(resPtr)
    }

    private func decodeEdgeResults(_ resPtr: OpaquePointer?) throws -> [Edge] {
        guard let res = resPtr else { return [] }
        defer { lattice_edge_result_free(res) }
        let count = lattice_edge_result_count(res)
        var out: [Edge] = []
        out.reserveCapacity(Int(count))
        for i in 0 ..< count {
            var eid: lattice_edge_id = 0
            var src: lattice_node_id = 0
            var tgt: lattice_node_id = 0
            var typePtr: UnsafePointer<CChar>?
            var typeLen: UInt32 = 0
            try checkLatticeError(lattice_edge_result_get_id(res, i, &eid))
            try checkLatticeError(lattice_edge_result_get(res, i, &src, &tgt, &typePtr, &typeLen))
            let typeName: String
            if let tPtr = typePtr, typeLen > 0 {
                let raw = UnsafeBufferPointer(
                    start: UnsafeRawPointer(tPtr).assumingMemoryBound(to: UInt8.self),
                    count: Int(typeLen)
                )
                typeName = String(decoding: raw, as: UTF8.self)
            } else {
                typeName = ""
            }
            let props = try getEdgeProperties(edgeID: eid)
            out.append(Edge(id: eid, sourceID: src, targetID: tgt, type: typeName, properties: props))
        }
        return out
    }

    // MARK: - Cypher Queries & Search inside Transaction

    @discardableResult
    public func query(
        _ cypher: String,
        parameters: [String: PropertyValue] = [:]
    ) throws -> QueryResult {
        let h = try requireOpen()
        let dbHandle = try database.requireHandle()
        var queryPtr: OpaquePointer?
        try cypher.withCString { cCypher in
            try checkLatticeError(lattice_query_prepare(dbHandle, cCypher, &queryPtr))
        }
        guard let q = queryPtr else {
            throw LatticeError.engine(code: .generic, message: "Failed to prepare query")
        }
        defer { lattice_query_free(q) }

        for (name, val) in parameters {
            try name.withCString { cName in
                if case let .vector(vec) = val {
                    try vec.withUnsafeBufferPointer { vecBuf in
                        try checkLatticeError(
                            lattice_query_bind_vector(q, cName, vecBuf.baseAddress, UInt32(vecBuf.count))
                        )
                    }
                } else {
                    try withLatticeValue(val) { valPtr in
                        try checkLatticeError(lattice_query_bind(q, cName, valPtr))
                    }
                }
            }
        }

        var packedPtr: OpaquePointer?
        let rc = lattice_query_execute_packed(q, h, &packedPtr)
        if rc != LATTICE_OK {
            let code = LatticeErrorCode(rawValue: rc.rawValue) ?? .generic
            let rawStage = lattice_query_last_error_stage(q)
            let stage = QueryErrorStage(rawValue: Int32(rawStage.rawValue)) ?? .none
            let msg = lattice_query_last_error_message(q).map { String(cString: $0) }
                ?? lattice_error_message(rc).map { String(cString: $0) }
                ?? "Query execution failed"
            let diag = lattice_query_last_error_code(q).map { String(cString: $0) }
            let loc: QueryErrorLocation? = lattice_query_last_error_has_location(q)
                ? QueryErrorLocation(
                    line: lattice_query_last_error_line(q),
                    column: lattice_query_last_error_column(q),
                    length: lattice_query_last_error_length(q)
                )
                : nil
            if stage == .none && diag == nil && loc == nil {
                throw LatticeError.engine(code: code, message: msg)
            }
            throw LatticeError.query(
                code: code,
                stage: stage,
                message: msg,
                diagnosticCode: diag,
                location: loc
            )
        }
        guard let packed = packedPtr else {
            return QueryResult(columns: [], rows: [])
        }
        defer { lattice_packed_result_free(packed) }
        return try decodePackedResultHandle(packed)
    }

    public func personalizedPageRank(
        seeds: [PPRSeed],
        options: PPROptions = PPROptions()
    ) throws -> [PPRNode] {
        let h = try requireOpen()
        return try runPPR(handle: h, isTxn: true, seeds: seeds, options: options)
    }

    public func retrieveContext(options: ContextOptions) throws -> ContextResult {
        let h = try requireOpen()
        return try runRetrieveContext(handle: h, isTxn: true, options: options)
    }

    /// Resolves an entity surface form across exact/folded, alias, fuzzy, and semantic vector tiers,
    /// optionally recording aliases or creating missing canonical entities inside this transaction.
    @discardableResult
    public func resolveEntity(
        label: String,
        name: String,
        options: ResolveEntityOptions = ResolveEntityOptions()
    ) throws -> ResolveEntityResult {
        let h = try requireOpen()
        return try runResolveEntity(
            txnHandle: h,
            isReadOnly: isReadOnly,
            label: label,
            name: name,
            options: options
        )
    }

    // MARK: - Durable Streams

    public func publishStream(
        _ stream: String,
        payload: PropertyValue,
        kind: String = "message"
    ) throws -> UInt64 {
        let h = try requireOpen()
        var seq: UInt64 = 0
        let streamBytes = Array(stream.utf8)
        let kindBytes = Array(kind.utf8)
        try streamBytes.withUnsafeBytes { sRaw in
            try kindBytes.withUnsafeBytes { kRaw in
                try withLatticeValue(payload) { valPtr in
                    let sPtr = sRaw.baseAddress?.assumingMemoryBound(to: CChar.self)
                    let kPtr = kindBytes.isEmpty ? nil : kRaw.baseAddress?.assumingMemoryBound(to: CChar.self)
                    try checkLatticeError(
                        lattice_stream_publish_get_sequence(
                            h,
                            sPtr,
                            streamBytes.count,
                            kPtr,
                            kindBytes.count,
                            valPtr,
                            &seq
                        )
                    )
                }
            }
        }
        return seq
    }

    public func setStreamOffset(stream: String, consumer: String, sequence: UInt64) throws {
        let h = try requireOpen()
        let sBytes = Array(stream.utf8)
        let cBytes = Array(consumer.utf8)
        try sBytes.withUnsafeBytes { sRaw in
            try cBytes.withUnsafeBytes { cRaw in
                try checkLatticeError(
                    lattice_stream_set_offset(
                        h,
                        sRaw.baseAddress?.assumingMemoryBound(to: CChar.self),
                        sBytes.count,
                        cRaw.baseAddress?.assumingMemoryBound(to: CChar.self),
                        cBytes.count,
                        sequence
                    )
                )
            }
        }
    }
}
