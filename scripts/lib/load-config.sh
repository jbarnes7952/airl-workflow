#!/usr/bin/env bash
# Load central workflow config from config/config.yaml into env vars.
# Source this file — do not execute it directly.
#
# Env vars are set only if not already exported, so shell-level overrides
# always win. If config/config.yaml does not exist, the existing env vars
# (or their hardcoded defaults elsewhere) are left untouched.

if [ "${_ATC_CONFIG_LOADED:-0}" = "1" ]; then return 0; fi
_ATC_CONFIG_LOADED=1

_load_cfg_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
_load_cfg_file="${ATC_CONFIG:-${_load_cfg_dir}/config/config.yaml}"

if [ ! -f "$_load_cfg_file" ]; then
    return 0
fi

# Parse the YAML with Python (no PyYAML dependency — handles our simple
# nested-scalar structure only). Emits `export KEY=value` lines.
_load_cfg_exports="$(python3 - "$_load_cfg_file" <<'PY'
import re, os, shlex, sys

def parse_yaml(path):
    flat = {}
    ancestors = []  # list of (indent, key)
    with open(path) as f:
        for line in f:
            raw = line.rstrip('\n')
            if not raw.strip() or raw.strip().startswith('#'):
                continue
            indent = len(raw) - len(raw.lstrip())
            content = raw.strip()
            # Strip inline comments
            if ' #' in content:
                content = content[:content.index(' #')].strip()
            m = re.match(r'^([A-Za-z_][A-Za-z0-9_]*)\s*:\s*(.*)', content)
            if not m:
                continue
            key, value = m.group(1), m.group(2).strip()
            while ancestors and ancestors[-1][0] >= indent:
                ancestors.pop()
            prefix = '.'.join(a[1] for a in ancestors)
            full_key = f"{prefix}.{key}" if prefix else key
            if value:
                flat[full_key] = value
            else:
                ancestors.append((indent, key))
    return flat

cfg = parse_yaml(sys.argv[1])
home = os.environ.get('HOME', '')

EXPORTS = [
    ('atc.mcp_url',            'ATC_MCP_URL'),
    ('atc.host',               'ATC_HOST'),
    ('atc.port',               'ATC_PORT'),
    ('atc.postgres.host',      'PGHOST'),
    ('atc.postgres.port',      'PGPORT'),
    ('atc.postgres.user',      'PGUSER'),
    ('atc.postgres.database',  'PGDATABASE'),
    ('timeouts.db_connect_seconds', 'PGCONNECT_TIMEOUT'),
    ('gitea.url',              'GITEA_URL'),
    ('gitea.org',              'GITEA_ORG'),
    ('agents.spawn_model',     'ATC_SPAWN_MODEL'),
    ('agents.max_supervisors', 'ATC_MAX_SUPERVISORS'),
    ('paths.tokens_dir',       'AIRL_TOKENS_DIR'),
    ('paths.workflow_root',    'AIRL_WORKFLOW_ROOT'),
    ('paths.g3_binary',        'G3_BINARY'),
    ('paths.airl_stdlib',      'AIRL_STDLIB'),
    ('paths.ecosystem',        'AIRL_ECOSYSTEM'),
    ('nas.host',               'NAS_HOST'),
]

for cfg_key, env_var in EXPORTS:
    if cfg_key not in cfg:
        continue
    if env_var in os.environ:
        continue  # shell override wins
    val = cfg[cfg_key].replace('~', home)
    print(f'export {env_var}={shlex.quote(val)}')
PY
)" || true

if [ -n "$_load_cfg_exports" ]; then
    eval "$_load_cfg_exports"
fi

unset _load_cfg_dir _load_cfg_file _load_cfg_exports
