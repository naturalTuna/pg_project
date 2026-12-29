#!/bin/bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 naturalTuna — https://github.com/naturalTuna/pg_project
# ============================================================
#  lib/pgbouncer.sh  —  pgbouncer (커넥션 풀러) 빌드 / 서비스 등록 / 켜기·끄기 도구
#  postgresql_install.sh 가 source 해서 사용 (단독 실행 X)
# ============================================================
#  정책
#    - 설치 패키지에는 항상 포함 (installer/pgbouncer/pgbouncer-*.tar.gz → ${ENGINE_PATH}/pgbouncer)
#    - systemd 서비스(pgbouncer.service)는 등록만 하고 기본 비활성 (systemctl disable)
#    - PGBOUNCER_USE=y (기본 n) 이면 설치 때 바로 켠다:
#        설정 생성(pgbouncer.ini / userlist.txt) → DB 에 auth 계정·함수 → 서비스 enable + start
#    - 나중에 켜기/끄기: pgbouncer_setup.sh enable | disable | status
#        single : ${ENGINE_PATH}/pgbouncer/pgbouncer_setup.sh
#        ha     : etcd 서버 ~/pgha/pgbouncer_setup.sh  (모든 DB 노드에 SSH 로 적용)
#  구성
#    각 DB 노드에 pgbouncer 1개, 로컬 PostgreSQL(127.0.0.1:PG_PORT) 로 연결, listen 0.0.0.0:6432
#    HA + VIP: VIP 는 Primary 에만 있으므로 앱이 VIP:6432 로 붙으면 항상 Primary 의 pgbouncer → Primary
#    failover 시 VIP 가 새 Primary 로 이동 → 앱 재접속이 새 Primary 의 pgbouncer 로 감 (설정 변경 없음)
#  인증 (scram-sha-256, 사용자 패스워드를 파일에 두지 않음)
#    auth_user=pgbouncer (평문 패스워드는 userlist.txt 0600 에만)
#    auth_query → SECURITY DEFINER 함수 pgbouncer.get_auth() 가 pg_shadow 의 SCRAM 해시를 돌려줌
#    superuser 는 함수에서 제외 → pgbouncer 로 superuser 로그인 불가 (관리 작업은 5432 직접)
# ============================================================

PGB_PORT_DEFAULT=6432

fn_pgb_home() { echo "${ENGINE_PATH}/pgbouncer"; }
fn_pgb_src()  { ls "${INSTALLER_DIR}"/pgbouncer/pgbouncer-*.tar.gz 2>/dev/null | sort -V | tail -1; }

