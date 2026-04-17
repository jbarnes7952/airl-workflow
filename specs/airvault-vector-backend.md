# Spec: AirVault — ChromaDB Vector Backend via AirPalace

**Date:** 2026-04-11
**Repos:** AirVault (primary), AirPalace (dependency, read-only)
**Status:** Ready for implementation

---

## Context

AirVault currently stores memories in SQLite and searches via `LIKE '%query%'`
(keyword matching). The `storage-search-vec` function is already stubbed with a
comment: "Wire a real embedding backend here when embeddings become available."

AirPalace (a ChromaDB HTTP client) was built as the intended vector backend.
This spec wires them together. The result is a **dual-backend** architecture:
SQLite remains the primary store (metadata, hierarchy, CRUD, list, recent);
ChromaDB is an optional vector index that replaces `LIKE` search when enabled.

ChromaDB embeds documents server-side using its default embedding function
(sentence-transformers). No embedding code is needed in AirVault.

---

## Design

### Dual-backend model

```
store(content)   → SQLite INSERT  +  ChromaDB add-documents   (if vector_enabled)
search(query)    → ChromaDB query → SQLite fetch by IDs       (if vector_enabled)
                 → SQLite LIKE                                 (if !vector_enabled)
delete(id)       → SQLite DELETE  +  ChromaDB delete-documents (if vector_enabled)
list / recent    → SQLite only    (metadata ops, no vector needed)
```

### Storage context

`storage-open` currently returns an `i64` (SQLite handle). With vector support,
callers need access to both the SQLite handle and the palace client. Change the
return type to a **storage context map**:

```airl
{
  "db"              i64     ;; SQLite handle (always present)
  "palace"          Map     ;; palace-connect result (nil if vector disabled)
  "collection_id"   String  ;; ChromaDB collection UUID (nil if vector disabled)
}
```

All functions that currently take `(db : i64)` gain a new signature taking
`(ctx : Map)` and extract `db` via `(map-get ctx "db")`. The palace client and
collection_id are extracted only in vector-path functions.

---

## Config changes (`src/config.airl`)

Add three new keys with defaults:

| Key | Default | Meaning |
|-----|---------|---------|
| `vector_enabled` | `"false"` | Enable ChromaDB vector search |
| `chromadb_host` | `"localhost"` | ChromaDB server host |
| `chromadb_port` | `"8000"` | ChromaDB server port (string, parse to i64) |

`vector_enabled` is already present in `default-config` as `"false"`. Add
`chromadb_host` and `chromadb_port` to the same map.

Add accessor helpers:
```airl
(defn vector-enabled? :pub :sig [(cfg : Map) -> Bool] ...)
(defn chromadb-host   :pub :sig [(cfg : Map) -> String] ...)
(defn chromadb-port   :pub :sig [(cfg : Map) -> i64] ...)
```

---

## Storage changes (`src/storage.airl`)

### `storage-open` — return context map

```airl
(defn storage-open :pub
  :sig [(path : String) (cfg : Map) -> Map]
  :body
    (do
      (storage-ensure-dir path)
      (let (db : i64 (vlt-sqlite-open path))
        (do
          (storage-init db)
          (kg-init db)
          (if (vector-enabled? cfg)
            (let (client : Map (palace-connect (chromadb-host cfg) (chromadb-port cfg)))
              (let (coll-id : String (vec-ensure-collection client (map-get-or cfg "collection" "airvault_drawers")))
                (map-from ["db" db "palace" client "collection_id" coll-id])))
            (map-from ["db" db "palace" nil "collection_id" nil]))))))
```

### `vec-ensure-collection` — get or create

```airl
(defn vec-ensure-collection
  :sig [(client : Map) (name : String) -> String]
  :body
    (let (existing : _ (palace-get-collection client name))
      (if (= existing nil)
        (palace-create-collection client name)
        (map-get-or existing "id" ""))))
```

### `storage-store` — dual-write

After the SQLite INSERT, if vector is enabled, add to ChromaDB:
```airl
;; existing SQLite insert (unchanged)
(vlt-sqlite-exec db sql)
;; vector dual-write
(if (not (= (map-get ctx "palace") nil))
  (palace-add-documents
    (map-get ctx "palace")
    (map-get ctx "collection_id")
    [id]
    [content]
    [(map-from ["wing" wing "room" room "hall" hall "source" source])])
  nil)
```

### `storage-search-vec` — real vector search

