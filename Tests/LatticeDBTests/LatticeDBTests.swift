import Foundation
import Testing
@testable import LatticeDB

@Suite("LatticeDB Swift Client Suite")
struct LatticeDBTests {
    @Test("CRUD, Cypher packed queries, nested properties, and serialization round-trip")
    func crudCypherAndSerialize() throws {
        #expect(Database.version == "0.25.0")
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

    @Test("Batched node/edge writes, 4-tier entity resolution, and GraphRAG recency + importance")
    func batchWritesEntityResolutionAndGraphRAGV2() throws {
        let db = try Database.inMemory()
        defer { try? db.close() }

        try db.createNodePropertyIndex(label: "Entity", property: "name")
        try db.createNodeFTSIndex(label: "Entity", property: "name")
        try db.createNodeFTSIndex(label: "Memory", property: "text")

        // Read-only entity resolution probe on missing entity does not create a node
        let missing = try db.resolveEntity(
            label: "Entity",
            name: "NonExistentDB",
            options: ResolveEntityOptions(createIfMissing: false, recordAlias: false)
        )
        #expect(missing.found == false)
        #expect(missing.created == false)
        #expect(missing.matchKind == .none)

        try db.write { txn in
            let pg = try txn.resolveEntity(label: "Entity", name: "PostgreSQL")
            #expect(pg.created == true)
            #expect(pg.matchKind == .created)

            // Punctuation/case-folded exact tier
            let folded = try txn.resolveEntity(label: "Entity", name: "Postgre-SQL")
            #expect(folded.created == false)
            #expect(folded.nodeID == pg.nodeID)
            #expect(folded.matchKind == .exact)

            // Typo fuzzy tier + automatic alias recording
            let fuzzy = try txn.resolveEntity(label: "Entity", name: "PostgrSQL")
            #expect(fuzzy.created == false)
            #expect(fuzzy.nodeID == pg.nodeID)
            #expect(fuzzy.matchKind == .fuzzy)

            // Subsequent lookup hits recorded alias directly
            let aliasHit = try txn.resolveEntity(label: "Entity", name: "PostgrSQL")
            #expect(aliasHit.nodeID == pg.nodeID)
            #expect(aliasHit.matchKind == .alias)

            let lt = try txn.resolveEntity(label: "Entity", name: "LatticeDB")
            #expect(lt.created == true)

            let edgeIDs = try txn.batchInsertEdges([
                EdgeSpec(
                    from: lt.nodeID,
                    to: pg.nodeID,
                    type: "BENCHMARKED_AGAINST",
                    properties: ["speedup": 3.45, "omitted": nil]
                ),
                EdgeSpec(
                    from: pg.nodeID,
                    to: lt.nodeID,
                    type: "INSPIRES"
                ),
            ])
            #expect(edgeIDs.count == 2)
        }

        let relRows = try db.query(
            "MATCH (a:Entity)-[r:BENCHMARKED_AGAINST]->(b:Entity) RETURN a.name AS a, b.name AS b, r.speedup AS speedup"
        )
        #expect(relRows.count == 1)
        #expect(relRows.rows[0]["a"] == .string("LatticeDB"))
        #expect(relRows.rows[0]["b"] == .string("PostgreSQL"))
        #expect(abs((relRows.rows[0]["speedup"]?.doubleValue ?? 0) - 3.45) < 1e-6)

        // Batch node insert + Ebbinghaus recency decay + importance weighting in retrieveContext v2
        let dayMs: Int64 = 86_400_000
        let nowMs: Int64 = 100 * dayMs
        let memIDs = try db.write { txn in
            try txn.batchInsertNodes([
                NodeSpec(
                    labels: ["Memory"],
                    properties: [
                        "text": "Architecture decision on vector quantization",
                        "valid_from": .int(nowMs - 30 * dayMs),
                        "importance": 0.1,
                    ]
                ),
                NodeSpec(
                    labels: ["Memory"],
                    properties: [
                        "text": "Architecture decision on vector quantization two-tier SQ8",
                        "valid_from": .int(nowMs),
                        "importance": 2.5,
                    ]
                ),
            ])
        }
        #expect(memIDs.count == 2)

        let ctx = try db.retrieveContext(
            options: ContextOptions(
                query: "Architecture decision vector quantization",
                recencyHalfLifeMilliseconds: UInt64(2 * dayMs),
                referenceTimeMilliseconds: nowMs,
                importanceProperty: "importance",
                importanceWeight: 1.0
            )
        )
        #expect(ctx.nodes.count == 2)
        #expect(ctx.nodes[0].id == memIDs[1])
        #expect(ctx.nodes[0].score > ctx.nodes[1].score * 10.0)
    }

    @Test("Native GGUF BERT local embedding engine (Accelerate AMX / Metal / SIMD), LocalEmbedder, AutoEmbedder, and Cypher embed()")
    func nativeGGUFLocalEmbeddings() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("latticedb-gguf-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let ggufURL = tmpDir.appendingPathComponent("synthetic_bert.gguf")
        try Self.writeSyntheticBertGGUF(to: ggufURL)
        let ggufPath = ggufURL.path

        let info = try Embedding.localModelInfo(model: ggufPath, pullIfMissing: false)
        #expect(info.dimensions == 8)
        #expect(["apple_metal_amx", "apple_accelerate_amx", "simd_cpu"].contains(info.backend))
        #expect(URL(fileURLWithPath: info.path).standardizedFileURL == ggufURL.standardizedFileURL)

        let vHello = try Embedding.localEmbed("hello world", model: ggufPath)
        #expect(vHello.count == 8)
        let norm = sqrt(vHello.reduce(Float(0)) { $0 + $1 * $1 })
        #expect(abs(norm - 1.0) < 1e-4)

        let batch = try Embedding.localEmbedBatch(["hello world", "graph vector"], model: ggufPath)
        #expect(batch.count == 2)
        for i in 0 ..< 8 {
            #expect(abs(vHello[i] - batch[0][i]) < 1e-4)
        }
        let dotDistinct = zip(batch[0], batch[1]).reduce(Float(0)) { $0 + $1.0 * $1.1 }
        #expect(dotDistinct < 0.9999)

        // LocalEmbedder + AutoEmbedder convenience pipeline
        let localEmbedder = try LocalEmbedder(model: ggufPath, pullIfMissing: false)
        #expect(localEmbedder.dimensions == 8)

        let db = try Database.inMemory(options: OpenOptions(enableVectors: true, vectorDimensions: 8))
        defer { try? db.close() }

        let autoPipeline = try AutoEmbedder(
            database: db,
            label: "Note",
            sourceProperties: ["text"],
            localEmbedder: localEmbedder,
            vectorProperty: "vec"
        )
        let noteIDs = try db.write { txn in
            try txn.batchInsertNodes([
                NodeSpec(labels: ["Note"], properties: ["text": "hello world"]),
                NodeSpec(labels: ["Note"], properties: ["text": "graph vector"]),
            ])
        }
        #expect(try autoPipeline.syncOnce() == 2)

        let vecHits = try db.vectorSearchIndex(
            label: "Note",
            property: "vec",
            queryVector: vHello,
            k: 2
        )
        #expect(vecHits.first?.nodeID == noteIDs[0])

        // Inline Cypher embed(text, model) + HNSW <=> pushdown
        try db.query(
            "CREATE (d:Doc {title: 'hello'}) SET d.embedding = embed('hello world', $model)",
            parameters: ["model": .string(ggufPath)]
        )
        try db.query(
            "CREATE (d:Doc {title: 'graph'}) SET d.embedding = embed('graph vector', $model)",
            parameters: ["model": .string(ggufPath)]
        )
        let cypherHits = try db.query(
            "MATCH (d:Doc) WHERE d.embedding <=> embed('hello world', $model) < 0.5 RETURN d.title AS title ORDER BY d.embedding <=> embed('hello world', $model) LIMIT 1",
            parameters: ["model": .string(ggufPath)]
        )
        #expect(cypherHits.count == 1)
        #expect(cypherHits.rows[0]["title"] == .string("hello"))

        // Embedded CLI runner sanity check
        #expect(LatticeCLI.run(arguments: ["--version"]) == 0)
    }

    @Test("Native GGUF reranking, Temporal Cypher AS OF, incremental directory indexer, and LatticeChatMemory")
    func rerankTemporalIndexerAndChatMemory() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("latticedb-023-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let ggufURL = tmpDir.appendingPathComponent("synthetic_rerank.gguf")
        try Self.writeSyntheticBertGGUF(to: ggufURL)
        let ggufPath = ggufURL.path

        #expect(try Embedding.localRerank("hello world", documents: []).isEmpty)
        let scores = try Embedding.localRerank(
            "hello world",
            documents: ["hello world", "graph vector"],
            model: ggufPath
        )
        #expect(scores.count == 2)
        #expect(scores[0] > scores[1])

        // 1. Temporal Cypher MATCH ... AS OF + Cypher rerank() + retrieveContext v3 reranking
        let db = try Database.inMemory()
        defer { try? db.close() }
        try db.createNodeFTSIndex(label: "Fact", property: "text")

        try db.query(
            "CREATE (a:Person {name: 'Alice', valid_from: 1000}), " +
                "(c1:Company {name: 'OldCorp', valid_from: 500}), " +
                "(c2:Company {name: 'NewCorp', valid_from: 1500}), " +
                "(a)-[:WORKS_AT {valid_from: 1000, valid_to: 2000}]->(c1), " +
                "(a)-[:WORKS_AT {valid_from: 2000}]->(c2), " +
                "(f1:Fact {text: 'hello world', valid_from: 1000}), " +
                "(f2:Fact {text: 'graph vector', valid_from: 1000})"
        )

        let cypherRanked = try db.query(
            "MATCH (f:Fact) RETURN f.text AS t, rerank('hello world', f.text, $m) AS s ORDER BY s DESC",
            parameters: ["m": .string(ggufPath)]
        )
        #expect(cypherRanked.count == 2)
        #expect(cypherRanked.rows[0]["t"] == .string("hello world"))

        let fRows = try db.query("MATCH (f:Fact) RETURN id(f) AS id ORDER BY id")
        let seedIDs = fRows.rows.compactMap { $0["id"]?.intValue.map { NodeID(bitPattern: $0) } }
        let ctx = try db.retrieveContext(
            options: ContextOptions(
                query: "hello world",
                seeds: seedIDs,
                useLocalRerank: true,
                rerankModel: ggufPath,
                rerankProperty: "text"
            )
        )
        #expect(ctx.nodes.count == 2)
        #expect(ctx.nodes[0].properties["text"] == .string("hello world"))

        let past = try db.query(
            "MATCH (p:Person {name: 'Alice'})-[:WORKS_AT]->(c:Company) AS OF $ts RETURN c.name AS c",
            parameters: ["ts": 1500]
        )
        #expect(past.rows.map { $0["c"] } == [.string("OldCorp")])

        let current = try db.query(
            "MATCH (p:Person {name: 'Alice'})-[:WORKS_AT]->(c:Company) AS OF $ts RETURN c.name AS c",
            parameters: ["ts": 2000]
        )
        #expect(current.rows.map { $0["c"] } == [.string("NewCorp")])

        // 2. Incremental directory / codebase / Markdown graph indexer
        let repoURL = tmpDir.appendingPathComponent("repo", isDirectory: true)
        let docsURL = repoURL.appendingPathComponent("docs", isDirectory: true)
        let srcURL = repoURL.appendingPathComponent("Sources", isDirectory: true)
        try FileManager.default.createDirectory(at: docsURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: srcURL, withIntermediateDirectories: true)

        try "# Overview\nReferences `GraphEngine` and [[architecture]].\n"
            .write(to: docsURL.appendingPathComponent("overview.md"), atomically: true, encoding: .utf8)
        try "# Architecture\nPersonalized PageRank over local files.\n"
            .write(to: docsURL.appendingPathComponent("architecture.md"), atomically: true, encoding: .utf8)
        try "public struct GraphEngine {\n    public func run() {}\n}\n"
            .write(to: srcURL.appendingPathComponent("GraphEngine.swift"), atomically: true, encoding: .utf8)

        let idxDB = try Database.open(
            path: tmpDir.appendingPathComponent("indexed.ltdb").path,
            options: OpenOptions(create: true)
        )
        defer { try? idxDB.close() }

        let st1 = try idxDB.indexDirectory(
            repoURL.path,
            options: IndexOptions(hashEmbedDimensions: 64, useHashEmbed: true)
        )
        #expect(st1.filesAdded == 3)
        #expect(st1.filesUnchanged == 0)
        #expect(st1.symbolsCreated >= 1)
        #expect(st1.embeddingsComputed == st1.sectionsCreated)

        let st2 = try idxDB.indexDirectory(
            repoURL.path,
            options: IndexOptions(hashEmbedDimensions: 64, useHashEmbed: true)
        )
        #expect(st2.filesUnchanged == 3)
        #expect(st2.filesAdded == 0)

        // 3. LatticeChatMemory with temporal AS OF
        let chat = try LatticeChatMemory(database: db, sessionID: "swift-session-1")
        _ = try chat.addUserMessage(
            "Migrating from Postgre-SQL to LatticeDB.",
            entities: ["Postgre-SQL", "LatticeDB"],
            timestampMilliseconds: 1000
        )
        _ = try chat.addAssistantMessage(
            "PostgreSQL entity merged cleanly.",
            entities: ["PostgreSQL"],
            timestampMilliseconds: 2000
        )
        let allMsgs = try chat.messages()
        #expect(allMsgs.count == 2)
        let pastMsgs = try chat.messages(asOfMilliseconds: 1500)
        #expect(pastMsgs.count == 1)
        #expect(pastMsgs[0].role == "user")
        #expect(try chat.recall("Migrating").nodes.count >= 1)
        #expect(try chat.clear() == 2)
    }

    @Test("v0.24.0 encrypted vaults, keyed upsert, temporal supersession, provenance closure, filtered search, and CSR analytics")
    func v024EncryptedVaultsTemporalProvenanceFilteredSearchAndCSR() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("latticedb-024-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let vaultPath = tmpDir.appendingPathComponent("vault.ltdb").path

        // 1. XChaCha20-Poly1305 AEAD encrypted vault creation & persistence
        do {
            let vault = try Database.open(
                path: vaultPath,
                options: OpenOptions(
                    create: true,
                    enableVectors: true,
                    vectorDimensions: 4,
                    encryptionKey: "swift-vault-secret-2026"
                )
            )
            defer { try? vault.close() }

            try vault.createNodePropertyIndex(label: "Entity", property: "key")
            try vault.createNodePropertyIndex(label: "Chunk", property: "tenant")
            try vault.createNodeFTSIndex(label: "Chunk", property: "text")

            try vault.write { txn in
                // O(1) keyed upsert
                let u1 = try txn.upsertNodeByKey(
                    label: "Entity",
                    keyProperty: "key",
                    keyValue: "alice",
                    properties: ["name": "Alice", "role": "Engineer"]
                )
                #expect(u1.created == true)
                let u2 = try txn.upsertNodeByKey(
                    label: "Entity",
                    keyProperty: "key",
                    keyValue: "alice",
                    properties: ["role": "Principal Engineer"]
                )
                #expect(u2.created == false)
                #expect(u2.nodeID == u1.nodeID)

                let acme = try txn.upsertNodeByKey(
                    label: "Entity",
                    keyProperty: "key",
                    keyValue: "acme",
                    properties: ["name": "Acme"]
                )
                let beta = try txn.upsertNodeByKey(
                    label: "Entity",
                    keyProperty: "key",
                    keyValue: "beta",
                    properties: ["name": "Beta"]
                )

                // SQL:2011 temporal relationship supersession
                let e1 = try txn.assertTemporalEdge(
                    from: u1.nodeID,
                    to: acme.nodeID,
                    type: "WORKS_AT",
                    validFromMilliseconds: 1000,
                    properties: ["title": "IC"]
                )
                #expect(e1.supersededCount == 0)

                let e2 = try txn.assertTemporalEdge(
                    from: u1.nodeID,
                    to: beta.nodeID,
                    type: "WORKS_AT",
                    validFromMilliseconds: 2000,
                    properties: ["title": "Lead"]
                )
                #expect(e2.supersededCount == 1)

                // Multi-tenant chunks + hasVector probe
                let cA = try txn.createNode(
                    labels: ["Chunk"],
                    properties: ["tenant": "tenant-a", "text": "quantum resistant storage vaults", "valid_from": 1500]
                )
                let cB = try txn.createNode(
                    labels: ["Chunk"],
                    properties: ["tenant": "tenant-b", "text": "quantum resistant storage vaults", "valid_from": 2500]
                )
                #expect(try txn.hasVector(nodeID: cA.id) == false)
                try txn.setVector(nodeID: cA.id, vector: [1.0, 0.0, 0.0, 0.0])
                try txn.setVector(nodeID: cB.id, vector: [1.0, 0.0, 0.0, 0.0])
                #expect(try txn.hasVector(nodeID: cA.id) == true)

                // Provenance closure invalidation: doc -[:HAS_CHUNK]-> chunk <-[:DERIVED_FROM]- fact
                let doc = try txn.createNode(labels: ["Document"], properties: ["uri": "doc://1"])
                let chunk = try txn.createNode(labels: ["DocChunk"], properties: ["body": "raw"])
                let fact = try txn.createNode(labels: ["DerivedFact"], properties: ["claim": "derived"])
                _ = try txn.createEdge(from: doc.id, to: chunk.id, type: "HAS_CHUNK")
                _ = try txn.createEdge(from: fact.id, to: chunk.id, type: "DERIVED_FROM")

                let forgetStats = try txn.forgetClosure(
                    rootNodeIDs: [doc.id],
                    options: ForgetClosureOptions(mode: .hardDelete)
                )
                #expect(forgetStats.rootsProcessed == 1)
                #expect(forgetStats.derivedAffected == 2)
                #expect(try txn.nodeExists(id: doc.id) == false)
                #expect(try txn.nodeExists(id: chunk.id) == false)
                #expect(try txn.nodeExists(id: fact.id) == false)
            }
        }

        // Wrong key or unencrypted open must fail with corruption/auth error
        let rawBytes = try Data(contentsOf: URL(fileURLWithPath: vaultPath))
        #expect(!String(decoding: rawBytes, as: UTF8.self).contains("Principal Engineer"))
        #expect(throws: LatticeError.self) {
            _ = try Database.open(
                path: vaultPath,
                options: OpenOptions(readOnly: true, encryptionKey: "wrong-passphrase")
            )
        }

        // Reopen encrypted vault and run pre-filtered search, windowed retrieveContext v4, and CSR analytics
        let reopened = try Database.open(
            path: vaultPath,
            options: OpenOptions(readOnly: true, encryptionKey: "swift-vault-secret-2026")
        )
        defer { try? reopened.close() }

        let asOf1500 = try reopened.query(
            "MATCH (:Entity {key: 'alice'})-[:WORKS_AT]->(c:Entity) AS OF 1500 RETURN c.key AS k"
        )
        #expect(asOf1500.rows.map { $0["k"] } == [.string("acme")])

        let vecFiltered = try reopened.vectorSearchFiltered(
            queryVector: [1.0, 0.0, 0.0, 0.0],
            filterProperty: "tenant",
            filterValue: "tenant-b",
            k: 5
        )
        #expect(vecFiltered.count == 1)

        let ftsFiltered = try reopened.ftsSearchFiltered(
            label: "Chunk",
            property: "text",
            query: "quantum vaults",
            filterProperty: "tenant",
            filterValue: "tenant-a",
            limit: 5
        )
        #expect(ftsFiltered.count == 1)

        let ctxV4 = try reopened.retrieveContext(
            options: ContextOptions(
                query: "quantum vaults",
                ftsLabel: "Chunk",
                ftsProperty: "text",
                windowStartMilliseconds: 1000,
                windowEndMilliseconds: 2000,
                windowStrict: true,
                filterProperty: "tenant",
                filterValue: "tenant-a"
            )
        )
        #expect(ctxV4.nodes.count == 1)
        #expect(ctxV4.nodes[0].properties["tenant"] == .string("tenant-a"))

        // Built-in CSR graph analytics procedures
        let pr = try reopened.query("CALL algo.pageRank() YIELD nodeId, score RETURN count(nodeId) AS n")
        #expect((pr.rows[0]["n"]?.intValue ?? 0) >= 3)
        let leiden = try reopened.query("CALL algo.leiden() YIELD nodeId, communityId RETURN count(nodeId) AS n")
        #expect((leiden.rows[0]["n"]?.intValue ?? 0) >= 3)
    }

