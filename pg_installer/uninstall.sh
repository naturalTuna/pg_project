#!/bin/bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 naturalTuna — https://github.com/naturalTuna/pg_project
# ============================================================
#  uninstall.sh — pg_project 로 설치한 PostgreSQL 삭제 (single / HA)
# ============================================================
#  실행 위치
#    single : 그 DB 서버에서 (설치 계정)
#    HA     : etcd 서버에서 (설치 계정) → SSH 로 모든 DB 노드까지 정리
#             DB 노드에서 그 노드만 지우려면 --node-only
#
#  기본은 --dry-run : 무엇을 정지 / 삭제 / 유지할지 보여주기만 하고 아무것도 바꾸지 않음
#  실제 삭제는 --execute
#
#  삭제 범위
#    (기본)          프로세스 정지, 서비스(systemd), crontab 줄, 엔진, 설정 파일, etcd
#                    → 데이터 / 로그 / 백업 / 아카이브는 남김 (재설치 시 그대로 사용 가능)
#    --purge-data    + 데이터(DATA_PATH), 로그(LOG_PATH), ~/.pgpass 의 설치 계정 줄
#    --purge-backup  + 아카이브, basebackup, dump, pgBackRest 저장소
#                      (클러스터 이름을 직접 입력해야 진행, 무인은 --confirm=<이름>)
#
#  정지 순서 / 안전장치
#    1) cron 먼저 제거 (vip_check / vip_watch / 백업이 중간에 다시 살리지 않게)
#    2) pgbouncer → Patroni (Replica 먼저, Leader 마지막) → PostgreSQL 잔여 확인
#       Patroni 는 systemctl stop 만 (kill -9 하면 watchdog 이 노드를 리부트할 수 있음)
#       PostgreSQL 이 남아 있으면 pg_ctl stop -m fast → -m immediate → 마지막에 남은 PID 만 kill -9
#    3) 정지 확인이 안 되면 그 자리에서 멈춤 (아무것도 지우지 않음)
#    4) 앱 접속이 남아 있으면 시작 전에 멈춤 (--force 로 무시)
#    rm -rf 는 절대경로 + 깊이 2 이상 + 시스템 경로 아님 일 때만. 최상위(/postgres 등)는 지우지 않음
#  지우지 않는 것: rpm / pip 패키지, 실행 계정, /etc/sudoers.d, 최상위 디렉토리(마운트 지점)
#
#  설치 정보: ~/.pg_project/install.conf (설치 때 생성). 없으면 ~/.postgresrc 로 추정
# ============================================================
set -uo pipefail

# 실행 중 자기 자신(~/.pg_project/uninstall.sh)을 지워도 안전하게 임시 복사본으로 다시 실행
if [[ -z "${_PGU_COPY:-}" ]]; then
    _tmp_self=$(mktemp /tmp/pg_uninstall.XXXXXX) && cp "$0" "${_tmp_self}" \
        && exec env _PGU_COPY="${_tmp_self}" _PGU_ORIG="$0" bash "${_tmp_self}" "$@"
fi
trap 'rm -f "${_PGU_COPY:-}"' EXIT

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BOLD='\033[1m'; NC='\033[0m'
info() { echo -e "  ${GREEN}✔${NC}  $*"; }
warn() { echo -e "  ${YELLOW}⚠${NC}  $*"; }
die()  { echo -e "  ${RED}✘${NC}  $*"; exit 1; }

usage() {
    cat <<USAGE
사용법: bash uninstall.sh [옵션]
  (옵션 없음)        --dry-run : 정지 / 삭제 / 유지 대상을 보여주기만 함
  --execute          실제로 정지 + 삭제
  --purge-data       데이터 / 로그 / ~/.pgpass 설치 계정 줄도 삭제
  --purge-backup     아카이브 / 백업 / dump / pgBackRest 저장소도 삭제
  -y, --yes          확인 질문 생략 (--purge-backup 은 --confirm=<클러스터이름> 도 필요)
  --confirm=<이름>   --purge-backup 무인 실행용 확인 값
  --force            앱 접속이 남아 있어도 진행
  --node-only        (HA) 이 DB 노드만 정리 (etcd 서버가 없어졌을 때)
  --hosts "h1 h2"    (HA) 설치 기록이 없을 때 DB 노드 목록 지정 (이 서버 = etcd 서버)
  -c <파일>          설치 기록 경로 (기본 ~/.pg_project/install.conf)
USAGE
}

