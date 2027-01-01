#!/bin/bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 naturalTuna — https://github.com/naturalTuna/pg_project
# docs/ai-guide.md 가 스크립트와 맞는지: 응답 파일 항목, 옵션, 지원 PG 범위 (DB 필요 없음)
set -uo pipefail
cd "$(dirname "$0")/../.."
A=docs/ai-guide.md; bad=0
need() { grep -qF -- "$1" "$A" || { echo "  ✘ $A 에 없음: $1"; bad=1; }; }
for k in $(grep -oE '^#?[A-Z][A-Z_]+=' pg_installer/install.conf.sample | tr -d '#=' | sort -u); do need "\`$k\`"; done
# 문서에만 있고 응답 파일에는 없는 이름
for k in $(sed -n '/^## 5\. 응답 파일/,/^## 6\./p' "$A" | grep '^| `' | cut -d'|' -f2 | grep -oE '[A-Z][A-Z_]+' | sort -u); do
    grep -qE "^#?$k=" pg_installer/install.conf.sample || { echo "  ✘ install.conf.sample 에 없는 항목: $k"; bad=1; }
done
for o in $(bash pg_installer/uninstall.sh --help 2>/dev/null | grep -oE '^ +(-[yc], )?--[a-z-]+' | grep -oE -- '--[a-z-]+' | grep -v dry-run); do need "$o"; done
for o in $(sed -nE 's/^ +(--[a-z-]+)\).*/\1/p' pg_installer/ha_test.sh pg_download.sh); do need "$o"; done
R=$(python3 -c 'import json;p=json.load(open("pg_installer/manifest.json"))["requires"]["pg"];print(p["min"],"~",p["max"])')
need "| PostgreSQL | $R |"
[[ $bad == 0 ]] && echo "✔ 문서와 스크립트가 일치"
exit $bad
