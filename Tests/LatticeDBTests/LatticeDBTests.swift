import Foundation
import Testing
@testable import LatticeDB

@Suite("LatticeDB Swift Client Suite")
struct LatticeDBTests {
    @Test("CRUD, Cypher packed queries, nested properties, and serialization round-trip")
    func crudCypherAndSerialize() throws {
        #expect(Database.version == "0.21.0")
        let db = try Database.inMemory()
        defer { try? db.close() }

        let (aliceID, bobID) = try db.write { txn -> (NodeID, NodeID) in
            let alice = try txn.createNode(
                labels: ["Person", "Researcher"],
                properties: [
                    "name": "Alice",
                    "age": 32,
                    "tags": ["graph", "rag"],
                    "meta": ["team": "core"],
                ]
            )
            let bob = try txn.createNode(
                labels: ["Person"],
                properties: ["name": "Bob", "age": 29]
            )
            _ = try txn.createEdge(
                from: alice.id,
                to: bob.id,
                type: "COLLABORATES_WITH",
                properties: ["since": 2024]
            )
            return (alice.id, bob.id)
        }

        let fetched = try db.read { txn in
            try txn.getNode(id: aliceID)
        }
        #expect(fetched?.properties["name"] == .string("Alice"))
        #expect(fetched?.labels.contains("Researcher") == true)

        let res = try db.query(
            "MATCH (a:Person)-[r:COLLABORATES_WITH]->(b:Person) WHERE a.age > $minAge RETURN a.name AS src, b.name AS dst, r.since AS since",
            parameters: ["minAge": 30]
        )
        #expect(res.count == 1)
        #expect(res.rows[0]["src"] == .string("Alice"))
        #expect(res.rows[0]["dst"] == .string("Bob"))
        #expect(res.rows[0]["since"] == .int(2024))
        #expect(bobID > aliceID)

        // Serialize -> Deserialize round-trip
        let snapshotBytes = try db.serialize()
        #expect(!snapshotBytes.isEmpty)
        let copyDB = try Database.deserialize(snapshotBytes)
        defer { try? copyDB.close() }
        let checkRes = try copyDB.query("MATCH (p:Person) RETURN count(p) AS c")
        #expect(checkRes.rows[0]["c"] == .int(2))
    }

    @Test("BM25 FTS, scoped HNSW vector search, Personalized PageRank, and GraphRAG retrieveContext")
    func ftsVectorPprAndGraphRAG() throws {
        let db = try Database.inMemory()
        defer { try? db.close() }

        try db.createNodeFTSIndex(label: "Paper", property: "body")
        let pipeline = try AutoEmbedder(
            database: db,
            label: "Paper",
            sourceProperties: ["title", "body"],
            vectorProperty: "vec",
            dimensions: 64
        )

        let (p1, p2) = try db.write { txn -> (NodeID, NodeID) in
            let a = try txn.createNode(
                labels: ["Paper"],
                properties: [
                    "title": "Forward-Push Personalized PageRank",
                    "body": "Sub-millisecond local graph spreading activation for retrieval augmented generation",
                ]
            )
            let b = try txn.createNode(
                labels: ["Paper"],
                properties: [
                    "title": "Two-Tier SQ8 HNSW Indexing",
                    "body": "Quantized scalar vectors with exact float32 reranking on B+Tree pages",
                ]
            )
            _ = try txn.createEdge(from: a.id, to: b.id, type: "CITES")
            return (a.id, b.id)
        }

        let embedded = try pipeline.syncOnce()
        #expect(embedded == 2)

        let ftsHits = try db.ftsSearch(label: "Paper", property: "body", query: "spreading activation")
        #expect(ftsHits.first?.nodeID == p1)

        let qVec = try Embedding.hashEmbed("Quantized scalar vectors float32 reranking", dimensions: 64)
        let vecHits = try db.vectorSearchIndex(label: "Paper", property: "vec", queryVector: qVec, k: 2)
        #expect(!vecHits.isEmpty)

        let pprRanked = try db.personalizedPageRank(seeds: [p1], options: PPROptions(maxHops: 2))
        #expect(pprRanked.contains(where: { $0.nodeID == p2 && $0.hop == 1 }))

        let ctx = try db.retrieveContext(
            options: ContextOptions(
                query: "spreading activation",
                useHashEmbed: true,
                maxHops: 2,
                maxNodes: 10,
                maxTokens: 1000
            )
        )
        #expect(ctx.nodes.count == 2)
        #expect(ctx.text.contains("Two-Tier SQ8 HNSW Indexing"))
    }