# shellcheck disable=SC2034  # FORCE 등은 node_body 로 declare -p 전달
EXECUTE=n; PURGE_DATA=n; PURGE_BACKUP=n; YES=n; CONFIRM=""; FORCE=n; NODE_ONLY=n; OPT_HOSTS=""
RECORD="${HOME}/.pg_project/install.conf"
# shellcheck disable=SC2034  # FORCE 는 node_body 로 declare -p 전달
while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run)      EXECUTE=n ;;
        --execute)      EXECUTE=y ;;
        --purge-data)   PURGE_DATA=y ;;
        --purge-backup) PURGE_BACKUP=y ;;
        -y|--yes)       YES=y ;;
        --confirm=*)    CONFIRM="${1#--confirm=}" ;;
        --force)        FORCE=y ;;
        --node-only)    NODE_ONLY=y ;;
        --hosts)        OPT_HOSTS="${2:-}"; shift ;;
        -c)             RECORD="${2:-}"; shift ;;
        -h|--help)      usage; exit 0 ;;
        *) usage; die "알 수 없는 옵션: $1" ;;
    esac
    shift
done

if [[ $(id -u) -eq 0 ]]; then
    die "root 로 실행하지 않습니다. 설치 계정(예: postgres)으로: su - postgres -c 'bash ${_PGU_ORIG:-$0} ...'
       (crontab / ~/.postgresrc / ~/.pgpass 가 설치 계정 것이라 root 로는 찾지 못함)"
fi

