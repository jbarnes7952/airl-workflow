# Spec: AirGraph — DAG Pipeline Framework for AIRL

**Date:** 2026-04-06  
**Repo:** `~/repos/AirGraph` (new, `minimumbuilds/AirGraph`)  
**Language:** AIRL  
**Version:** 0.1.0  
**Bump type:** minor (new project)

---

## Problem

AIRL already has async execution (`airline`), Kafka I/O (`AIRL_castle`), HTTP I/O (`AIReqL`),
and MCP tools (`AirTraffic`). What it lacks is a way to compose these into multi-step pipelines
where execution order is determined by data dependencies, not hand-written code.

Today every ETL pipeline, agent workflow, or data transformation chain must:
- Manually wire `airline` futures in dependency order
- Re-implement topological scheduling per project
- Hand-roll fan-out and fan-in logic
- Duplicate error propagation and retry logic at each step
- Build bespoke observability hooks

AirGraph provides a single, composable primitive for all of this.

---

## Goal

A pure-AIRL DAG execution framework that:

1. Lets users declare pipelines as graphs of typed nodes and edges
2. Schedules execution automatically via topological sort + `airline` async parallelism
3. Ships built-in connectors for Kafka, HTTP, MCP tools, and files
4. Integrates with `canopy` (live TUI progress) and `AIRLchart` (DOT export)
5. Supports static edge contract verification via Z3

## Scope

- **In scope:** DAG construction and validation, topological execution, async parallelism
  via `airline`, source/sink/transform/fan-out/fan-in nodes, built-in connectors,
  per-node observability, error propagation modes (fail-fast, skip, retry), Z3 edge
  contracts, TLA+ model, `canopy` TUI integration, `AIRLchart` DOT export
- **Out of scope:** Distributed execution across cluster nodes (deferred to 0.5.0 pending
  AirRaft availability), stateful streaming with exactly-once semantics, cyclic graphs,
  dynamic graph mutation during execution

---

## Architecture

```
User code
  └── graph-new / graph-node / graph-edge / graph-run

AirGraph core
  ├── graph-build           # validate acyclicity, type-check edges
  ├── graph-scheduler       # topological sort → ready queue
  ├── graph-executor        # dispatch ready nodes via airline futures
  └── graph-stats           # per-node metrics accumulator

Built-in connectors
  ├── kafka-source / kafka-sink    (AIRL_castle)
  ├── http-source / http-sink      (AIReqL)
  ├── mcp-tool-node                (AirTraffic)
  ├── file-source / file-sink      (stdlib/io)
  └── const-source                 (testing)

Integration layer
  ├── graph-dot             # emit Graphviz DOT via AIRLchart
  └── graph-tui             # live progress tree via canopy
```

All executor state flows through the reactor as
`(ExecutorState, Event) → (ExecutorState, [Effect])`.
Effects are: `DispatchNode`, `RecordOutput`, `AdvanceReady`, `RecordError`, `Complete`.
This mirrors AirRaft's reactor pattern and makes execution deterministically testable.

---

## Node Taxonomy

| Type | Shape | Purpose | Examples |
|------|-------|---------|---------|
| Source | `() → T` | Produces data, no inputs | Kafka topic, HTTP fetch, file, constant |
| Transform | `T → U` | Pure function, 1 input | parse, enrich, validate, encode |
| Fan-out | `T → {String → T}` | Routes to named output ports | partition-by, broadcast, split |
| Fan-in | `[T] → U` | Merges N inputs to 1 | zip, merge, reduce, join |
| Sink | `T → ()` | Consumes data, no output | Kafka produce, HTTP POST, file write |

Fan-out emits a map of tagged values; downstream nodes subscribe to a specific tag via
`"node-name.tag"` input notation. This avoids a separate "router" concept.

---

## Data Structures

### GraphConfig

```airl
{
  "name"         String     # pipeline identifier
  "on-error"     String     # "fail-fast" | "skip" | "retry" (default: "fail-fast")
  "max-retries"  i64        # retry attempts per node (default: 3, only if on-error=retry)
  "backoff-ms"   i64        # base retry backoff in ms (default: 100)
  "parallelism"  i64        # max concurrent nodes per wave (default: cpu-count)
}
```

