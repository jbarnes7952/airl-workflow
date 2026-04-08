# Spec: AirRaft — RAFT Consensus SDK for AIRL

**Date:** 2026-04-04  
**Repo:** `~/repos/AirRaft` (new, `minimumbuilds/AirRaft`)  
**Language:** AIRL  
**Version:** 0.1.0  
**Bump type:** minor (new project)

---

## Problem

AIRL services that need distributed coordination — replicated state machines, leader
election, distributed locks, consensus-gated writes — have no standard primitive for it.
Each service would have to hand-roll its own consensus protocol, which is notoriously
error-prone. RAFT is the most understandable correct consensus algorithm; AirRaft makes
it a reusable SDK.

## Goal

A pure-AIRL RAFT implementation that:

1. Works over `airline`'s async TCP transport
2. Exposes a simple callback API for user-defined state machines
3. Threads all state explicitly (no mutation) via the reactor pattern
4. Is embeddable: your service `require`s AirRaft and calls `raft-new` / `raft-start`

## Scope

- **In scope:** Leader election, log replication, log compaction (snapshots), cluster
  membership changes (add/remove peer), linearizable reads via lease/quorum read
- **Out of scope:** Multi-Raft (partitioned keyspace), joint consensus membership changes
  (single-server changes only), Byzantine fault tolerance

---

## Architecture

```
User service
  └── raft-propose(state, entry)           # submit a command
  └── raft-start(config, apply-fn)         # start the reactor loop

AirRaft core
  ├── election timer (set-timer → airline reactor)
  ├── heartbeat timer (leader only)
  ├── peer TCP connections (async-tcp-connect per peer)
  └── RPC dispatch (RequestVote, AppendEntries, InstallSnapshot)

airline reactor
  ├── async-tcp-accept (incoming RPCs)
  ├── async-tcp-connect (outgoing to peers)
  └── set-timer (election / heartbeat timeouts)
```

All state flows through the reactor as `(RaftState, Event) → (RaftState, [Effect])`.
Effects are interpreted by the reactor engine (send RPC, persist entry, call apply-fn).

---

## Data Structures

### RaftConfig

```airl
# Constructed by caller, passed to raft-start
{
  "node-id"         String    # unique node identifier, e.g. "node-1"
  "peers"           [String]  # list of peer addresses "host:port"
  "election-min-ms" i64       # default 150
  "election-max-ms" i64       # default 300
  "heartbeat-ms"    i64       # default 50
  "data-dir"        String    # path prefix for persistent storage
  "port"            i64       # TCP port to listen on
}
```

### RaftState (internal, threaded through reactor)

```airl
{
  # Persistent (must survive restart)
  "current-term"    i64       # latest term seen
  "voted-for"       String    # candidate-id voted for in current term, "" = none
  "log"             [LogEntry]

  # Volatile
  "role"            String    # "follower" | "candidate" | "leader"
  "leader-id"       String    # "" if unknown
  "commit-index"    i64       # index of highest committed entry
  "last-applied"    i64       # index of last entry applied to state machine

  # Leader only (reset on election)
  "next-index"      {String -> i64}   # peer-id -> next log index to send
  "match-index"     {String -> i64}   # peer-id -> highest replicated index
  "votes-granted"   {String -> Bool}  # peer-id -> vote received?

  # Timeouts
  "election-deadline-ms"  i64
  "last-heartbeat-ms"     i64

  # User state machine (opaque, threaded through)
  "app-state"       Any
}
```

### LogEntry

```airl
{"term" i64 "index" i64 "data" String}
# data is application-defined (JSON-encoded command)
```

### RPC Messages (JSON over TCP, length-prefixed)

All messages: 4-byte big-endian length + JSON payload.

**RequestVote RPC**
```json
{
  "type": "request-vote",
  "term": 3,
  "candidate-id": "node-1",
  "last-log-index": 42,
  "last-log-term": 2
}
```

