#!/bin/bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 naturalTuna — https://github.com/naturalTuna/pgboxed
# ============================================================
#  PostgreSQL Install Script v1.0
#  - single 모드 : 로컬 서버에 PostgreSQL 설치
#  - ha 모드     : etcd 서버(local)에서 빌드 후
#                  Primary / Standby 로 scp 배포
#                  Patroni + etcd 자동 구성
#
#  [사전 조건 - HA 모드]
#  1. /etc/hosts 에 etcd / primary / standby 호스트 등록
#  2. ssh-keygen + ssh-copy-id 로 키 교환 완료
#  3. Primary / Standby 의 실행 유저가 sudo NOPASSWD 설정
#     예) /etc/sudoers.d/postgres
#         postgres ALL=(ALL) NOPASSWD: ALL
# ============================================================

set -eE
# 안내 없이 멈추는 일이 없도록, 어디서 멈췄는지 남김 (naturalTuna)
trap '_rc=$?; [[ ${BASH_SUBSHELL} -eq 0 ]] && echo "  ✘  설치가 여기서 멈췄습니다: ${BASH_SOURCE[0]##*/}:${LINENO} (종료 코드 ${_rc})  로그: $([[ "${INSTALL_MODE:-}" == ha ]] && echo "${HA_LOG:-}" || echo "${LOG_INSTALL:-}")" >&2' ERR

# ── 모듈 경로 ────────────────────────────────────────────────
#  설치 로직은 lib/ 에 기능별로 나뉘어 있다.
#    common.sh  출력 함수, conf 생성, rpm 설치, PG / extension 빌드
#    input.sh   실행 옵션(-c/-y), 입력값 수집, 설정 확인, 로그 초기화
#    backup.sh  백업 / WAL 정리 / 복구 스크립트 배포 (basebackup)
#    pgbackrest.sh  pgBackRest 빌드 / 설정 / 크론 / 복구 스크립트
#    vip.sh     HA VIP (Patroni callback + 보정 cron + etcd 서버 감시자)
#    ha_safety.sh  HA 안전장치 (watchdog / failsafe_mode / synchronous_mode / ttl)
#    node_watch.sh HA 노드 재부팅 감지 알림 (etcd 서버 cron)
#    pgbouncer.sh  pgbouncer 빌드 / 서비스(기본 비활성) / pgbouncer_setup.sh
#    single.sh  single 모드 설치
#    ha.sh      ha 모드 설치 (etcd + Patroni)
INSTALL_LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib"
for _m in common pgbackrest input backup vip ha_safety node_watch pgbouncer patroni_common single ha; do
    [[ -f "${INSTALL_LIB}/${_m}.sh" ]] || { echo "lib/${_m}.sh 가 없습니다 (${INSTALL_LIB}). 패키지를 다시 확인하세요."; exit 1; }
done

# shellcheck source=lib/common.sh
source "${INSTALL_LIB}/common.sh"
fn_require_non_root "postgresql_install.sh"
# shellcheck source=lib/pgbackrest.sh
source "${INSTALL_LIB}/pgbackrest.sh"
# shellcheck source=lib/input.sh
source "${INSTALL_LIB}/input.sh" "$@"
# shellcheck source=lib/backup.sh
source "${INSTALL_LIB}/backup.sh"
# shellcheck source=lib/vip.sh
source "${INSTALL_LIB}/vip.sh"
# shellcheck source=lib/ha_safety.sh
source "${INSTALL_LIB}/ha_safety.sh"
# shellcheck source=lib/node_watch.sh
source "${INSTALL_LIB}/node_watch.sh"
# shellcheck source=lib/pgbouncer.sh
source "${INSTALL_LIB}/pgbouncer.sh"
# shellcheck source=lib/patroni_common.sh
source "${INSTALL_LIB}/patroni_common.sh"

# shellcheck source=/dev/null
case "${INSTALL_MODE}" in
    single) source "${INSTALL_LIB}/single.sh" ;;
    ha)     source "${INSTALL_LIB}/ha.sh" ;;