    @Test("Global GraphRAG hierarchical Leiden communities and zero-knowledge encrypted snapshot deltas")
    func communityHierarchyAndSnapshotDeltas() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("latticedb-025-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let vaultPath = tmpDir.appendingPathComponent("vault.ltdb").path
        let restoredPath = tmpDir.appendingPathComponent("vault-restored.ltdb").path
        let secret = "swift-025-zero-knowledge-delta-key-256bit!"

        let db = try Database.open(
            path: vaultPath,
            options: OpenOptions(create: true, encryptionKey: secret)
        )
        defer { try? db.close() }

        try db.createNodeFTSIndex(label: "Service", property: "description")

        try db.write { txn in
            let ids = try txn.batchInsertNodes([
                NodeSpec(labels: ["Service"], properties: ["name": "AuthService", "description": "OAuth2 login and JWT tokens"]),
                NodeSpec(labels: ["Service"], properties: ["name": "TokenValidator", "description": "Ed25519 signature verification"]),
                NodeSpec(labels: ["Service"], properties: ["name": "SessionStore", "description": "Sliding session expiry cache"]),
                NodeSpec(labels: ["Service"], properties: ["name": "PaymentGateway", "description": "Card tokenization and charges"]),
                NodeSpec(labels: ["Service"], properties: ["name": "LedgerEngine", "description": "Double-entry settlement ledger"]),
                NodeSpec(labels: ["Service"], properties: ["name": "InvoiceMailer", "description": "PDF receipts and billing webhooks"]),
            ])
            _ = try txn.batchInsertEdges([
                EdgeSpec(from: ids[0], to: ids[1], type: "CALLS"),
                EdgeSpec(from: ids[1], to: ids[2], type: "CALLS"),
                EdgeSpec(from: ids[0], to: ids[2], type: "CALLS"),
                EdgeSpec(from: ids[3], to: ids[4], type: "CALLS"),
                EdgeSpec(from: ids[4], to: ids[5], type: "CALLS"),
                EdgeSpec(from: ids[3], to: ids[5], type: "CALLS"),
            ])
        }

        let hStats1 = try db.refreshHierarchy(options: HierarchyOptions(levels: 2))
        #expect(hStats1.levelsBuilt >= 1)
        #expect(hStats1.communitiesCreated >= 2)

        let dirtyRows = try db.query("CALL algo.hierarchy.dirty() YIELD nodeId, communityKey RETURN nodeId, communityKey")
        #expect(dirtyRows.count >= 2)
        if let firstCommID = dirtyRows.rows.first?["nodeId"]?.intValue.map({ NodeID(bitPattern: $0) }) {
            try db.setCommunitySummary(
                communityNodeID: firstCommID,
                summary: "Authentication & Identity Subsystem: OAuth2 login, Ed25519 JWT verification, and session lifecycle."
            )
        }

        let globalCtx = try db.retrieveContext(
            options: ContextOptions(
                query: "Identity Subsystem JWT verification",
                maxNodes: 6,
                maxTokens: 1000
            )
        )
        #expect(globalCtx.text.contains("Global Community Themes"))
        #expect(globalCtx.text.contains("Authentication & Identity Subsystem"))

        // Export zero-knowledge LSM1 manifest from live encrypted vault and save v1 disk bytes
        let manifestV1 = try db.snapshotManifest()
        #expect(manifestV1.count >= 48)
        let v1CipherBytes = try Data(contentsOf: URL(fileURLWithPath: vaultPath))
        #expect(String(decoding: v1CipherBytes.prefix(4), as: UTF8.self) == "LENC")

        // Mutate one node and export incremental LSD1 delta
        try db.write { txn in
            _ = try txn.createNode(labels: ["Service"], properties: ["name": "FraudScorer", "description": "Real-time charge risk scoring"])
        }
        let delta = try db.snapshotDiff(baseManifest: manifestV1)
        let info = try Database.snapshotInspectDelta(delta)
        #expect(info.isEncrypted == true)
        #expect(info.isBootstrap == false)
        #expect(info.changedBlocks > 0)
        #expect(info.changedBlocks < info.targetBlocks)
        #expect(info.databaseIDHex.count == 32)

        // Apply delta in zero-knowledge mode (without secret!) onto v1 ciphertext bytes
        let patchedCipherBytes = try Database.snapshotApplyBytes(deltaBytes: delta, baseBytes: v1CipherBytes)
        try patchedCipherBytes.write(to: URL(fileURLWithPath: restoredPath))

        let restoredDB = try Database.open(
            path: restoredPath,
            options: OpenOptions(create: false, readOnly: true, lock: false, encryptionKey: secret)
        )
        defer { try? restoredDB.close() }
        let check = try restoredDB.query("MATCH (s:Service {name: 'FraudScorer'}) RETURN s.description AS d")
        #expect(check.count == 1)
        #expect(check.rows[0]["d"] == .string("Real-time charge risk scoring"))
    }

