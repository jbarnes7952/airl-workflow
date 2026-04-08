# mynameisAIRL — MCP Prompt Server for Teaching AIRL

## Context

AIRL has a comprehensive LLM guide (`AIRL-LLM-Guide.md`, 50KB) specifically written to teach LLMs the language. Currently there's no automated way to inject this into an LLM's context. mynameisAIRL is an MCP server that serves this guide as an MCP **prompt**, so any Claude Code client can connect and get AIRL knowledge on demand.

AirTraffic (the AIRL MCP framework) currently supports tools only. This effort extends it with prompt support, then builds the mynameisAIRL server on top.

## Decisions

- **MCP primitive:** Prompts (single `teach_airl` prompt)
- **Guide delivery:** Read from filesystem at runtime (volume-mounted in Docker)
- **Location:** `~/repos/AIRL/servers/mynameisairl/`
- **Deployment:** Docker container, stdio transport
- **Architecture:** Prompts stored as data in server state (no dispatcher closure needed — prompts are pure data, unlike tools)

## Implementation Steps

### Step 1: Extend AirTraffic with prompt support

**File:** `~/repos/AirTraffic/.worktrees/worker:airtraffic:01/issue-001/src/airtraffic.airl`

Changes (all additive — no breaking changes to existing callers):

1. **Add `"prompts"` key to `airtraffic-new`** (line 54-59)
   - Add `"prompts" []` to the initial server state map

2. **Add `airtraffic-prompt` registration function** (after `airtraffic-tool`, ~line 74)
   - Takes `(server, prompt-def)`, appends to `server["prompts"]`
   - `prompt-def` is a Map with: `"name"`, `"description"`, `"arguments"`, `"messages"`
   - Unlike tools, no role filtering — prompts are universally available
   ```airl
   (defn airtraffic-prompt
     :sig [(server : Map) (prompt-def : Map) -> Map]
     :body (let (prompts : List (map-get server "prompts"))
       (map-set server "prompts" (append prompts prompt-def))))
   ```

3. **Add `airtraffic-handle-prompts-list`** (after tools-list handler)
   - Returns prompt metadata (name, description, arguments) WITHOUT messages
   - Strips `"messages"` from each prompt-def to keep the list response small
   ```airl
   (defn airtraffic-handle-prompts-list
     :sig [(server : Map) (id : Any) -> String]
     :body (let (prompts : List (map-get server "prompts"))
       (let (summaries : List (map prompts (fn [p]
         (map-from ["name" (map-get p "name")
                    "description" (map-get-or p "description" "")
                    "arguments" (map-get-or p "arguments" [])]))))
         (jsonrpc-response id (map-from ["prompts" summaries])))))
   ```

4. **Add `airtraffic-handle-prompts-get`** (after prompts-list)
   - Finds prompt by name from `server["prompts"]`
   - Returns full prompt including `"description"` and `"messages"`
   - Returns error if prompt name not found

5. **Update `airtraffic-handle-initialize`** (line 82-89)
   - Add `"prompts" (map-from ["listChanged" false])` to capabilities

6. **Extend `airtraffic-dispatch`** (line 142-155)
   - Add branches for `"prompts/list"` and `"prompts/get"` in the if/else chain
   - No new parameters — prompt data is in the server state

### Step 2: Write mynameisairl.airl

**File:** `~/repos/AIRL/servers/mynameisairl/mynameisairl.airl`

Structure:
- `mni-parse-args` — parse `--guide <path>` from CLI args
- `mni-resolve-guide-path` — CLI arg > `AIRL_GUIDE` env var > `/data/AIRL-LLM-Guide.md` (Docker default)
- Main entry:
  1. Resolve guide path
  2. Validate file exists
  3. Read guide content via `read-file`
  4. Build prompt-def with messages containing the guide text
  5. Create server via `airtraffic-new "mynameisAIRL" "0.1.0" "supervisor" ""`
  6. Register prompt via `airtraffic-prompt`
  7. Serve via `airtraffic-serve-batch` with no-op tool dispatcher

### Step 3: Write build.sh

**File:** `~/repos/AIRL/servers/mynameisairl/build.sh`

Convenience script that invokes g3 with the AirTraffic framework modules + mynameisairl.airl:
```bash
"$G3" \
    "$AT_ROOT/src/transport.airl" \
    "$AT_ROOT/src/jsonrpc.airl" \
    "$AT_ROOT/src/schema.airl" \
    "$AT_ROOT/src/airtraffic.airl" \
    "$SCRIPT_DIR/mynameisairl.airl" \
    -o "${1:-$SCRIPT_DIR/mynameisairl}"
```

