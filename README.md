# LatticeDB for Swift

**Embedded single-file graph, vector, and full-text database for macOS and iOS.**

[Website](https://latticedb.org) · [Documentation](https://docs.latticedb.org) · [Live Playground](https://latticedb.org/playground.html) · [Core Engine](https://github.com/jeffhajewski/latticedb) · [Benchmarks](https://docs.latticedb.org/performance/benchmarks.html)

---

## What is LatticeDB?

**LatticeDB** is an embedded, serverless database — like SQLite, but built for connected, semantic, and textual data. Your entire database lives in **a single `.ltdb` file** (or `:memory:`) with full ACID transactions and a write-ahead log (WAL). There is no server to run, no Docker container, and no configuration.

Instead of stitching together SQLite + a vector store + a full-text engine + custom graph code, LatticeDB runs all of them inside one engine and one query language (**Cypher**):

- **Property Graph** — labeled nodes, typed relationships, ordered indexes, multi-hop traversals (`*1..5`, `shortestPath`), and point-in-time temporal queries (`MATCH ... AS OF`).
- **Vector Search & On-Device Embeddings** — native HNSW similarity search (`<=>`) plus a built-in GGUF BERT embedding and cross-encoder reranking engine accelerated by Apple `Accelerate` AMX and `Metal` GPU.
- **Full-Text Search** — BM25 lexical ranking, phrases, prefixes, and typo-tolerant fuzzy search (`@@`).
- **GraphRAG & Agent Primitives** — one-call Personalized PageRank + hierarchical Global GraphRAG (`refreshHierarchy`, `CALL algo.hierarchy.refresh()`), CSR graph analytics (`CALL algo.pageRank()`, `CALL algo.leiden()`), temporal relationship supersession, provenance closure invalidation, microsecond Copy-on-Write branching (`fork` / `diff` / `mergeFork`), entity resolution, and durable event streams.
- **Zero-Dependency On-Disk Encryption & Zero-Knowledge Deltas** — full-database `XChaCha20-Poly1305` AEAD encryption at rest covering `.ltdb` pages, `-wal` frames, journals, and hot backups (`OpenOptions(encryptionKey: ...)`), plus incremental `LSM1` / `LSD1` binary page deltas (`snapshotManifest`, `snapshotDiff`, `snapshotApplyBytes`) that sync encrypted vaults without exposing the encryption key.

## What is `latticedb-swift`?

**`latticedb-swift`** is the official Swift 6 SDK for **macOS 13+** and **iOS 16+**.

- Ships a prebuilt universal **`LatticeDBCore.xcframework`** (macOS `arm64` + `x86_64`, iOS `arm64`, and iOS Simulator `arm64` + `x86_64`) directly through Swift Package Manager — **zero external dependencies** and no Zig or C toolchain required.
- Provides idiomatic, `Sendable` Swift 6 APIs for transactions, parameterized Cypher, batched writes, on-device embeddings, GraphRAG retrieval, and chat memory.
- Produces portable `.ltdb` files that you can inspect or debug from your terminal or browser using the `lattice` CLI and **Lattice Studio** visual workbench.

---

## Installation

### 1. Install `latticedb-swift` (Swift Package Manager)

**In Xcode:**
Go to **File → Add Package Dependencies…** and paste:

```text
https://github.com/jeffhajewski/latticedb-swift.git
```

**In `Package.swift`:**

```swift
dependencies: [
    .package(url: "https://github.com/jeffhajewski/latticedb-swift.git", from: "0.24.0"),
],
targets: [
    .target(
        name: "YourApp",
        dependencies: [
            .product(name: "LatticeDB", package: "latticedb-swift"),
        ]
    ),
]
```

### 2. Install the LatticeDB CLI & Studio *(Optional)*

Install the `lattice` CLI on macOS or Linux to query `.ltdb` files produced by your app, inspect graphs visually in **Lattice Studio**, or expose a database over MCP:

```bash
curl -fsSL https://raw.githubusercontent.com/jeffhajewski/latticedb/main/dist/install.sh | bash
```

```bash
lattice shell knowledge.ltdb          # interactive Cypher shell
lattice studio knowledge.ltdb --open  # visual graph & GraphRAG workbench in your browser
lattice check knowledge.ltdb          # verify page, WAL, and index integrity
```

*(No-install alternative: `npx @hajewski/latticedb studio knowledge.ltdb --open` or `uvx latticedb studio knowledge.ltdb --open`.)*

---

## Quick Start

Open a single-file database, store a small knowledge graph with text and vectors, and query across **graph relationships + vector similarity (`<=>`) + BM25 full-text (`@@`)** in one statement:

```swift
import LatticeDB

let db = try Database.open(
    path: "knowledge.ltdb",
    options: OpenOptions(create: true, enableVectors: true, vectorDimensions: 128)
)
defer { try? db.close() }

// Index Chunk.text for BM25 full-text search
try db.createNodeFTSIndex(label: "Chunk", property: "text")

// Write nodes, embeddings, and relationships in an ACID transaction
try db.write { txn in
    let alice = try txn.createNode(labels: ["Person"], properties: ["name": "Alice", "field": "ML"])
    let doc = try txn.createNode(labels: ["Document"], properties: ["title": "Attention Is All You Need"])

    let text = "The transformer architecture relies on self-attention mechanisms."
    let chunk = try txn.createNode(labels: ["Chunk"], properties: ["text": .string(text)])

    // Built-in offline hash embedding (use LocalEmbedder for neural embeddings; see below)
    let vec = try Embedding.hashEmbed(text, dimensions: 128)
    try txn.setVector(nodeID: chunk.id, key: "embedding", vector: vec)

    try txn.createEdge(from: chunk.id, to: doc.id, type: "PART_OF")
    try txn.createEdge(from: doc.id, to: alice.id, type: "AUTHORED_BY")
}

// Query across vector distance (<=>), full-text match (@@), and graph edges
let queryVec = try Embedding.hashEmbed("transformer self-attention", dimensions: 128)
let results = try db.query(
    """
    MATCH (chunk:Chunk)-[:PART_OF]->(doc:Document)-[:AUTHORED_BY]->(author:Person)
    WHERE chunk.embedding <=> $query < 0.5
      AND chunk.text @@ "self-attention"
    RETURN doc.title AS title, author.name AS author, chunk.text AS text
    ORDER BY chunk.embedding <=> $query
    LIMIT 5
    """,
    parameters: ["query": .vector(queryVec)]
)

for row in results {
    print("\(row["title"]?.stringValue ?? "") by \(row["author"]?.stringValue ?? "")")
}
```

Use `try Database.inMemory()` instead of `Database.open(path:options:)` whenever you want a fast ephemeral database for tests or scratchpads.

---

## Examples

### On-Device Neural Embeddings & GraphRAG (`Accelerate` AMX + `Metal`)

Run real GGUF BERT embeddings (`bge-small`, `minilm`, `hf://...`, or a bundled `.gguf` file) locally on Apple Silicon with zero API keys or external servers, then retrieve a token-budgeted GraphRAG prompt via Personalized PageRank:

```swift
let db = try Database.open(path: "notes.ltdb", options: OpenOptions(create: true))
defer { try? db.close() }

try db.createNodeFTSIndex(label: "Note", property: "body")

// Auto-downloads and caches 'bge-small' on first run (or pass a bundled .gguf path)
let localEmbedder = try LocalEmbedder(model: "bge-small")
let autoEmbed = try AutoEmbedder(
    database: db,
    label: "Note",
    sourceProperties: ["title", "body"],
    localEmbedder: localEmbedder
)

try db.write { txn in
    let ids = try txn.batchInsertNodes([
        NodeSpec(labels: ["Note"], properties: [
            "title": "Personalized PageRank",
            "body": "Spreading activation ranks multi-hop graph neighbors around seed hits.",
        ]),
        NodeSpec(labels: ["Note"], properties: [
            "title": "Copy-on-Write Forking",
            "body": "Instant in-memory branches let agents test changes before merging.",
        ]),
    ])
    try txn.batchInsertEdges([
        EdgeSpec(from: ids[0], to: ids[1], type: "RELATES_TO"),
    ])
}

// Embed newly written notes in a batched Metal / AMX pass
try autoEmbed.syncOnce()

// Fuse BM25 + HNSW vectors + Reciprocal Rank Fusion + Local Personalized PageRank
let context = try db.retrieveContext(
    options: ContextOptions(
        query: "how do we rank multi-hop graph context?",
        useLocalEmbed: true,
        embedModel: "bge-small",
        maxHops: 2,
        maxTokens: 1500
    )
)
print(context.text)
```

### Index a Local Directory, Codebase, or Markdown Vault

Turn a folder of Markdown notes (`[[WikiLinks]]`, headings, YAML frontmatter) and source code (11 languages, symbols, and imports) into a queryable graph in one call, skipping unchanged files via SHA-256:

```swift
let stats = try db.indexDirectory(
    "./docs",
    options: IndexOptions(embedModel: "bge-small", useLocalEmbed: true)
)
print("Indexed \(stats.filesAdded) files, \(stats.sectionsCreated) sections, \(stats.linksCreated) links")
```

### Agent Conversation Memory & Point-in-Time Queries (`AS OF`)

Persist multi-turn conversations with automatic entity resolution (folding typos and aliases like `"Postgre-SQL"` and `"PostgreSQL"` onto one canonical entity node) and query historical state at any timestamp:

```swift
let chat = try LatticeChatMemory(database: db, sessionID: "thread-1")

try chat.addUserMessage(
    "We are moving local search from Postgre-SQL to LatticeDB.",
    entities: ["Postgre-SQL", "LatticeDB"]
)
try chat.addAssistantMessage(
    "Linked both entities in your project graph.",
    entities: ["PostgreSQL", "LatticeDB"]
)

// GraphRAG recall across past turns and shared entities
let relevant = try chat.recall("local search migration", maxTokens: 1000)
print(relevant.text)

// Temporal Cypher: query relationships valid at a specific millisecond timestamp
let historical = try db.query(
    "MATCH (p:Person)-[:WORKS_AT]->(c:Company) AS OF $ts RETURN p.name, c.name",
    parameters: ["ts": .int(1_735_000_000_000)]
)
```

### Speculative Sandboxes (`fork` → `diff` → `mergeFork`)

Clone a writable Copy-on-Write branch in microseconds without copying the file on disk — useful for agent tool sandboxes, previews, and undoable workflows:

```swift
let sandbox = try db.fork()
defer { try? sandbox.close() }

try sandbox.query("CREATE (:Note {title: 'Draft Plan', body: 'Validated in sandbox'})")

let delta = try sandbox.diff(from: db)
if !delta.isEmpty {
    let merged = try db.mergeFork(sandbox)
    print("Merged \(merged.nodesAdded) new nodes and \(merged.edgesAdded) new edges")
}
```

### Encrypted-at-Rest Vaults, Temporal Memory & CSR Graph Analytics

Encrypt `.ltdb` files and WAL frames with `XChaCha20-Poly1305` AEAD, assert SQL:2011 temporal edges with automatic `valid_to` supersession, and run CSR community detection (`CALL algo.leiden()`) in Cypher:

```swift
let vault = try Database.open(
    path: "vault.ltdb",
    options: OpenOptions(create: true, encryptionKey: myKeychainSecret)
)
defer { try? vault.close() }

try vault.createNodePropertyIndex(label: "Entity", property: "key")

try vault.write { txn in
    let alice = try txn.upsertNodeByKey(
        label: "Entity",
        keyProperty: "key",
        keyValue: "user:alice",
        properties: ["name": "Alice"]
    )
    let team = try txn.upsertNodeByKey(
        label: "Entity",
        keyProperty: "key",
        keyValue: "team:core",
        properties: ["name": "Core Storage"]
    )
    _ = try txn.assertTemporalEdge(
        from: alice.nodeID,
        to: team.nodeID,
        type: "MEMBER_OF",
        validFromMilliseconds: 1_735_000_000_000
    )
}

let communities = try vault.query(
    "CALL algo.leiden() YIELD nodeId, communityId RETURN communityId, count(nodeId) AS size"
)
```

---

## Benchmarks & How LatticeDB Compares

### Head-to-Head vs SQLite (Same Hardware, Same WAL + `fsync` Durability)

Measured on an Apple M5 (macOS, `100 MB` page cache, `WAL` enabled, synchronous `fsync` on every commit) through each engine's public C API (`zig build capi-benchmark`). SQLite 3.51 runs with `journal_mode=WAL`, `synchronous=FULL`, native C `FTS5`, and a compiled C cosine scan (`100K` nodes/chunks, `500K` edges):

| Workload (100K scale unless noted) | LatticeDB | SQLite 3.51 | Result |
|---|---:|---:|---|
| Single durable write (`fsync` commit, p50) | 39.8 µs | 37.5 µs | Parity (`5.4 µs` vs `9.8 µs` in `normal` sync) |
| Batch insert, 1,000/txn (WAL + `fsync`) | **2.09M nodes/s** | 1.82M rows/s | **1.15x faster** (`953K/s` w/ 4 CDC events/node) |
| Indexed point lookup (p50) | **2.5 µs** | 2.8 µs | **1.1x faster** (`0.24 µs` by node ID) |
| 1–2 hop indexed joins (p50) | 5.0 µs / 9.7 µs | 3.7 µs / 9.3 µs | Tie on short joins |
| `*1..5` `DISTINCT` graph reachability (3,811 nodes) | **919 µs** | 3,168 µs | **3.45x faster** (`O(V+E)` BFS vs recursive CTE) |
| BM25 full-text top-10 (p50) | **92 µs** | 133 µs (FTS5) | **1.45x faster** |
| 128-d Vector top-10 + 1-hop graph (p50) | **160 µs** | 23.1 ms | **144x faster** (HNSW vs linear vector scan) |
| Hybrid BM25 + Vector + RRF + 2-hop graph (p50) | **338 µs** | 25.1 ms | **74x faster** |

### Comparison with PostgreSQL, Neo4j, and Vector Databases

LatticeDB's 1M-vector figures below are measured on the same Apple M5 (`1M` 128-d cosine vectors, ACID WAL enabled). Figures for external databases come from vendor and independent published benchmarks on their own hardware for architectural and order-of-magnitude context (see [Competitive Analysis](https://docs.latticedb.org/performance/competitive-analysis.html) for all sources):

| System | Deployment | ~1M Vector 10-NN | Graph Traversal | Best Fit |
|---|---|---|---|---|
| **LatticeDB** | **Embedded single `.ltdb` file** (macOS, iOS, Linux, Windows, WASM) | **`0.21 ms`** warm / **`1.34 ms`** in 100 MB cache | **Native Cypher (`9.7 µs` 2-hop) + Local PPR** | **On-device apps, AI agents, GraphRAG, local knowledge graphs** |
| **SQLite + `sqlite-vec`** | Embedded single file | `~17 ms` (brute-force scan) | SQL joins & recursive CTEs | Pure tabular data & multi-process file sharing |
| **PostgreSQL + `pgvector`** | Client-server RDBMS | `~5 ms` (@ 99% recall) + network | SQL joins & recursive CTEs | Shared multi-client backend relational state |
| **Neo4j** | Client-server JVM cluster | Native HNSW + Bolt network RTT (`~10–28 ms` server lookups) | Full Cypher + APOC + GDS | Multi-service cloud graph clusters & multi-machine scale |
| **LanceDB / Chroma** | Embedded directory / server | `3–5 ms` | None (flat chunks + filters) | Flat vector datasets without graph relationships |
| **Qdrant / Weaviate** | Distributed vector server | `~1–2 ms` + network | None (payload filters only) | Sharded cloud search over 10M–1B+ vectors |

**When to choose something else:** LatticeDB is a single-file, single-writer embedded engine. If multiple backend servers need to write concurrently over a network or you need multi-node sharding across billions of records, use **PostgreSQL**, **Neo4j**, or **Qdrant**. If your data lives inside a macOS/iOS app, CLI, local service, or per-user/per-agent file, LatticeDB gives you sub-millisecond graph, vector, and text retrieval with zero infrastructure.

---

## Where to Go Next

- **[Documentation Book (`docs.latticedb.org`)](https://docs.latticedb.org)** — Full guides, configuration, architecture, and API docs
  - [Quick Start & Core Concepts](https://docs.latticedb.org/getting-started/concepts.html)
  - [Cypher Query Language Reference](https://docs.latticedb.org/cypher/overview.html)
  - [Working with Local & Neural Embeddings](https://docs.latticedb.org/guides/embeddings.html)
  - [Building a GraphRAG System](https://docs.latticedb.org/guides/rag-system.html)
  - [Copy-on-Write Branching & Lattice Studio](https://docs.latticedb.org/guides/branching-and-graphrag.html)
- **[Database Comparisons](https://docs.latticedb.org/comparisons/overview.html)** — Detailed trade-offs [vs SQLite](https://docs.latticedb.org/comparisons/vs-sqlite.html), [vs Neo4j](https://docs.latticedb.org/comparisons/vs-neo4j.html), [vs Vector Databases](https://docs.latticedb.org/comparisons/vs-vector-databases.html), and [vs Kùzu / LadybugDB](https://docs.latticedb.org/comparisons/vs-kuzu.html)
- **[Benchmarks & Methodology](https://docs.latticedb.org/performance/benchmarks.html)** — Full percentile spreads and instructions to reproduce every benchmark from source
- **[Live Browser Playground](https://latticedb.org/playground.html)** — Try Cypher, vector search, and GraphRAG live in your browser (1.9 MB WebAssembly engine, no install)
- **[Core Engine Repository (`jeffhajewski/latticedb`)](https://github.com/jeffhajewski/latticedb)** — Zig storage engine, `lattice` CLI, `lattice studio`, `lattice mcp`, and Python / TypeScript / WebAssembly / Rust / Go / Java SDKs

---

## Contributing & Releases

For local development against a sibling `../latticedb` checkout:

```bash
./scripts/sync_xcframework.sh          # stage LatticeDBCore.xcframework from ../latticedb
LATTICE_LOCAL_XCFRAMEWORK=1 swift test # run the Swift 6 test suite locally
```

Tagged SwiftPM binary releases are built and published automatically by [`.github/workflows/release.yml`](.github/workflows/release.yml):

```bash
gh workflow run release.yml -R jeffhajewski/latticedb-swift -f version=0.24.0
```

## License

[MIT](LICENSE)