    @Test("Copy-on-Write fork, diff, and mergeFork with concurrent parent allocations")
    func forkDiffAndMerge() throws {
        let db = try Database.inMemory()
        defer { try? db.close() }

        try db.query(
            "CREATE (a:Topic {name: 'GraphRAG', score: 1})-[:RELATES]->(b:Topic {name: 'PPR', score: 2})"
        )

        let fork = try db.fork()
        defer { try? fork.close() }

        #expect(try fork.diff(from: db).isEmpty == true)

        // Concurrent parent mutation allocates overlapping IDs
        try db.query("CREATE (:Topic {name: 'MainOnly', score: 10})")

        // Isolated fork mutations
        try fork.query("MATCH (t:Topic {name: 'GraphRAG'}) SET t.score = 99")
        try fork.query(
            "MATCH (p:Topic {name: 'PPR'}) CREATE (p)-[:RELATES]->(:Topic {name: 'SwiftClient', score: 7})"
        )

        let delta = try fork.diff(from: db)
        #expect(delta.isEmpty == false)
        #expect(delta.summary.nodesAdded == 1)
        #expect(delta.summary.nodesModified == 1)
        #expect(delta.summary.edgesAdded == 1)

        let mergeStats = try db.mergeFork(fork)
        #expect(mergeStats.nodesAdded == 1)
        #expect(mergeStats.nodesModified == 1)
        #expect(mergeStats.edgesAdded == 1)

        let rows = try db.query("MATCH (t:Topic) RETURN t.name AS name, t.score AS score")
        var scores: [String: Int64] = [:]
        for r in rows {
            if let name = r["name"]?.stringValue, let s = r["score"]?.intValue {
                scores[name] = s
            }
        }
        #expect(scores == [
            "GraphRAG": 99,
            "PPR": 2,
            "MainOnly": 10,
            "SwiftClient": 7,
        ])
    }

    @Test("Engine observability metrics, Prometheus exporter, slow-query flight recorder, and CALL db.metrics()")
    func observabilityMetricsAndPrometheus() throws {
        let db = try Database.inMemory()
        defer { try? db.close() }

        try db.setSlowQueryThresholdMicros(0)
        try db.query("CREATE (:Agent {name: 'Atlas'})")
        let rows = try db.query("MATCH (a:Agent) RETURN a.name AS name")
        #expect(rows.count == 1)

        let snap = try db.metrics()
        #expect(snap.graph.nodes == 1)
        #expect(snap.queries.total >= 2)
        #expect(snap.latencies.query.count >= 2)
        #expect(snap.slowQueries.count >= 2)

        let prom = try db.metricsPrometheus()
        #expect(prom.contains("lattice_graph_nodes 1"))
        #expect(prom.contains("lattice_queries_total"))
        #expect(prom.contains("lattice_query_duration_seconds_bucket"))

        let proc = try db.query("CALL db.metrics() YIELD name, category, value RETURN name, category, value")
        let hasGraphNodes = proc.rows.contains { row in
            row["name"]?.stringValue == "nodes"
                && row["category"]?.stringValue == "graph"
                && row["value"]?.intValue == 1
        }
        #expect(hasGraphNodes)

        try db.clearSlowQueries()
        #expect(try db.metrics().slowQueries.isEmpty)

        try db.resetMetrics()
        #expect(try db.metrics().queries.total == 0)
    }

    @Test("File-backed persistence, WAL checkpoint, online hot backup, streams, and Cypher error diagnostics")
    func persistenceBackupStreamsAndDiagnostics() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("latticedb-swift-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let dbPath = tmpDir.appendingPathComponent("primary.ltdb").path
        let backupPath = tmpDir.appendingPathComponent("backup.ltdb").path

        do {
            let db = try Database.open(path: dbPath, options: OpenOptions(create: true))
            defer { try? db.close() }

            let seq = try db.write { txn -> UInt64 in
                _ = try txn.createNode(labels: ["Note"], properties: ["title": "Durable Swift Graph"])
                return try txn.publishStream("agent_events", payload: ["step": 1, "ok": true], kind: "trace")
            }
            #expect(seq >= 1)

            let events = try db.readStream("agent_events", afterSequence: 0, limit: 10)
            #expect(events.count == 1)
            #expect(events[0].kind == "trace")
            #expect(events[0].payload.mapValue?["step"] == .int(1))

            let ckpt = try db.checkpoint(mode: .truncate)
            #expect(ckpt.walTruncated == true)

            let backupStats = try db.backup(to: backupPath)
            #expect(backupStats.bytesCopied > 0)

            // Structured Cypher parse diagnostics
            do {
                _ = try db.query("MATC (broken")
                Issue.record("Expected malformed Cypher query to throw LatticeError.query")
            } catch let LatticeError.query(_, stage, _, _, location) {
                #expect(stage == .parse)
                #expect(location != nil)
            }
        }

        let backupDB = try Database.open(path: backupPath, options: OpenOptions(readOnly: true))
        defer { try? backupDB.close() }
        let rows = try backupDB.query("MATCH (n:Note) RETURN n.title AS title")
        #expect(rows.count == 1)
        #expect(rows.rows[0]["title"] == .string("Durable Swift Graph"))
    }
}
