#!/bin/bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 naturalTuna — https://github.com/naturalTuna/pgboxed
# =============================================================
# 외부 모듈(pgmonhub, pgplanwise, pgmover) 받기 / 검증 / 번들에 넣기  [naturalTuna]
#   pg_download.sh 가 source 해서 사용 (info / warn / error / fn_sha256 / LOCK 은 pg_download.sh 것)
#
#   버전 결정 순서
#     1) 환경변수 PGMONHUB_SRC / PGPLANWISE_SRC / PGMOVER_SRC : 받지 않고 그 로컬 폴더를 사용 (개발용, sha256 확인 안 함)
#     2) --lock BUILD_LOCK.txt 에 기록된 버전과 sha256
#     3) modules.lock 에 고정된 버전과 sha256
#   받기 실패 / sha256 불일치 / 내용물 이상이면 번들 생성을 중단한다 (건너뛰지 않음).
#
#   지원 PG 범위와 의존성은 각 모듈의 manifest.json 이 기준
#     requires.pg {min,max} · requires.rpm · requires.rpm_by_major · requires.extensions
# =============================================================
MODULES_LOCK="${SCRIPT_DIR}/modules.lock"
MODULES_TMP=""
MODULE_NAMES=(pgmonhub pgplanwise pgmover)      # 새 모듈은 여기와 modules.lock 에 추가
# 2027-01 에 이름이 바뀐 도구. 옛 환경변수(PGMON_SRC 등)도 받는다
PGMONHUB_SRC="${PGMONHUB_SRC:-${PGMON_SRC:-}}"; PGPLANWISE_SRC="${PGPLANWISE_SRC:-${PGTUNE_SRC:-}}"; PGMOVER_SRC="${PGMOVER_SRC:-${PGMIG_SRC:-}}"

# 옛 이름으로 기록된 BUILD_LOCK 인지. 옛 번들을 똑같이 만들려면 그때의 레포가 필요하므로 알리기만 함
fn_module_old_lock() {
    local o; for o in PGMON PGTUNE PGMIG; do
        [[ -z "${LOCK[$o]:-}" ]] || { warn "BUILD_LOCK 에 옛 이름의 도구(${o,,} ${LOCK[$o]})가 있습니다. 새 이름의 도구를 modules.lock 버전으로 받습니다 (PG / extension 은 기록대로)."; return 0; }
    done
}
declare -A MODULE_DIR=() MODULE_VER=() MODULE_SHA=()

fn_module_download() {   # $1=URL $2=저장 경로
    if command -v curl &>/dev/null; then curl -fsSL --retry 2 --max-time 120 -o "$2" "$1"
    else wget -q --timeout=60 --tries=3 -O "$2" "$1"; fi
}

fn_modules_tmp() {       # 임시 폴더 (스크립트가 끝나면 삭제)
    [[ -n "${MODULES_TMP}" ]] || { MODULES_TMP=$(mktemp -d); trap 'rm -rf "${MODULES_TMP}"' EXIT; }
}

# 받을 수 있는 모듈인지 (아직 릴리스가 없어 modules.lock 에 없는 모듈은 질문 자체를 생략하기 위함)
fn_module_available() {  # $1=이름
    local key="${1^^}" src_var="${1^^}_SRC"
    [[ -n "${!src_var:-}" || -n "${LOCK[$key]:-}" ]] || grep -qsE "^$1=" "${MODULES_LOCK}"
}

# manifest 의 지원 PG 범위와 비교.  출력: "ok|min|max" / "no|min|max" / "none||" (범위 기록 없음)
fn_manifest_pg_status() {   # $1=manifest $2=PG 메이저
    [[ -f "$1" ]] || { echo "none||"; return 0; }
    python3 - "$1" "$2" <<'PY'
import sys, json
pg = json.load(open(sys.argv[1])).get("requires", {}).get("pg") or {}
lo, hi, v = pg.get("min"), pg.get("max"), int(sys.argv[2])
if lo is None and hi is None:
    print("none||")
else:
    ok = (lo is None or v >= lo) and (hi is None or v <= hi)
    print("%s|%s|%s" % ("ok" if ok else "no", lo or "", hi or ""))
PY
}