### NodeDef (internal)

```airl
{
  "name"     String          # unique within the graph
  "type"     String          # "source" | "transform" | "fan-out" | "fan-in" | "sink"
  "fn"       Fn              # the computation: (inputs) → output
  "inputs"   [String]        # input port names: "node-name" or "node-name.tag"
  "ensures"  [String]        # optional Z3 postcondition strings on the output
}
```

### ExecutorState (internal, threaded through reactor)

```airl
{
  "pending"    {String -> NodeDef}      # nodes not yet ready
  "ready"      [String]                 # nodes with all inputs satisfied
  "running"    {String -> Future}       # in-flight airline futures
  "outputs"    {String -> Any}          # completed node outputs, keyed by port name
  "errors"     {String -> String}       # node-name -> error message
  "metrics"    {String -> NodeMetrics}  # per-node observability data
}
```

### NodeMetrics

```airl
{
  "status"        String   # "pending" | "running" | "done" | "failed" | "skipped"
  "started-ms"    i64
  "finished-ms"   i64
  "latency-ms"    i64      # derived: finished - started
  "records-in"    i64
  "records-out"   i64
  "retry-count"   i64
  "error"         String   # "" if no error
}
```

---

## Public API

### `graph-new(name) → Graph`

Creates an empty, mutable graph builder.

```airl
(let g (graph-new "etl-pipeline"))
```

### `graph-source(g, name, connector) → Graph`

Adds a source node backed by `connector`. Returns updated graph.

```airl
(graph-source g "raw" (kafka-source {:topic "events" :group "etl-v1"}))
```

### `graph-node(g, name, fn, inputs) → Graph`

Adds a transform node. `inputs` is a list of port names (`"node-name"` or
`"node-name.tag"` for fan-out ports).

```airl
(graph-node g "parse"    parse-json-fn    ["raw"])
(graph-node g "enrich"   enrich-user-fn   ["parse"])
(graph-node g "validate" validate-fn      ["enrich"])
```

### `graph-node-with-contract(g, name, fn, inputs, ensures) → Graph`

Variant of `graph-node` that attaches Z3 postcondition strings to the output edge.
Verified statically at `graph-build` time.

```airl
(graph-node-with-contract g "parse" parse-json-fn ["raw"]
  ["(result[\"type\"] != nil)" "(result[\"ts\"] > 0)"])
```

### `graph-fan-out(g, name, router-fn, inputs) → Graph`

Adds a fan-out node. `router-fn` returns a map of tag → value. Downstream nodes
subscribe to `"name.tag"`.

```airl
(graph-fan-out g "branch" route-by-type-fn ["validate"])
; Downstream subscribes to "branch.audit" or "branch.ingest"
```

### `graph-fan-in(g, name, merge-fn, inputs) → Graph`

Adds a fan-in node. `merge-fn` receives a list of values (one per input port).

```airl
(graph-fan-in g "merge" list-concat-fn ["enrich-a" "enrich-b"])
```

### `graph-sink(g, name, connector, inputs) → Graph`

Adds a sink node. `connector` is a pre-built sink (kafka-sink, http-sink, etc.).

```airl
(graph-sink g "to-kafka" (kafka-sink {:topic "processed"}) ["to-avro"])
```

### `graph-build(g) → {ok Bool, errors [String]}`

Validates the graph: checks acyclicity, verifies all input ports are satisfied,
runs Z3 contract verification on annotated edges. Must succeed before `graph-run`.

```airl
(let result (graph-build g))
(if (not result["ok"])
  (for-each result["errors"] println))
```

### `graph-run(g, config) → GraphResult`

Executes the graph to completion. Blocks until all sinks finish (or first error in
fail-fast mode). Returns aggregated metrics and any errors.

```airl
(let result (graph-run g {:on-error "retry" :max-retries 3 :backoff-ms 100}))
```

### `graph-run-stream(g, config) → ()`

