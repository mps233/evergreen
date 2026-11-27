#!/opt/homebrew/bin/bash
# 自动维护分类：报告里标了 `| apply |` 的条目视为日常维护，
# 直接写入 decisions.md 的 apply 行，不需要人工裁决。
#
# 安全边界：
#   - 只处理 `| apply |` 标题，`| review |` 留给巡检 agent 在 Upstream Watch tab 直接问用户。
#   - pinned / vendored 目标永远不自动实施。
#   - 同一 target + 版本已有决定时不重复写入。
set -euo pipefail

REPORT="${1:?用法: classify.sh <报告路径> [decisions路径] [日期]}"
DECISIONS="${2:-${UW_DECISIONS:?UW_DECISIONS not set; run through bin/daily.sh or export it}}"
TODAY="${3:-$(date +%F)}"

python3 - "$REPORT" "$DECISIONS" "$TODAY" <<'PY'
import json
import os
import re
import sys
from pathlib import Path

report_path, decisions_path, today = sys.argv[1:4]
report = Path(report_path).read_text(encoding='utf-8')
decisions = Path(decisions_path)
targets_path = Path(os.environ.get('UW_TARGETS', '')) if os.environ.get('UW_TARGETS') else None
targets = {}
if targets_path:
    try:
        targets = json.loads(targets_path.read_text(encoding='utf-8'))
    except Exception:
        targets = {}

# 不允许自动实施的 target：来自 profile 的 policy.denyAutoApply。
DENY = set()
try:
    _profile = json.loads(Path(os.environ['UW_PROFILE_JSON']).read_text(encoding='utf-8'))
    DENY = set((_profile.get('policy') or {}).get('denyAutoApply') or [])
except Exception:
    DENY = set()

heading_re = re.compile(r'^###\s+(\S+)\s+(\S+)\s+→\s+(\S+)')
decision_re = re.compile(r'\|\s*([^|]+?)\s*\|\s*([^|]+?)\s*\|\s*(apply|done|ignore|watch|manual|superseded|visual-ok)\s*\|')

existing = set()
if decisions.exists():
    for line in decisions.read_text(encoding='utf-8').splitlines():
        m = decision_re.search(line)
        if m:
            existing.add((m.group(1).strip(), m.group(2).strip()))

added = []
skipped = []
for line in report.splitlines():
    if not line.startswith('### ') or '| apply |' not in line:
        continue
    m = heading_re.match(line)
    if not m:
        continue
    target, old, new = m.group(1), m.group(2), m.group(3)
    if targets and target not in targets:
        base = target.rsplit('/', 1)[-1]
        if base in targets:
            target = base
    if target in DENY or (targets.get(target) or {}).get('ecosystem') == 'external':
        skipped.append((target, 'pinned/vendored/external'))
        continue
    if (target, new) in existing:
        skipped.append((target, 'already decided'))
        continue
    added.append(f'- {today} | {target} | {new} | apply | 自动：日常维护（{old} → {new}）')

if added:
    with decisions.open('a', encoding='utf-8') as f:
        for line in added:
            f.write(line + '\n')

print(f'classify: added={len(added)} skipped={len(skipped)}')
for target, reason in skipped:
    print(f'  skip {target}: {reason}')
PY
