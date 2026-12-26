# LatticeDB Swift (`latticedb-swift`)

Native Swift 6 client for **[LatticeDB](https://latticedb.org)** — an embedded, single-file property graph, HNSW vector, BM25 full-text, durable stream, and GraphRAG Personalized PageRank database for macOS and iOS.

## Highlights

- **Zero External Dependencies & Zero `unsafeFlags`**: Links against `LatticeDBCore.xcframework` (`CLattice`) so downstream iOS and macOS apps consume `LatticeDB` directly via Swift Package Manager.
- **Swift 6 Strict Concurrency Ready**: Strongly-typed `Sendable` models (`PropertyValue`, `Node`, `Edge`, `QueryResult`, `ContextResult`, `DatabaseMetrics`, `MergeStats`).
- **One-Call LPR1 Packed Cypher Engine**: `db.query(_:parameters:)` serializes and decodes entire Cypher result sets in a single FFI round-trip, including `CALL db.metrics()`, `CALL algo.ppr(...)`, `CALL algo.shortestPath(...)`, and `CALL db.retrieveContext(...)`.
- **Hybrid GraphRAG & Forward-Push Local PPR**: `db.retrieveContext(options:)` fuses BM25 full-text, scoped HNSW vector k-NN, Reciprocal Rank Fusion (RRF), and Local Personalized PageRank into token-budgeted LLM context.
- **Instant Copy-on-Write Branching, Diff & Merge**: `let sandbox = try db.fork()`, `try sandbox.diff(from: db)`, and `try db.mergeFork(sandbox)` for speculative agent execution.
- **Declarative `AutoEmbedder` & Durable Changefeed**: Background or manual `syncOnce()` vector indexing with built-in feedback-loop prevention and consumer lag tracking.
- **Built-In Engine Observability**: Microsecond latency histograms (`p50`/`p95`/`p99`/`max`), slow-query flight recorder, structured `db.metrics()`, and Prometheus/OpenMetrics `db.metricsPrometheus()`.

## Local Setup (with sibling `latticedb` checkout)

1. Stage or build `LatticeDBCore.xcframework` from your sibling `../latticedb` checkout:
   ```bash
   ./scripts/sync_xcframework.sh
   ```
   *(To cross-compile universal macOS + iOS + iOS Simulator slices manually, run `../latticedb/scripts/build_xcframework.sh`.)*

2. Build and run the Swift Testing suite:
   ```bash
   swift test
   ```

## Quick Start

```swift
import LatticeDB

let db = try Database.open(path: "memory.ltdb", options: OpenOptions(create: true))
defer { try? db.close() }

try db.createNodeFTSIndex(label: "Memory", property: "body")
let embedder = try AutoEmbedder(
    database: db,
    label: "Memory",
    sourceProperties: ["title", "body"],
    dimensions: 128
)

try db.write { txn in
    let a = try txn.createNode(
        labels: ["Memory"],
        properties: [
            "title": "Personalized PageRank",
            "body": "Forward-push spreading activation for local GraphRAG agents"
        ]
    )
    let b = try txn.createNode(
        labels: ["Memory"],
        properties: [
            "title": "Copy-on-Write Forking",
            "body": "Speculative sandbox branches with diff and atomic mergeFork"
        ]
    )
    try txn.createEdge(from: a.id, to: b.id, type: "RELATES_TO")
}

try embedder.syncOnce()

// One-call GraphRAG context retrieval
let ctx = try db.retrieveContext(
    options: ContextOptions(
        query: "spreading activation",
        useHashEmbed: true,
        maxHops: 2,
        maxTokens: 1500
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

## Publishing a Release Tag

For tagged GitHub releases, zip `LatticeDBCore.xcframework`, compute its SwiftPM checksum with:

```bash
ditto -c -k --sequesterRsrc --keepParent Artifacts/LatticeDBCore.xcframework LatticeDBCore.xcframework.zip
swift package compute-checksum LatticeDBCore.xcframework.zip
```

and point `.binaryTarget(name: "CLattice", url: "...", checksum: "...")` in `Package.swift` at the release asset.