Streaming variant: sources emit items continuously (e.g., Kafka consumer loop).
Nodes process items as they arrive. Runs until cancelled or source exhausted.

```airl
(graph-run-stream g {:on-error "skip" :parallelism 4})
```

### `graph-stats(g) → {String -> NodeMetrics}`

Returns per-node metrics from the last `graph-run` / `graph-run-stream`.

```airl
(let stats (graph-stats g))
(println (stats["parse"]["latency-ms"]))
```

### `graph-dot(g) → String`

Emits a Graphviz DOT representation of the graph topology. Integrates with
`AIRLchart`'s DOT renderer.

```airl
(file-write "pipeline.dot" (graph-dot g))
; $ dot -Tsvg pipeline.dot -o pipeline.svg
```

---

## Built-in Connectors

### Source connectors

```airl
; Kafka consumer — emits one record per item, manages offset commits
(kafka-source {:topic String :group String :from "earliest"|"latest"})

; HTTP — fetches once on graph start, emits response body
(http-source {:url String :method "GET"|"POST" :body String :headers {String->String}})

; File — emits lines one at a time (streaming) or full content (batch)
(file-source {:path String :mode "lines"|"batch"})

; Constant — emits a single value (useful for testing and seeding)
(const-source value)
```

### Sink connectors

```airl
; Kafka producer — sends each item as a message; acks before advancing
(kafka-sink {:topic String :key-fn Fn})

; HTTP — POSTs each item as JSON body; follows AIReqL retry policy
(http-sink {:url String :method "POST"|"PUT" :headers {String->String}})

; File — writes each item as a line (append) or full file (overwrite)
(file-sink {:path String :mode "append"|"overwrite"})
```

### MCP tool node (AirTraffic)

```airl
; Calls a registered MCP tool; input becomes the tool's argument map;
; output is the tool's return value.
(mcp-tool-node {:tool String :server String})
```

Example: use an LLM summarizer tool as a pipeline step:

```airl
(graph-node g "summarize" (mcp-tool-node {:tool "summarize" :server "mynameisairl"}) ["parse"])
```

---

## Error Propagation Modes

| Mode | Behaviour |
|------|-----------|
| `"fail-fast"` | First node error stops the whole graph immediately |
| `"skip"` | Failed node emits `nil`; downstream nodes receive `nil` and may handle it |
| `"retry"` | Failed node retried up to `max-retries` with exponential backoff; fails-fast after exhaustion |

Per-node override is supported:

```airl
(graph-node-opts g "enrich" {:on-error "skip"})   ; override for this node only
```

---

## Z3 Edge Contracts

Postcondition strings attached via `graph-node-with-contract` are verified statically
at `graph-build` time using the same Z3 path as `airl-solver`. The contract is checked
against the node function's declared `:ensures` clauses.

This enables statically verified dataflow: if `parse` promises
`result["type"] != nil`, then `enrich`'s Z3 context can assume it — no defensive nil
checks needed in user code.

If `graph-build` cannot verify a contract (Unknown or TranslationError), it emits a
warning but does not block execution. Runtime contract violation raises an error under
the configured `on-error` mode.

---

## Observability: canopy TUI Integration

`graph-run` and `graph-run-stream` accept an optional `tui Bool` flag. When enabled,
a `canopy` overlay renders live node status:

```
┌─ etl-pipeline ──────────────────────────────────────────────┐
│  raw        [source]   ████████████████████  done   12,400r  │
│  parse      [xform ]   ████████████████████  done   12,400r  │
│  enrich     [xform ]   █████████████░░░░░░░  run    8,211r   │
│  validate   [xform ]   ░░░░░░░░░░░░░░░░░░░░  wait            │
│  branch     [fanout]   ░░░░░░░░░░░░░░░░░░░░  wait            │
│  to-avro    [xform ]   ░░░░░░░░░░░░░░░░░░░░  wait            │
│  to-kafka   [sink  ]   ░░░░░░░░░░░░░░░░░░░░  wait            │
│                                                               │
│  Elapsed: 4.2s  Throughput: 1,955 rec/s  Errors: 0           │
└───────────────────────────────────────────────────────────────┘
```

