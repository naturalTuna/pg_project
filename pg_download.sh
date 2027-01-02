#!/bin/bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 naturalTuna — https://github.com/naturalTuna/pgboxed

# ============================================================
#  PostgreSQL Download Script v3.0
#  - 폐쇄망 설치를 위한 패키지 다운로드
#  - single / HA(Patroni + etcd) 모드 지원
#  - v3.0: 모듈 분리 구조
#          pg_installer/, extensions/ 와 별도 레포 모듈(pgmonhub, pgplanwise, pgmover)을
#          하나의 postgresql/ 디렉토리로 패키징
#  - pgmonhub / pgplanwise / pgmover 는 modules.lock 에 고정한 릴리스를 받아 sha256 확인 후 사용 (modules.sh)
# ============================================================

set -e

# ── 스크립트 위치 기준 ────────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ── 모듈 경로 ────────────────────────────────────────────────
MODULE_INSTALLER="${SCRIPT_DIR}/pg_installer"
MODULE_EXT="${SCRIPT_DIR}/extensions"
EXT_CATALOG="${MODULE_EXT}/manifest.json"

# ── 출력 경로 ────────────────────────────────────────────────
WORK_DIR="postgresql"
INSTALLER_DIR="${WORK_DIR}/installer"

# ── 색상 / 출력 함수 ─────────────────────────────────────────
BOLD='\033[1m'; GREEN='\033[0;32m'; CYAN='\033[0;36m'
YELLOW='\033[1;33m'; RED='\033[0;31m'; NC='\033[0m'

info()  { echo -e "  ${GREEN}✔${NC}  $*"; }
warn()  { echo -e "  ${YELLOW}⚠${NC}  $*"; }
error() { echo -e "  ${RED}✘${NC}  $*"; exit 1; }
step()  { echo -e "\n${CYAN}${BOLD}▶  $*${NC}"; }
div()   { echo -e "  ─────────────────────────────────────────────"; }

echo ""
echo -e "${BOLD}╔══════════════════════════════════════════════╗${NC}"
echo -e "${BOLD}║   PostgreSQL Download Script  v3.0           ║${NC}"
echo -e "${BOLD}╚══════════════════════════════════════════════╝${NC}"
echo ""

# ── 모듈 존재 확인 ───────────────────────────────────────────
[[ -d "${MODULE_INSTALLER}" ]] || error "pg_installer/ 모듈을 찾을 수 없습니다: ${MODULE_INSTALLER}"
[[ -f "${MODULE_INSTALLER}/postgresql_install.sh" ]] || error "pg_installer/postgresql_install.sh 가 없습니다."
[[ -f "${MODULE_INSTALLER}/manifest.json" ]] || error "pg_installer/manifest.json 이 없습니다."

# ── 사전 도구 확인 (tar / wget / python3) ────────────────────
if ! command -v tar &>/dev/null; then
    error "tar 가 없습니다. 설치 후 재실행:\n    sudo dnf install -y tar"
fi
if ! command -v python3 &>/dev/null; then
    error "python3 가 없습니다."
fi
if ! command -v wget &>/dev/null && ! command -v curl &>/dev/null; then
    error "wget 또는 curl 이 필요합니다.\n    sudo dnf install -y curl"
fi

# ── manifest.json 파싱 헬퍼 ──────────────────────────────────
fn_manifest_rpms() {
    # $1=manifest  $2=PG 메이저(선택) — rpm_by_major 에서 "이 버전 이상" 항목도 추가
    local manifest="$1" major="${2:-0}"
    python3 - "$manifest" "$major" <<'PY'
import sys, json
with open(sys.argv[1]) as f:
    m = json.load(f)
major = int(sys.argv[2] or 0)
req = m.get("requires", {})
for r in req.get("rpm", []):
    print(r)
for k, pkgs in req.get("rpm_by_major", {}).items():
    if k.isdigit() and major >= int(k):
        for r in pkgs:
            print(r)
PY
}

# extensions/manifest.json (카탈로그) 파서.
#   source == "git" 인 항목만 "이름|repo|git_ref|build" 형태로 출력한다.
#   contrib(내장)이나 기타 source 는 다운로드 대상이 아니므로 제외.
fn_catalog_git_exts() {
    #   source == "git" 인 항목만 "이름|repo|git_ref|build|ref_pattern" 으로 출력.
    #   git_ref 가 비었거나 "auto" 면 auto (태그 자동 선택)
    #   $2.. = 모듈이 필요로 하는 extension. 카탈로그에서 disabled 여도 받는다
    python3 - "$@" <<'PY'
import sys, json
with open(sys.argv[1]) as f:
    m = json.load(f)
need = set(sys.argv[2:])
for name, meta in m.get("extensions", {}).items():
    if meta.get("source") != "git" and not (meta.get("source") == "disabled" and name in need):
        continue
    repo = meta.get("repo", "")
    if not repo:
        sys.stderr.write(f"[catalog] {name}: repo 누락 — 건너뜀\n")
        continue
    ref = meta.get("git_ref", "") or "auto"
    print("|".join([name, repo, ref, meta.get("build", "pgxs"), meta.get("ref_pattern", "")]))
PY
}

# 카탈로그의 source (contrib / git / disabled, 없으면 빈 값)
fn_catalog_source() {
    python3 -c 'import sys,json
print(json.load(open(sys.argv[1])).get("extensions", {}).get(sys.argv[2], {}).get("source", ""))' "$1" "$2"
}

# ── 실행 옵션 ────────────────────────────────────────────────
#   --verify        : 이 서버에서 시험 빌드로 검증 (빌드용 -devel 설치 필요, 기본 off)
#   --lock FILE     : BUILD_LOCK.txt 의 PG 버전 / 기능 / extension 태그로 동일 구성 재다운로드
VERIFY=false
LOCK_FILE=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --verify) VERIFY=true; shift ;;
        --lock)   LOCK_FILE="$2"; shift 2 ;;
        -h|--help)
            echo "사용법: bash $0 [--verify] [--lock BUILD_LOCK.txt]"
            echo "  --verify     다운로드한 구성으로 이 서버에서 시험 빌드 (PG + extension)"
            echo "               → 폐쇄망에서 빌드 가능한지 미리 확인. 이 서버에 -devel 패키지를 설치함"
            echo "  --lock FILE  이전에 만든 BUILD_LOCK.txt 와 같은 PG 버전 / 기능 / extension 태그 / 도구(pgmonhub·pgplanwise·pgmover) 버전으로 받기"
            echo "환경변수 (개발용)"
            echo "  PGMONHUB_SRC=/경로   pgmonhub 릴리스를 받지 않고 로컬 폴더 사용"
            echo "  PGPLANWISE_SRC=/경로  pgplanwise 릴리스를 받지 않고 로컬 폴더 사용"
            echo "  PGMOVER_SRC=/경로   pgmover 릴리스를 받지 않고 로컬 폴더 사용"
            exit 0 ;;
        *) echo "알 수 없는 옵션: $1  (도움말: -h)"; exit 1 ;;
    esac
done

declare -A LOCK=()
if [[ -n "${LOCK_FILE}" ]]; then
    [[ -f "${LOCK_FILE}" ]] || error "lock 파일이 없습니다: ${LOCK_FILE}"
    while IFS= read -r _l || [[ -n "${_l}" ]]; do
        [[ "${_l}" =~ ^([A-Za-z0-9_]+)=(.*)$ ]] && LOCK["${BASH_REMATCH[1]}"]="${BASH_REMATCH[2]}"
    done < "${LOCK_FILE}"
    [[ -n "${LOCK[PG_VERSION]:-}" ]] || error "lock 파일에 PG_VERSION 이 없습니다: ${LOCK_FILE}"
fi

# 외부 모듈(pgmonhub / pgplanwise / pgmover) 받기 — 버전과 sha256 은 modules.lock 에 고정
# shellcheck source=modules.sh
source "${SCRIPT_DIR}/modules.sh"

# ── 무결성 검증 ──────────────────────────────────────────────
#   PostgreSQL 소스 / etcd : 배포처가 공개한 sha256 과 대조 (불일치면 중단)
#   GitHub 태그 tarball(extension / pgBackRest) : 공식 체크섬이 없으므로 BUILD_LOCK.txt 에
#     SHA256_* 로 기록하고, --lock 으로 다시 받을 때 같은지 대조 (태그가 바뀌었으면 중단)
#   마지막에 패키지 전체 SHA256SUMS 생성 → 폐쇄망 설치 시작 때 postgresql_install.sh 가 검증
#   업스트림 체크섬을 받을 수 없는 미러 환경이면: SKIP_UPSTREAM_SHA256=1 bash pg_download.sh
fn_fetch_text() {   # URL 내용을 stdout 으로
    if command -v curl &>/dev/null; then curl -fsSL --max-time 30 "$1"; else wget -qO- --timeout=30 "$1"; fi
}
fn_sha256() { sha256sum "$1" | awk '{print $1}'; }
fn_verify_upstream_sha256() {   # $1=파일 $2=기대 해시(비면 실패) $3=설명
    local _got _exp="$2"
    if [[ -z "${_exp}" ]]; then
        [[ "${SKIP_UPSTREAM_SHA256:-0}" == 1 ]] && { warn "$3: 업스트림 sha256 확인 생략 (SKIP_UPSTREAM_SHA256=1)"; return 0; }
        error "$3: 업스트림 sha256 을 받지 못했습니다 (미러 환경이면 SKIP_UPSTREAM_SHA256=1)"
    fi
    _got=$(fn_sha256 "$1")
    [[ "${_got}" == "${_exp}" ]] || { rm -f "$1"; error "$3: sha256 불일치 — 파일 삭제함 (기대 ${_exp} / 실제 ${_got})"; }
    info "$3: sha256 확인 ✔"
}
fn_check_lock_sha256() {        # $1=키 $2=파일  (--lock 일 때 기록된 해시와 대조)
    local _exp="${LOCK[$1]:-}"
    [[ -n "${_exp}" ]] || return 0
    [[ "$(fn_sha256 "$2")" == "${_exp}" ]] \
        || error "$1: BUILD_LOCK 의 sha256 과 다름 — 같은 태그인데 내용이 바뀜 (태그 이동 / 변조 의심): $2"
}

# ── GitHub 태그 목록 (git 있으면 ls-remote, 없으면 API) ─────
fn_list_tags() {
    local repo="$1"
    if command -v git &>/dev/null; then
        git ls-remote --tags --refs "https://github.com/${repo}" 2>/dev/null \
            | sed 's|.*refs/tags/||'
    else
        curl -fsSL "https://api.github.com/repos/${repo}/tags?per_page=100" 2>/dev/null \
            | python3 -c 'import sys,json
for t in json.load(sys.stdin): print(t["name"])' 2>/dev/null
    fi
}

