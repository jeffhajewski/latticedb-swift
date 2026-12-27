# LatticeDB Swift (`latticedb-swift`)

Native Swift 6 client for **[LatticeDB](https://latticedb.org)** — an embedded, single-file property graph, HNSW vector, BM25 full-text, durable stream, and GraphRAG Personalized PageRank database for macOS and iOS.

## Highlights

- **Zero External Dependencies & Zero `unsafeFlags`**: Links against `LatticeDBCore.xcframework` (`CLattice`) so downstream iOS and macOS apps consume `LatticeDB` directly via Swift Package Manager.
- **Native GGUF BERT Embeddings & Cross-Encoder Reranking (`Accelerate` AMX + `Metal` GPU + SIMD)**: `LocalEmbedder`, `Embedding.localEmbed` / `localEmbedBatch`, and `Embedding.localRerank` execute memory-mapped `.gguf` bi-encoders and cross-encoder rerankers (`bge-small`, `minilm`, `ms-marco-minilm`, `hf://...`, or local `.gguf` files) directly on Apple Silicon AMX and Metal GPU with zero external ML runtimes, plus inline Cypher `embed(text[, model])` and `rerank(query, doc[, model])`.
- **Incremental Codebase, Repo & Markdown Graph Indexer**: `db.indexDirectory(_:options:)` materializes and maintains `:Document`, `:Section`, and `:Symbol` graphs (`[[WikiLinks]]`, YAML frontmatter, lexical symbols across 11 languages, resolved `:IMPORTS`, inline `:MENTIONS`) with O(1) SHA-256 unchanged-file skipping.
- **Temporal Cypher `MATCH ... AS OF` & `LatticeChatMemory`**: First-class point-in-time queries over `[valid_from, valid_to)` validity intervals, paired with `LatticeChatMemory` for entity-linked multi-turn agent conversations.
- **2.09M nodes/s Batched Graph Mutations**: `txn.batchInsertNodes(_:)` and `txn.batchInsertEdges(_:)` ingest thousands of labeled, property-bearing nodes and relationships in a single FFI round-trip.
- **4-Tier Native Entity Resolution**: `db.resolveEntity(label:name:options:)` and `txn.resolveEntity(...)` cascade across case/accent-folded exact matches, recorded `aliases`, Levenshtein fuzzy search, and scoped HNSW semantic similarity.
- **Hybrid GraphRAG, Ebbinghaus Recency Decay & Forward-Push Local PPR**: `db.retrieveContext(options:)` fuses BM25 full-text, scoped HNSW vector k-NN, Reciprocal Rank Fusion (RRF), continuous Ebbinghaus time-decay (`recencyHalfLifeMilliseconds`), importance weighting, and Local Personalized PageRank into token-budgeted LLM context.
- **Swift 6 Strict Concurrency Ready**: Strongly-typed `Sendable` models (`PropertyValue`, `Node`, `Edge`, `NodeSpec`, `EdgeSpec`, `QueryResult`, `ContextResult`, `ResolveEntityResult`, `DatabaseMetrics`, `MergeStats`).
- **One-Call LPR1 Packed Cypher Engine**: `db.query(_:parameters:)` serializes and decodes entire Cypher result sets in a single FFI round-trip, including `CALL db.metrics()`, `CALL algo.ppr(...)`, `CALL algo.shortestPath(...)`, and `CALL db.retrieveContext(...)`.
- **Instant Copy-on-Write Branching, Diff & Merge**: `let sandbox = try db.fork()`, `try sandbox.diff(from: db)`, and `try db.mergeFork(sandbox)` for speculative agent execution.
- **Declarative `AutoEmbedder` & Durable Changefeed**: Background or manual `syncOnce()` vector indexing (with batched `LocalEmbedder` support) and built-in feedback-loop prevention.
- **Built-In Engine Observability**: Microsecond latency histograms (`p50`/`p95`/`p99`/`max`), slow-query flight recorder, structured `db.metrics()`, and Prometheus/OpenMetrics `db.metricsPrometheus()`.

## Installation (Swift Package Manager)

Add `latticedb-swift` to your `Package.swift` dependencies (or in Xcode via **File → Add Package Dependencies…**):

```swift
dependencies: [
    .package(url: "https://github.com/jeffhajewski/latticedb-swift.git", from: "0.23.0"),
],
targets: [
    .target(
        name: "YourTarget",
        dependencies: [
            .product(name: "LatticeDB", package: "latticedb-swift"),
        ]
    ),
]
```

Tagged releases download a prebuilt universal `LatticeDBCore.xcframework.zip` (macOS `arm64` + `x86_64`, iOS `arm64`, and iOS Simulator `arm64` + `x86_64`) verified by SwiftPM SHA-256 checksum — no Zig installation required for consumers.

## Local Development (with sibling `latticedb` checkout)

1. Stage or build `LatticeDBCore.xcframework` from your sibling `../latticedb` checkout:
   ```bash
   ./scripts/sync_xcframework.sh
   ```
   *(To cross-compile universal macOS + iOS + iOS Simulator slices manually, run `../latticedb/scripts/build_xcframework.sh`.)*

2. Build and run the Swift Testing suite against the local XCFramework:
   ```bash
   LATTICE_LOCAL_XCFRAMEWORK=1 swift test
   ```

## Quick Start

```swift
import LatticeDB

let db = try Database.open(path: "memory.ltdb", options: OpenOptions(create: true))
defer { try? db.close() }

try db.createNodeFTSIndex(label: "Memory", property: "body")
try db.createNodePropertyIndex(label: "Entity", property: "name")
try db.createNodeFTSIndex(label: "Entity", property: "name")

// Native local GGUF embeddings (auto-downloads 'bge-small' on first use, accelerated via Accelerate AMX + Metal)
let localEmbedder = try LocalEmbedder(model: "bge-small")
let embedder = try AutoEmbedder(
    database: db,
    label: "Memory",
    sourceProperties: ["title", "body"],
    localEmbedder: localEmbedder
)

try db.write { txn in
    let ids = try txn.batchInsertNodes([
        NodeSpec(
            labels: ["Memory"],
            properties: [
                "title": "Personalized PageRank",
                "body": "Forward-push spreading activation for local GraphRAG agents",
                "importance": 2.0,
            ]
        ),
        NodeSpec(
            labels: ["Memory"],
            properties: [
                "title": "Copy-on-Write Forking",
                "body": "Speculative sandbox branches with diff and atomic mergeFork",
                "importance": 1.5,
            ]
        ),
    ])

    // 4-tier native entity resolution (exact/folded -> aliases -> Levenshtein fuzzy -> HNSW semantic)
    let canonical = try txn.resolveEntity(label: "Entity", name: "LatticeDB")
    _ = try txn.batchInsertEdges([
        EdgeSpec(from: ids[0], to: ids[1], type: "RELATES_TO"),
        EdgeSpec(from: ids[0], to: canonical.nodeID, type: "ABOUT"),
    ])
}

try embedder.syncOnce()

// One-call GraphRAG context retrieval with recency decay & importance weighting
let ctx = try db.retrieveContext(
    options: ContextOptions(
        query: "spreading activation",
        useLocalEmbed: true,
        embedModel: "bge-small",
        maxHops: 2,
        maxTokens: 1500,
        recencyHalfLifeMilliseconds: 7 * 86_400_000,
        importanceProperty: "importance",
        importanceWeight: 0.5
    )
)
print(ctx.text)

// Speculative Copy-on-Write fork -> diff -> merge
let fork = try db.fork()
try fork.query("CREATE (:Memory {title: 'Agent Hypothesis', body: 'Verified in sandbox'})")
let delta = try fork.diff(from: db)
if !delta.isEmpty {
    let merged = try db.mergeFork(fork)
    print("Merged \(merged.nodesAdded) new nodes")
}
try fork.close()

// Observability & Prometheus export
let metrics = try db.metrics()
print("Queries: \(metrics.queries.total), p95: \(metrics.latencies.query.p95Us) µs")
```

## Automated Release Workflow

Cutting a SwiftPM binary release is fully automated via [`.github/workflows/release.yml`](.github/workflows/release.yml). Trigger it from the GitHub Actions UI or via `gh`:

```bash
gh workflow run release.yml -R jeffhajewski/latticedb-swift -f version=0.23.0
```

The workflow cross-compiles the universal macOS + iOS + iOS Simulator `LatticeDBCore.xcframework`, runs `swift test`, zips and computes the SwiftPM SHA-256 checksum, updates `Package.swift`, tags `v<version>`, publishes the GitHub Release asset, and verifies external SwiftPM consumption in a clean temporary package.
