import Foundation

/// A single persisted conversation turn inside `LatticeChatMemory`.
public struct ChatMessage: Sendable, Equatable {
    public let nodeID: NodeID
    public let sessionID: String
    public let role: String
    public let content: String
    public let turnIndex: Int64
    public let timestampMilliseconds: Int64
    public let metadata: [String: PropertyValue]
}

/// Graph-backed multi-turn conversation memory (`:ChatSession -[:HAS_MESSAGE]-> :ChatMessage -[:NEXT_MESSAGE]-> :ChatMessage`)
/// with 4-tier entity resolution (`:MENTIONS`), Personalized PageRank GraphRAG `recall()`, and point-in-time Temporal Cypher `AS OF` queries.
public final class LatticeChatMemory: @unchecked Sendable {
    public let database: Database
    public let sessionID: String
    public let entityLabel: String

    public init(
        database: Database,
        sessionID: String = "default",
        entityLabel: String = "Entity",
        ensureIndexes: Bool = true
    ) throws {
        self.database = database
        self.sessionID = sessionID
        self.entityLabel = entityLabel

        if ensureIndexes {
            try? database.createNodePropertyIndex(label: "ChatSession", property: "session_id")
            try? database.createNodeFTSIndex(label: "ChatMessage", property: "content")
            try? database.createNodePropertyIndex(label: entityLabel, property: "name")
            try? database.createNodeFTSIndex(label: entityLabel, property: "name")
        }
    }

    @discardableResult
    public func addMessage(
        role: String,
        content: String,
        entities: [String] = [],
        timestampMilliseconds: Int64? = nil,
        metadata: [String: PropertyValue] = [:]
    ) throws -> ChatMessage {
        let nowMs = timestampMilliseconds ?? Int64(Date().timeIntervalSince1970 * 1000.0)

        let sessionRows = try database.query(
            "MERGE (s:ChatSession {session_id: $sid}) " +
                "ON CREATE SET s.valid_from = $ts " +
                "RETURN id(s) AS id",
            parameters: ["sid": .string(sessionID), "ts": .int(nowMs)]
        )
        let sessionNodeID = NodeID(bitPattern: sessionRows.rows.first?["id"]?.intValue ?? 0)

        let tailRows = try database.query(
            "MATCH (s:ChatSession {session_id: $sid})-[:HAS_MESSAGE]->(m:ChatMessage) " +
                "RETURN id(m) AS id, m.turn_index AS idx ORDER BY m.turn_index DESC LIMIT 1",
            parameters: ["sid": .string(sessionID)]
        )
        let prevMsgID = tailRows.rows.first?["id"]?.intValue.map { NodeID(bitPattern: $0) }
        let nextTurn = (tailRows.rows.first?["idx"]?.intValue ?? -1) + 1

        var props = metadata
        props["session_id"] = .string(sessionID)
        props["role"] = .string(role)
        props["content"] = .string(content)
        props["turn_index"] = .int(nextTurn)
        props["valid_from"] = .int(nowMs)
        props["created_at"] = .int(nowMs)

        let msgNodeID = try database.write { txn -> NodeID in
            let msg = try txn.createNode(labels: ["ChatMessage"], properties: props)
            _ = try txn.createEdge(
                from: sessionNodeID,
                to: msg.id,
                type: "HAS_MESSAGE",
                properties: ["valid_from": .int(nowMs)]
            )
            if let prev = prevMsgID {
                _ = try txn.createEdge(
                    from: prev,
                    to: msg.id,
                    type: "NEXT_MESSAGE",
                    properties: ["valid_from": .int(nowMs)]
                )
            }
            for ent in entities where !ent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let resolved = try txn.resolveEntity(label: entityLabel, name: ent)
                _ = try txn.createEdge(
                    from: msg.id,
                    to: resolved.nodeID,
                    type: "MENTIONS",
                    properties: ["valid_from": .int(nowMs)]
                )
            }
            return msg.id
        }

        return ChatMessage(
            nodeID: msgNodeID,
            sessionID: sessionID,
            role: role,
            content: content,
            turnIndex: nextTurn,
            timestampMilliseconds: nowMs,
            metadata: metadata
        )
    }

    @discardableResult
    public func addUserMessage(
        _ content: String,
        entities: [String] = [],
        timestampMilliseconds: Int64? = nil
    ) throws -> ChatMessage {
        try addMessage(
            role: "user",
            content: content,
            entities: entities,
            timestampMilliseconds: timestampMilliseconds
        )
    }

    @discardableResult
    public func addAssistantMessage(
        _ content: String,
        entities: [String] = [],
        timestampMilliseconds: Int64? = nil
    ) throws -> ChatMessage {
        try addMessage(
            role: "assistant",
            content: content,
            entities: entities,
            timestampMilliseconds: timestampMilliseconds
        )
    }

    /// Returns persisted messages in chronological turn order, optionally evaluated at a historical
    /// point in time via Temporal Cypher `MATCH ... AS OF`.
    public func messages(limit: Int? = nil, asOfMilliseconds: Int64? = nil) throws -> [ChatMessage] {
        let temporalClause = asOfMilliseconds != nil ? " AS OF $as_of" : ""
        var params: [String: PropertyValue] = ["sid": .string(sessionID)]
        if let asOf = asOfMilliseconds {
            params["as_of"] = .int(asOf)
        }
        let rows = try database.query(
            "MATCH (s:ChatSession {session_id: $sid})-[:HAS_MESSAGE]->(m:ChatMessage)\(temporalClause) " +
                "RETURN id(m) AS id, m.role AS role, m.content AS content, " +
                "m.turn_index AS idx, m.valid_from AS ts " +
                "ORDER BY m.turn_index ASC",
            parameters: params
        )
        let all: [ChatMessage] = rows.rows.map { r in
            ChatMessage(
                nodeID: NodeID(bitPattern: r["id"]?.intValue ?? 0),
                sessionID: sessionID,
                role: r["role"]?.stringValue ?? "user",
                content: r["content"]?.stringValue ?? "",
                turnIndex: r["idx"]?.intValue ?? 0,
                timestampMilliseconds: r["ts"]?.intValue ?? 0,
                metadata: [:]
            )
        }
        if let limit, limit > 0, all.count > limit {
            return Array(all.suffix(limit))
        }
        return all
    }

    /// Retrieves relevant past turns and linked entities via Personalized PageRank GraphRAG.
    public func recall(
        _ query: String,
        maxNodes: UInt32 = 15,
        maxTokens: UInt32 = 1500,
        asOfMilliseconds: Int64? = nil
    ) throws -> ContextResult {
        try database.retrieveContext(
            options: ContextOptions(
                query: query,
                ftsLabel: "ChatMessage",
                ftsProperty: "content",
                maxHops: 2,
                maxNodes: maxNodes,
                maxTokens: maxTokens,
                asOfMilliseconds: asOfMilliseconds
            )
        )
    }

    /// Detach-deletes all `:ChatMessage` nodes belonging to this session and returns the deleted count.
    @discardableResult
    public func clear() throws -> Int {
        let countRes = try database.query(
            "MATCH (:ChatSession {session_id: $sid})-[:HAS_MESSAGE]->(m:ChatMessage) RETURN count(m) AS c",
            parameters: ["sid": .string(sessionID)]
        )
        let total = Int(countRes.rows.first?["c"]?.intValue ?? 0)
        if total > 0 {
            _ = try database.query(
                "MATCH (:ChatSession {session_id: $sid})-[:HAS_MESSAGE]->(m:ChatMessage) DETACH DELETE m",
                parameters: ["sid": .string(sessionID)]
            )
        }
        return total
    }
}