Replace the LIKE fallback with ChromaDB query when palace is available:
```airl
(defn storage-search-vec :pub
  :sig [(ctx : Map) (query : String) (wing : String) (n : i64) -> List]
  :body
    (let (palace : _ (map-get ctx "palace"))
      (if (= palace nil)
        ;; fallback: LIKE search via SQLite
        (storage-search (map-get ctx "db") query wing)
        ;; vector path: query ChromaDB → fetch full rows from SQLite by ID
        (let (where-filter : _ (if (= wing "") nil (map-from ["wing" (map-from ["$eq" wing])])))
             (results : List (palace-query palace (map-get ctx "collection_id") [query] n where-filter))
          (let (ids : List (map (fn [r] (map-get r "id")) results))
            (fetch-drawers-by-ids (map-get ctx "db") ids))))))
```

### `fetch-drawers-by-ids` — bulk fetch by ID list

```airl
(defn fetch-drawers-by-ids
  :sig [(db : i64) (ids : List) -> List]
  :body
    (if (empty? ids) []
      (let (placeholders : String (join (map (fn [id] (str "'" (sql-escape id) "'")) ids) ", "))
        (vlt-sqlite-query db
          (str "SELECT id, wing, room, hall, content, source, created_at "
               "FROM drawers WHERE id IN (" placeholders ") "
               "ORDER BY created_at DESC")))))
```

### `storage-delete` — dual-delete

After the SQLite DELETE, if palace is present, also delete from ChromaDB:
```airl
(if (not (= (map-get ctx "palace") nil))
  (palace-delete-documents (map-get ctx "palace") (map-get ctx "collection_id") [id])
  nil)
```

### Signatures to update (db → ctx)

These functions take `(db : i64)` today and must accept `(ctx : Map)` instead,
extracting `(map-get ctx "db")` internally:

- `storage-store`
- `storage-search`
- `storage-search-vec`
- `storage-search-wing`
- `storage-search-recent`
- `storage-list`
- `storage-delete`
- `storage-delete-by-source`

---

## Call-site updates

### `main.airl`

`storage-open` now takes `cfg` as a second argument and returns a Map:
```airl
;; before
(let (db : i64 (storage-open db-path))
  ...)
;; after
(let (ctx : Map (storage-open db-path cfg))
  ...)
```

Pass `ctx` instead of `db` to `run-cli` and `run-mcp-server`.

### `src/cli.airl` and `src/mcp.airl`

Rename all `db` parameters to `ctx`. Each call to a storage function already
passes `db` as the first arg — change to `ctx`.

### Other modules referencing `db`

Check: `knowledge_graph.airl`, `audit.airl`, `layers.airl`, `miner.airl`,
`convo_miner.airl`, `repair.airl`, `onboarding.airl`. Any that call
`vlt-sqlite-*` directly use the raw `db i64` and are unaffected. Only those
calling the public `storage-*` functions need updating.

---

## Build changes (`build.sh` / `README.md`)

Add `AirPalace` source files to the compile command:
```bash
$G3 -- \
  $STDLIB/json.airl $STDLIB/string.airl $STDLIB/map.airl $STDLIB/path.airl \
  $AIRPALACE/src/client.airl \
  $AIRPALACE/src/palace.airl \
  src/config.airl src/storage.airl src/audit.airl ... src/mcp.airl \
  main.airl -o airvault
```

Add `AIRPALACE_DIR` env var (default `../AirPalace`).

---

## Tests (`tests/test_airvault.airl`)

Add a test group `run-vector-tests` covering:

1. `vector-enabled?` returns false for default config
2. `vector-enabled?` returns true when `vector_enabled = "true"` in config
3. `chromadb-host` / `chromadb-port` return defaults when not set
4. `storage-open` with `vector_enabled=false` returns ctx with `palace=nil`
5. `fetch-drawers-by-ids` with empty list returns `[]`
6. `fetch-drawers-by-ids` with known IDs returns matching rows
7. `storage-search-vec` with `palace=nil` falls back to LIKE (offline-safe)

Vector-path integration tests (require live ChromaDB — mark as optional):
- store → ChromaDB add succeeds
- search-vec → returns semantically relevant result
- delete → removes from both backends

---

## Acceptance criteria

- `vector_enabled=false` (default): all existing tests pass, behaviour unchanged
- `vector_enabled=true` with live ChromaDB:
  - `airvault cli store` writes to both backends
  - `airvault cli search` returns results ranked by semantic similarity
  - `airvault cli delete` removes from both backends
  - `airvault mcp` tools (`store`, `search`, `list`, `delete`) all work
- No changes to the CLI or MCP interface — callers are unaffected
- `storage-search-vec` gracefully falls back to LIKE if ChromaDB is unreachable

---

## Out of scope

- Backfill migration (syncing existing SQLite records into ChromaDB)
- Custom embedding model selection
- ChromaDB auth / remote deployment
- Hybrid re-ranking (vector + keyword fusion)
