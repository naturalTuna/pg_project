#!/bin/bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 naturalTuna — https://github.com/naturalTuna/pg_project
# =============================================================
# modules.lock 을 각 도구의 최신 GitHub 릴리스로 갱신  [naturalTuna]
#   사용: bash scripts/update_modules_lock.sh        바뀐 내용을 출력하고 modules.lock 을 고침 (커밋은 안 함)
#   .github/workflows/update-modules.yml 이 매달 두 번 실행해서 바뀐 게 있으면 PR 을 만든다.
#
#   - 정식 릴리스(vX.Y.Z)만. 지금보다 낮은 버전으로는 바꾸지 않음
#   - tarball 을 직접 받아 계산한 sha256 이 릴리스의 .sha256 파일과 같아야 기록
#   - 버전은 그대로인데 파일이 바뀌어 있으면 중단 (릴리스 파일 교체 / 변조 의심)
#   - modules.lock 에 없던 도구는 첫 릴리스가 나오면 줄을 추가
# =============================================================
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LOCK_PATH="${MODULES_LOCK_PATH:-${ROOT}/modules.lock}"
API="https://api.github.com/repos/naturalTuna"
DL="https://github.com/naturalTuna"
die() { echo "[update_modules_lock] $*" >&2; exit 1; }
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT

fetch() {        # $1=URL $2=저장 경로. 테스트는 FETCH_CMD 로 바꿔 끼움
    if [[ -n "${FETCH_CMD:-}" ]]; then "${FETCH_CMD}" "$1" "$2"; return; fi
    local -a h=()
    [[ -z "${GH_TOKEN:-}" || "$1" != https://api.github.com/* ]] || h=(-H "Authorization: Bearer ${GH_TOKEN}")
    curl -fsSL --retry 2 --max-time 120 "${h[@]}" -o "$2" "$1"
}

names=$(sed -nE 's/^MODULE_NAMES=\(([a-z ]+)\).*/\1/p' "${ROOT}/modules.sh")
[[ -n "${names}" ]] || die "modules.sh 에서 MODULE_NAMES 를 읽지 못함"

for n in ${names}; do
    # /releases/latest 는 초안 / 사전 릴리스를 빼고 돌려준다
    fetch "${API}/${n}/releases/latest" "$W/${n}.json" || die "${n}: 최신 릴리스 조회 실패"
    info=$(python3 - "$W/${n}.json" "$n" <<'PY'
import sys, json, re
r = json.load(open(sys.argv[1])); n = sys.argv[2]
m = re.fullmatch(r"v(\d+\.\d+\.\d+)", r.get("tag_name", ""))
if not m: sys.exit("태그 형식이 vX.Y.Z 가 아님: %r" % r.get("tag_name"))
have = {a["name"] for a in r.get("assets", [])}
f = "%s-%s.tar.gz" % (n, m.group(1))
print(m.group(1), "yes" if {f, f + ".sha256"} <= have else "no")
PY
    ) || die "${n}: 릴리스 정보를 읽지 못함"
    read -r new has <<< "${info}"
    line=$(grep -E "^${n}=" "${LOCK_PATH}" || true)
    cur=""; cur_sha=""
    if [[ -n "${line}" ]]; then
        [[ "${line}" =~ ^${n}=([0-9.]+)[[:space:]]+sha256=([0-9a-f]{64})[[:space:]]*$ ]] || die "modules.lock 형식 오류: ${line}"
        cur="${BASH_REMATCH[1]}"; cur_sha="${BASH_REMATCH[2]}"
    fi
    if [[ "${has}" != yes ]]; then
        echo "- ${n}: v${new} 릴리스에 tarball / sha256 이 없음 → 건너뜀" >&2; continue
    fi
    if [[ -n "${cur}" && "${cur}" != "${new}" && "$(printf '%s\n' "${cur}" "${new}" | sort -V | tail -1)" == "${cur}" ]]; then
        echo "- ${n}: 최신 릴리스(${new})가 지금(${cur})보다 낮음 → 그대로" >&2; continue
    fi
    f="${n}-${new}.tar.gz"; u="${DL}/${n}/releases/download/v${new}/${f}"
    fetch "$u" "$W/$f" || die "${n} ${new}: tarball 받기 실패"
    fetch "$u.sha256" "$W/$f.sha256" || die "${n} ${new}: sha256 받기 실패"
    got=$(sha256sum "$W/$f" | cut -d' ' -f1); exp=$(awk 'NR==1{print $1}' "$W/$f.sha256")
    [[ "${got}" == "${exp}" ]] || die "${n} ${new}: tarball 과 .sha256 이 다름 (${got} / ${exp})"
    if [[ "${cur}" == "${new}" ]]; then
        [[ "${got}" == "${cur_sha}" ]] || die "${n} ${new}: 버전은 같은데 파일이 바뀜 (고정값 ${cur_sha} / 지금 ${got}). 릴리스를 확인할 것"
        continue
    fi
    if [[ -n "${cur}" ]]; then sed -i -E "s/^${n}=.*/${n}=${new} sha256=${got}/" "${LOCK_PATH}"
    else echo "${n}=${new} sha256=${got}" >> "${LOCK_PATH}"; fi
    echo "${n} ${cur:-(없음)} → ${new}"          # stdout 은 바뀐 것만 (워크플로가 PR 제목으로 사용)
done
