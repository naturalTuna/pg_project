#!/bin/bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 naturalTuna — https://github.com/naturalTuna/pg_project
# =============================================================
# 외부 모듈(pgmon, pgtune) 받기 / 검증 / 번들에 넣기  [naturalTuna]
#   pg_download.sh 가 source 해서 사용 (info / warn / error / fn_sha256 / LOCK 은 pg_download.sh 것)
#
#   버전 결정 순서
#     1) 환경변수 PGMON_SRC / PGTUNE_SRC : 받지 않고 그 로컬 폴더를 사용 (개발용, sha256 확인 안 함)
#     2) --lock BUILD_LOCK.txt 에 기록된 버전과 sha256
#     3) modules.lock 에 고정된 버전과 sha256
#   받기 실패 / sha256 불일치 / 내용물 이상이면 번들 생성을 중단한다 (건너뛰지 않음).
# =============================================================
MODULES_LOCK="${SCRIPT_DIR}/modules.lock"
MODULES_TMP=""
declare -A MODULE_DIR=() MODULE_VER=() MODULE_SHA=()

fn_module_download() {   # $1=URL $2=저장 경로
    if command -v curl &>/dev/null; then curl -fsSL --retry 2 --max-time 120 -o "$2" "$1"
    else wget -q --timeout=60 --tries=3 -O "$2" "$1"; fi
}

# 모듈을 준비하고 MODULE_DIR / MODULE_VER / MODULE_SHA 를 채운다
fn_module_prepare() {    # $1=이름(pgmon|pgtune) $2=있어야 하는 파일(진입점)
    local name="$1" entry="$2" key="${1^^}" src_var="${1^^}_SRC" ver sha line url tgz got
    local src="${!src_var:-}"

    if [[ -n "${src}" ]]; then
        [[ -f "${src}/${entry}" ]] || error "${src_var}=${src} 에 ${entry} 가 없습니다."
        MODULE_DIR[$name]="$(cd "${src}" && pwd)"; MODULE_VER[$name]="local"; MODULE_SHA[$name]=""
        warn "${name}: 로컬 소스 사용 (${src_var}=${MODULE_DIR[$name]}) — 개발용, sha256 확인 안 함"
        return 0
    fi

    if [[ -n "${LOCK[$key]:-}" ]]; then
        ver="${LOCK[$key]}"; sha="${LOCK[SHA256_${key}]:-}"
        [[ "${ver}" != local ]] || error "${name}: BUILD_LOCK 이 로컬 소스로 만든 번들입니다 — ${src_var} 로 같은 소스를 지정하세요."
    else
        [[ -f "${MODULES_LOCK}" ]] || error "modules.lock 이 없습니다: ${MODULES_LOCK}"
        line=$(grep -E "^${name}=" "${MODULES_LOCK}" || true)
        [[ "${line}" =~ ^${name}=([^[:space:]]+)[[:space:]]+sha256=([^[:space:]]+)[[:space:]]*$ ]] \
            || error "modules.lock 에 '${name}=버전 sha256=...' 줄이 없거나 형식이 잘못됐습니다."
        ver="${BASH_REMATCH[1]}"; sha="${BASH_REMATCH[2]}"
        [[ -z "${LOCK_FILE:-}" ]] || warn "${name}: 예전 BUILD_LOCK 이라 버전 기록이 없음 → modules.lock 의 ${ver} 사용"
    fi
    [[ "${ver}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || error "${name}: 버전 형식이 X.Y.Z 가 아닙니다: ${ver}"
    [[ "${sha}" =~ ^[0-9a-f]{64}$ ]] || error "${name}: sha256 이 없거나 형식이 잘못됐습니다: '${sha}'"

    [[ -n "${MODULES_TMP}" ]] || { MODULES_TMP=$(mktemp -d); trap 'rm -rf "${MODULES_TMP}"' EXIT; }
    url="https://github.com/naturalTuna/${name}/releases/download/v${ver}/${name}-${ver}.tar.gz"
    tgz="${MODULES_TMP}/${name}-${ver}.tar.gz"
    info "${name} ${ver} 받는 중: ${url}"
    fn_module_download "${url}" "${tgz}" \
        || error "${name} ${ver} 다운로드 실패: ${url}\n     (GitHub 접속이 안 되면 다른 곳에서 받아 풀고 ${src_var}=<폴더> 로 지정)"
    # SKIP_UPSTREAM_SHA256 과 무관하게 항상 확인 (고정값이 레포 안에 있으므로 미러 환경에서도 가능)
    got=$(fn_sha256 "${tgz}")
    [[ "${got}" == "${sha}" ]] || error "${name} ${ver}: sha256 불일치 — 중단 (기대 ${sha} / 실제 ${got})"
    tar -xzf "${tgz}" -C "${MODULES_TMP}" || error "${name} ${ver}: 압축 해제 실패"
    [[ -f "${MODULES_TMP}/${name}-${ver}/${entry}" ]] || error "${name} ${ver}: 릴리스에 ${entry} 가 없습니다."
    MODULE_DIR[$name]="${MODULES_TMP}/${name}-${ver}"; MODULE_VER[$name]="${ver}"; MODULE_SHA[$name]="${sha}"
    info "${name} ${ver}: sha256 확인 ✔"
}

# 준비한 모듈을 번들로 복사. 실행에 필요 없는 파일은 빼서 번들 구조를 분리 전과 같게 유지
#   로컬 소스(PGMON_SRC 등)는 작업 폴더이므로 .git / 접속 비밀번호 / 로그도 여기서 걸러진다
fn_module_install() {    # $1=이름 $2=번들 안 경로
    local name="$1" dest="$2"
    local -a ex=(.git .github .gitignore .gitattributes LICENSE CHANGELOG.md scripts dist)
    case "${name}" in
        pgmon)  ex+=(README.md docs manifest.json) ;;
        pgtune) ex+=(setup.py tests bench build) ;;      # README.md 는 번들 안 사용 설명서로 남김
    esac
    local -a opt=(--exclude=__pycache__ --exclude=pgtune_log '--exclude=*.egg-info') ; local e
    for e in "${ex[@]}"; do opt+=("--exclude=./${e}"); done
    rm -rf "${dest}"; mkdir -p "${dest}"
    ( cd "${MODULE_DIR[$name]}" && tar "${opt[@]}" -cf - . ) | tar -xf - -C "${dest}" --no-same-owner
    # 접속 정보(pgmon.conf) / 로그 / pid 는 패키지에서 제외
    if [[ -d "${dest}/conf" ]]; then find "${dest}/conf" -mindepth 1 ! -name '*.sample' -delete; fi
}

# BUILD_LOCK.txt 에 남길 줄
fn_module_lock_lines() {
    local n
    for n in pgmon pgtune; do
        [[ -n "${MODULE_VER[$n]:-}" ]] || continue
        echo "${n^^}=${MODULE_VER[$n]}"
        [[ -z "${MODULE_SHA[$n]}" ]] || echo "SHA256_${n^^}=${MODULE_SHA[$n]}"
    done
}