# ── 태그 후보 선택: 정식 릴리스(숫자.숫자…, 앞 v 허용)만, 최신순 최대 4개 ──
#   $1=ref_pattern ({major} 치환)  $2=PG 메이저   stdin=태그 목록
fn_pick_refs() {
    python3 -c '
import sys, re
pat, major = sys.argv[1], sys.argv[2]
pat = pat.replace("{major}", major) if pat else ""
stable = re.compile(r"^v?\d+(\.\d+)*$")
tags = [t.strip() for t in sys.stdin if t.strip()]
if pat:   # 패턴이 있으면 패턴에 맞는 태그 (REL18_1_8_1 같은 비숫자 태그 포함)
    tags = [t for t in tags if re.search(pat, t) and not t.endswith("^{}")]
else:
    tags = [t for t in tags if stable.match(t)]
key = lambda t: tuple(int(x) for x in re.findall(r"\d+", t))
for t in sorted(set(tags), key=key, reverse=True)[:4]:
    print(t)
' "$1" "$2"
}

# ── 기능(features) 판단 ─────────────────────────────────────
#   $1=installer manifest  $2=PG 소스의 configure 파일  $3=lock 기능 목록("LOCK:a,b" 또는 "")
#   출력: 이름|configure옵션|pkgconfig|rpm(공백구분)|상태(ok/unsupported/locked_out)
fn_resolve_features() {
    python3 - "$1" "$2" "$3" <<'PY'
import sys, json, re
m = json.load(open(sys.argv[1]))
conf = open(sys.argv[2], errors="ignore").read()
lock = sys.argv[3]
locked = None
if lock.startswith("LOCK:"):
    locked = set(x for x in lock[5:].split(",") if x)
for f in m.get("features", []):
    opt = f["configure"].split("=")[0]
    supported = re.search(r"(^|\s)" + re.escape(opt) + r"(\s|=|\[|$)", conf, re.M) is not None
    if not supported:
        st = "unsupported"
    elif locked is not None and f["name"] not in locked:
        st = "locked_out"
    else:
        st = "ok"
    print("|".join([f["name"], f["configure"], f.get("pkgconfig", ""), " ".join(f.get("rpm", [])), st]))
PY
}

fn_configure_base() {
    python3 -c 'import sys,json
for o in json.load(open(sys.argv[1])).get("configure_base", []): print(o)' "$1"
}

# ── extension make_args (카탈로그) ──────────────────────────
fn_ext_make_args() {
    python3 -c 'import sys,json
v = json.load(open(sys.argv[1])).get("extensions", {}).get(sys.argv[2], {})
print(v.get("make_args", ""))' "$1" "$2"
}

# ── PG 버전 — 지원 버전(메이저) 현황 표 + 직접 입력 ───────────
step "다운로드 옵션 설정"
div

echo -e "  ${BOLD}PostgreSQL 지원 버전 현황${NC}"
echo ""

# PostgreSQL 공식 EOL 페이지에서 버전 정보 조회 (메이저 버전 단위)
_PG_EOL_URL="https://endoflife.date/api/postgresql.json"
_PG_JSON=""
if command -v curl &>/dev/null; then
    _PG_JSON=$(curl -sf --max-time 5 "${_PG_EOL_URL}" 2>/dev/null || true)
elif command -v wget &>/dev/null; then
    _PG_JSON=$(wget -qO- --timeout=5 "${_PG_EOL_URL}" 2>/dev/null || true)
fi

PG_VERSION_DEFAULT="17.10"  # fallback 기본값
if [[ -n "${_PG_JSON}" ]]; then
    mapfile -t _PG_LINES < <(python3 - <<PYEOF
import json
from datetime import date

data = json.loads('''${_PG_JSON}''')
today = date.today()

active = []
for entry in data:
    try:
        if date.fromisoformat(entry.get('eol', '')) >= today:
            active.append(entry)
    except Exception:
        pass
active.sort(key=lambda e: int(e.get('cycle', '0')), reverse=True)

print(f"  {'메이저':>4}  {'최신버전':<12}  {'지원 종료일':<12}")
print(f"  {'----':>4}  {'--------':<12}  {'----------':<12}")
for entry in active:
    print(f"  {entry['cycle']:>4}  {entry['latest']:<12}  {entry['eol']:<12}")

default = active[1]['latest'] if len(active) >= 2 else (active[0]['latest'] if active else "17.10")
print(f"__DEFAULT__:{default}")
PYEOF
    )
    for _line in "${_PG_LINES[@]}"; do
        if [[ "${_line}" == __DEFAULT__:* ]]; then
            PG_VERSION_DEFAULT="${_line#__DEFAULT__:}"
        else
            echo "${_line}"
        fi
    done
else
    echo "  (버전 정보 자동 조회 실패 — 아래는 참고용 정보입니다)"
    echo ""
    echo "    메이저   최신버전     지원 종료일"
    echo "    ──────   ──────────   ────────────"
    echo "      19     19.0         2031-11"
    echo "      18     18.4         2030-11-08"
    echo "      17     17.10        2029-11-08"
    echo "      16     16.9         2028-11-09"
    echo "      15     15.13        2027-11-11"
fi

echo ""
div
echo ""
if [[ -n "${LOCK_FILE}" ]]; then
    PG_VERSION="${LOCK[PG_VERSION]}"
    info "lock 파일 사용: ${LOCK_FILE}  → PostgreSQL ${PG_VERSION} 고정"
else
    read -rp "  다운로드할 PostgreSQL 버전을 입력하세요 [${PG_VERSION_DEFAULT}]: " PG_VERSION
    PG_VERSION="${PG_VERSION:-${PG_VERSION_DEFAULT}}"
fi
[[ -z "${PG_VERSION}" ]] && error "버전을 입력해야 합니다."
PG_MAJOR="${PG_VERSION%%.*}"
[[ "${PG_MAJOR}" =~ ^[0-9]+$ ]] || error "PostgreSQL 버전 형식이 잘못됐습니다: ${PG_VERSION}"
info "선택된 버전: PostgreSQL ${PG_VERSION}  (major: ${PG_MAJOR})"

# 미지원 구성을 받기 전에 확인. 입력이 없거나(엔터 / 무인 실행) y 가 아니면 중단
fn_confirm_unsupported() {
    local _a=""
    read -rp "  그래도 계속할까요? [y/N]: " _a || true
    [[ "${_a,,}" =~ ^(y|yes)$ ]] || error "중단했습니다. 번들은 만들지 않았습니다."
}
IFS='|' read -r _st _lo _hi <<< "$(fn_manifest_pg_status "${MODULE_INSTALLER}/manifest.json" "${PG_MAJOR}")"
if [[ "${_st}" == no ]]; then
    warn "PostgreSQL ${PG_MAJOR} 은 이 설치 스크립트의 지원 범위(${_lo}~${_hi})가 아닙니다. 설치 / HA 동작을 확인하지 않은 버전입니다."
    fn_confirm_unsupported
fi

# ── HA 여부 ──────────────────────────────────────────────────
echo ""
read -rp "  설치 모드를 선택하세요 [single/ha] (기본: single): " INSTALL_MODE
INSTALL_MODE="${INSTALL_MODE:-single}"
[[ "${INSTALL_MODE}" =~ ^(single|ha)$ ]] || error "single 또는 ha 를 입력하세요."

# ── pgmonhub 포함 여부 ───────────────────────────────────────────
echo ""
read -rp "  pgmonhub 모니터링 툴도 함께 패키징 하시겠습니까? [Y/n]: " DOWNLOAD_MON
DOWNLOAD_MON="${DOWNLOAD_MON:-y}"

# ── pgmover 포함 여부 (기본 안 받음) ────────────────────────────
#   modules.lock 에 없으면(릴리스 전) 묻지 않는다. --lock 에 기록돼 있으면 기본값 Y
DOWNLOAD_MIG=n
if fn_module_available pgmover; then
    _d=n; _p="y/N"; [[ -z "${LOCK[PGMOVER]:-}" ]] || { _d=y; _p="Y/n"; }
    echo ""
    read -rp "  pgmover (Oracle → PostgreSQL 이관 툴)도 함께 패키징 하시겠습니까? [${_p}]: " DOWNLOAD_MIG || true
    DOWNLOAD_MIG="${DOWNLOAD_MIG:-${_d}}"
fi

# ── 외부 모듈 준비 (실패하면 여기서 중단 — 뒤의 긴 다운로드 전에 확인) ──
#   pgplanwise 는 항상 패키징 (python3 표준 라이브러리 + psql 만 사용, 추가 설치 없음)
echo ""
fn_module_old_lock
if [[ "${DOWNLOAD_MON,,}" =~ ^(y|yes)$ ]]; then fn_module_prepare pgmonhub pgmonhub.sh; fi
fn_module_prepare pgplanwise pgplanwise.py
if [[ "${DOWNLOAD_MIG,,}" =~ ^(y|yes)$ ]]; then fn_module_prepare pgmover pgmover.sh; fi

# ── 모듈별 지원 PG 범위 확인 + 필요한 extension 수집 (각 모듈의 manifest.json) ──
MODULES_SKIPPED=()
declare -A EXT_NEED=()     # extension → 필요로 하는 모듈들
for _m in "${MODULE_NAMES[@]}"; do
    [[ -n "${MODULE_DIR[$_m]:-}" ]] || continue
    fn_module_check_pg "$_m" "${PG_MAJOR}" || { MODULES_SKIPPED+=("$_m"); continue; }
    while IFS= read -r _e; do
        [[ -z "$_e" ]] || EXT_NEED["$_e"]="${EXT_NEED[$_e]:-}${EXT_NEED[$_e]:+, }$_m"
    done < <(fn_manifest_exts "${MODULE_DIR[$_m]}/manifest.json")
