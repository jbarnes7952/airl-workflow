# Getting Started

## Prerequisites

- **Claude Code CLI** (`claude`) installed and authenticated
- **ATC** running on your NAS (see [Infrastructure](infrastructure.md))
- **Gitea** accessible at the configured host (see `config/config.yaml`)
- **psql** (PostgreSQL client) for operator recovery scripts
- **tmux** (recommended — Supervisors open in split panes when running inside a tmux session)
- **Python 3.10+** on the operator machine

## 1. Clone the repo

```bash
git clone <gitea-url>/MinimumBuilds/airl-workflow ~/repos/airl-workflow
cd ~/repos/airl-workflow
```

## 2. Configure

Copy the example config and adjust for your environment:

```bash
cp config/config.example.yaml config/config.yaml
$EDITOR config/config.yaml
```

At minimum, set:
- `atc.host` / `atc.port` — where ATC MCP is running
- `atc.postgres.*` — Postgres connection details
- `gitea.host` / `gitea.port` — your Gitea instance
- `paths.workflow_root` — absolute path to this checkout on the operator machine

See [Configuration](configuration.md) for all options.

## 3. Set up your ATC bearer token

The Director needs a bearer token to authenticate with ATC. Mint one on the NAS:

```bash
ssh user@${NAS_HOST} bash /volume1/docker/atc/bin/add-user.sh \
  --role director <your-username>
```

Store the token:

```bash
mkdir -p ~/.config/airl/tokens && chmod 700 ~/.config/airl/tokens
printf '%s' '<token>' > ~/.config/airl/tokens/director
chmod 600 ~/.config/airl/tokens/director
```

Alternatively, export it in your shell: `export ATC_DIRECTOR_TOKEN=<token>`

## 4. Register the ATC MCP server with Claude Code

```bash
claude mcp add atc --transport sse http://${ATC_HOST}:${ATC_PORT}/sse \
  --header "Authorization: Bearer $(cat ~/.config/airl/tokens/director)"
```

Verify it's connected:

```bash
claude mcp list
# atc: Connected
```

## 5. Launch the Director

```bash
./start-v2
```

The Director will run its startup protocol (health check → register → heartbeat) and then wait for work.

## 6. Give it work

Talk to the Director in natural language:

```
Here's a spec for CairLI: <paste spec or give a file path>
```

```
Fix the argument parser bug in AirMux — details in ~/Downloads/bug-report.md
```

```
Add JSON export to AirVault — the full spec is at artifacts/specs/airvault-json-export.md
```

The Director will ask clarifying questions, decompose the work into issues, dispatch Supervisors, and report back when done.

## Launching the Overseer (optional)

The Overseer is a separate session that monitors the entire Director fleet and consolidates escalations. Run it on any machine that has ATC access:

```bash
bash scripts/start-overseer.sh
```

You need an overseer token (minted similarly to the director token, with `--role overseer`).

## Dashboard

The ATC dashboard runs at `http://${NAS_HOST}:7654` — it shows the live agent tree, issue queue, worktrees, and deploy status.
