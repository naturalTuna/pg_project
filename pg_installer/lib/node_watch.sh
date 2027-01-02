#!/bin/bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 naturalTuna — https://github.com/naturalTuna/pgboxed
# ============================================================
#  lib/node_watch.sh  —  HA 노드 재부팅 감지 + 알림 (etcd 서버의 node_watch.sh)
#  postgresql_install.sh / add_node.sh 가 source 해서 사용 (단독 실행 X)
# ============================================================
#  왜
#    watchdog 펜싱(Patroni 멈춤 → 노드 강제 리부트), 커널 패닉, VM 호스트 장애로 노드가 재부팅돼도
#    Patroni 가 자동으로 다시 붙으면 아무도 모르고 지나간다. 재부팅은 "왜 재부팅됐나" 를 꼭 봐야 하는 사건.
#  동작 (etcd 서버 crontab 매분)
#    각 노드의 /proc/sys/kernel/random/boot_id (부팅할 때마다 바뀌는 값) 를 SSH 로 읽어
#    지난번 값과 다르면 NODE_REBOOTED(CRIT) 알림. etcd 서버 자신도 같이 본다.
#    SSH 가 2분 연속 안 되면 NODE_UNREACHABLE(WARN), 다시 되면 RESOLVED.
#    알림: node_watch.log + syslog(태그 pgnode) + pgmonhub notify.sh (PGMON_HOME 지정 시)
#  VIP 사용 여부와 무관하게 HA 설치면 배포 (HA_NODE_WATCH=n 으로 끔)
# ============================================================