# manifest 의 requires.extensions 를 한 줄에 하나씩
fn_manifest_exts() {     # $1=manifest
    [[ -f "$1" ]] || return 0
    python3 -c 'import sys,json
for e in json.load(open(sys.argv[1])).get("requires", {}).get("extensions", []): print(e)' "$1"
}

# 준비한 모듈이 고른 PG 를 지원하는지. 지원하지 않으면 번들 대상에서 빼고 1 을 돌려준다
fn_module_check_pg() {   # $1=이름 $2=PG 메이저
    local st lo hi
    IFS='|' read -r st lo hi <<< "$(fn_manifest_pg_status "${MODULE_DIR[$1]}/manifest.json" "$2")"
    case "${st}" in
        ok)   info "$1 ${MODULE_VER[$1]}: PostgreSQL $2 지원 (${lo}~${hi})" ;;
        none) warn "$1 ${MODULE_VER[$1]}: 지원 PG 범위가 기록되지 않은 버전 → 확인 없이 포함" ;;
        *)    warn "$1 ${MODULE_VER[$1]}: PostgreSQL $2 미지원 (지원 ${lo}~${hi}) → 번들에서 제외"
              unset "MODULE_DIR[$1]" "MODULE_VER[$1]" "MODULE_SHA[$1]"
              return 1 ;;
    esac
}

# 모듈을 준비하고 MODULE_DIR / MODULE_VER / MODULE_SHA 를 채운다
fn_module_prepare() {    # $1=이름(MODULE_NAMES) $2=있어야 하는 파일(진입점)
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

    fn_modules_tmp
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
#   로컬 소스(PGMONHUB_SRC 등)는 작업 폴더이므로 .git / 접속 비밀번호 / 로그도 여기서 걸러진다
fn_module_install() {    # $1=이름 $2=번들 안 경로
    local name="$1" dest="$2"
    local -a ex=(.git .github .gitignore .gitattributes LICENSE CHANGELOG.md scripts dist)
    case "${name}" in
        pgmonhub)   ex+=(README.md docs tests) ;;                   # manifest.json 은 upgrade 가 버전 기록에 씀
        pgplanwise) ex+=(setup.py tests bench build manifest.json) ;;   # README.md 는 번들 안 사용 설명서로 남김
        pgmover)  ex+=(test bench manifest.json) ;;                   # README.txt / CHANGELOG.txt 는 남김
    esac
    local -a opt=(--exclude=__pycache__ --exclude=pgplanwise_log --exclude=pgtune_log --exclude=pgmover_log '--exclude=*.egg-info') ; local e
    for e in "${ex[@]}"; do opt+=("--exclude=./${e}"); done
    rm -rf "${dest}"; mkdir -p "${dest}"
    ( cd "${MODULE_DIR[$name]}" && tar "${opt[@]}" -cf - . ) | tar -xf - -C "${dest}" --no-same-owner
    # 접속 정보(pgmonhub.conf) / 로그 / pid 는 패키지에서 제외
    if [[ -d "${dest}/conf" ]]; then find "${dest}/conf" -mindepth 1 ! -name '*.sample' ! -name '*.example' -delete; fi
}

# BUILD_LOCK.txt 에 남길 줄
fn_module_lock_lines() {
    local n
    for n in "${MODULE_NAMES[@]}"; do
        [[ -n "${MODULE_VER[$n]:-}" ]] || continue
        echo "${n^^}=${MODULE_VER[$n]}"
        [[ -z "${MODULE_SHA[$n]}" ]] || echo "SHA256_${n^^}=${MODULE_SHA[$n]}"
    done
}

# pgmover 용 oracle_fdw + Oracle Instant Client 받기 (fdw/download.sh 가 라이선스 동의를 직접 물음)  [naturalTuna]
#   동의를 대신하지 않는다: --accept-oracle-license 를 넘기지 않음
fn_pgmover_fdw_download() {   # $1=Instant Client 메이저(23|19)
    fn_modules_tmp
    bash "${MODULE_DIR[pgmover]}/fdw/download.sh" --client "$1" --out "${MODULES_TMP}/pgmover_fdw" \
        || error "oracle_fdw / Instant Client 를 받지 못했습니다 (동의하지 않았거나 다운로드 실패).\n     Oracle 파일 없이 만들려면 다시 실행해서 이 질문에 N 을 고르세요."
}