esac

# ── 설치 기록 (uninstall.sh 용) ──
if [[ "${INSTALL_MODE}" == "ha" ]]; then
    fn_save_install_record_local etcd
    for _h in "${HA_PRIMARY_HOST}" "${HA_STANDBY_HOST}"; do fn_save_install_record_remote "${_h}" db; done
else
    fn_save_install_record_local single
fi

# ============================================================
#  완료 메시지
# ============================================================
echo ""
echo -e "${BOLD}╔══════════════════════════════════════════════╗${NC}"
echo -e "${BOLD}║              설치 완료! 🎉                   ║${NC}"
echo -e "${BOLD}╠══════════════════════════════════════════════╣${NC}"
echo -e "${BOLD}║${NC}  설치 모드  : ${INSTALL_MODE}"
echo -e "${BOLD}║${NC}  엔진 경로  : ${ENGINE_PATH}"
echo -e "${BOLD}║${NC}  Data 경로  : ${DATA_PATH}"
echo -e "${BOLD}║${NC}  Log 경로   : ${LOG_PATH}"
[[ -n "${ARC_PATH}"  ]] && echo -e "${BOLD}║${NC}  Archive    : ${ARC_PATH}"
[[ -n "${BACK_PATH}" ]] && echo -e "${BOLD}║${NC}  Backup     : ${BACK_PATH}"
[[ "${BACKUP_TOOL}" == "pgbackrest" ]] && \
echo -e "${BOLD}║${NC}  pgBackRest : $([[ ${INSTALL_MODE} == ha ]] && echo "etcd ${HA_ETCD_HOST}:")${PGBR_REPO}  (stanza ${PGBR_STANZA})"
if [[ "${INSTALL_MODE}" == "ha" ]]; then
echo -e "${BOLD}╠══════════════════════════════════════════════╣${NC}"
echo -e "${BOLD}║${NC}  etcd       : ${HA_ETCD_HOST}"
echo -e "${BOLD}║${NC}  Primary    : ${HA_PRIMARY_HOST}:${PG_PORT}"
echo -e "${BOLD}║${NC}  Standby    : ${HA_STANDBY_HOST}:${PG_PORT}"
echo -e "${BOLD}║${NC}  복제 유저  : ${REPL_USER_HA}"
fi
if [[ -d "${SCRIPT_DIR}/monitoring/pgmonhub" ]]; then
echo -e "${BOLD}╠══════════════════════════════════════════════╣${NC}"
echo -e "${BOLD}║${NC}  pgmonhub 위치 : ${SCRIPT_DIR}/monitoring/pgmonhub/"
echo -e "${BOLD}║${NC}"
echo -e "${BOLD}║${NC}  [ 모니터링 시작 전 체크리스트 ]"
echo -e "${BOLD}║${NC}  1) 각 DB 서버에 postgresql_install.sh 실행"
echo -e "${BOLD}║${NC}     (contrib extension 소스 빌드 시 자동 설치됨)"
echo -e "${BOLD}║${NC}  2) pgmonhub 저장소 DB 설치 (이 서버, single 모드)"
echo -e "${BOLD}║${NC}     bash postgresql_install.sh  →  single 선택"
echo -e "${BOLD}║${NC}  3) pgmonhub 실행"
echo -e "${BOLD}║${NC}     bash ${SCRIPT_DIR}/monitoring/pgmonhub/pgmonhub.sh"
echo -e "${BOLD}║${NC}  4) 웹 화면 (선택)  https://<이 서버>:8443"
echo -e "${BOLD}║${NC}     bash ${SCRIPT_DIR}/monitoring/pgmonhub/pgmonhub_ctl.sh server-setup"
fi
echo -e "${BOLD}╚══════════════════════════════════════════════╝${NC}"
echo ""

INSTALL_END=$(date '+%Y-%m-%d %H:%M:%S')
cat >> "${LOG_INSTALL}" <<END_LOG

[완료]
  Finished : ${INSTALL_END}
  상태     : SUCCESS
============================================================
END_LOG
