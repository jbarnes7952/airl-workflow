#!/usr/bin/env bash
# Claude Code UserPromptSubmit hook: remind Director when to use Researcher vs direct dispatch.
#
# Fires before Claude processes each user message. Injects a protocol reminder so the
# Director routes correctly without needing to recall the rule from memory.
#
# Receives: {"prompt": "<user message text>"}  on stdin
# Output (stdout): context injected into Claude's turn before it responds
# Exit 0: always allow (this hook never blocks)

set -euo pipefail

INPUT="$(cat)"
PROMPT="$(echo "$INPUT" | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('prompt',''))" 2>/dev/null || echo "")"

# Only inject for messages that look like task/feature/fix requests.
# Skip short conversational messages, questions, and status checks.
LOWER="$(echo "$PROMPT" | tr '[:upper:]' '[:lower:]')"

# Signals this is a task-shaped message
IS_TASK=0
for KEYWORD in "fix" "add" "implement" "build" "create" "dispatch" "spawn" "issue" "bug" "feature" "update" "refactor" "support" "enable" "integrate" "extend" "port"; do
    if echo "$LOWER" | grep -qw "$KEYWORD"; then
        IS_TASK=1
        break
    fi
done

if [[ "$IS_TASK" -eq 0 ]]; then
    exit 0
fi

cat <<'EOF'
[DIRECTOR PROTOCOL REMINDER]
Before acting on this request, apply the routing rule:

  Clear single-repo issue (target repo is obvious)
    → Dispatch directly to that project's Supervisor. NO Researcher needed.
    → Example: "fix linker error in AirMux" → AirMux Supervisor, no Researcher

  Cross-repo / ambiguous / novel requirement (2+ repos, unclear scope, or no obvious home)
    → Spawn Researcher first via the Researcher Protocol.
    → Example: "add streaming support across CairLI and airline" → Researcher

Team naming: TeamCreate name = bare hostname only (e.g. "the-cube"), never hostname+project.
EOF

exit 0