### Step 4: Write Dockerfile

**File:** `~/repos/AIRL/servers/mynameisairl/Dockerfile`

Two-stage build:
- **Builder stage:** Ubuntu 24.04, install Rust toolchain + LLVM deps, build g3, compile mynameisairl
- **Runtime stage:** Minimal Ubuntu 24.04, copy binary + guide file
- Default entrypoint: `mynameisairl --guide /data/AIRL-LLM-Guide.md`

Build context needs files from both AIRL and AirTraffic repos, so include a `docker-build.sh` wrapper that assembles a temporary build context.

### Step 5: Write docker-build.sh

**File:** `~/repos/AIRL/servers/mynameisairl/docker-build.sh`

```bash
#!/usr/bin/env bash
# Assembles build context and runs docker build
# Copies needed files from AIRL and AirTraffic into a temp dir
# then runs: docker build -t mynameisairl .
```

### Step 6: Write tests

**File:** `~/repos/AIRL/servers/mynameisairl/tests/test-mynameisairl.sh`

Following the existing `test-workflow.sh` pattern:

| Test | Method | Assertion |
|------|--------|-----------|
| Initialize | `initialize` | Response has `"mynameisAIRL"`, `"prompts"` in capabilities |
| Prompts list | `prompts/list` | Contains `"teach_airl"` with description |
| Prompts get | `prompts/get` `{"name":"teach_airl"}` | Has `"messages"`, contains guide text |
| Unknown prompt | `prompts/get` `{"name":"bogus"}` | Error response |
| Empty tools | `tools/list` | Returns `{"tools":[]}` |
| Unknown method | `bogus/method` | Method not found error |

### Step 7: Write usage instructions

**File:** `~/repos/AIRL/servers/mynameisairl/README.md`

#### Building the Docker image
```bash
cd ~/repos/AIRL/servers/mynameisairl
bash docker-build.sh
```

#### Installing the MCP server in Claude Code
```bash
# Docker (recommended — no AIRL toolchain needed)
claude mcp add mynameisAIRL -s user -t stdio -- \
    docker run -i --rm mynameisairl

# Docker with custom guide file (volume mount overrides built-in guide)
claude mcp add mynameisAIRL -s user -t stdio -- \
    docker run -i --rm -v /path/to/AIRL-LLM-Guide.md:/data/AIRL-LLM-Guide.md mynameisairl

# Native binary (requires g3 toolchain)
claude mcp add mynameisAIRL -s user -t stdio -- \
    /path/to/mynameisairl --guide ~/repos/AIRL/AIRL-LLM-Guide.md
```

#### Verifying it works
```bash
# Check the server is registered
claude mcp list

# Test it manually
echo '{"jsonrpc":"2.0","id":1,"method":"prompts/list","params":{}}' | \
    docker run -i --rm mynameisairl
```

### Step 8: Update ECOSYSTEM.md

**File:** `~/repos/AIRL/ECOSYSTEM.md`

Add mynameisAIRL entry under Libraries section.

## Key Files

| File | Action |
|------|--------|
| `~/repos/AirTraffic/.worktrees/worker:airtraffic:01/issue-001/src/airtraffic.airl` | Modify — add prompt support |
| `~/repos/AIRL/servers/mynameisairl/mynameisairl.airl` | Create — the server |
| `~/repos/AIRL/servers/mynameisairl/build.sh` | Create — native build script |
| `~/repos/AIRL/servers/mynameisairl/Dockerfile` | Create — Docker image |
| `~/repos/AIRL/servers/mynameisairl/docker-build.sh` | Create — Docker build wrapper |
| `~/repos/AIRL/servers/mynameisairl/tests/test-mynameisairl.sh` | Create — integration tests |
| `~/repos/AIRL/servers/mynameisairl/README.md` | Create — usage + install instructions |
| `~/repos/AIRL/ECOSYSTEM.md` | Modify — add mynameisAIRL entry |
| `~/repos/AIRL/AIRL-LLM-Guide.md` | Read only — the guide content served by the server |

## Verification

1. **Build AirTraffic** — run existing workflow tests to confirm prompt additions don't break tools
2. **Build mynameisairl** — `bash build.sh` compiles without errors
3. **Run tests** — `bash tests/test-mynameisairl.sh` passes all 6 test cases
4. **Docker build** — `bash docker-build.sh` produces image
5. **Docker test** — `echo '{"jsonrpc":"2.0","id":1,"method":"prompts/get","params":{"name":"teach_airl"}}' | docker run -i --rm mynameisairl` returns guide content
6. **Claude Code integration** — `claude mcp add` registers server, `claude mcp list` shows it