done
[[ -n "${MODULE_DIR[pgmonhub]:-}" ]] || DOWNLOAD_MON=n
if [[ ${#MODULES_SKIPPED[@]} -gt 0 ]]; then
    warn "PostgreSQL ${PG_MAJOR} 에서 빠지는 도구: ${MODULES_SKIPPED[*]}"
    fn_confirm_unsupported
fi

# ── pgmover: oracle_fdw + Oracle Instant Client (기본 안 받음, 라이선스 동의는 download.sh 가 물음) ──
PGMOVER_CLIENT=""
if [[ -n "${MODULE_DIR[pgmover]:-}" ]]; then
    echo ""
    echo "  pgmover 로 Oracle 에서 이관하려면 PG 서버에 oracle_fdw + Oracle Instant Client 가 필요합니다."
    echo "  Instant Client 는 Oracle 라이선스에 동의해야 받을 수 있습니다 (Y 를 고르면 동의 여부를 다시 묻습니다)."
    read -rp "  지금 함께 받으시겠습니까? [y/N]: " _a || true
    if [[ "${_a,,}" =~ ^(y|yes)$ ]]; then
        _c="${LOCK[PGMOVER_ORACLE_CLIENT]:-23}"
        read -rp "  소스 Oracle 버전: 19c 이상이면 23, 11.2 ~ 18c 면 19 [${_c}]: " PGMOVER_CLIENT || true
        PGMOVER_CLIENT="${PGMOVER_CLIENT:-${_c}}"
        [[ "${PGMOVER_CLIENT}" =~ ^(23|19)$ ]] || error "23 또는 19 를 입력하세요."
        fn_pgmover_fdw_download "${PGMOVER_CLIENT}"
    else
        info "Oracle 파일은 받지 않음 (나중에: bash tools/pgmover/fdw/download.sh)"
    fi
fi

echo ""
echo -e "${BOLD}╔══════════════════════════════════════════════╗${NC}"
echo -e "${BOLD}║              패키징 구성 확인                ║${NC}"
echo -e "${BOLD}╠══════════════════════════════════════════════╣${NC}"
echo -e "${BOLD}║${NC}  PG 버전    : ${PG_VERSION}"
echo -e "${BOLD}║${NC}  설치 모드  : ${INSTALL_MODE}"
if [[ "${DOWNLOAD_MON,,}" =~ ^(y|yes)$ ]]; then
echo -e "${BOLD}║${NC}  pgmonhub   : Y  (${MODULE_VER[pgmonhub]})"
else
echo -e "${BOLD}║${NC}  pgmonhub   : N"
fi
if [[ -n "${MODULE_DIR[pgplanwise]:-}" ]]; then
echo -e "${BOLD}║${NC}  pgplanwise : Y  (${MODULE_VER[pgplanwise]}, 규칙 기반 튜닝)"
else
echo -e "${BOLD}║${NC}  pgplanwise : N  (PG ${PG_MAJOR} 미지원)"
fi
if [[ -n "${MODULE_DIR[pgmover]:-}" ]]; then
echo -e "${BOLD}║${NC}  pgmover    : Y  (${MODULE_VER[pgmover]}, Oracle 파일: ${PGMOVER_CLIENT:-없음})"
else
echo -e "${BOLD}║${NC}  pgmover    : N"
fi
echo -e "${BOLD}║${NC}  pgBackRest : Y  (설치 시 백업 방식 선택지 — 소스 + 빌드 rpm)"
echo -e "${BOLD}║${NC}  시험 빌드  : $([[ ${VERIFY} == true ]] && echo 'Y (--verify)' || echo 'N')"
[[ -n "${LOCK_FILE}" ]] && echo -e "${BOLD}║${NC}  lock       : ${LOCK_FILE}"
echo -e "${BOLD}╚══════════════════════════════════════════════╝${NC}"
echo ""

# ── 출력 디렉토리 초기화 ──────────────────────────────────────
mkdir -p "${WORK_DIR}"
mkdir -p "${INSTALLER_DIR}"
PKG_LOG="${WORK_DIR}/PKG_download.log"

# ============================================================
#  1. PostgreSQL 소스 다운로드
#     (rpm 보다 먼저 받는다 — 이 소스의 configure 로 지원 기능을 판단하기 때문)
# ============================================================
step "1. PostgreSQL ${PG_VERSION} 소스 다운로드"
div

PG_BASE="postgresql-${PG_VERSION}"
PG_TARBALL_NAME="${PG_BASE}.tar.gz"
PG_URL="https://ftp.postgresql.org/pub/source/v${PG_VERSION}/${PG_TARBALL_NAME}"
PG_DEST="${INSTALLER_DIR}/${PG_TARBALL_NAME}"

if [[ -f "${PG_DEST}" ]]; then
    info "이미 존재합니다: ${PG_DEST} (스킵)"
else
    info "다운로드 중: ${PG_URL}"
    # .part 로 받은 뒤 검증 후 이름 변경 — 실패 시 깨진 파일이 남아
    # 다음 실행에서 "이미 존재(스킵)" 처리되는 것을 방지
    rm -f "${PG_DEST}.part"
    if command -v wget &>/dev/null; then
        wget -q --show-progress -O "${PG_DEST}.part" "${PG_URL}" \
            || { rm -f "${PG_DEST}.part"; error "PostgreSQL ${PG_VERSION} 소스 다운로드 실패 (버전 확인): ${PG_URL}"; }
    else
        curl -fL --progress-bar -o "${PG_DEST}.part" "${PG_URL}" \
            || { rm -f "${PG_DEST}.part"; error "PostgreSQL ${PG_VERSION} 소스 다운로드 실패 (버전 확인): ${PG_URL}"; }
    fi
    tar -tzf "${PG_DEST}.part" &>/dev/null \
        || { rm -f "${PG_DEST}.part"; error "받은 파일이 올바른 tar.gz 가 아닙니다: ${PG_URL}"; }
    mv "${PG_DEST}.part" "${PG_DEST}"
    info "PostgreSQL 소스 다운로드 완료 → ${PG_DEST}"
fi
# 공식 sha256 (ftp.postgresql.org 의 <파일>.sha256) 과 대조 — 캐시된 파일도 매번 확인
fn_verify_upstream_sha256 "${PG_DEST}" \
    "$(fn_fetch_text "${PG_URL}.sha256" 2>/dev/null | awk '{print $1}' | head -1)" "PostgreSQL ${PG_VERSION} 소스"

# ============================================================
#  2. 빌드 기능 판단
#     pg_installer/manifest.json 의 features 중, 받은 PG 소스의 configure 가
#     지원하는 옵션만 골라서 → rpm 목록 + installer/build_features.txt 생성
#     (PG 버전별 표를 사람이 관리하지 않아도 됨)
# ============================================================
step "2. 빌드 기능 판단 (PostgreSQL ${PG_VERSION} configure 기준)"
div

BUILD_FEATURES_FILE="${INSTALLER_DIR}/build_features.txt"
FEATURES_ON=()
FEATURE_RPMS=()
_CONF_TXT=$(mktemp)
tar -xzOf "${PG_DEST}" "${PG_BASE}/configure" > "${_CONF_TXT}" 2>/dev/null \
    || error "소스에서 configure 를 읽지 못했습니다: ${PG_DEST}"

_LOCK_FEAT=""
[[ -n "${LOCK_FILE}" ]] && _LOCK_FEAT="LOCK:${LOCK[FEATURES]:-}"

{
    echo "# postgresql_install.sh 가 읽는 configure 옵션 (pg_download.sh 생성 — PostgreSQL ${PG_VERSION})"
    echo "# BASE|옵션            : 항상 사용"
    echo "# FEATURE|이름|옵션|pkg-config : 해당 -devel 이 설치돼 있을 때만 사용"
    while IFS= read -r _o; do echo "BASE|${_o}"; done < <(fn_configure_base "${MODULE_INSTALLER}/manifest.json")
} > "${BUILD_FEATURES_FILE}"

while IFS='|' read -r _fn _fflag _fpc _frpm _fst; do
    [[ -z "${_fn}" ]] && continue
    case "${_fst}" in
        ok)
            echo "FEATURE|${_fn}|${_fflag}|${_fpc}" >> "${BUILD_FEATURES_FILE}"
            FEATURES_ON+=("${_fn}")
            # shellcheck disable=SC2206
            FEATURE_RPMS+=(${_frpm})
            info "  ✔ ${_fn}  (${_fflag})  ← ${_frpm}" ;;
        unsupported)
            info "  - ${_fn}  : PostgreSQL ${PG_MAJOR} 에서 지원 안 함 (${_fflag%%=*} 없음) → 제외" ;;
        locked_out)
            info "  - ${_fn}  : lock 파일 FEATURES 에 없음 → 제외" ;;
    esac
done < <(fn_resolve_features "${MODULE_INSTALLER}/manifest.json" "${_CONF_TXT}" "${_LOCK_FEAT}")
rm -f "${_CONF_TXT}"
info "기능 목록 → ${BUILD_FEATURES_FILE}"

# ============================================================
#  3. 의존 패키지 다운로드 (dnf)
# ============================================================
step "3. 의존 패키지 다운로드"
div

declare -A _RPM_MAP
while IFS= read -r pkg; do
    [[ -n "$pkg" ]] && _RPM_MAP["$pkg"]=1