    private static func writeSyntheticBertGGUF(to url: URL) throws {
        let vocab = [
            "[PAD]",
            "[UNK]",
            "[CLS]",
            "[SEP]",
            "\u{2581}hello",
            "\u{2581}world",
            "\u{2581}graph",
            "\u{2581}vector",
        ]
        let specs: [(name: String, dims: [Int])] = [
            ("token_embd.weight", [8, vocab.count]),
            ("position_embd.weight", [8, 16]),
            ("token_types.weight", [8, 2]),
            ("token_embd_norm.weight", [8]),
            ("token_embd_norm.bias", [8]),
            ("blk.0.attn_q.weight", [8, 8]),
            ("blk.0.attn_q.bias", [8]),
            ("blk.0.attn_k.weight", [8, 8]),
            ("blk.0.attn_k.bias", [8]),
            ("blk.0.attn_v.weight", [8, 8]),
            ("blk.0.attn_v.bias", [8]),
            ("blk.0.attn_output.weight", [8, 8]),
            ("blk.0.attn_output.bias", [8]),
            ("blk.0.attn_output_norm.weight", [8]),
            ("blk.0.attn_output_norm.bias", [8]),
            ("blk.0.ffn_up.weight", [8, 16]),
            ("blk.0.ffn_up.bias", [16]),
            ("blk.0.ffn_down.weight", [16, 8]),
            ("blk.0.ffn_down.bias", [8]),
            ("blk.0.layer_output_norm.weight", [8]),
            ("blk.0.layer_output_norm.bias", [8]),
        ]

        func appendU32(_ buf: inout Data, _ val: UInt32) {
            var le = val.littleEndian
            withUnsafeBytes(of: &le) { buf.append(contentsOf: $0) }
        }
        func appendU64(_ buf: inout Data, _ val: UInt64) {
            var le = val.littleEndian
            withUnsafeBytes(of: &le) { buf.append(contentsOf: $0) }
        }
        func appendF32(_ buf: inout Data, _ val: Float) {
            appendU32(&buf, val.bitPattern)
        }
        func appendStr(_ buf: inout Data, _ s: String) {
            let raw = Array(s.utf8)
            appendU64(&buf, UInt64(raw.count))
            buf.append(contentsOf: raw)
        }
        func kvStr(_ buf: inout Data, _ key: String, _ val: String) {
            appendStr(&buf, key)
            appendU32(&buf, 8)
            appendStr(&buf, val)
        }
        func kvU32(_ buf: inout Data, _ key: String, _ val: UInt32) {
            appendStr(&buf, key)
            appendU32(&buf, 4)
            appendU32(&buf, val)
        }
        func kvF32(_ buf: inout Data, _ key: String, _ val: Float) {
            appendStr(&buf, key)
            appendU32(&buf, 6)
            appendF32(&buf, val)
        }

        var hdr = Data("GGUF".utf8)
        appendU32(&hdr, 3)
        appendU64(&hdr, UInt64(specs.count))
        appendU64(&hdr, 14)

        kvStr(&hdr, "general.architecture", "bert")
        kvStr(&hdr, "general.name", "swift-synthetic-bert")
        kvU32(&hdr, "bert.block_count", 1)
        kvU32(&hdr, "bert.context_length", 16)
        kvU32(&hdr, "bert.embedding_length", 8)
        kvU32(&hdr, "bert.feed_forward_length", 16)
        kvU32(&hdr, "bert.attention.head_count", 2)
        kvF32(&hdr, "bert.attention.layer_norm_epsilon", 1e-12)
        kvU32(&hdr, "bert.pooling_type", 1)
        kvU32(&hdr, "tokenizer.ggml.cls_token_id", 2)
        kvU32(&hdr, "tokenizer.ggml.seperator_token_id", 3)
        kvU32(&hdr, "tokenizer.ggml.unknown_token_id", 1)
        kvU32(&hdr, "tokenizer.ggml.padding_token_id", 0)

        appendStr(&hdr, "tokenizer.ggml.tokens")
        appendU32(&hdr, 9)
        appendU32(&hdr, 8)
        appendU64(&hdr, UInt64(vocab.count))
        for tok in vocab {
            appendStr(&hdr, tok)
        }

        var tensorData = Data()
        for (sIdx, spec) in specs.enumerated() {
            while tensorData.count % 32 != 0 {
                tensorData.append(0)
            }
            let relOff = UInt64(tensorData.count)
            appendStr(&hdr, spec.name)
            appendU32(&hdr, UInt32(spec.dims.count))
            var count = 1
            for d in spec.dims {
                appendU64(&hdr, UInt64(d))
                count *= d
            }
            appendU32(&hdr, 0) // F32
            appendU64(&hdr, relOff)

            let isNormW = spec.name.hasSuffix("norm.weight")
            let isBias = spec.name.hasSuffix(".bias")
            for k in 0 ..< count {
                let val: Float = isNormW ? 1.0 : (isBias ? 0.0 : Float(0.05 * sin(Double(sIdx * 37 + k))))
                appendF32(&tensorData, val)
            }
        }

        while hdr.count % 32 != 0 {
            hdr.append(0)
        }
        var full = hdr
        full.append(tensorData)
        try full.write(to: url)
    }