# ── 설치 기록 읽기 (KEY="값" 줄만, source 하지 않음) ──
REC_KEYS="INSTALL_MODE ROLE CLUSTER_NAME ENGINE_BASE ENGINE_PATH DATA_PATH LOG_PATH PG_PORT BACKUP_TOOL ARC_PATH BACK_PATH DUMP_PATH PGBR_REPO PGBR_STANZA HA_ETCD_HOST HA_PRIMARY_HOST HA_STANDBY_HOST HA_EXTRA_HOSTS HA_SSH_PORT ETCD_NODES HA_VIP_USE HA_VIP HA_VIP_PREFIX PGPASS_USERS"
for _k in ${REC_KEYS}; do printf -v "${_k}" '%s' ""; done
if [[ -f "${RECORD}" ]]; then
    while IFS= read -r _l; do
        [[ "${_l}" =~ ^([A-Z_0-9]+)=\"(.*)\"$ ]] || continue
        [[ " ${REC_KEYS} " == *" ${BASH_REMATCH[1]} "* ]] || continue
        printf -v "${BASH_REMATCH[1]}" '%s' "${BASH_REMATCH[2]}"
    done < "${RECORD}"
    REC_SRC="${RECORD}"
else
    REC_SRC="(설치 기록 없음 — 각 서버 ~/.postgresrc 로 추정)"
    if [[ -n "${OPT_HOSTS}" ]]; then INSTALL_MODE=ha; ROLE=etcd; else INSTALL_MODE=single; ROLE=single; fi
fi
[[ -n "${OPT_HOSTS}" ]] && { HA_PRIMARY_HOST=""; HA_STANDBY_HOST=""; HA_EXTRA_HOSTS="${OPT_HOSTS}"; }
HA_SSH_PORT="${HA_SSH_PORT:-22}"
SSH_OPTS="-o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new -p ${HA_SSH_PORT}"

if [[ "${INSTALL_MODE}" == "ha" && "${ROLE}" == "db" && "${NODE_ONLY}" != "y" ]]; then
    die "이 서버는 HA DB 노드입니다. HA 는 etcd 서버(${HA_ETCD_HOST:-?})에서 실행하세요.
       etcd 서버가 이미 없으면 이 노드만: bash uninstall.sh --node-only [--execute]"
fi
[[ "${NODE_ONLY}" == "y" ]] && ROLE=db

# ============================================================
#  노드 작업 본문 — 로컬은 bash -s, 원격은 ssh host bash -s 로 같은 코드 실행
#  STEP: plan(조회) / check(앱 접속) / precron(cron 만 제거) / stop(정지) / remove(삭제)
# ============================================================
node_body() {
cat <<'NODEBODY'
set -uo pipefail
SUDO=""; [ "$(id -u)" -ne 0 ] && SUDO="sudo -n"
HAS_SYSTEMD=n; { command -v systemctl >/dev/null && [ -d /run/systemd/system ]; } && HAS_SYSTEMD=y
FAILS=0
p()    { printf '%s\n' "$*"; }
act()  { printf '  [%s] %s\n' "$1" "$2"; }
fail() { p "  [실패] $*"; FAILS=$((FAILS+1)); }

# 설치 기록이 없던 예전 설치본: ~/.postgresrc 에서 경로 추정
if [ -z "${ENGINE_PATH}" ] && [ -f "$HOME/.postgresrc" ]; then
    ENGINE_PATH=$(sed -n 's/^export PGHOME=//p' "$HOME/.postgresrc" | tail -1)
    DATA_PATH=$(sed -n 's/^export PGDATA=//p' "$HOME/.postgresrc" | tail -1)
    PG_PORT=$(sed -n 's/^export PGPORT=//p' "$HOME/.postgresrc" | tail -1)
    LOG_PATH=$(sed -n "s/^alias pglog='cd \(.*\)'$/\1/p" "$HOME/.postgresrc" | tail -1)
    BACK_PATH=$(sed -n "s/^alias pgback='cd \(.*\)'$/\1/p" "$HOME/.postgresrc" | tail -1)
    DUMP_PATH=$(sed -n "s/^alias pgdump='cd \(.*\)'$/\1/p" "$HOME/.postgresrc" | tail -1)
    if [ -z "${ARC_PATH}" ] && [ -f "${DATA_PATH}/postgresql.conf" ]; then
        ARC_PATH=$(sed -n "s|^archive_command *= *'test ! -f \([^ ]*\)/%f.*|\1|p" "${DATA_PATH}/postgresql.conf" | tail -1)
    fi
    [ -z "${PGPASS_USERS}" ] && PGPASS_USERS="postgres"
fi
PG_PORT="${PG_PORT:-5432}"

# rm -rf 허용 경로: 절대경로, 깊이 2 이상, 시스템 / 홈 경로 아님
safe_path() {
    local x
    case "$1" in /*) ;; *) return 1 ;; esac
    x=$(readlink -m "$1" 2>/dev/null || echo "$1")
    case "$x" in
        /|/bin|/boot|/dev|/etc|/home|/lib|/lib64|/opt|/proc|/root|/run|/sbin|/srv|/sys|/tmp|/usr|/var|/mnt|/media) return 1 ;;
        /usr/*|/etc/*|/proc/*|/sys/*|/dev/*|/boot/*|/bin/*|/sbin/*|/lib/*|/lib64/*) return 1 ;;
    esac
    [ "$x" = "$(readlink -m "$HOME")" ] && return 1
    [ "$(printf '%s' "$x" | tr -cd '/' | wc -c)" -ge 2 ] || return 1
    return 0
}
dsize() { timeout 20 du -sh "$1" 2>/dev/null | cut -f1 || echo "?"; }

postmasters() {   # "pid datadir"
    ps -eo pid=,args= 2>/dev/null | awk -v e="${ENGINE_PATH}/bin/postgres" '$2==e {
        d=""; for (i=3;i<=NF;i++) if ($i=="-D" && i<NF) d=$(i+1); print $1, d }'
}
patronis()   { ps -eo pid=,args= 2>/dev/null | awk -v y="${ENGINE_PATH}/etc/patroni/patroni.yml" 'index($0,"patroni") && index($0,y) && !index($0,"awk") {print $1}'; }
pgbouncers() { ps -eo pid=,args= 2>/dev/null | awk -v b="${ENGINE_PATH}/pgbouncer/bin/pgbouncer" '$2==b {print $1}'; }
etcds()      { ps -eo pid=,comm= 2>/dev/null | awk '$2=="etcd" {print $1}'; }

# 이 설치가 만든 crontab 줄
cron_match() {   # cron_match [-v]
    local v=""; [ "${1:-}" = "-v" ] && v="-v"
    if [ "${ROLE}" = "etcd" ]; then
        if [ -n "${PGBR_STANZA}" ]; then
            grep ${v} -F -e "$HOME/pgvip/" -e "$HOME/pgha/" -e "--stanza=${PGBR_STANZA} --type="
        else
            grep ${v} -F -e "$HOME/pgvip/" -e "$HOME/pgha/"
        fi
    else
        grep ${v} -F -e "${ENGINE_PATH}/" -e "$HOME/pgvip/" -e "$HOME/pgha/"
    fi
}
cron_lines() { crontab -l 2>/dev/null | cron_match; }

UNITS="patroni.service pgbouncer.service pgvip-check.timer pgvip-check.service etcd.service"
[ "${ROLE}" = "etcd" ] && UNITS="etcd.service"
units_present() { for u in ${UNITS}; do [ -f "/etc/systemd/system/$u" ] && echo "$u"; done; }

vip_here() { [ -n "${VIP}" ] && ip -o -4 addr show 2>/dev/null | grep -q "inet ${VIP}/"; }

# 이 노드 PG 를 쓰는 앱 접속 수 (Patroni / 복제 / 자기 자신 제외). 확인 불가 = -1
client_count() {
    [ -n "$(postmasters)" ] || { echo 0; return; }
    local n
    n=$("${ENGINE_PATH}/bin/psql" -X -w -At -p "${PG_PORT}" -U postgres -d postgres -c \
        "select count(*) from pg_stat_activity where backend_type='client backend' and pid<>pg_backend_pid()
           and coalesce(application_name,'') not like 'Patroni%'" 2>/dev/null)
    case "$n" in ''|*[!0-9]*) echo -1 ;; *) echo "$n" ;; esac
}

# 지울 디렉토리 목록: "라벨|경로|조건(y=삭제)"
dir_targets() {
    if [ "${ROLE}" = "etcd" ]; then
        if [ -x "${ENGINE_PATH}/bin/postgres" ]; then
            echo "엔진(pgBackRest)|${ENGINE_PATH}|keep-local-pg"
        else
            echo "엔진(pgBackRest)|${ENGINE_PATH}|y"
        fi
        echo "pgBackRest 저장소|${PGBR_REPO}|${PURGE_BACKUP}"
        echo "VIP 감시|$HOME/pgvip|y"
        echo "재부팅 감시 / pgbouncer 도구|$HOME/pgha|y"
        return
    fi
    echo "엔진|${ENGINE_PATH}|y"
    echo "데이터|${DATA_PATH}|${PURGE_DATA}"
    echo "로그|${LOG_PATH}|${PURGE_DATA}"
    echo "아카이브|${ARC_PATH}|${PURGE_BACKUP}"
    echo "basebackup|${BACK_PATH}|${PURGE_BACKUP}"
    echo "dump|${DUMP_PATH}|${PURGE_BACKUP}"
    [ "${INSTALL_MODE}" = "single" ] && echo "pgBackRest 저장소|${PGBR_REPO}|${PURGE_BACKUP}"
    echo "VIP 감시|$HOME/pgvip|y"
    echo "재부팅 감시 / pgbouncer 도구|$HOME/pgha|y"
}
SYS_FILES_DB="/etc/patroni /etc/modules-load.d/softdog.conf /etc/udev/rules.d/61-patroni-watchdog.rules"
SYS_FILES_ETCD="/etc/etcd /var/lib/etcd /usr/local/etcd /usr/local/bin/etcd /usr/local/bin/etcdctl"
sys_files() {
    local f
    if [ "${ROLE}" != "etcd" ]; then for f in ${SYS_FILES_DB}; do [ -e "$f" ] || [ -L "$f" ] && echo "$f"; done; fi
    # etcd 는 이 서버에 etcd 서비스가 있을 때만 (3노드 etcd 면 DB 노드에도 있음)
    if [ -f /etc/systemd/system/etcd.service ] || [ "${ROLE}" = "etcd" ]; then
        for f in ${SYS_FILES_ETCD}; do [ -e "$f" ] || [ -L "$f" ] && echo "$f"; done
    fi
}
rc_blocks() { for f in "$HOME/.bashrc" "$HOME/.bash_profile"; do grep -q '\.postgresrc' "$f" 2>/dev/null && echo "$f"; done; }
pgpass_lines() {
    [ -f "$HOME/.pgpass" ] || return 0
    local u; for u in ${PGPASS_USERS}; do grep -c "^\*:\*:\*:${u}:" "$HOME/.pgpass" | sed "s/^/${u} /"; done | awk '$2>0'
}

# ── plan: 조회만 ──
do_plan() {
    local l pid d n
    p "  역할: ${ROLE}   엔진: ${ENGINE_PATH:-?}   데이터: ${DATA_PATH:-?}   포트: ${PG_PORT}"
    [ -z "${ENGINE_PATH}" ] && { p "  설치 흔적 없음 (~/.pg_project/install.conf, ~/.postgresrc 둘 다 없음)"; return 0; }
    p "  [프로세스]"
    if [ "${ROLE}" != "etcd" ]; then
        postmasters | while read -r pid d; do act "정지" "PostgreSQL pid ${pid} (-D ${d:-?})"; done
        for pid in $(patronis);   do act "정지" "Patroni pid ${pid}"; done
        for pid in $(pgbouncers); do act "정지" "pgbouncer pid ${pid}"; done
        n=$(client_count)
        if [ "$n" -gt 0 ]; then act "주의" "앱 접속 ${n}개 (실행 시 --force 없으면 멈춤)"
        elif [ "$n" -lt 0 ]; then act "주의" "앱 접속 수 확인 불가 (psql 접속 실패)"; fi
    fi
    if [ "${ROLE}" = "etcd" ] || [ -f /etc/systemd/system/etcd.service ]; then
        for pid in $(etcds); do act "정지" "etcd pid ${pid}"; done
    fi
    [ "${ROLE}" = "etcd" ] && [ -x "${ENGINE_PATH}/bin/postgres" ] && \
        act "유지" "이 서버의 single PostgreSQL (pgmon 저장소 등) — 지우려면 이 서버에서 single 로 따로 uninstall"
    vip_here && act "제거" "VIP ${VIP}"
    p "  [crontab]"
    cron_lines | while IFS= read -r l; do act "제거" "$l"; done
    p "  [systemd]"
    for l in $(units_present); do act "제거" "/etc/systemd/system/$l"; done
    [ "${HAS_SYSTEMD}" = y ] || act "참고" "systemd 없음 — 서비스 단계 건너뜀"
    p "  [디렉토리]"
    dir_targets | while IFS='|' read -r lb d c; do
        [ -n "$d" ] && [ -e "$d" ] || continue
        if ! safe_path "$d"; then act "건너뜀" "${lb} ${d} (보호 경로 — 수동 확인)"
        elif [ "$c" = y ]; then act "삭제" "${lb} ${d} ($(dsize "$d"))"
        elif [ "$c" = keep-local-pg ]; then act "유지" "${lb} ${d} (single PostgreSQL 이 같은 엔진 경로 사용 — pgBackRest stanza ${PGBR_STANZA} 설정만 수동 정리)"
        else
            case "$lb" in 데이터|로그) act "유지" "${lb} ${d} ($(dsize "$d")) ← --purge-data" ;;
                         *)         act "유지" "${lb} ${d} ($(dsize "$d")) ← --purge-backup" ;; esac
        fi
    done
    p "  [시스템 / 홈 파일]"
    for l in $(sys_files); do act "삭제" "$l"; done
    if [ "${ROLE}" != "etcd" ]; then
        [ -f "$HOME/.postgresrc" ] && act "삭제" "~/.postgresrc"
        for l in $(rc_blocks); do act "수정" "${l} 의 .postgresrc 로드 블록"; done
        pgpass_lines | while read -r u n; do
            if [ "${PURGE_DATA}" = y ]; then act "수정" "~/.pgpass 의 ${u} 줄 ${n}개"; else act "유지" "~/.pgpass 의 ${u} 줄 ← --purge-data"; fi
        done
    fi
    [ -d "$HOME/.pg_project" ] && act "삭제" "~/.pg_project (설치 기록)"
}

# ── precron: cron 만 먼저 제거 (감시자 / 보정 / 백업이 중간에 개입하지 않게) ──
do_precron() {
    local n
    n=$(cron_lines | wc -l)
    [ "$n" -gt 0 ] || { p "  crontab: 대상 없음"; return 0; }
    # 전부 읽은 뒤에 쓴다 (읽는 중에 덮어쓰지 않게)
    local keep; keep=$(crontab -l 2>/dev/null | cron_match -v)
    printf '%s\n' "${keep}" | crontab - 2>/dev/null || true
    if [ "$(cron_lines | wc -l)" -eq 0 ]; then p "  crontab: ${n}줄 제거"; else fail "crontab 줄 제거"; fi
}

wait_gone() {   # wait_gone <초> <함수>
    local i=0
    while [ $i -lt "$1" ]; do [ -z "$($2)" ] && return 0; sleep 1; i=$((i+1)); done
    [ -z "$($2)" ]
}

# ── check: 바꾸기 전에 앱 접속 확인 (남아 있으면 3) ──
do_check() {
    local n
    [ -n "${ENGINE_PATH}" ] && [ "${ROLE}" != "etcd" ] || return 0
    n=$(client_count)
    if [ "$n" -gt 0 ] && [ "${FORCE}" != y ]; then
        p "  [중단] 앱 접속 ${n}개가 남아 있습니다. 확인 (조회):"
        "${ENGINE_PATH}/bin/psql" -X -w -p "${PG_PORT}" -U postgres -d postgres -c \
          "select pid, usename, datname, client_addr, application_name, state from pg_stat_activity
            where backend_type='client backend' and pid<>pg_backend_pid() and coalesce(application_name,'') not like 'Patroni%'" 2>/dev/null | sed 's/^/    /'
        p "  앱을 먼저 내리거나 --force 로 진행"
        return 3
    fi
    [ "$n" -lt 0 ] && p "  앱 접속 수 확인 불가 (psql 접속 실패) — 계속 진행"
    return 0
}

# ── stop: pgbouncer → Patroni → PostgreSQL 잔여 → VIP ──
do_stop() {
    local pid d
    [ -n "${ENGINE_PATH}" ] || return 0
    if [ "${HAS_SYSTEMD}" = y ]; then
        for u in pgvip-check.timer pgbouncer.service; do
            [ -f "/etc/systemd/system/$u" ] && ${SUDO} systemctl stop "$u" >/dev/null 2>&1
        done
    fi
    for pid in $(pgbouncers); do kill -INT "$pid" 2>/dev/null; done
    wait_gone 10 pgbouncers || { for pid in $(pgbouncers); do kill -TERM "$pid" 2>/dev/null; done; wait_gone 5 pgbouncers; }
    [ -z "$(pgbouncers)" ] && p "  pgbouncer: 정지됨" || fail "pgbouncer 정지"

    if [ -n "$(patronis)" ]; then
        if [ "${HAS_SYSTEMD}" = y ] && [ -f /etc/systemd/system/patroni.service ]; then
            timeout 180 ${SUDO} systemctl stop patroni >/dev/null 2>&1
        else
            for pid in $(patronis); do kill -TERM "$pid" 2>/dev/null; done
        fi
        if ! wait_gone 30 patronis; then
            # watchdog 사용 중이면 kill -9 는 노드 리부트를 부를 수 있어 하지 않는다
            p "  [중단] Patroni 가 정지되지 않습니다 (pid $(patronis | paste -sd' ' -))."
            p "         kill -9 는 하지 않음 (watchdog 이 노드를 리부트할 수 있음). journalctl -u patroni 확인 후 다시 실행"
            return 1
        fi
        p "  Patroni: 정지됨"
    fi

    if [ -n "$(postmasters)" ]; then
        postmasters | while read -r pid d; do
            "${ENGINE_PATH}/bin/pg_ctl" -D "${d:-${DATA_PATH}}" stop -m fast -t 60 >/dev/null 2>&1
        done
        if ! wait_gone 5 postmasters; then
            p "  PostgreSQL: fast 정지 실패 → immediate"
            postmasters | while read -r pid d; do
                "${ENGINE_PATH}/bin/pg_ctl" -D "${d:-${DATA_PATH}}" stop -m immediate -t 30 >/dev/null 2>&1
            done
        fi
        if ! wait_gone 5 postmasters; then
            p "  PostgreSQL: immediate 실패 → 남은 프로세스 kill -9"
            for pid in $(postmasters | awk '{print $1}'); do
                pkill -9 -P "$pid" 2>/dev/null; kill -9 "$pid" 2>/dev/null
            done
        fi
        if ! wait_gone 10 postmasters; then
            p "  [중단] PostgreSQL 이 남아 있습니다: $(postmasters | paste -sd' ' -)"
            return 1
        fi
    fi
    [ -z "$(postmasters)" ] && p "  PostgreSQL: 정지 확인 (남은 postmaster 없음)"

    if vip_here; then
        local dev; dev=$(ip -o -4 addr show | awk -v v="${VIP}/" 'index($4,v)==1 {print $2; exit}')
        ${SUDO} ip addr del "${VIP}/${VIP_PREFIX:-32}" dev "${dev}" 2>/dev/null \
          && p "  VIP ${VIP}: 제거" || fail "VIP ${VIP} 제거 (sudo ip addr del ${VIP}/${VIP_PREFIX} dev ${dev})"
    fi
    return 0
}

rmrf() {   # rmrf <라벨> <경로>
    [ -n "$2" ] && [ -e "$2" ] || return 0
    safe_path "$2" || { p "  건너뜀(보호 경로): $1 $2"; return 0; }
    rm -rf "$2" 2>/dev/null || ${SUDO} rm -rf "$2" 2>/dev/null
    [ -e "$2" ] && fail "$1 삭제: $2" || p "  삭제: $1 $2"
}

# ── remove ──
do_remove() {
    local u f lb d c
    [ -n "${ENGINE_PATH}" ] || return 0
    if [ "${ROLE}" != "etcd" ] && [ -n "$(postmasters)" ]; then
        p "  [중단] PostgreSQL 이 다시 떠 있습니다 — 삭제하지 않음"; return 1
    fi
    # etcd (etcd 서버 / 3노드 etcd 의 DB 노드)
    if [ "${HAS_SYSTEMD}" = y ] && [ -f /etc/systemd/system/etcd.service ]; then
        ${SUDO} systemctl stop etcd >/dev/null 2>&1
    fi
    if [ "${ROLE}" = "etcd" ] || [ -f /etc/systemd/system/etcd.service ]; then
        for f in $(etcds); do kill -TERM "$f" 2>/dev/null; done
        wait_gone 15 etcds || fail "etcd 정지"
        [ -z "$(etcds)" ] && [ -f /etc/etcd/etcd.conf ] && p "  etcd: 정지됨"
    fi
    # systemd unit
    if [ "${HAS_SYSTEMD}" = y ]; then
        for u in $(units_present); do
            ${SUDO} systemctl disable --now "$u" >/dev/null 2>&1
            ${SUDO} rm -f "/etc/systemd/system/$u" && p "  삭제: /etc/systemd/system/$u" || fail "unit 삭제 $u"
        done
        ${SUDO} systemctl daemon-reload >/dev/null 2>&1
    else
        for u in $(units_present); do ${SUDO} rm -f "/etc/systemd/system/$u" 2>/dev/null && p "  삭제: /etc/systemd/system/$u"; done
    fi
    for f in $(sys_files); do
        ${SUDO} rm -rf "$f" 2>/dev/null; [ -e "$f" ] || [ -L "$f" ] && fail "삭제 $f" || p "  삭제: $f"
    done
    # 디렉토리
    while IFS='|' read -r lb d c; do
        [ "$c" = y ] && rmrf "$lb" "$d"
    done < <(dir_targets)
    # 홈
    if [ "${ROLE}" != "etcd" ]; then
        [ -f "$HOME/.postgresrc" ] && rm -f "$HOME/.postgresrc" && p "  삭제: ~/.postgresrc"
        for f in $(rc_blocks); do
            cp -p "$f" "$f.pg_uninstall.bak"
            sed -i -e '/^# PostgreSQL\( Environment\)\{0,1\}$/{N;N;N;/\.postgresrc/d;}' "$f"
            grep -q '\.postgresrc' "$f" && fail "${f} 에 .postgresrc 줄이 남음 (수동 확인)" || p "  수정: ${f} (.postgresrc 블록 제거, 백업 ${f}.pg_uninstall.bak)"
        done
        if [ "${PURGE_DATA}" = y ] && [ -f "$HOME/.pgpass" ]; then
            for u in ${PGPASS_USERS}; do
                [ -n "$u" ] && sed -i "/^\*:\*:\*:${u}:/d" "$HOME/.pgpass"
            done
            p "  수정: ~/.pgpass (${PGPASS_USERS} 줄 제거)"
        fi
    fi
    [ -d "$HOME/.pg_project" ] && rm -rf "$HOME/.pg_project" && p "  삭제: ~/.pg_project"
    [ "${FAILS}" -eq 0 ]
}

case "${STEP}" in
    plan)    do_plan ;;
    check)   do_check ;;
    precron) do_precron ;;
    stop)    do_stop ;;
    remove)  do_remove ;;
esac
NODEBODY
}

NODE_VARS="STEP ROLE INSTALL_MODE ENGINE_PATH DATA_PATH LOG_PATH PG_PORT ARC_PATH BACK_PATH DUMP_PATH PGBR_REPO PGBR_STANZA VIP VIP_PREFIX PURGE_DATA PURGE_BACKUP FORCE PGPASS_USERS"
VIP=""; VIP_PREFIX=""
# shellcheck disable=SC2034  # node_body 로 declare -p 전달
[[ "${HA_VIP_USE}" == "y" ]] && { VIP="${HA_VIP}"; VIP_PREFIX="${HA_VIP_PREFIX}"; }

# run_node <host|local> <STEP> <ROLE> — 출력 앞에 [host] 붙임
run_node() {
    # shellcheck disable=SC2034  # declare -p 로 전달
    local h="$1" STEP="$2" ROLE="$3" rc
    # 원격 노드는 그 노드의 기록/추정 경로를 우선 쓰도록, 기록이 없을 때만 비워서 보냄
    { declare -p ${NODE_VARS} 2>/dev/null; node_body; } > "${WORKDIR}/node.sh"
    if [[ "$h" == "local" ]]; then
        bash -s < "${WORKDIR}/node.sh" 2>&1 | sed "s/^/[$(hostname -s)] /"; rc=${PIPESTATUS[0]}
    else
        # shellcheck disable=SC2086
        ssh ${SSH_OPTS} "$h" bash -s < "${WORKDIR}/node.sh" 2>&1 | sed "s/^/[$h] /"; rc=${PIPESTATUS[0]}
    fi
    return "${rc}"
}

WORKDIR=$(mktemp -d); trap 'rm -rf "${WORKDIR}"; rm -f "${_PGU_COPY:-}"' EXIT

# ── 대상 노드 ──
DB_HOSTS=()
if [[ "${INSTALL_MODE}" == "ha" && "${ROLE}" == "etcd" ]]; then
    for _h in ${HA_PRIMARY_HOST} ${HA_STANDBY_HOST} ${HA_EXTRA_HOSTS}; do
        [[ " ${DB_HOSTS[*]:-} " == *" ${_h} "* ]] || DB_HOSTS+=("${_h}")
    done
    [[ ${#DB_HOSTS[@]} -gt 0 ]] || die "DB 노드 목록이 없습니다 (--hosts \"h1 h2\")"
fi
NAME="${CLUSTER_NAME:-$(hostname -s)}"

echo -e "${BOLD}"
echo "╔══════════════════════════════════════════════════════╗"
echo "║   pg_project uninstall  —  $([[ ${EXECUTE} == y ]] && echo '실행 (--execute)   ' || echo '미리보기 (--dry-run)')       ║"
echo "╚══════════════════════════════════════════════════════╝"
echo -e "${NC}"
echo "  설치 기록 : ${REC_SRC}"
echo "  모드      : ${INSTALL_MODE}$([[ ${INSTALL_MODE} == ha ]] && echo "  클러스터 ${CLUSTER_NAME:-?}  DB 노드: ${DB_HOSTS[*]:-이 노드만}")"
echo "  삭제 범위 : 엔진·서비스·cron·설정$([[ ${PURGE_DATA} == y ]] && echo ' + 데이터·로그')$([[ ${PURGE_BACKUP} == y ]] && echo ' + 백업·아카이브')"
echo ""

# ── 1) plan (항상) ──
PLAN_FAIL=0
if [[ ${#DB_HOSTS[@]} -gt 0 ]]; then
    for _h in "${DB_HOSTS[@]}"; do
        echo -e "${BOLD}── DB 노드 ${_h}${NC}"
        if ! ssh ${SSH_OPTS} "${_h}" true 2>/dev/null; then warn "${_h} SSH 접속 불가"; PLAN_FAIL=1; continue; fi
        run_node "${_h}" plan db
    done
    echo -e "${BOLD}── etcd 서버 (이 서버)${NC}"
    run_node local plan etcd
else
    echo -e "${BOLD}── 이 서버${NC}"
    run_node local plan "${ROLE}"
fi
echo ""
echo "  지우지 않는 것: rpm / pip 패키지, 실행 계정, /etc/sudoers.d, 최상위 디렉토리(/postgres 등 마운트 지점)"

if [[ "${EXECUTE}" != "y" ]]; then
    echo ""
    info "미리보기만 했습니다 (아무것도 바꾸지 않음). 실제 삭제:"
    echo "      bash ${_PGU_ORIG:-$0} --execute$([[ ${PURGE_DATA} == y ]] && echo ' --purge-data')$([[ ${PURGE_BACKUP} == y ]] && echo ' --purge-backup')$([[ ${NODE_ONLY} == y ]] && echo ' --node-only')"
    exit 0
fi
[[ ${PLAN_FAIL} -eq 0 ]] || die "접속 안 되는 노드가 있어 중단합니다. 그 노드는 직접 들어가 --node-only 로 정리"

# ── 2) 확인 ──
if [[ "${PURGE_BACKUP}" == "y" ]]; then
    if [[ "${YES}" == "y" ]]; then
        [[ "${CONFIRM}" == "${NAME}" ]] || die "--purge-backup 무인 실행은 --confirm=${NAME} 가 필요합니다"
    else
        warn "백업 / 아카이브까지 지우면 이 DB 는 복구할 수 없습니다."
        read -rp "  계속하려면 이름을 입력 (${NAME}): " _ans
        [[ "${_ans}" == "${NAME}" ]] || die "취소"
    fi
elif [[ "${YES}" != "y" ]]; then
    read -rp "  위 내용대로 정지 / 삭제할까요? [y/N]: " _ans
    [[ "${_ans,,}" == "y" ]] || die "취소"
fi

# ── 3) 실행 ──
if [[ ${#DB_HOSTS[@]} -gt 0 ]]; then
    echo -e "\n${BOLD}▶ 앱 접속 확인${NC}"
    for _h in "${DB_HOSTS[@]}"; do run_node "${_h}" check db || die "${_h}: 앱 접속이 남아 있어 중단 (아무것도 바꾸지 않음). --force 로 무시"; done
    echo -e "\n${BOLD}▶ cron 제거 (감시자 / 보정 / 백업 먼저 멈춤)${NC}"
    run_node local precron etcd || die "etcd 서버 cron 제거 실패"
    for _h in "${DB_HOSTS[@]}"; do run_node "${_h}" precron db || die "${_h} cron 제거 실패"; done

    # Replica 먼저, Leader 마지막 (Leader 를 먼저 내리면 Replica 가 승격하려 함)
    _leader=""; _order=()
    for _h in "${DB_HOSTS[@]}"; do
        _c=$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 "http://${_h}:8008/primary" 2>/dev/null)
        if [[ "${_c}" == "200" && -z "${_leader}" ]]; then _leader="${_h}"; else _order+=("${_h}"); fi
    done
    [[ -n "${_leader}" ]] && _order+=("${_leader}")
    echo -e "\n${BOLD}▶ 정지 (순서: ${_order[*]}${_leader:+, Leader=${_leader}})${NC}"
    for _h in "${_order[@]}"; do
        run_node "${_h}" stop db || die "${_h} 정지 실패 — 여기서 멈춤 (아직 아무것도 지우지 않음). 원인 해결 후 다시 실행"
    done
    echo -e "\n${BOLD}▶ 삭제${NC}"
    _rfail=0
    for _h in "${DB_HOSTS[@]}"; do run_node "${_h}" remove db || _rfail=1; done
    run_node local remove etcd || _rfail=1
else
    echo -e "\n${BOLD}▶ 앱 접속 확인${NC}"; run_node local check "${ROLE}" || die "앱 접속이 남아 있어 중단 (아무것도 바꾸지 않음). --force 로 무시"
    echo -e "\n${BOLD}▶ cron 제거${NC}";  run_node local precron "${ROLE}" || die "cron 제거 실패"
    echo -e "\n${BOLD}▶ 정지${NC}";       run_node local stop "${ROLE}" || die "정지 실패 — 여기서 멈춤 (아직 아무것도 지우지 않음)"
    echo -e "\n${BOLD}▶ 삭제${NC}";       _rfail=0; run_node local remove "${ROLE}" || _rfail=1
fi

echo ""
if [[ ${_rfail} -eq 0 ]]; then
    info "삭제 완료. 남은 것 확인 (조회):"
else
    warn "일부 항목 실패 ([실패] 줄). 남은 것 확인 (조회):"
fi
echo "      ps -ef | grep -E '[p]ostgres|[p]atroni|[e]tcd|[p]gbouncer'"
echo "      crontab -l; systemctl list-unit-files | grep -E 'patroni|etcd|pgbouncer|pgvip'"
[[ "${PURGE_DATA}" != "y" ]] && echo "      데이터 / 로그는 남아 있음 (재설치 시 사용 가능, 지우려면 --purge-data)"
exit ${_rfail}