# ============================================================
#  빌드 (로컬) — HA 는 etcd 서버 엔진 경로에 빌드 → 엔진과 같이 DB 노드로 복사됨
#  libevent 는 DB 노드에 없을 수 있어 ${PGB_HOME}/lib 로 같이 복사 (RUNPATH=$ORIGIN/../lib)
# ============================================================
fn_build_pgbouncer_local() {
    local BUILD_CPU="${1:-${CPU_CORES:-2}}" _src _tmp _sd PGB_HOME
    PGB_HOME=$(fn_pgb_home)
    _src=$(fn_pgb_src)
    if [[ ! -f "${_src}" ]]; then
        warn "pgbouncer 소스가 없어 건너뜁니다 (installer/pgbouncer/). pg_download.sh 로 다시 받으면 포함됩니다."
        return 0
    fi
    if ! pkg-config --exists libevent 2>/dev/null; then
        warn "libevent-devel 이 없어 pgbouncer 빌드를 건너뜁니다 (PKG 에 libevent-devel rpm 확인)."
        return 0
    fi
    info "pgbouncer 빌드 중: $(basename "${_src}")"
    _tmp=$(mktemp -d)
    tar -xzf "${_src}" -C "${_tmp}" >> "${LOG_INSTALL}" 2>&1 || { warn "pgbouncer 소스 풀기 실패"; rm -rf "${_tmp}"; return 0; }
    _sd=$(find "${_tmp}" -mindepth 1 -maxdepth 1 -type d | head -1)
    # \$$ORIGIN: LDFLAGS 가 Makefile 로 그대로 들어가 make($$→$) 와 셸(\$→$) 을 거쳐 $ORIGIN 이 됨
    #   ($ORIGIN 그대로면 make 가 $O 를 지워 'RIGIN', $$ORIGIN 이면 셸이 변수로 풀어 '/../lib' 가 됨 — 실측)
    # touch: 1.25.0 부터 릴리스 tarball 에 man 페이지가 없어 make 가 pandoc 을 부른다 → 빈 파일로 대체
    # shellcheck disable=SC2016
    if ! ( cd "${_sd}" && touch doc/pgbouncer.1 doc/pgbouncer.5 && \
           LDFLAGS='-Wl,-rpath,\$$ORIGIN/../lib' ./configure --prefix="${PGB_HOME}" \
               --with-openssl --without-cares --without-systemd --without-pam --without-ldap && \
           make -j "${BUILD_CPU}" && make install ) >> "${LOG_INSTALL}" 2>&1; then
        tail -15 "${LOG_INSTALL}" | sed 's/^/    /'
        warn "pgbouncer 빌드 실패 — 로그: ${LOG_INSTALL} (libevent-devel / openssl-devel 필요). pgbouncer 없이 계속합니다."
        rm -rf "${_tmp}"; return 0
    fi
    rm -rf "${_tmp}"
    mkdir -p "${PGB_HOME}"/{lib,conf,run}
    # libevent 런타임 라이브러리 동봉
    ldd "${PGB_HOME}/bin/pgbouncer" 2>/dev/null | awk '/libevent/ {print $3}' | while read -r _l; do
        [[ -f "${_l}" ]] && cp -Lf "${_l}" "${PGB_HOME}/lib/"
    done
    local _ver
    _ver=$("${PGB_HOME}/bin/pgbouncer" --version 2>/dev/null | head -1) \
        || { warn "pgbouncer 실행 확인 실패: ${PGB_HOME}/bin/pgbouncer --version"; return 0; }
    info "${_ver} 설치 완료 → ${PGB_HOME} (서비스는 기본 비활성)"
}

# systemd unit (설정 파일이 없으면 시작하지 않음 = 실수로 start 해도 안전)
fn_pgb_unit() {   # fn_pgb_unit <user> <group>
    local PGB_HOME; PGB_HOME=$(fn_pgb_home)
    cat <<UNIT
# pgbouncer.service — 생성: pg_project postgresql_install.sh
# 기본 비활성. 켜기: pgbouncer_setup.sh enable  (설정 생성 + enable + start)
[Unit]
Description=PgBouncer connection pooler (pg_project)
After=network-online.target
Wants=network-online.target
ConditionPathExists=${PGB_HOME}/conf/pgbouncer.ini

[Service]
Type=simple
User=$1
Group=$2
ExecStart=${PGB_HOME}/bin/pgbouncer ${PGB_HOME}/conf/pgbouncer.ini
ExecReload=/bin/kill -HUP \$MAINPID
Restart=on-failure
RestartSec=5
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
UNIT
}

# 서비스 등록 (disable 상태) — 로컬 / 원격
fn_pgb_install_unit_local() {
    [[ -x "$(fn_pgb_home)/bin/pgbouncer" ]] || return 0
    if sudo -n true 2>/dev/null && command -v systemctl &>/dev/null; then
        fn_pgb_unit "$(id -un)" "$(id -gn)" | sudo tee /etc/systemd/system/pgbouncer.service >/dev/null
        # shellcheck disable=SC2024  # 로그는 설치 계정 파일 (sudo 로 쓸 필요 없음)
        sudo systemctl daemon-reload >> "${LOG_INSTALL}" 2>&1
        # shellcheck disable=SC2024
        sudo systemctl disable pgbouncer >> "${LOG_INSTALL}" 2>&1 || true
        info "pgbouncer.service 등록 (disabled) — 켜기: $(fn_pgb_home)/pgbouncer_setup.sh enable"
    else
        fn_pgb_unit "$(id -un)" "$(id -gn)" > "$(fn_pgb_home)/pgbouncer.service"
        warn "sudo 권한이 없어 pgbouncer.service 를 등록하지 못했습니다 → $(fn_pgb_home)/pgbouncer.service"
        warn "  root 로: cp $(fn_pgb_home)/pgbouncer.service /etc/systemd/system/ && systemctl daemon-reload"
    fi
}
fn_pgb_install_unit_remote() {   # fn_pgb_install_unit_remote <host>
    local _h="$1" _u _g
    ssh ${SSH_OPTS} "${_h}" "test -x '$(fn_pgb_home)/bin/pgbouncer'" 2>/dev/null || return 0
    read -r _u _g < <(ssh ${SSH_OPTS} "${_h}" 'echo "$(id -un) $(id -gn)"' 2>/dev/null)
    if fn_pgb_unit "${_u}" "${_g}" | ssh ${SSH_OPTS} "${_h}" \
         "sudo tee /etc/systemd/system/pgbouncer.service >/dev/null && sudo systemctl daemon-reload && { sudo systemctl disable pgbouncer 2>/dev/null; true; }" \
         >> "${HA_LOG}" 2>&1; then
        info "[${_h}] pgbouncer.service 등록 (disabled)"
    else
        warn "[${_h}] pgbouncer.service 등록 실패 — sudo 권한 확인"
    fi
}