**RequestVote Reply**
```json
{"type": "request-vote-reply", "term": 3, "vote-granted": true}
```

**AppendEntries RPC** (also used as heartbeat when entries=[])
```json
{
  "type": "append-entries",
  "term": 3,
  "leader-id": "node-1",
  "prev-log-index": 41,
  "prev-log-term": 2,
  "entries": [{"term": 3, "index": 42, "data": "{\"cmd\":\"set\",\"k\":\"x\",\"v\":\"1\"}"}],
  "leader-commit": 41
}
```

**AppendEntries Reply**
```json
{"type": "append-entries-reply", "term": 3, "success": true, "match-index": 42}
```

**InstallSnapshot RPC**
```json
{
  "type": "install-snapshot",
  "term": 3,
  "leader-id": "node-1",
  "last-included-index": 100,
  "last-included-term": 3,
  "data": "<base64-encoded snapshot>"
}
```

**InstallSnapshot Reply**
```json
{"type": "install-snapshot-reply", "term": 3}
```

---

## Public API

### `raft-new(config) → RaftState`

Creates initial RaftState from config. Loads persisted term/log from `data-dir` if
present; otherwise starts fresh (term=0, empty log, follower).

```airl
(let state (raft-new config))
```

### `raft-start(state, config, apply-fn) → ()`

Starts the reactor event loop. Blocks until the process exits (or the node is removed
from the cluster). Internally:
- Binds TCP listener on `config["port"]`
- Sets election timer
- Runs reactor loop: dispatches incoming RPCs and timer fires to core state machine

```airl
(raft-start state config (fn [app-state entry]
  # called when entry is committed and ready to apply
  # returns new app-state
  (apply-command app-state entry)))
```

### `raft-propose(state, data) → Future<{ok Bool, error String}>`

Submits a command to the RAFT log. Only succeeds if this node is the current leader.
If follower, returns `{ok false, error "not-leader", leader-hint "node-2"}`.
The future resolves when the entry is committed (quorum acknowledged).

```airl
(let result (await (raft-propose state (json-encode command))))
(if result["ok"]
  (println "committed")
  (println (concat "redirect to " result["leader-hint"])))
```

### `raft-read-linearizable(state, query-fn) → Future<Any>`

Issues a linearizable read by confirming leadership (heartbeat quorum) then calling
`query-fn` on the current app-state. Returns the query result without a log roundtrip.

### `raft-snapshot(state, snapshot-data) → RaftState`

Triggers log compaction. Discards log entries up to `last-applied`, stores
`snapshot-data` (caller-serialized app state) in `data-dir`. Returns updated state.
Should be called periodically when the log grows large (e.g., every 1000 entries).

### `raft-add-peer(state, peer-id, addr) → Future<{ok Bool}>`

Single-server membership change: adds `peer-id` at `addr` to the cluster.
Uses a joint-consensus-free single-server approach (Ongaro §4.1). Only leader can
initiate; returns error if follower.

### `raft-remove-peer(state, peer-id) → Future<{ok Bool}>`

Removes `peer-id` from the cluster. If removing the leader, the leader steps down after
the config change is committed.

---

## Core State Machine (internal)

The internal logic follows the RAFT paper directly, implemented as pure functions:

```airl
# Dispatch incoming event to the right handler
(fn raft-step [state event]
  (cond
    (= event["type"] "election-timeout")     (raft-start-election state)
    (= event["type"] "heartbeat-timeout")    (raft-send-heartbeats state)
    (= event["type"] "request-vote")         (raft-handle-request-vote state event)
    (= event["type"] "request-vote-reply")   (raft-handle-vote-reply state event)
    (= event["type"] "append-entries")       (raft-handle-append-entries state event)
    (= event["type"] "append-entries-reply") (raft-handle-ae-reply state event)
    (= event["type"] "install-snapshot")     (raft-handle-snapshot state event)
    (= event["type"] "propose")              (raft-handle-propose state event)
    true                                     state))
```