---

## TLA+ Model

AirGraph's executor is a strong TLA+ candidate. The ready queue + parallel dispatch
pattern has classic distributed-scheduler races:

- `NoDuplicateExecution`: no node executes more than once per graph-run
- `NoOrphanedNode`: every non-source node eventually executes if all its inputs complete
- `TopologicalOrder`: no node begins execution before all its input ports are satisfied
- `NoStaleOutput`: a node's output is never consumed before the node completes

These will be specified in `tla/airgraph_executor.tla` and checked with TLC using a
bounded model (3 nodes, 2 parallel workers, 2 input records).

---

## File Layout

```
AirGraph/
  VERSION                  0.1.0
  README.md
  CLAUDE.md
  CHANGELOG.md
  LICENSE                  MIT
  .gitignore
  run-tests.sh

  src/
    graph.airl             # public API: graph-new, graph-node, graph-run, etc.
    builder.airl           # graph construction and acyclicity validation (DFS)
    scheduler.airl         # topological sort → wave-ordered ready queue
    executor.airl          # airline-backed async dispatch, reactor state machine
    connectors/
      kafka.airl           # kafka-source / kafka-sink (AIRL_castle)
      http.airl            # http-source / http-sink (AIReqL)
      mcp.airl             # mcp-tool-node (AirTraffic)
      file.airl            # file-source / file-sink
      const.airl           # const-source
    contracts.airl         # Z3 edge contract verification bridge (airl-solver)
    metrics.airl           # NodeMetrics accumulator
    tui.airl               # canopy live progress overlay
    dot.airl               # Graphviz DOT emitter (AIRLchart bridge)
    util.airl              # topological sort helpers, port name parsing

  tests/
    builder_test.airl      # acyclicity detection, port resolution, contract checks
    scheduler_test.airl    # topological ordering, wave computation
    executor_test.airl     # node dispatch, error modes, retry logic
    connector_test.airl    # const-source/sink round-trip, file source/sink
    integration_test.airl  # full pipeline: const-source → transforms → file-sink

  tla/
    airgraph_executor.tla  # TLA+ model of executor scheduler
    MC_airgraph.cfg        # TLC bounds: 3 nodes, 2 workers, 2 records

  examples/
    etl/
      main.airl            # Kafka → parse → enrich → validate → Kafka
    agent-pipeline/
      main.airl            # HTTP source → MCP summarizer → file sink
    kv-transform/
      main.airl            # const-source → map transform → file-sink (no I/O deps)
```

---

## Example: ETL Pipeline

```airl
(require "airgraph/graph")
(require "airgraph/connectors/kafka")
(require "airgraph/connectors/http")
(require "airl/json")

(fn parse-event [raw]
  (json-decode raw))

(fn enrich-user [event]
  (assoc event "region" (lookup-region event["user-id"])))

(fn route-by-type [event]
  (cond
    (= event["type"] "purchase") {"ingest" event}
    (= event["type"] "audit")    {"audit"  event}
    true                         {"drop"   event}))

(let g
  (-> (graph-new "purchase-etl")
    (graph-source  "raw"       (kafka-source {:topic "raw-events" :group "etl-v1"}))
    (graph-node    "parse"     parse-event     ["raw"])
    (graph-node    "enrich"    enrich-user     ["parse"])
    (graph-fan-out "branch"    route-by-type   ["enrich"])
    (graph-node    "to-avro"   avro-encode     ["branch.ingest"])
    (graph-node    "to-json"   json-pretty     ["branch.audit"])
    (graph-sink    "kafka-out" (kafka-sink {:topic "processed"}) ["to-avro"])
    (graph-sink    "audit-log" (http-sink {:url webhook-url})    ["to-json"])))

(let build-result (graph-build g))
(if (not build-result["ok"])
  (do (for-each build-result["errors"] println) (exit 1)))

(graph-run g {:on-error "retry" :max-retries 3 :tui true})
```

---

## Example: Agent Pipeline (MCP tools as nodes)