done < <(fn_manifest_rpms "${MODULE_INSTALLER}/manifest.json" "${PG_MAJOR}")
for pkg in "${FEATURE_RPMS[@]}"; do _RPM_MAP["$pkg"]=1; done
info "pg_installer 요구 패키지 (PG${PG_MAJOR}): $(fn_manifest_rpms "${MODULE_INSTALLER}/manifest.json" "${PG_MAJOR}" | tr '\n' ' ')"
[[ ${#FEATURE_RPMS[@]} -gt 0 ]] && info "기능별 패키지: ${FEATURE_RPMS[*]}"

for _m in "${MODULE_NAMES[@]}"; do      # 포함하는 모듈의 rpm (manifest.json 이 없는 예전 버전은 건너뜀)
    [[ -f "${MODULE_DIR[$_m]:-/nonexistent}/manifest.json" ]] || continue
    _mrpm=$(fn_manifest_rpms "${MODULE_DIR[$_m]}/manifest.json" "${PG_MAJOR}")
    [[ -n "${_mrpm}" ]] || continue
    while IFS= read -r pkg; do
        [[ -n "$pkg" ]] && _RPM_MAP["$pkg"]=1
    done <<< "${_mrpm}"
    info "${_m} 요구 패키지: ${_mrpm//$'\n'/ }"
done

PKG_LIST=()
for pkg in "${!_RPM_MAP[@]}"; do
    PKG_LIST+=("$pkg")
done

# CRB(CodeReady Builder) 저장소 감지.
#   perl-ExtUtils-Embed 등 일부 -devel 패키지는 CRB 에만 있다.
#   Rocky/Alma 9 = crb, EL8 = powertools. 존재하는 repo id 를 찾아 활성화.
_ENABLE_OPT=()
if command -v dnf &>/dev/null; then
    for _r in crb powertools; do
        if dnf repolist --all 2>/dev/null | grep -qiE "^${_r}\b"; then
            _ENABLE_OPT=(--enablerepo="${_r}")
            break
        fi
    done
fi

PKG_EXPECT=0   # 받은 rpm 수 — 패키징 끝에서 그대로 남아 있는지 대조
read -rp "  의존 패키지를 다운로드 하시겠습니까? [Y/n]: " DOWNLOAD_PKG
DOWNLOAD_PKG="${DOWNLOAD_PKG:-y}"

if [[ ${#PKG_LIST[@]} -eq 0 ]]; then
    warn "manifest.json 에 requires.rpm 항목이 없습니다. 패키지 다운로드를 건너뜁니다."
    DOWNLOAD_PKG="n"
fi

case "${DOWNLOAD_PKG,,}" in
    y|yes)
        # dnf --downloaddir 는 상대 경로를 cwd 기준으로 보장하지 않으므로 절대 경로로 넘긴다
        # dnf 는 받은 rpm 경로를 임시파일로 기록해 두고, 다음 dnf install 이 성공하면 지운다 (keepcache=0).
        #   PKG 에 바로 받으면 --verify 의 dnf install 이 PKG 를 통째로 비우므로,
        #   임시 폴더(.PKG_dl)에 받은 뒤 PKG 로 옮긴다. (naturalTuna)
        mkdir -p "${WORK_DIR}/PKG" "${WORK_DIR}/.PKG_dl"
        PKG_DIR="$(cd "${WORK_DIR}/PKG" && pwd)"
        PKG_TMP="$(cd "${WORK_DIR}/.PKG_dl" && pwd)"
        # 이전에 받은 rpm 은 임시 폴더로 옮겨 재사용 (이미 받은 파일은 dnf 가 건너뜀)
        find "${PKG_DIR}" -maxdepth 1 -name '*.rpm' -exec mv -f -t "${PKG_TMP}" {} +

        # 이미 설치된 패키지의 의존성은 dnf 가 받지 않는다 → 폐쇄망 서버에서 누락될 수 있음
        _pre_inst=()
        for _p in "${PKG_LIST[@]}"; do
            if [[ "${_p}" == *-devel ]] && rpm -q "${_p}" &>/dev/null; then _pre_inst+=("${_p}"); fi
        done
        if [[ ${#_pre_inst[@]} -gt 0 ]]; then
            warn "이 서버에 빌드 패키지 ${#_pre_inst[@]}개가 이미 설치돼 있습니다 — 그 의존 rpm 이 PKG 에서 빠질 수 있습니다."
            warn "  폐쇄망 반입용은 OS 만 설치된 깨끗한 서버에서 받으세요."
        fi

        info "의존 패키지를 다운로드합니다..."
        info "다운로드 로그 → ${PKG_LOG}"
        if [[ ${#_ENABLE_OPT[@]} -gt 0 ]]; then
            info "CRB 저장소 활성화: ${_ENABLE_OPT[0]#--enablerepo=}"
        else
            warn "CRB/PowerTools 저장소를 찾지 못했습니다. perl-ExtUtils-Embed 등이 누락될 수 있습니다."
        fi

        # 1차: install --downloadonly 로 의존성까지 모두 다운로드
        #   - dnf install 은 --arch 를 지원하지 않으므로 -x '*.i686' 로 32비트 제외
        #   - --skip-broken: 일부 패키지를 못 찾아도 멈추지 않고 나머지 진행
        sudo dnf install -y --downloadonly \
            --downloaddir="${PKG_TMP}" \
            --skip-broken \
            "${_ENABLE_OPT[@]}" \
            -x '*.i686' \
            "${PKG_LIST[@]}" >> "${PKG_LOG}" 2>&1 || true

        # 2차 보강: download --resolve 로 누락분 보충
        sudo dnf download -y \
            --resolve \
            --arch x86_64 \
            --skip-broken \
            "${_ENABLE_OPT[@]}" \
            --downloaddir="${PKG_TMP}" \
            "${PKG_LIST[@]}" >> "${PKG_LOG}" 2>&1 || true

        _pkg_count=$(find "${PKG_TMP}" -name "*.rpm" 2>/dev/null | wc -l)
        info "rpm 파일 ${_pkg_count}개 다운로드 완료"
        if [[ ${_pkg_count} -eq 0 ]]; then
            warn "rpm 0개 — 저장소 접근 실패 또는 패키지명 오류 가능. ${PKG_LOG} 확인"
        fi
        # 목록의 rpm 이 PKG 에 실제로 다 들어왔는지 확인하고, 빠진 것은 하나씩 다시 받는다
        #   (이 서버에 이미 설치된 패키지는 install --downloadonly 가 건너뛰고,
        #    dnf download 는 목록 중 하나라도 이름을 못 찾으면 전체가 실패하므로 개별 재시도)
        _pkg_miss=()
        for _p in "${PKG_LIST[@]}"; do
            ls "${PKG_TMP}/${_p}"-[0-9]*.rpm &>/dev/null || _pkg_miss+=("${_p}")
        done
        if [[ ${#_pkg_miss[@]} -gt 0 ]]; then
            info "PKG 에 없는 rpm ${#_pkg_miss[@]}개 개별 재다운로드: ${_pkg_miss[*]}"
            for _p in "${_pkg_miss[@]}"; do
                sudo dnf download -y --resolve "${_ENABLE_OPT[@]}" -x '*.i686' \
                    --destdir="${PKG_TMP}" "${_p}" >> "${PKG_LOG}" 2>&1 || true
            done
            _still=()
            for _p in "${_pkg_miss[@]}"; do
                ls "${PKG_TMP}/${_p}"-[0-9]*.rpm &>/dev/null || _still+=("${_p}")
            done
            if [[ ${#_still[@]} -gt 0 ]]; then
                warn "끝내 받지 못한 rpm: ${_still[*]}  (저장소 / 패키지명 확인, ${PKG_LOG})"
                for _p in gcc make bison flex; do
                    [[ " ${_still[*]} " == *" ${_p} "* ]] && error "빌드 필수 rpm(${_p}) 이 없어 설치가 불가능합니다."
                done
            fi
        fi
        # 이 서버에 이미 깔려 있어서 빠진 의존 rpm 보충 (naturalTuna)
        #   dnf 는 설치된 패키지의 의존성을 받지 않음. 예: git 을 깔면 perl 이 따라 들어오고, 그러면 PKG 에 perl 이 빠져
        #   최소 설치 서버에서 configure 가 "Perl not found" 로 멈춤
        #   → 빈 루트 기준으로 "OS 기본" 과 "OS 기본 + 빌드 패키지" 를 각각 풀어서 차이만 추가
        #   OS 기본 쪽은 받은 rpm 과 소스가 같은 것만 추가 (glibc-devel 은 같은 버전의 glibc 를 요구함 → 마이너 버전이 낮은 서버용)
        info "이미 설치된 패키지 때문에 빠진 의존 rpm 확인 중..."
        _root="$(mktemp -d)"; _clo="$(mktemp -d)"
        _rel="$(. /etc/os-release; echo "${VERSION_ID%%.*}")"
        _solve() { sudo dnf install -y --downloadonly --installroot="${_root}" --releasever="${_rel}" --downloaddir="${_clo}" \
                       --setopt=install_weak_deps=False --skip-broken "${_ENABLE_OPT[@]}" -x '*.i686' "$@" >> "${PKG_LOG}" 2>&1; }
        _os_base=(systemd dnf openssh-server openssh-clients sudo passwd cronie NetworkManager firewalld selinux-policy-targeted)
        if _solve "${_os_base[@]}" && ls "${_clo}"/*.rpm > "${_root}.base" 2>/dev/null && _solve "${_os_base[@]}" "${PKG_LIST[@]}"; then
            _add=0
            for _f in "${_clo}"/*.rpm; do
                grep -qxF "${_f}" "${_root}.base" && continue
                [[ -f "${PKG_TMP}/${_f##*/}" ]] || { sudo cp "${_f}" "${PKG_TMP}/"; _add=$((_add+1)); }
            done
            rpm -qp --nosignature --qf '%{SOURCERPM}\n' "${PKG_TMP}"/*.rpm 2>/dev/null | sort -u > "${_root}.src"
            while read -r _f; do
                [[ -f "${PKG_TMP}/${_f##*/}" ]] && continue
                grep -qxF "$(rpm -qp --nosignature --qf '%{SOURCERPM}' "${_f}" 2>/dev/null)" "${_root}.src" || continue
                sudo cp "${_f}" "${PKG_TMP}/"; _add=$((_add+1))
            done < "${_root}.base"
            info "빠진 의존 rpm ${_add}개 추가"
        else
            warn "의존 rpm 전체 확인 실패 (${PKG_LOG}) — OS 만 설치된 깨끗한 서버에서 받은 번들인지 확인하세요."
        fi
        sudo rm -rf "${_root}" "${_clo}"; rm -f "${_root}.base" "${_root}.src"
        sudo chown -R "$(id -un):$(id -gn)" "${PKG_TMP}" 2>/dev/null || true
        find "${PKG_TMP}" -maxdepth 1 -name '*.rpm' -exec mv -f -t "${PKG_DIR}" {} +
        rm -rf "${PKG_TMP}"
        _pkg_count=$(find "${PKG_DIR}" -name "*.rpm" 2>/dev/null | wc -l)
        PKG_EXPECT=${_pkg_count}
        info "PKG 최종 rpm ${_pkg_count}개 → ${PKG_DIR}/"
        ;;
    n|no)
        warn "패키지 다운로드를 건너뜁니다."
        ;;
esac

# ============================================================
#  4. Extension 소스 다운로드 (GitHub 태그 tarball)
#     카탈로그(extensions/manifest.json)의 source=git 항목.
#     git_ref=auto 면 최신 정식 릴리스 태그를 자동 선택 (ref_pattern 반영)
#     --lock 이면 lock 파일의 태그를 그대로 사용
# ============================================================
declare -A EXT_FINAL=()   # 이름 → 최종 태그
declare -A EXT_CANDS=()   # 이름 → 후보 태그 (최신순, --verify 실패 시 다음 후보로)
declare -A EXT_REPO=()
EXT_SRC_DIR="${INSTALLER_DIR}/extensions"

# $1=이름 $2=repo $3=태그 → ${EXT_SRC_DIR}/<이름>-<태그>.tar.gz (같은 이름의 다른 태그 파일은 정리)
fn_ext_download() {
    local _n="$1" _repo="$2" _ref="$3"
    local _dest="${EXT_SRC_DIR}/${_n}-${_ref}.tar.gz"
    local _url="https://github.com/${_repo}/archive/refs/tags/${_ref}.tar.gz"
    # 같은 extension 의 다른 태그 tarball 은 정리 (설치 서버에서 두 버전을 빌드하지 않도록)
    if [[ -f "${_dest}" ]]; then
        find "${EXT_SRC_DIR}" -maxdepth 1 -name "${_n}-*.tar.gz" ! -name "${_n}-${_ref}.tar.gz" -delete
        return 0
    fi
    rm -f "${_dest}.part"
    if command -v wget &>/dev/null; then
        wget -q -O "${_dest}.part" "${_url}" || { rm -f "${_dest}.part"; return 1; }
    else
        curl -fsSL -o "${_dest}.part" "${_url}" || { rm -f "${_dest}.part"; return 1; }
    fi
    tar -tzf "${_dest}.part" &>/dev/null || { rm -f "${_dest}.part"; return 1; }
    find "${EXT_SRC_DIR}" -maxdepth 1 -name "${_n}-*.tar.gz" ! -name "${_n}-${_ref}.tar.gz" -delete
    mv "${_dest}.part" "${_dest}"
    fn_check_lock_sha256 "SHA256_EXT_${_n}" "${_dest}"
}

if [[ -f "${EXT_CATALOG}" ]]; then
    step "4. Extension 소스 다운로드 (git tarball)"
    div
    mkdir -p "${EXT_SRC_DIR}"
    # 설치 서버가 참조할 수 있도록 카탈로그도 함께 복사
    cp "${EXT_CATALOG}" "${EXT_SRC_DIR}/manifest.json"

    _ext_count=0
    _ext_fail=0
    while IFS='|' read -r _ext_name _ext_repo _ext_ref _ext_build _ext_pat; do
        [[ -z "${_ext_name}" ]] && continue

        if [[ -n "${LOCK_FILE}" ]]; then
            if [[ -n "${LOCK[EXT_${_ext_name}]:-}" ]]; then
                _cands="${LOCK[EXT_${_ext_name}]}"
            else
                info "  - ${_ext_name}: lock 파일에 없음 → 제외"
                continue
            fi
        elif [[ "${_ext_ref}" == "auto" ]]; then
            _cands=$(fn_list_tags "${_ext_repo}" | fn_pick_refs "${_ext_pat}" "${PG_MAJOR}" | tr '\n' ' ')
            _cands="${_cands% }"
            if [[ -z "${_cands}" ]]; then
                warn "  ${_ext_name}: 태그 조회 실패 또는 조건(${_ext_pat:-정식 릴리스})에 맞는 태그 없음 [${_ext_repo}]"
                _ext_fail=$((_ext_fail + 1))
                continue
            fi
        else
            _cands="${_ext_ref}"
        fi

        _first="${_cands%% *}"
        EXT_REPO["${_ext_name}"]="${_ext_repo}"
        EXT_CANDS["${_ext_name}"]="${_cands}"
        _how="고정"; [[ "${_ext_ref}" == "auto" ]] && _how="auto"; [[ -n "${LOCK_FILE}" ]] && _how="lock"

        if fn_ext_download "${_ext_name}" "${_ext_repo}" "${_first}"; then
            EXT_FINAL["${_ext_name}"]="${_first}"
            info "  ✔ ${_ext_name} ${_first}  (${_how})  → ${EXT_SRC_DIR}/${_ext_name}-${_first}.tar.gz"
            _ext_count=$((_ext_count + 1))
        else
            warn "  ✘ ${_ext_name} ${_first} 다운로드 실패 — repo(${_ext_repo}) / 태그 확인"
            _ext_fail=$((_ext_fail + 1))
        fi
    done < <(fn_catalog_git_exts "${EXT_CATALOG}" "${!EXT_NEED[@]}")

    info "extension 소스 ${_ext_count}개 패키징 완료 → ${EXT_SRC_DIR}/"
    if [[ ${_ext_fail} -gt 0 ]]; then warn "실패 ${_ext_fail}개 — 위 로그 확인"; fi

    # 모듈이 필요로 하는 extension 이 이 PG 메이저용으로 준비됐는지 (contrib 는 PG 소스에 포함)
    for _e in "${!EXT_NEED[@]}"; do
        [[ -z "${EXT_FINAL[$_e]:-}" ]] || continue
        [[ "$(fn_catalog_source "${EXT_CATALOG}" "$_e")" == contrib ]] && continue
        warn "${EXT_NEED[$_e]} 에 필요한 ${_e} 를 PostgreSQL ${PG_MAJOR} 용으로 준비하지 못했습니다 → 그 extension 을 쓰는 기능은 동작하지 않습니다."
    done
else
    warn "extension 카탈로그가 없습니다 (${EXT_CATALOG}). extension 다운로드를 건너뜁니다."
fi

# ============================================================
#  4-B. pgBackRest 소스 (백업 방식 선택지) — 최신 release/x.y.z 태그
#     installer/pgbackrest/pgbackrest-<버전>.tar.gz
#     + meson / ninja pip 휠 (meson rpm 을 못 받는 환경 대비, 설치 서버에서 rpm 이 없을 때만 사용)
# ============================================================
PGBR_DIR="${INSTALLER_DIR}/pgbackrest"
PGBR_REF=""
step "4-B. pgBackRest 소스 다운로드"
div
mkdir -p "${PGBR_DIR}"
if [[ -n "${LOCK_FILE}" && -n "${LOCK[PGBACKREST]:-}" ]]; then
    PGBR_REF="${LOCK[PGBACKREST]}"
else
    PGBR_REF=$(fn_list_tags "pgbackrest/pgbackrest" | fn_pick_refs '^release/\d+\.\d+\.\d+$' "${PG_MAJOR}" | head -1)
fi
if [[ -z "${PGBR_REF}" ]]; then
    warn "pgBackRest 태그 조회 실패 — 설치 시 백업 방식은 basebackup 만 선택 가능"
else
    PGBR_VER="${PGBR_REF#release/}"
    PGBR_DEST="${PGBR_DIR}/pgbackrest-${PGBR_VER}.tar.gz"
    if [[ -f "${PGBR_DEST}" ]]; then
        info "pgBackRest ${PGBR_VER} 이미 존재 (스킵)"
    else
        _u="https://github.com/pgbackrest/pgbackrest/archive/refs/tags/${PGBR_REF}.tar.gz"
        rm -f "${PGBR_DEST}.part"
        if command -v wget &>/dev/null; then wget -q -O "${PGBR_DEST}.part" "${_u}"; else curl -fsSL -o "${PGBR_DEST}.part" "${_u}"; fi
        if tar -tzf "${PGBR_DEST}.part" &>/dev/null; then
            find "${PGBR_DIR}" -maxdepth 1 -name 'pgbackrest-*.tar.gz' -delete
            mv "${PGBR_DEST}.part" "${PGBR_DEST}"
            fn_check_lock_sha256 SHA256_PGBACKREST "${PGBR_DEST}"
            info "pgBackRest ${PGBR_VER} → ${PGBR_DEST}"
        else
            rm -f "${PGBR_DEST}.part"; PGBR_REF=""
            warn "pgBackRest 다운로드 실패: ${_u}"
        fi
    fi
    # meson / ninja 휠 (rpm 이 있으면 설치 서버에서 쓰지 않음)
    if [[ -n "${PGBR_REF}" ]] && ! ls "${PGBR_DIR}"/wheels/meson-*.whl &>/dev/null; then
        mkdir -p "${PGBR_DIR}/wheels"
        pip3 download -q --only-binary=:all: meson ninja --dest "${PGBR_DIR}/wheels" >> "${PKG_LOG}" 2>&1 \
            && info "meson / ninja 휠 → ${PGBR_DIR}/wheels (meson rpm 없을 때 대비)" \
            || warn "meson / ninja 휠 다운로드 실패 (rpm 으로 설치되면 문제 없음)"
    fi
fi

# ============================================================
#  4-C. pgbouncer 소스 (커넥션 풀러) — 최신 pgbouncer_x_y_z 태그의 릴리스 tarball
#     installer/pgbouncer/pgbouncer-<버전>.tar.gz
#     GitHub archive 는 configure / libusual 서브모듈이 없어 빌드 불가 → 릴리스 첨부 tarball 사용
#     설치 시 항상 빌드·포함, 서비스는 기본 비활성 (PGBOUNCER_USE=y 또는 pgbouncer_setup.sh enable 로 켬)
# ============================================================
PGB_DIR="${INSTALLER_DIR}/pgbouncer"
PGB_REF=""
step "4-C. pgbouncer 소스 다운로드"
div
mkdir -p "${PGB_DIR}"
if [[ -n "${LOCK_FILE}" && -n "${LOCK[PGBOUNCER]:-}" ]]; then
    PGB_REF="${LOCK[PGBOUNCER]}"
else
    PGB_REF=$(fn_list_tags "pgbouncer/pgbouncer" | fn_pick_refs '^pgbouncer_\d+_\d+_\d+$' "${PG_MAJOR}" | head -1)
fi
if [[ -z "${PGB_REF}" ]]; then
    warn "pgbouncer 태그 조회 실패 — pgbouncer 없이 패키징 (설치에는 영향 없음)"
else
    PGB_VER="${PGB_REF#pgbouncer_}"; PGB_VER="${PGB_VER//_/.}"
    PGB_DEST="${PGB_DIR}/pgbouncer-${PGB_VER}.tar.gz"
    if [[ -f "${PGB_DEST}" ]]; then
        info "pgbouncer ${PGB_VER} 이미 존재 (스킵)"
    else
        rm -f "${PGB_DEST}.part"
        for _u in "https://github.com/pgbouncer/pgbouncer/releases/download/${PGB_REF}/pgbouncer-${PGB_VER}.tar.gz" \
                  "https://www.pgbouncer.org/downloads/files/${PGB_VER}/pgbouncer-${PGB_VER}.tar.gz"; do
            if command -v wget &>/dev/null; then wget -q -O "${PGB_DEST}.part" "${_u}"; else curl -fsSL -o "${PGB_DEST}.part" "${_u}"; fi
            # 빌드 가능한 릴리스 tarball 인지 (configure + libusual 포함)
            if tar -tzf "${PGB_DEST}.part" 2>/dev/null | grep -q "^pgbouncer-${PGB_VER}/configure$"; then break; fi
            rm -f "${PGB_DEST}.part"
        done
        if [[ -f "${PGB_DEST}.part" ]]; then
            find "${PGB_DIR}" -maxdepth 1 -name 'pgbouncer-*.tar.gz' -delete
            mv "${PGB_DEST}.part" "${PGB_DEST}"
            fn_check_lock_sha256 SHA256_PGBOUNCER "${PGB_DEST}"
            info "pgbouncer ${PGB_VER} → ${PGB_DEST}"
        else
            PGB_REF=""
            warn "pgbouncer ${PGB_VER} 다운로드 실패 — pgbouncer 없이 패키징 (설치에는 영향 없음)"
        fi
    fi
fi

# ============================================================
#  4-V. 시험 빌드 (--verify, 기본 off)
#     이 서버(설치 서버와 같은 OS)에서 실제로 configure / make 해서
#     "받은 구성으로 폐쇄망에서 빌드 가능한가" 를 미리 확인한다.
#       1) PKG_LIST 의 -devel 을 이 서버에 설치
#       2) PG 를 임시 경로에 빌드 (installer 와 같은 옵션 규칙)
#       3) extension 을 그 PG 로 PGXS 빌드 — 실패하면 이전 태그로 자동 후퇴
#       4) ldd / rpm -qf 로 런타임 라이브러리 rpm 점검
#     결과 → ${WORK_DIR}/VERIFY_REPORT.txt, 상세 로그 → ${WORK_DIR}/VERIFY.log
# ============================================================
VERIFY_RESULT="skipped"

fn_try_ext_build() {
    # $1=이름 $2=태그 $3=pg_config $4=로그
    local _n="$1" _ref="$2" _pgc="$3" _log="$4" _d _margs=()
    _d=$(mktemp -d)
    tar -xzf "${EXT_SRC_DIR}/${_n}-${_ref}.tar.gz" -C "${_d}" --strip-components=1 || { rm -rf "${_d}"; return 1; }
    read -r -a _margs <<< "$(fn_ext_make_args "${EXT_CATALOG}" "${_n}")"
    echo "=== extension ${_n} ${_ref} (make_args: ${_margs[*]:-없음}) ===" >> "${_log}"
    ( cd "${_d}" && \
      make USE_PGXS=1 PG_CONFIG="${_pgc}" "${_margs[@]}" -j"$(nproc)" && \
      make USE_PGXS=1 PG_CONFIG="${_pgc}" "${_margs[@]}" install ) >> "${_log}" 2>&1
    local _rc=$?
    rm -rf "${_d}"
    return ${_rc}
}

fn_verify() {
    local VLOG="${WORK_DIR}/VERIFY.log" REPORT="${WORK_DIR}/VERIFY_REPORT.txt"
    VERIFY_RESULT="failed"
    : > "${VLOG}"

    step "4-V. 시험 빌드 (--verify)"
    div
    warn "이 서버에 빌드용 패키지(gcc, make, -devel)를 설치합니다 (sudo dnf install)."
    sudo dnf install -y --skip-broken "${_ENABLE_OPT[@]}" gcc make "${PKG_LIST[@]}" >> "${VLOG}" 2>&1 || true

    local VT PREFIX
    VT=$(mktemp -d)
    PREFIX="${VT}/inst"
    tar -xzf "${PG_DEST}" -C "${VT}"

    # installer 와 같은 규칙: BASE 는 항상, FEATURE 는 pkg-config 로 lib 가 확인될 때만
    local _opts=(--prefix="${PREFIX}") _miss=() _t _a _b _c _d
    while IFS='|' read -r _t _a _b _c; do
        case "${_t}" in
            BASE)    _opts+=("${_a}") ;;
            FEATURE) if pkg-config --exists "${_c}" 2>/dev/null; then _opts+=("${_b}"); else _miss+=("${_a}"); fi ;;
        esac
    done < <(grep -v '^#' "${BUILD_FEATURES_FILE}")

    {
        echo "================================================================"
        echo "  시험 빌드 결과 (--verify)  $(date '+%Y-%m-%d %H:%M:%S')"
        echo "  서버 : $(hostname)  /  $(. /etc/os-release 2>/dev/null; echo "${PRETTY_NAME:-unknown}")"
        echo "  PG   : ${PG_VERSION}"
        echo "================================================================"
        echo ""
        echo "[configure 옵션]"
        echo "  ${_opts[*]:1}"
        if [[ ${#_miss[@]} -gt 0 ]]; then
            echo "  ⚠ 지원은 되지만 -devel 을 설치하지 못해 제외된 기능: ${_miss[*]}"
            echo "    → 이 OS 저장소에 해당 rpm 이 없음. 설치 서버에서도 같은 기능이 빠집니다."
        fi
        echo ""
    } > "${REPORT}"

    info "  PostgreSQL 시험 빌드 중 (configure + make, 수 분 소요)..."
    if ! ( cd "${VT}/${PG_BASE}" && ./configure "${_opts[@]}" ) >> "${VLOG}" 2>&1; then
        { echo "[PostgreSQL] ✘ configure 실패 — 마지막 로그:"; tail -15 "${VLOG}" | sed 's/^/    /'; } >> "${REPORT}"
        warn "  ✘ configure 실패 — ${REPORT} 확인"
        rm -rf "${VT}"; return 1
    fi
    if ! ( cd "${VT}/${PG_BASE}" && make -j"$(nproc)" && make install ) >> "${VLOG}" 2>&1; then
        { echo "[PostgreSQL] ✘ make 실패 — 마지막 로그:"; tail -15 "${VLOG}" | sed 's/^/    /'; } >> "${REPORT}"
        warn "  ✘ make 실패 — ${REPORT} 확인"
        rm -rf "${VT}"; return 1
    fi
    echo "[PostgreSQL] ✔ configure / make / install 성공" >> "${REPORT}"
    info "  ✔ PostgreSQL 빌드 성공"

    # extension: 후보 태그를 최신부터 시도, 실패하면 이전 태그로 후퇴
    echo "" >> "${REPORT}"
    echo "[extension]" >> "${REPORT}"
    local _n _ref _ok _tried _excluded=()
    for _n in $(printf '%s\n' "${!EXT_FINAL[@]}" | sort); do
        _ok=""; _tried=()
        for _ref in ${EXT_CANDS[${_n}]}; do
            if [[ "${_ref}" != "${EXT_FINAL[${_n}]}" ]]; then
                fn_ext_download "${_n}" "${EXT_REPO[${_n}]}" "${_ref}" || { _tried+=("${_ref}(다운로드 실패)"); continue; }
            fi
            if fn_try_ext_build "${_n}" "${_ref}" "${PREFIX}/bin/pg_config" "${VLOG}"; then
                _ok="${_ref}"; break
            fi
            _tried+=("${_ref}")
            warn "  ${_n} ${_ref} 빌드 실패 → 다음(이전) 태그 시도"
        done
        if [[ -n "${_ok}" ]]; then
            EXT_FINAL["${_n}"]="${_ok}"
            echo "  ✔ ${_n} ${_ok}${_tried:+   (실패 후 후퇴: ${_tried[*]})}" >> "${REPORT}"
            info "  ✔ ${_n} ${_ok} 빌드 성공"
        else
            unset 'EXT_FINAL[${_n}]'
            find "${EXT_SRC_DIR}" -maxdepth 1 -name "${_n}-*.tar.gz" -delete
            echo "  ✘ ${_n} — 후보 전부 빌드 실패 (${_tried[*]}) → 패키지에서 제외" >> "${REPORT}"
            _excluded+=("${_n}")
            warn "  ✘ ${_n} 후보 태그 전부 빌드 실패 → 패키지에서 제외"
        fi
    done

    # pgBackRest 시험 빌드
    local _pgbr_src
    _pgbr_src=$(ls "${PGBR_DIR}"/pgbackrest-*.tar.gz 2>/dev/null | head -1)
    if [[ -n "${_pgbr_src}" ]]; then
        local _bd
        _bd=$(mktemp -d)
        tar -xzf "${_pgbr_src}" -C "${_bd}" --strip-components=1
        if command -v meson &>/dev/null && ( cd "${_bd}" && \
             PKG_CONFIG_PATH="${PREFIX}/lib/pkgconfig" meson setup build . -Dlibssh2=disabled && \
             meson compile -C build ) >> "${VLOG}" 2>&1 && "${_bd}/build/src/pgbackrest" version >> "${VLOG}" 2>&1; then
            echo "  ✔ pgBackRest $(basename "${_pgbr_src}" .tar.gz) 빌드 성공" >> "${REPORT}"
            info "  ✔ pgBackRest 빌드 성공"
        else
            echo "  ✘ pgBackRest 빌드 실패 (meson / bzip2-devel / lz4-devel 확인) — VERIFY.log" >> "${REPORT}"
            warn "  ✘ pgBackRest 빌드 실패 — 설치 시 basebackup 만 사용 가능"
        fi
        rm -rf "${_bd}"
    fi

    # pgbouncer 시험 빌드
    local _pgb_src
    _pgb_src=$(ls "${PGB_DIR}"/pgbouncer-*.tar.gz 2>/dev/null | head -1)
    if [[ -n "${_pgb_src}" ]]; then
        local _bd
        _bd=$(mktemp -d)
        tar -xzf "${_pgb_src}" -C "${_bd}" --strip-components=1
        # 1.25.0 부터 릴리스 tarball 에 man 페이지가 없어 make 가 pandoc 을 부른다 → 빈 파일로 대체
        if ( cd "${_bd}" && touch doc/pgbouncer.1 doc/pgbouncer.5 && \
             ./configure --with-openssl --without-cares --without-systemd && make ) >> "${VLOG}" 2>&1 \
             && "${_bd}/pgbouncer" --version >> "${VLOG}" 2>&1; then
            echo "  ✔ pgbouncer $(basename "${_pgb_src}" .tar.gz) 빌드 성공" >> "${REPORT}"
            info "  ✔ pgbouncer 빌드 성공"
        else
            echo "  ✘ pgbouncer 빌드 실패 (libevent-devel / openssl-devel 확인) — VERIFY.log" >> "${REPORT}"
            warn "  ✘ pgbouncer 빌드 실패 — 설치 시 pgbouncer 건너뜀"
        fi
        rm -rf "${_bd}"
    fi

    # 런타임 라이브러리 점검
    local _libs _nf _paths _rt _pk _missing
    _libs=$(ldd "${PREFIX}/bin/postgres" "${PREFIX}"/lib/*.so 2>/dev/null || true)
    _nf=$(grep "not found" <<< "${_libs}" | awk '{print $1}' | sort -u)
    _paths=$(grep -oE '=> /[^ ]+' <<< "${_libs}" | awk '{print $2}' | sort -u)
    _rt=$(for _p in ${_paths}; do rpm -qf --qf '%{NAME}\n' "${_p}" 2>/dev/null; done | grep -v "not owned" | sort -u)
    _pk=$(for _f in "${WORK_DIR}"/PKG/*.rpm; do [[ -f "${_f}" ]] && rpm -qp --qf '%{NAME}\n' "${_f}" 2>/dev/null; done | sort -u)
    _missing=$(comm -23 <(echo "${_rt}") <(echo "${_pk}") | grep -v '^$' || true)
    {
        echo ""
        echo "[런타임 라이브러리]"
        if [[ -n "${_nf}" ]]; then
            echo "  ✘ 찾을 수 없는 라이브러리: $(echo ${_nf})"
        else
            echo "  ✔ 누락 라이브러리 없음 (ldd)"
        fi
        echo "  사용하는 rpm: $(echo ${_rt})"
        if [[ -n "${_missing}" ]]; then
            echo "  PKG/ 에 없는 rpm (대상 서버에 기본 설치돼 있는지 확인): $(echo ${_missing})"
        fi
    } >> "${REPORT}"

    rm -rf "${VT}"
    if [[ -n "${_nf}" ]]; then
        warn "  ✘ 누락 라이브러리 있음 — ${REPORT} 확인"
        return 1
    fi
    echo "" >> "${REPORT}"
    if [[ ${#_excluded[@]} -gt 0 ]]; then
        VERIFY_RESULT="passed(excluded:$(IFS=,; echo "${_excluded[*]}"))"
        echo "결과: PASSED — 단, 빌드 안 되는 extension 제외: ${_excluded[*]}" >> "${REPORT}"
        warn "  시험 빌드 통과 — 단, extension 제외: ${_excluded[*]} → ${REPORT}"
    else
        VERIFY_RESULT="passed"
        echo "결과: PASSED" >> "${REPORT}"
        info "  ✔ 시험 빌드 통과 → ${REPORT}"
    fi
}

if [[ "${VERIFY}" == true ]]; then
    fn_verify || warn "시험 빌드 실패 — ${WORK_DIR}/VERIFY_REPORT.txt, VERIFY.log 확인"
fi

# ============================================================
#  5. HA 패키지 다운로드 (etcd / Patroni)
# ============================================================
if [[ "${INSTALL_MODE}" == "ha" ]]; then
    step "5. HA 패키지 다운로드 (etcd + Patroni)"
    div

    ETCD_VERSION="3.5.12"
    ETCD_TARBALL="etcd-v${ETCD_VERSION}-linux-amd64.tar.gz"
    ETCD_URL="https://github.com/etcd-io/etcd/releases/download/v${ETCD_VERSION}/${ETCD_TARBALL}"
    ETCD_DEST="${INSTALLER_DIR}/${ETCD_TARBALL}"

    if [[ -f "${ETCD_DEST}" ]]; then
        info "etcd 이미 존재 (스킵)"
    else
        info "etcd 다운로드 중..."
        rm -f "${ETCD_DEST}.part"
        if command -v wget &>/dev/null; then
            wget -q --show-progress -O "${ETCD_DEST}.part" "${ETCD_URL}" \
                || { rm -f "${ETCD_DEST}.part"; error "etcd 다운로드 실패: ${ETCD_URL}"; }
        else
            curl -fL --progress-bar -o "${ETCD_DEST}.part" "${ETCD_URL}" \
                || { rm -f "${ETCD_DEST}.part"; error "etcd 다운로드 실패: ${ETCD_URL}"; }
        fi
        mv "${ETCD_DEST}.part" "${ETCD_DEST}"
        info "etcd 다운로드 완료 → ${ETCD_DEST}"
    fi
    # 릴리스 SHA256SUMS 와 대조
    fn_verify_upstream_sha256 "${ETCD_DEST}" \
        "$(fn_fetch_text "https://github.com/etcd-io/etcd/releases/download/v${ETCD_VERSION}/SHA256SUMS" 2>/dev/null \
           | awk -v f="${ETCD_TARBALL}" '$2 == f {print $1}' | head -1)" "etcd ${ETCD_VERSION}"

    # Patroni pip 패키지
    PATRONI_TMP="${INSTALLER_DIR}/patroni_pkgs"
    if [[ -d "${PATRONI_TMP}" ]] && ls "${PATRONI_TMP}"/patroni-*.whl &>/dev/null \
       && ls "${PATRONI_TMP}"/psycopg* &>/dev/null && ls "${PATRONI_TMP}"/ydiff-*.whl &>/dev/null; then
        info "Patroni 패키지 이미 존재 (스킵)"
    else
        mkdir -p "${PATRONI_TMP}"
        info "Patroni pip 패키지 다운로드 중..."
        sudo dnf install -y python3-pip >> "${PKG_LOG}" 2>&1 || true
        # EL8 의 pip 9 는 요즘 휠(manylinux2014)을 몰라서 psycopg2 를 소스로 빌드하려다 실패한다.
        #   → python 3.6 을 지원하는 마지막 pip 휠을 같이 넣고 그것으로 받음. 대상 서버 설치 때도 같은 휠을 씀 (patroni_common.sh)
        PIP=(pip3); PIP_OPT=()
        if (( $(pip3 --version | sed -E 's/^pip ([0-9]+).*/\1/') < 20 )); then
            pip3 download --no-deps pip==21.3.1 --dest "${PATRONI_TMP}" >> "${PKG_LOG}" 2>&1 \
                || error "pip 21.3.1 다운로드 실패. 로그: ${PKG_LOG}"
            PIP=(python3 "${PATRONI_TMP}/pip-21.3.1-py3-none-any.whl/pip"); PIP_OPT=(--only-binary=psycopg2-binary)
            info "오래된 pip ($(pip3 --version | awk '{print $2}')) → pip 21.3.1 사용 (번들에도 포함)"
        fi
        # psycopg2-binary: Patroni 가 PostgreSQL 에 붙는 드라이버 (patroni[etcd3] 만으로는 안 받아짐)
        "${PIP[@]}" download "${PIP_OPT[@]}" \
            "patroni[etcd3]" psycopg2-binary \
            --dest "${PATRONI_TMP}" >> "${PKG_LOG}" 2>&1 \
            || error "Patroni pip 패키지 다운로드 실패. 로그: ${PKG_LOG}"
        ls "${PATRONI_TMP}"/patroni-*.whl "${PATRONI_TMP}"/psycopg2_binary-*.whl &>/dev/null \
            || error "patroni / psycopg2-binary 휠이 받아지지 않았습니다. 로그: ${PKG_LOG}"
        # 소스(tar.gz)로만 받아진 패키지(ydiff 등)는 폐쇄망에서 빌드가 안 되므로 여기서 휠로 만든다
        #   (patronictl 은 ydiff 가 없으면 실행 자체가 안 됨)
        #   setup.py 방식 패키지는 wheel 모듈이 있어야 휠을 만들 수 있다 (없으면 빌드 실패)
        pip3 install --user -q wheel setuptools >> "${PKG_LOG}" 2>&1 || true
        for _sd in "${PATRONI_TMP}"/*.tar.gz; do
            [[ -f "${_sd}" ]] || continue
            if "${PIP[@]}" wheel --no-deps -w "${PATRONI_TMP}" "${_sd}" >> "${PKG_LOG}" 2>&1; then
                rm -f "${_sd}"
            else
                warn "휠 변환 실패: $(basename "${_sd}") (로그: ${PKG_LOG})"
            fi
        done
        # 그래도 ydiff 휠이 없으면 PyPI 의 최신 ydiff 휠을 받는다
        #   (Patroni 가 요구하는 범위(<1.5) 밖일 수 있지만 patronictl 은 정상 동작함 — 실서버 확인)
        if ! ls "${PATRONI_TMP}"/ydiff-*.whl &>/dev/null; then
            "${PIP[@]}" download --no-deps --only-binary=:all: ydiff --dest "${PATRONI_TMP}" >> "${PKG_LOG}" 2>&1 \
                && rm -f "${PATRONI_TMP}"/ydiff-*.tar.gz \
                && warn "ydiff 소스 빌드 실패 → 최신 ydiff 휠로 대체 (patronictl 동작에는 문제 없음)"
        fi
        ls "${PATRONI_TMP}"/ydiff-*.whl &>/dev/null \
            || error "ydiff 휠이 없습니다 (patronictl 실행에 필요). 로그: ${PKG_LOG}"
        ls "${PATRONI_TMP}"/python_etcd-*.whl &>/dev/null \
            || error "python-etcd 휠이 없습니다 (Patroni 가 etcd 에 붙는 데 필요). 로그: ${PKG_LOG}"
        info "Patroni 패키지 다운로드 완료 → ${PATRONI_TMP}/"
        tar -czf "${INSTALLER_DIR}/patroni_pkgs.tar.gz" \
            -C "${INSTALLER_DIR}" patroni_pkgs
        info "Patroni 패키지 압축 완료 → ${INSTALLER_DIR}/patroni_pkgs.tar.gz"
    fi
fi

# ============================================================
#  6. pgmonhub 모듈 복사
# ============================================================
step "6. pgmonhub 패키징"
div

case "${DOWNLOAD_MON,,}" in
    y|yes)
        MON_DIR="${WORK_DIR}/monitoring"
        MON_HUB_DIR="${MON_DIR}/pgmonhub"

        info "pgmonhub ${MODULE_VER[pgmonhub]} 복사 중 → ${MON_HUB_DIR}/"
        # 같은 폴더에 만들어 둔 옛 이름 번들이 섞이지 않게. 여기서 직접 실행해 쓰던 것(접속 설정이 있음)은 지우지 않음
        if [[ -f "${MON_DIR}/pgmon/conf/pgmon.conf" ]]; then warn "쓰던 설정이 있어 그대로 둠: ${MON_DIR}/pgmon  (pgmonhub_ctl.sh upgrade --from 으로 옮긴 뒤 지우세요)"
        else rm -rf "${MON_DIR}/pgmon"; fi
        fn_module_install pgmonhub "${MON_HUB_DIR}"

        chmod +x "${MON_HUB_DIR}/pgmonhub.sh"             2>/dev/null || true
        chmod +x "${MON_HUB_DIR}/collector/collect.sh"  2>/dev/null || true
        chmod +x "${MON_HUB_DIR}/lib/"*.sh              2>/dev/null || true

        cat > "${MON_DIR}/MONITORING_README.txt" << 'MONEOF'
================================================================
  pgmonhub 모니터링 툴 설치 가이드 (오프라인)
================================================================

[ 디렉토리 구조 ]
  monitoring/
  ├── pgmonhub/               ← pgmonhub 스크립트
  │   ├── pgmonhub.sh
  │   ├── lib/
  │   ├── sql/init.sql
  │   └── collector/
  └── MONITORING_README.txt

[ 실행 순서 ]
  1. 각 DB 서버에 postgresql_install.sh 실행
  2. pgmonhub 저장소 DB 설치 (이 서버, single 모드)
     bash postgresql_install.sh → single 선택
  3. pgmonhub 실행 (저장소 초기화 + 대상 DB 등록)
     bash monitoring/pgmonhub/pgmonhub.sh
  4. 수집 상시 실행
     bash monitoring/pgmonhub/pgmonhub_ctl.sh cron-install
  5. 웹 화면 (선택)  https://<이 서버>:8443
     bash monitoring/pgmonhub/pgmonhub_ctl.sh server-setup
     bash monitoring/pgmonhub/pgmonhub_ctl.sh server-start

[ 예전 번들의 monitoring/pgmon 을 쓰고 있었다면 ]
  위 2 ~ 4 대신 (설정과 수집 데이터 유지, 저장소 DB 는 먼저 백업)
     pg_dump -U postgres -Fc pgmon > pgmon_db.dump
     bash monitoring/pgmonhub/pgmonhub_ctl.sh upgrade --from <옛 monitoring/pgmon 경로>

================================================================
MONEOF
        info "pgmonhub 패키징 완료 → ${MON_HUB_DIR}/"
        ;;
    n|no)
        rm -rf "${WORK_DIR}/monitoring"      # 같은 폴더에 예전에 만든 것이 남아 섞이지 않게
        info "pgmonhub 패키징을 건너뜁니다."
        ;;
esac

# ============================================================
#  7. pg_installer 복사
# ============================================================
step "7. pg_installer 패키징"
div

INSTALL_DEST="${WORK_DIR}/postgresql_install.sh"
info "postgresql_install.sh 복사 중 → ${INSTALL_DEST}"
cp "${MODULE_INSTALLER}/postgresql_install.sh" "${INSTALL_DEST}"
chmod +x "${INSTALL_DEST}"
# 설치 로직 모듈 (common / input / backup / single / ha)
rm -rf "${WORK_DIR}/lib"
cp -r "${MODULE_INSTALLER}/lib" "${WORK_DIR}/lib"
[[ -f "${MODULE_INSTALLER}/add_node.sh" ]] && cp "${MODULE_INSTALLER}/add_node.sh" "${WORK_DIR}/add_node.sh"
[[ -f "${MODULE_INSTALLER}/ha_test.sh" ]] && cp "${MODULE_INSTALLER}/ha_test.sh" "${WORK_DIR}/ha_test.sh"
[[ -f "${MODULE_INSTALLER}/uninstall.sh" ]] && cp "${MODULE_INSTALLER}/uninstall.sh" "${WORK_DIR}/uninstall.sh"
info "postgresql_install.sh + lib/ 복사 완료 → ${INSTALL_DEST}, ${WORK_DIR}/lib/"
if [[ -f "${MODULE_INSTALLER}/install.conf.sample" ]]; then
    cp "${MODULE_INSTALLER}/install.conf.sample" "${WORK_DIR}/install.conf.sample"
    info "무인 설치 응답 파일 샘플 → ${WORK_DIR}/install.conf.sample"
fi

# ============================================================
#  8. pgplanwise 복사 (pgmonhub 는 ../../tools/pgplanwise 에서 찾음)
# ============================================================
step "8. pgplanwise 패키징"
rm -rf "${WORK_DIR}/tools/pg_tune" "${WORK_DIR}/tools/pgmig" "${WORK_DIR}/tools/pgmig_fdw"   # 옛 이름
div
if [[ -n "${MODULE_DIR[pgplanwise]:-}" ]]; then
    fn_module_install pgplanwise "${WORK_DIR}/tools/pgplanwise"
    info "pgplanwise ${MODULE_VER[pgplanwise]} 복사 완료 → ${WORK_DIR}/tools/pgplanwise/"
    info "  pgmonhub Statement 화면 [t] 튜닝에서 자동으로 찾아 사용합니다."
else
    rm -rf "${WORK_DIR}/tools/pgplanwise"
    info "pgplanwise 패키징을 건너뜁니다 (PG ${PG_MAJOR} 미지원)."
fi

# ============================================================
#  8-B. pgmover 복사 (선택) — 설치 스크립트는 건드리지 않음. 이관할 때만 PG 서버에서 직접 실행
#     tools/pgmover/       이관 툴
#     tools/pgmover_fdw/   oracle_fdw 소스 + Instant Client + build.sh (받기로 한 경우만)
# ============================================================
rm -rf "${WORK_DIR}/tools/pgmover_fdw"
if [[ -n "${MODULE_DIR[pgmover]:-}" ]]; then
    step "8-B. pgmover 패키징"
    div
    fn_module_install pgmover "${WORK_DIR}/tools/pgmover"
    info "pgmover ${MODULE_VER[pgmover]} 복사 완료 → ${WORK_DIR}/tools/pgmover/  (사용법: README.txt)"
    if [[ -n "${PGMOVER_CLIENT}" ]]; then
        cp -r "${MODULES_TMP}/pgmover_fdw" "${WORK_DIR}/tools/pgmover_fdw"
        info "oracle_fdw + Instant Client ${PGMOVER_CLIENT} → ${WORK_DIR}/tools/pgmover_fdw/"
        info "  PG 설치 후: bash tools/pgmover_fdw/build.sh --pg-config <PG설치경로>/bin/pg_config  (HA 는 모든 DB 노드에서)"
        warn "Oracle Instant Client 가 들어 있는 번들입니다. 외부에 전달하기 전에 Oracle 재배포 조건을 확인하세요."
    fi
else
    rm -rf "${WORK_DIR}/tools/pgmover"
fi

# ── PKG 의 rpm 이 받은 그대로 남아 있는지 확인 (사라진 채로 폐쇄망에 반입되는 것 방지) ──
_pkg_now=$(find "${WORK_DIR}/PKG" -name '*.rpm' 2>/dev/null | wc -l)
if [[ ${_pkg_now} -lt ${PKG_EXPECT} ]]; then
    error "PKG 의 rpm 이 사라졌습니다 (받은 수 ${PKG_EXPECT} → 현재 ${_pkg_now}). 스크립트를 다시 실행하세요."
fi

# ============================================================
#  BUILD_LOCK.txt — 이번 다운로드 구성 기록
#    bash pg_download.sh --lock BUILD_LOCK.txt 로 같은 구성 재다운로드
# ============================================================
LOCK_OUT="${WORK_DIR}/BUILD_LOCK.txt"
{
    echo "# pg_download.sh 빌드 잠금 파일 — $(date '+%Y-%m-%d %H:%M:%S')  ($(hostname), $(. /etc/os-release 2>/dev/null; echo "${PRETTY_NAME:-unknown}"))"
    echo "# 같은 구성으로 다시 받기:  bash pg_download.sh --lock BUILD_LOCK.txt"
    echo "PG_VERSION=${PG_VERSION}"
    echo "FEATURES=$(IFS=,; echo "${FEATURES_ON[*]}")"
    for _n in $(printf '%s\n' "${!EXT_FINAL[@]}" | sort); do
        echo "EXT_${_n}=${EXT_FINAL[${_n}]}"
    done
    [[ -n "${PGBR_REF}" ]] && echo "PGBACKREST=${PGBR_REF}"
    [[ -n "${PGB_REF}" ]] && echo "PGBOUNCER=${PGB_REF}"
    fn_module_lock_lines
    [[ -z "${PGMOVER_CLIENT}" ]] || echo "PGMOVER_ORACLE_CLIENT=${PGMOVER_CLIENT}"
    echo "# ── sha256 (--lock 재다운로드 시 같은지 대조: 태그 이동 / 변조 감지) ──"
    for _f in "${EXT_SRC_DIR}"/*.tar.gz; do
        [[ -f "${_f}" ]] || continue
        for _n in "${!EXT_FINAL[@]}"; do
            [[ "$(basename "${_f}")" == "${_n}-${EXT_FINAL[${_n}]}.tar.gz" ]] && echo "SHA256_EXT_${_n}=$(fn_sha256 "${_f}")"
        done
    done
    [[ -n "${PGBR_REF}" && -f "${PGBR_DEST:-}" ]] && echo "SHA256_PGBACKREST=$(fn_sha256 "${PGBR_DEST}")"
    [[ -n "${PGB_REF}" && -f "${PGB_DEST:-}" ]] && echo "SHA256_PGBOUNCER=$(fn_sha256 "${PGB_DEST}")"
    echo "VERIFY=${VERIFY_RESULT}"
    echo "# ── 받은 rpm (기록용 — --lock 재다운로드 시 rpm 은 저장소의 현재 버전을 받음) ──"
    for _f in "${WORK_DIR}"/PKG/*.rpm; do
        [[ -f "${_f}" ]] && echo "#RPM $(rpm -qp --qf '%{NAME}-%{VERSION}-%{RELEASE}.%{ARCH}' "${_f}" 2>/dev/null || basename "${_f}")"
    done
} > "${LOCK_OUT}"
info "구성 기록 → ${LOCK_OUT}"

# ── 패키지 전체 체크섬 (폐쇄망 반입 후 postgresql_install.sh 가 시작할 때 검증) ──
#   설치 중 다시 만드는 묶음(PKG.tar.gz / patroni_pkgs.tar.gz)과 실행 산출물은 제외
( cd "${WORK_DIR}" && find . -type f ! -name SHA256SUMS ! -path './installer/PKG.tar.gz' \
      ! -path './installer/patroni_pkgs.tar.gz' ! -name '*.log' ! -path './monitoring/pgmonhub/conf/*' ! -path './monitoring/pgmon/*' \
      -print0 | sort -z | xargs -0 sha256sum ) > "${WORK_DIR}/SHA256SUMS"
info "패키지 체크섬 → ${WORK_DIR}/SHA256SUMS ($(wc -l < "${WORK_DIR}/SHA256SUMS")개 파일)"

# ============================================================
#  최종 디렉토리 구조 출력
# ============================================================
echo ""
echo -e "${BOLD}╔══════════════════════════════════════════════╗${NC}"
echo -e "${BOLD}║           다운로드 완료!                     ║${NC}"
echo -e "${BOLD}╠══════════════════════════════════════════════╣${NC}"
echo -e "${BOLD}║${NC}  ${WORK_DIR}/"

_inst_files=()
for _f in "${INSTALLER_DIR}"/*; do
    [[ -f "${_f}" ]] && _inst_files+=("$(basename "${_f}")")
done
_has_mon=false
[[ -d "${WORK_DIR}/monitoring" ]] && _has_mon=true
_root_files=()
for _f in "${WORK_DIR}"/*; do
    [[ -f "${_f}" ]] && _root_files+=("$(basename "${_f}")")
done

_has_root=${#_root_files[@]}
if [[ ${_has_root} -gt 0 ]] || [[ "${_has_mon}" == true ]]; then
    echo -e "${BOLD}║${NC}  ├── installer/"
else
    echo -e "${BOLD}║${NC}  └── installer/"
fi
_inst_total=${#_inst_files[@]}
for _i in "${!_inst_files[@]}"; do
    if (( _i == _inst_total - 1 )); then
        echo -e "${BOLD}║${NC}  │   └── ${_inst_files[${_i}]}"
    else
        echo -e "${BOLD}║${NC}  │   ├── ${_inst_files[${_i}]}"
    fi
done

if [[ "${_has_mon}" == true ]]; then
    if [[ ${_has_root} -gt 0 ]]; then
        echo -e "${BOLD}║${NC}  ├── monitoring/"
    else
        echo -e "${BOLD}║${NC}  └── monitoring/"
    fi
    echo -e "${BOLD}║${NC}  │   ├── pgmonhub/"
    echo -e "${BOLD}║${NC}  │   │   ├── pgmonhub.sh"
    echo -e "${BOLD}║${NC}  │   │   └── lib/  sql/  collector/"
    echo -e "${BOLD}║${NC}  │   └── MONITORING_README.txt"
fi

if [[ -d "${WORK_DIR}/lib" ]]; then
    echo -e "${BOLD}║${NC}  ├── lib/  (설치 스크립트 모듈)"
fi
if [[ -d "${WORK_DIR}/tools" ]]; then
    echo -e "${BOLD}║${NC}  ├── tools/"
    for _d in "${WORK_DIR}"/tools/*/; do
        [[ -d "${_d}" ]] && echo -e "${BOLD}║${NC}  │   ├── $(basename "${_d}")/"
    done
fi
for _i in "${!_root_files[@]}"; do
    if (( _i == _has_root - 1 )); then
        echo -e "${BOLD}║${NC}  └── ${_root_files[${_i}]}"
    else
        echo -e "${BOLD}║${NC}  ├── ${_root_files[${_i}]}"
    fi
done
echo -e "${BOLD}╚══════════════════════════════════════════════╝${NC}"
echo ""