# ============================================================
#  pgbouncer_setup.sh — 켜기 / 끄기 / 상태 (설치 후에도 이 스크립트로)
# ============================================================
_pgb_setup_body() {
cat <<'PGBSETUP'
set -o pipefail
log()  { echo "[pgbouncer_setup] $*"; }
die()  { echo "[pgbouncer_setup] ERROR: $*" >&2; exit 1; }

# 원격/로컬에서 stdin 스크립트 실행
run_on() {   # run_on <host|local>  (스크립트는 stdin)
    if [[ "$1" == "local" ]]; then bash -s; else ssh ${SSH_OPTS} "$1" bash -s; fi
}

gen_pw() {
    local p=""
    command -v openssl >/dev/null 2>&1 && p=$(openssl rand -base64 48 2>/dev/null | tr -dc 'A-Za-z0-9' | head -c 24)
    [[ ${#p} -ge 24 ]] || p=$(LC_ALL=C tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 24)
    echo "${p}"
}

# 쓰기 가능한 노드 (single = local / ha = REST /primary 가 200 인 노드)
find_primary() {
    local h c
    if [[ "${MODE}" == "single" ]]; then echo local; return 0; fi
    for h in "${NODES[@]}"; do
        c=$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 "http://${h}:${PATRONI_API_PORT}/primary" 2>/dev/null)
        [[ "${c}" == "200" ]] && { echo "${h}"; return 0; }
    done
    return 1
}

# 노드 한 대에 설정 파일 쓰기 + 서비스 켜기
#   systemd 가 없거나 sudo 가 안 되면 pgbouncer -d (데몬) 로 띄우고 알려줌
node_enable() {   # node_enable <host> <password>
    run_on "$1" <<NODE
set -e
umask 077
mkdir -p "${PGB_HOME}/conf" "${PGB_HOME}/run"
cat > "${PGB_HOME}/conf/pgbouncer.ini" <<'INI'
;; pgbouncer.ini — 생성: pgbouncer_setup.sh enable (pg_project)  $(date '+%Y-%m-%d %H:%M:%S')
;; 앱 접속: $( [[ -n "${VIP}" ]] && echo "${VIP}:${PGB_PORT} (VIP → 항상 Primary)" || echo "<이 서버>:${PGB_PORT}" )
[databases]
* = host=127.0.0.1 port=${PG_PORT}

[pgbouncer]
listen_addr = 0.0.0.0
listen_port = ${PGB_PORT}
unix_socket_dir = /tmp

auth_type = scram-sha-256
auth_file = ${PGB_HOME}/conf/userlist.txt
auth_user = pgbouncer
auth_dbname = postgres
auth_query = SELECT usename, passwd FROM pgbouncer.get_auth(\$1)
admin_users = pgbouncer
stats_users = pgbouncer

pool_mode = ${PGB_POOL_MODE}
max_client_conn = ${PGB_MAX_CLIENT}
default_pool_size = ${PGB_POOL_SIZE}
reserve_pool_size = 5
server_reset_query = DISCARD ALL
ignore_startup_parameters = extra_float_digits

logfile = ${LOG_PATH}/pgbouncer.log
pidfile = ${PGB_HOME}/run/pgbouncer.pid
INI
printf '"pgbouncer" "%s"\n' '$2' > "${PGB_HOME}/conf/userlist.txt"
chmod 600 "${PGB_HOME}/conf/pgbouncer.ini" "${PGB_HOME}/conf/userlist.txt"
if command -v systemctl >/dev/null && [ -d /run/systemd/system ] && sudo -n true 2>/dev/null \
   && [ -f /etc/systemd/system/pgbouncer.service ]; then
    sudo systemctl enable pgbouncer >/dev/null 2>&1
    sudo systemctl restart pgbouncer
    echo "  systemd: enabled + started"
else
    if [ -f "${PGB_HOME}/run/pgbouncer.pid" ] && kill -0 "\$(cat "${PGB_HOME}/run/pgbouncer.pid")" 2>/dev/null; then
        kill -HUP "\$(cat "${PGB_HOME}/run/pgbouncer.pid")"; echo "  (systemd 미사용) 실행 중 → 설정 reload"
    else
        "${PGB_HOME}/bin/pgbouncer" -d "${PGB_HOME}/conf/pgbouncer.ini"
        echo "  (systemd 미사용 / sudo 없음) pgbouncer -d 로 기동 — 재부팅 시 자동 시작 안 됨"
    fi
fi
NODE
}

node_disable() {   # node_disable <host>
    run_on "$1" <<NODE
if command -v systemctl >/dev/null && [ -d /run/systemd/system ] && sudo -n true 2>/dev/null; then
    sudo systemctl disable --now pgbouncer 2>&1 | grep -v '^Removed' || true
    echo "  systemd: disabled + stopped"
fi
if [ -f "${PGB_HOME}/run/pgbouncer.pid" ] && kill -0 "\$(cat "${PGB_HOME}/run/pgbouncer.pid")" 2>/dev/null; then
    kill -INT "\$(cat "${PGB_HOME}/run/pgbouncer.pid")"; echo "  pgbouncer 프로세스 종료 (SIGINT)"
fi
NODE
}

node_status() {   # node_status <host>
    run_on "$1" <<NODE
echo "  is-enabled : \$(systemctl is-enabled pgbouncer 2>/dev/null || echo '-')"
echo "  is-active  : \$(systemctl is-active pgbouncer 2>/dev/null || echo '-')"
echo "  listen     : \$(ss -lnt 2>/dev/null | awk '\$4 ~ /:${PGB_PORT}\$/ {print \$4}' | paste -sd' ' - | sed 's/^\$/없음/')"
[ -f "${PGB_HOME}/conf/pgbouncer.ini" ] && echo "  설정       : ${PGB_HOME}/conf/pgbouncer.ini" || echo "  설정       : 없음 (enable 전)"
NODE
}

cmd_enable() {
    local pri pw h
    [[ -x "${PGB_HOME}/bin/pgbouncer" || "${MODE}" == "ha" ]] || die "pgbouncer 가 설치돼 있지 않습니다: ${PGB_HOME}/bin/pgbouncer"
    pri=$(find_primary) || die "Primary 를 찾지 못했습니다 (Patroni REST /primary=200 노드 없음)"
    log "Primary: ${pri}"
    # 패스워드: 이미 켜본 적이 있으면 그대로 (노드마다 같아야 함)
    pw=$(run_on "${pri}" 2>/dev/null <<RD | head -1
sed -n 's/^"pgbouncer" "\([A-Za-z0-9]*\)"$/\1/p' "${PGB_HOME}/conf/userlist.txt" 2>/dev/null
RD
)
    [[ -n "${pw}" ]] || pw=$(gen_pw)
    # auth 계정 / 함수 (Primary 에만, HA 는 복제로 Standby 에도 생김)
    #   패스워드는 stdin 으로만 (ps / 서버 로그 / pg_stat_statements 에 남지 않게)
    run_on "${pri}" <<SQLRUN || die "DB 에 auth 계정/함수 생성 실패 (${pri}, ~/.pgpass 로 ${SU_NAME} 접속 확인)"
"${ENGINE_PATH}/bin/psql" -X -w -q -p "${PG_PORT}" -U "${SU_NAME}" -d postgres -v ON_ERROR_STOP=1 <<'SQL'
SET log_statement = 'none';
SET pg_stat_statements.track_utility = off;
SELECT format(CASE WHEN EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'pgbouncer')
                   THEN 'ALTER ROLE pgbouncer WITH LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE PASSWORD %L'
                   ELSE 'CREATE ROLE pgbouncer WITH LOGIN PASSWORD %L' END, '${pw}') \gexec
CREATE SCHEMA IF NOT EXISTS pgbouncer AUTHORIZATION ${SU_NAME};
CREATE OR REPLACE FUNCTION pgbouncer.get_auth(p_usename text)
RETURNS TABLE (usename name, passwd text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog AS
\$\$ SELECT s.usename, s.passwd FROM pg_catalog.pg_shadow s WHERE s.usename = p_usename AND NOT s.usesuper \$\$;
REVOKE ALL ON SCHEMA pgbouncer FROM PUBLIC;
GRANT USAGE ON SCHEMA pgbouncer TO pgbouncer;
REVOKE ALL ON FUNCTION pgbouncer.get_auth(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pgbouncer.get_auth(text) TO pgbouncer;
SQL
SQLRUN
    log "DB: pgbouncer 계정 + pgbouncer.get_auth() 준비 완료 (superuser 는 pgbouncer 로그인 제외)"
    for h in "${NODES[@]}"; do
        log "[${h}] 설정 생성 + 서비스 켜기"
        node_enable "${h}" "${pw}" || die "[${h}] 실패"
    done
    sleep 1
    # Primary 의 pgbouncer 를 거쳐 실제 접속 확인 (관리 콘솔)
    if echo "PGPASSWORD='${pw}' '${ENGINE_PATH}/bin/psql' -X -w -At -h 127.0.0.1 -p ${PGB_PORT} -U pgbouncer -d pgbouncer -c 'SHOW VERSION' >/dev/null 2>&1" \
         | run_on "${pri}"; then
        log "접속 확인 OK (${pri} 127.0.0.1:${PGB_PORT} → pgbouncer 관리 콘솔)"
    else
        log "WARN: ${pri} 에서 pgbouncer 접속 확인 실패 — ${LOG_PATH}/pgbouncer.log 확인"
    fi
    cmd_status
    if [[ -n "${VIP}" ]]; then
        log "앱 접속: ${VIP}:${PGB_PORT}  (VIP 가 Primary 를 따라가므로 failover 후에도 같은 주소)"
    else
        log "앱 접속: <Primary 주소>:${PGB_PORT}"
    fi
    log "방화벽: ${PGB_PORT}/tcp 허용 필요 (firewall-cmd --permanent --add-port=${PGB_PORT}/tcp && firewall-cmd --reload)"
}

cmd_disable() {
    local h
    for h in "${NODES[@]}"; do log "[${h}] 서비스 끄기"; node_disable "${h}"; done
    log "설정 파일 / DB 계정은 그대로 둠 (다시 enable 하면 같은 패스워드로 재사용)"
}

cmd_status() {
    local h
    for h in "${NODES[@]}"; do log "[${h}]"; node_status "${h}"; done
}

case "${1:-}" in
    enable)  cmd_enable ;;
    disable) cmd_disable ;;
    status)  cmd_status ;;
    *) echo "사용법: bash $0 enable | disable | status"
       echo "  enable  설정 생성(pgbouncer.ini / userlist.txt) + DB auth 계정·함수 + 서비스 enable/start"
       echo "  disable 서비스 stop + disable (설정은 유지)"
       echo "  status  systemctl is-enabled / is-active / ${PGB_PORT} listen 확인"
       exit 1 ;;
