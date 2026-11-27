#!/opt/homebrew/bin/bash
# Clean stale decisions: if a target's latest decision is done/ignore/watch/manual,
# older `| apply |` lines for that target are marked `| superseded |`.
# Default is dry-run; pass --apply to write decisions.md.
#
# Usage: bash bin/clean-decisions.sh [--apply]

set -uo pipefail
DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=lib/common.sh
source "$DIR/lib/common.sh"

WRITE=0
[[ "${1:-}" == "--apply" ]] && WRITE=1

python3 - "$DECISIONS" "$WRITE" <<'PY'
import re
import sys

path, write = sys.argv[1], sys.argv[2] == '1'
lines = open(path, encoding='utf-8').read().splitlines()
parsed = []
last = {}
for i, line in enumerate(lines):
    m = re.match(r'^-\s*([^|]+?)\s*\|\s*([^|]+?)\s*\|\s*([^|]+?)\s*\|\s*(apply|done|ignore|watch|manual|superseded|visual-ok)\s*\|', line)
    if not m:
        continue
    target, version, action = m.group(2).strip(), m.group(3).strip(), m.group(4)
    parsed.append((i, target, version, action))
    last[target] = i

changed = []
out = list(lines)
for i, target, version, action in parsed:
    if action != 'apply':
        continue
    if target in last and last[target] > i and parsed:
        # Only supersede when the target's latest decision is not apply.
        latest_action = next((a for (j, t, v, a) in reversed(parsed) if t == target), '')
        if latest_action in ('done', 'ignore', 'watch', 'manual', 'superseded'):
            out[i] = lines[i].replace('| apply |', '| superseded |', 1)
            changed.append((target, version, latest_action))

for target, version, latest_action in changed:
    print(f'  {target} {version}: apply -> superseded (latest: {latest_action})')

if not changed:
    print('没有需要清理的旧 apply 行')
    sys.exit(0)

if not write:
    print(f'\n上述 {len(changed)} 行未写入；加 --apply 执行。')
    sys.exit(0)

open(path, 'w', encoding='utf-8').write('\n'.join(out) + '\n')
print(f'\n已写入 {len(changed)} 行。')
PY