```airl
(require "airgraph/graph")
(require "airgraph/connectors/http")
(require "airgraph/connectors/mcp")
(require "airgraph/connectors/file")

(let g
  (-> (graph-new "doc-summarizer")
    (graph-source "fetch"     (http-source {:url doc-index-url}))
    (graph-node   "parse-toc" extract-urls-fn   ["fetch"])
    (graph-node   "summarize" (mcp-tool-node {:tool "summarize" :server "mynameisairl"})
                              ["parse-toc"])
    (graph-node   "format"    format-markdown-fn ["summarize"])
    (graph-sink   "write"     (file-sink {:path "summary.md" :mode "overwrite"})
                              ["format"])))

(graph-run g {:on-error "skip"})
```

---

## Acceptance Criteria

- **Acyclicity:** `graph-build` rejects any graph containing a cycle; error message names the cycle
- **Topological order:** No node begins execution before all its input ports are satisfied (enforced by scheduler; verified by TLA+ model)
- **Parallel branches:** Two independent branches in the same wave execute concurrently via `airline` futures; wall time ≈ max(branch latency), not sum
- **Fan-out routing:** `route-by-type` returns `{"audit" v}` → only `branch.audit` consumers fire
- **Fan-in merge:** `graph-fan-in` waits for all input ports before invoking merge-fn
- **Error modes:** fail-fast stops at first error; skip propagates nil; retry re-executes up to limit
- **Z3 contracts:** `graph-node-with-contract` with a verifiable postcondition passes `graph-build`; a falsifiable postcondition fails `graph-build` with a counterexample
- **canopy TUI:** `graph-run` with `{:tui true}` renders live node status without corrupting output
- **DOT export:** `graph-dot` emits valid Graphviz DOT; `dot -Tsvg` produces a renderable graph
- **No mutation:** All graph state is threaded explicitly; no mutable global state; safe to run multiple pipelines concurrently

---

## Invariants

1. **DAG Integrity:** A graph accepted by `graph-build` is acyclic and all input ports are resolvable
2. **Output Immutability:** A node's output value is never modified after it is recorded
3. **Single Execution:** Each node executes exactly once per `graph-run` invocation
4. **Ordering:** If node B depends on node A, B starts only after A completes
5. **Isolation:** A node function receives only its declared inputs; it cannot read other nodes' outputs directly

---

## Dependencies

| Dependency | Version | Purpose |
|------------|---------|---------|
| `airline` | ≥0.3.0 | Async node execution, work-stealing parallelism |
| `AIRL_castle` | ≥0.4.0 | Kafka source/sink connectors |
| `AIReqL` | ≥0.2.0 | HTTP source/sink connectors |
| `AirTraffic` | ≥0.1.0 | MCP tool nodes |
| `canopy` | ≥0.1.0 | Live TUI progress overlay |
| `AIRLchart` | ≥0.1.0 | DOT graph export |
| `stdlib` | latest | json, collections, string, io |

---

## Rollout Plan

| Version | Scope |
|---------|-------|
| **0.1.0** | `graph-new`, `graph-node`, `graph-sink`, `graph-build` (acyclicity + port resolution), `graph-run` (synchronous, transforms only, fail-fast), `const-source`, `file-source`/`file-sink`, full unit + integration tests |
| **0.2.0** | `airline` integration — parallel branch execution, async source/sink dispatch; Kafka + HTTP connectors; `graph-run-stream` |
| **0.3.0** | `graph-fan-out`, `graph-fan-in`; `skip` and `retry` error modes; `graph-stats`; `graph-dot` (AIRLchart); `graph-tui` (canopy) |
| **0.4.0** | `graph-node-with-contract` (Z3 edge contracts); MCP tool nodes (AirTraffic); `graph-node-opts` per-node overrides; examples/ |
| **0.5.0** | TLA+ executor model; distributed execution across AirRaft cluster nodes; production hardening (back-pressure, connection retry, metrics export) |

---

## Registration

Add to workflow project registry (`CLAUDE.md` and `db/`):

```
repos/AirGraph | AIRL | DAG pipeline framework
```

Add to ECOSYSTEM.md in `~/repos/AIRL` under Libraries.