### Election Timer

```airl
(fn reset-election-timer [state config]
  (let timeout-ms (+ config["election-min-ms"]
                      (mod (random-int) (- config["election-max-ms"]
                                           config["election-min-ms"]))))
  (set-timer state timeout-ms election-timeout-fn))
```

### Starting an Election

```airl
(fn raft-start-election [state]
  (let new-term (+ state["current-term"] 1))
  (let state2 (-> state
    (assoc "role" "candidate")
    (assoc "current-term" new-term)
    (assoc "voted-for" state["node-id"])
    (assoc "votes-granted" {state["node-id"] true})))
  (persist-term-and-vote state2)   # must be durable before sending RPCs
  (broadcast-request-vote state2))
```

### Quorum Check (leader side)

```airl
(fn quorum-reached? [state]
  (let cluster-size (+ 1 (length state["peers"])))
  (let votes (length (filter (fn [v] v) (values state["votes-granted"]))))
  (>= votes (+ 1 (/ cluster-size 2))))
```

### Commit Index Advancement (leader)

After receiving `append-entries-reply`:
```airl
(fn advance-commit-index [state]
  # find highest N where: N > commit-index, log[N].term == current-term,
  # and a majority of match-index[peer] >= N
  (let sorted-matches (sort (values state["match-index"])))
  (let quorum-idx (nth sorted-matches (/ (length sorted-matches) 2)))
  (if (and (> quorum-idx state["commit-index"])
           (= (log-term-at state quorum-idx) state["current-term"]))
    (assoc state "commit-index" quorum-idx)
    state))
```

---

## Persistence

RAFT correctness requires durable writes of `current-term`, `voted-for`, and log entries
before responding to RPCs.

Persistence uses simple newline-delimited JSON files:

```
{data-dir}/
  term          # single line: current term as integer
  voted-for     # single line: node-id string or empty
  log           # newline-delimited JSON, one LogEntry per line
  snapshot      # base64 encoded snapshot blob (if compacted)
  snapshot-meta # {"last-included-index": N, "last-included-term": T}
```

Functions:
- `persist-term-and-vote(state)` — atomic write of term+voted-for
- `persist-log-append(entries)` — append-only write to log file
- `persist-snapshot(state, data)` — write snapshot + truncate log
- `load-persistent-state(data-dir)` — called by raft-new on startup

---

## Transport: airline async TCP

Each peer connection is an independent `async-tcp-connect` future managed by the reactor.

**Outgoing (leader → follower):**
```airl
(fn send-rpc [state peer-id message]
  (let addr (peer-addr state peer-id))
  (let payload (json-encode message))
  (let frame (concat (int32-be (string-length payload)) payload))
  (async-tcp-send state addr frame))
```

**Incoming (all nodes):**
```airl
# In the reactor accept loop:
(fn handle-incoming [state conn]
  (let frame-future (async-tcp-recv-n conn 4))   # read 4-byte length
  (await-then frame-future (fn [len-bytes]
    (let msg-len (bytes-to-int32-be len-bytes))
    (let body-future (async-tcp-recv-n conn msg-len))
    (await-then body-future (fn [body]
      (let event (json-decode body))
      (raft-step state event))))))
```

---

## Concurrency Model

AIRL has no mutation and no threads. All state is passed explicitly. The `airline` reactor
handles one event at a time (no concurrent state access). This makes RAFT's
"server processes one RPC at a time" invariant naturally satisfied — no locks needed.

Election and heartbeat timers are managed via `set-timer`. The reactor fires callbacks
sequentially, so timer + network events interleave safely without races.

---

## File Layout