_node_watch_body() {
cat <<'NODEWATCH'
export PATH="${PATH}:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"   # cron 의 짧은 PATH 보완 (기존 PATH 우선)
LOG="${WATCH_HOME}/node_watch.log"
log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" >> "${LOG}"; }

if [[ -n "${PGMON_HOME}" && -f "${PGMON_HOME}/lib/notify.sh" ]]; then
    # shellcheck source=/dev/null
    source "${PGMON_HOME}/lib/notify.sh"
fi
alert() {   # alert <FIRED|RESOLVED> <severity> <state> <message>
    log "ALERT $1 [$2] ${3}: $4"
    logger -t pgnode -p daemon.warning "[${CLUSTER_NAME}] $1 [$2] $3: $4" 2>/dev/null || true
    declare -F notify_alert >/dev/null && notify_alert "$1" "${CLUSTER_NAME}" "$2" "node_state" "$3" "OK" "$4"
    return 0
}

# Patroni 역할 (DB 노드만, 실패하면 빈 값)
node_role() {
    curl -s --max-time 3 "http://$1:${PATRONI_API_PORT}/patroni" 2>/dev/null | python3 -c '
import sys, json
try:
    d = json.load(sys.stdin); print("%s/%s" % (d.get("role", "?"), d.get("state", "?")))
except Exception:
    pass' 2>/dev/null
}

# 상태 파일: "<boot_id>|<연속 SSH 실패 수>|<UNREACHABLE 알림 여부 y/n>|<마지막 역할>"
check_node() {   # check_node <이름> <호스트|local>
    local name="$1" host="$2" sf out bid up role
    sf="${WATCH_HOME}/.node_watch_${CLUSTER_NAME}.${name}"
    local p_bid="" p_fail=0 p_noti="n" p_role=""
    [[ -f "${sf}" ]] && IFS='|' read -r p_bid p_fail p_noti p_role < "${sf}"
    if [[ "${host}" == "local" ]]; then
        out="$(cat /proc/sys/kernel/random/boot_id 2>/dev/null) $(cut -d' ' -f1 /proc/uptime 2>/dev/null)"
    else
        out=$(ssh ${SSH_OPTS} "${host}" "echo \$(cat /proc/sys/kernel/random/boot_id) \$(cut -d' ' -f1 /proc/uptime)" 2>/dev/null)
    fi
    read -r bid up <<< "${out}"
    if [[ ! "${bid}" =~ ^[0-9a-f-]{36}$ ]]; then
        p_fail=$(( ${p_fail:-0} + 1 ))
        if [[ ${p_fail} -ge 2 && "${p_noti}" != "y" ]]; then
            alert FIRED WARN "NODE_UNREACHABLE" "${name}(${host}) SSH ${p_fail}분 연속 실패 — 노드 다운 / 네트워크 / 재부팅 중"
            p_noti="y"
        fi
        echo "${p_bid}|${p_fail}|${p_noti}|${p_role}" > "${sf}"
        [[ "${VERBOSE}" == "y" ]] && echo "${name}(${host}) SSH 실패 ${p_fail}회"
        return 0
    fi
    [[ "${host}" != "local" ]] && role=$(node_role "${host}")
    [[ -z "${role}" ]] && role="${p_role}"
    if [[ "${p_noti}" == "y" ]]; then
        alert RESOLVED OK "NODE_UNREACHABLE" "${name}(${host}) SSH 복구"
    fi
    if [[ -z "${p_bid}" ]]; then
        log "${name}(${host}) 기준 boot_id 기록 (uptime ${up%.*}s)"
    elif [[ "${bid}" != "${p_bid}" ]]; then
        local boot_at hint=""
        boot_at=$(date -d "@$(( $(date +%s) - ${up%.*} ))" '+%Y-%m-%d %H:%M:%S' 2>/dev/null)
        [[ "${p_role}" == primary/* || "${p_role}" == master/* ]] && hint=" — 직전 역할이 Primary: watchdog 펜싱 가능성"
        alert FIRED CRIT "NODE_REBOOTED" "${name}(${host}) 재부팅 감지 — 부팅 ${boot_at} (uptime ${up%.*}s), 직전 역할=${p_role:-?} 현재=${role:-?}${hint}. 원인: 해당 노드 journalctl -b -1 -n 100 / last -x reboot"
    fi
    # 역할은 "직전 역할" 로 남겨 다음 재부팅 때 참고 (DB 노드가 아니면 빈 값)
    echo "${bid}|0|n|${role}" > "${sf}"
    [[ "${VERBOSE}" == "y" ]] && echo "${name}(${host}) boot_id=${bid:0:8}… uptime=${up%.*}s role=${role:--}"
    return 0
}

mkdir -p "${WATCH_HOME}"
exec 9> "${WATCH_HOME}/.node_watch_${CLUSTER_NAME}.lock"
flock -n 9 || exit 0
VERBOSE=n; [[ "${1:-}" == "--once" ]] && VERBOSE=y
check_node "${SELF_NAME}" local
for n in "${NODES[@]}"; do
    IFS='|' read -r _nm _h _ <<< "${n}"
    check_node "${_nm}" "${_h}"
done
exit 0
NODEWATCH
}

# etcd 서버(설치 실행 서버)에 배포 — ENGINE_BASE 는 PHASE 6 에서 지워지므로 HOME 아래
fn_deploy_node_watch() {
    [[ "${HA_NODE_WATCH:-y}" == "y" ]] || { info "노드 재부팅 감시 사용 안 함 (HA_NODE_WATCH=n)"; return 0; }
    local _home="${HOME_DIR}/pgha"
    mkdir -p "${_home}"
    {
        echo '#!/bin/bash'
        echo '# node_watch.sh — HA 노드(+ 이 서버) 재부팅 감지 + 알림'
        echo "# 생성: postgresql_install.sh  $(date '+%Y-%m-%d %H:%M:%S')"
        echo '# 사용법: bash node_watch.sh [--once]   (cron 매분)'
        echo '# shellcheck disable=SC2034'
        echo "CLUSTER_NAME=\"${CLUSTER_NAME}\""
        echo "SELF_NAME=\"etcd\""
        echo "NODES=(\"primary|${HA_PRIMARY_HOST}|${HA_PRIMARY_IP}\" \"standby|${HA_STANDBY_HOST}|${HA_STANDBY_IP}\")"
        echo 'PATRONI_API_PORT="8008"'
        echo "SSH_OPTS=\"-o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new -p ${HA_SSH_PORT:-22}\""
        echo "WATCH_HOME=\"${_home}\""
        echo 'PGMON_HOME=""                 # pgmonhub 설치 경로를 넣으면 pgmonhub 알림 채널(notify.conf)로 발송'
        _node_watch_body
    } > "${_home}/node_watch.sh"
    chmod 750 "${_home}/node_watch.sh"
    ( crontab -l 2>/dev/null | grep -vF "${_home}/node_watch.sh" || true
      echo "* * * * * bash ${_home}/node_watch.sh >/dev/null 2>&1" ) | crontab -
    bash "${_home}/node_watch.sh" --once 2>/dev/null | sed 's/^/  [node_watch] /'
    info "노드 재부팅 감시 배포: ${_home}/node_watch.sh (이 서버 crontab 매분, 로그 node_watch.log)"
}