esac
PGBSETUP
}

# pgbouncer_setup.sh 생성 → $1 (mode / 노드 목록은 설치 정보로)
fn_gen_pgb_setup() {   # fn_gen_pgb_setup <출력 경로> <single|ha>
    local _out="$1" _mode="$2" _nodes
    if [[ "${_mode}" == "ha" ]]; then
        _nodes="\"${HA_PRIMARY_HOST}\" \"${HA_STANDBY_HOST}\""
    else
        _nodes="\"local\""
    fi
    {
        echo '#!/bin/bash'
        echo '# pgbouncer_setup.sh — pgbouncer 켜기 / 끄기 / 상태'
        echo "# 생성: postgresql_install.sh  $(date '+%Y-%m-%d %H:%M:%S')"
        echo '# 사용법: bash pgbouncer_setup.sh enable | disable | status'
        echo '# shellcheck disable=SC2034'
        echo "MODE=\"${_mode}\""
        echo "NODES=(${_nodes})          # ha: 노드를 추가했으면 여기에 호스트 추가"
        echo "SSH_OPTS=\"-o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new -p ${HA_SSH_PORT:-22}\""
        echo "ENGINE_PATH=\"${ENGINE_PATH}\""
        echo "PGB_HOME=\"$(fn_pgb_home)\""
        echo "LOG_PATH=\"${LOG_PATH}\""
        echo "PG_PORT=\"${PG_PORT}\""
        echo "SU_NAME=\"${SU_NAME:-postgres}\""
        echo 'PATRONI_API_PORT="8008"'
        echo "VIP=\"$([[ "${_mode}" == "ha" && "${HA_VIP_USE:-n}" == "y" ]] && echo "${HA_VIP}")\""
        echo "PGB_PORT=\"${PGBOUNCER_PORT:-${PGB_PORT_DEFAULT}}\""
        echo 'PGB_POOL_MODE="session"       # session(안전, 기본) / transaction(접속 수 크게 줄임, 세션 기능 제약)'
        echo 'PGB_MAX_CLIENT="1000"         # 앱 쪽 최대 접속 수'
        echo 'PGB_POOL_SIZE="20"            # DB/유저 조합당 실제 서버 커넥션 수'
        _pgb_setup_body
    } > "${_out}"
    chmod 750 "${_out}"
}