```
AirRaft/
  VERSION                  0.1.0
  README.md
  CLAUDE.md
  CHANGELOG.md
  LICENSE                  MIT
  .gitignore
  run-tests.sh

  src/
    raft.airl              # public API: raft-new, raft-start, raft-propose, etc.
    state.airl             # RaftState struct helpers, accessors
    election.airl          # election timeout, start-election, vote handling
    replication.airl       # append-entries, log management, commit advancement
    snapshot.airl          # log compaction, InstallSnapshot
    membership.airl        # add-peer, remove-peer
    transport.airl         # TCP framing, RPC send/recv, peer connection mgmt
    persistence.airl       # term/vote/log durable storage
    util.airl              # random-int, int32-be, length-prefix helpers

  tests/
    election_test.airl     # leader election scenarios
    replication_test.airl  # log replication, commit, linearizable reads
    partition_test.airl    # network partition simulation
    snapshot_test.airl     # log compaction, snapshot install
    membership_test.airl   # add/remove peer

  examples/
    kv-store/              # minimal replicated key-value store using AirRaft
      main.airl
      state-machine.airl
```

---

## Example: Replicated Key-Value Store

```airl
(require "airraft/raft")
(require "airl/json")

# State machine: apply committed log entries to KV map
(fn apply-kv [kv-state entry]
  (let cmd (json-decode entry["data"]))
  (cond
    (= cmd["op"] "set")    (assoc kv-state cmd["key"] cmd["value"])
    (= cmd["op"] "delete") (dissoc kv-state cmd["key"])
    true                   kv-state))

# Start a 3-node cluster node
(let config {
  "node-id"         "node-1"
  "peers"           ["node-2:7001" "node-3:7002"]
  "election-min-ms" 150
  "election-max-ms" 300
  "heartbeat-ms"    50
  "data-dir"        "/var/airraft/node-1"
  "port"            7000
})

(let initial-state (raft-new config))
(raft-start initial-state config apply-kv)
```

---

## Acceptance Criteria

- **Leader election**: 3-node cluster elects a leader within 2×election-max-ms after cold start
- **Log replication**: `raft-propose` on leader → entry committed and applied on all nodes within 3 heartbeat intervals
- **Crash recovery**: Node restarts, reloads term/vote/log from disk, rejoins cluster; leader brings it up to date
- **Leader failover**: Kill the leader → new leader elected within 2×election-max-ms; no data loss for committed entries
- **Log compaction**: After 1000 entries, snapshot triggered; new joiner receives snapshot + delta, not full log
- **Membership change**: `raft-add-peer` adds a node; old 2-of-3 quorum transitions to 3-of-4; no committed entries lost
- **Linearizable reads**: `raft-read-linearizable` returns value reflecting all committed writes

---

## Invariants (from RAFT paper)

These must hold at all times and guide test design:

1. **Election Safety**: At most one leader per term
2. **Leader Append-Only**: Leader never overwrites or deletes log entries; only appends
3. **Log Matching**: If two logs contain entry with same index+term, all preceding entries are identical
4. **Leader Completeness**: If entry is committed in term T, all future leaders have that entry
5. **State Machine Safety**: If a node applies log[i] to its state machine, no other node applies a different entry at i

---

## Dependencies

| Dependency | Version | Purpose |
|------------|---------|---------|
| `airline` | ≥0.3.0 | Async TCP transport, reactor, set-timer |
| `stdlib` | latest | json-encode/decode, base64, string ops |

---

## Rollout Plan

1. **0.1.0** — Core: election, replication, persistence, 3-node happy-path passing
2. **0.2.0** — Log compaction (InstallSnapshot)
3. **0.3.0** — Membership changes (add/remove peer)
4. **0.4.0** — Linearizable reads, KV example, full test suite
5. **0.5.0** — Production hardening: back-pressure, connection retry, split-brain detection

---

## Registration

Add to workflow project registry (`CLAUDE.md` and `db/`):

```
repos/AirRaft | AIRL | RAFT consensus SDK
```

Add to ECOSYSTEM.md in `~/repos/AIRL` alongside other SDK repos.
