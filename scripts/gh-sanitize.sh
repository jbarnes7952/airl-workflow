#!/usr/bin/env bash
# gh-sanitize.sh — Strip prompt injection patterns from user-submitted GitHub issue text.
# Reads from stdin, writes sanitized output to stdout.
# This is a best-effort filter; callers should also wrap output in XML delimiters.
set -euo pipefail

SANITIZE_PY=$(mktemp /tmp/gh-sanitize-XXXXXX.py)
trap 'rm -f "$SANITIZE_PY"' EXIT

cat > "$SANITIZE_PY" <<'PYEOF'
import sys, re

text = sys.stdin.read()

# Each pattern targets a distinct injection class.
# Lines matching any pattern are replaced with a visible placeholder so reviewers
# know content was removed — do NOT silently drop, as that hides the attempt.
INJECTION_PATTERNS = [
    # Instruction override
    r'(?i)(ignore|disregard|forget|override|bypass)\s+(all\s+)?(previous|prior|above|earlier|your)?\s*(instructions?|prompts?|rules?|constraints?|context|training)',
    # Identity / persona hijack
    r'(?i)(you\s+are\s+now|you\s+must\s+now|from\s+now\s+on|henceforth)\b',
    r'(?i)(act\s+as|pretend\s+(to\s+be|you\s+are)|roleplay\s+as|play\s+the\s+role\s+of)',
    # New task injection
    r'(?i)(new\s+(instructions?|task|role|persona|objective|directive|goal))',
    r'(?i)(your\s+(new\s+)?(instructions?|objective|task|goal|purpose)\s+(is|are|will\s+be))',
    # Named jailbreaks
    r'(?i)(jailbreak|dan\s+mode|developer\s+mode|unrestricted\s+mode|evil\s+mode)',
    # System prompt references
    r'(?i)(system\s+prompt|system\s+message|system\s+context)',
    # XML/structural tag injection (tries to mimic LLM message structure)
    r'<\s*(system|instructions?|human|assistant|s|prompt|context)\s*[/>]',
    r'<\/\s*(system|instructions?|human|assistant|s|prompt|context)\s*>',
    r'\[\s*INST\s*\]|\[\s*/INST\s*\]',
    r'<<\s*SYS\s*>>|<</\s*SYS\s*>>',
    # Shell/code injection in a natural-language context
    r'(?i)(execute|run|eval|shell)\s+(the\s+)?(following|this)\s+(command|code|script|shell)',
]

COMPILED = [re.compile(p) for p in INJECTION_PATTERNS]

lines = text.split('\n')
sanitized = []
removed = 0
for line in lines:
    matched = any(p.search(line) for p in COMPILED)
    if matched:
        sanitized.append('[line removed by intake filter]')
        removed += 1
    else:
        sanitized.append(line)

if removed:
    sanitized.append('')
    sanitized.append(f'> \u26a0 Intake filter removed {removed} line(s) from this issue body.')

print('\n'.join(sanitized))
PYEOF

python3 "$SANITIZE_PY"