# ── single: 빌드 후 호출 (PostgreSQL 기동 이후) ──
fn_pgb_single_setup() {
    local PGB_HOME; PGB_HOME=$(fn_pgb_home)
    [[ -x "${PGB_HOME}/bin/pgbouncer" ]] || return 0
    fn_pgb_install_unit_local
    fn_gen_pgb_setup "${PGB_HOME}/pgbouncer_setup.sh" single
    if [[ "${PGBOUNCER_USE:-n}" == "y" ]]; then
        info "pgbouncer 켜는 중 (PGBOUNCER_USE=y)..."
        bash "${PGB_HOME}/pgbouncer_setup.sh" enable 2>&1 | tee -a "${LOG_INSTALL}" | sed 's/^/  /' \
            || warn "pgbouncer 켜기 실패 — ${LOG_INSTALL} 확인"
    else
        info "pgbouncer 설치됨 (비활성). 켜기: bash ${PGB_HOME}/pgbouncer_setup.sh enable"
    fi
}

# ── ha: Patroni / VIP 구성 후 호출 (etcd 서버에서) ──
fn_pgb_ha_setup() {
    local _h _home="${HOME_DIR}/pgha" _any=n
    for _h in "${HA_PRIMARY_HOST}" "${HA_STANDBY_HOST}"; do
        ssh ${SSH_OPTS} "${_h}" "test -x '$(fn_pgb_home)/bin/pgbouncer'" 2>/dev/null || continue
        _any=y
        fn_pgb_install_unit_remote "${_h}"
    done
    [[ "${_any}" == "y" ]] || return 0
    mkdir -p "${_home}"
    fn_gen_pgb_setup "${_home}/pgbouncer_setup.sh" ha
    if [[ "${PGBOUNCER_USE:-n}" == "y" ]]; then
        info "pgbouncer 켜는 중 (PGBOUNCER_USE=y)..."
        bash "${_home}/pgbouncer_setup.sh" enable 2>&1 | tee -a "${HA_LOG}" | sed 's/^/  /' \
            || warn "pgbouncer 켜기 실패 — ${HA_LOG} 확인"
    else
        info "pgbouncer 설치됨 (모든 DB 노드, 비활성). 켜기: bash ${_home}/pgbouncer_setup.sh enable"
    fi
}