    @Test("Zero-copy 16B Spans, BLAKE3 blob deduplication, subspan FTS, Cypher text(), and blobsGC")
    func spansAndBlobsDeduplicationSubspanFTSAndGC() throws {
        let db = try Database.inMemory()
        defer { try? db.close() }

        try db.createNodeFTSIndex(label: "Symbol", property: "body")

        let source = "pub fn alphaHelper() -> u32 { return 42; }\npub fn betaCompute() -> u32 { return alphaHelper() + 7; }\n"
        var fileSpan = Span(blobID: 0, length: 0)
        var betaSpan = Span(blobID: 0, length: 0)

        try db.write { txn in
            fileSpan = try txn.putTextBlob(source)
            let dupSpan = try txn.putTextBlob(source)
            #expect(fileSpan.blobID == dupSpan.blobID)

            let betaStart = UInt32(source.range(of: "pub fn betaCompute")!.lowerBound.utf16Offset(in: source))
            let betaLen = UInt32(source.utf8.count) - betaStart
            betaSpan = fileSpan.slice(offset: betaStart, length: betaLen)

            let fileNode = try txn.createNode(labels: ["File"], properties: ["path": "lib.zig", "content": .span(fileSpan)])
            let symNode = try txn.createNode(labels: ["Symbol"], properties: ["name": "betaCompute", "body": .span(betaSpan)])
            _ = try txn.createEdge(from: fileNode.id, to: symNode.id, type: "DEFINES")
        }

        #expect(try db.readSpanText(betaSpan).hasPrefix("pub fn betaCompute()"))
        let ftsHits = try db.ftsSearch(label: "Symbol", property: "body", query: "alphaHelper", limit: 5)
        #expect(ftsHits.count == 1)

        let cypher = try db.query("MATCH (s:Symbol) RETURN s.name AS name, text(s.body) AS code, byte_size(s.body) AS sz")
        #expect(cypher.rows.count == 1)
        #expect(cypher.rows[0]["name"]?.stringValue == "betaCompute")
        #expect(cypher.rows[0]["code"]?.stringValue?.contains("betaCompute") == true)
        #expect(cypher.rows[0]["sz"]?.intValue == Int64(betaSpan.length))

        let gc = try db.blobsGC()
        #expect(gc.chunksCompacted == 0)
    }

    @Test("FTS identifier sub-tokenization, Porter stemming, and code trigrams")
    func ftsIdentifiersStemmingAndTrigrams() throws {
        let db = try Database.inMemory()
        defer { try? db.close() }

        try db.createNodeFTSIndex(label: "Symbol", property: "qname", options: .code)
        try db.createNodeFTSIndex(label: "Symbol", property: "doc")

        try db.write { txn in
            _ = try txn.createNode(
                labels: ["Symbol"],
                properties: [
                    "qname": "api_purchaseorder_2",
                    "doc": "Validate and persist purchase orders"
                ]
            )
            _ = try txn.createNode(
                labels: ["Symbol"],
                properties: [
                    "qname": "cord_murder_helper",
                    "doc": "Unrelated trigram collision distractor"
                ]
            )
        }

        let res = try db.query(
            "MATCH (s:Symbol) WHERE s.qname @@ 'order' AND s.doc @@ 'purchasing' RETURN s.qname AS q"
        )
        #expect(res.rows.count == 1)
        #expect(res.rows[0]["q"]?.stringValue == "api_purchaseorder_2")
    }
}
