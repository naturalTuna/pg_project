#!/bin/bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 naturalTuna — https://github.com/naturalTuna/pg_project
# shellcheck disable=SC2034,SC2329  # 설치 lib 가 읽는 입력 변수를 테스트에서 채움 / trap 함수
# pgbouncer 테스트 — lib/pgbouncer.sh 로 실제 빌드 → (기본 비활성 확인) → enable → scram 접속 → disable
#   systemd / sudo 가 없는 환경이라 서비스는 pgbouncer -d 대체 경로로 검증 (unit 파일 내용은 따로 확인)
#   사용 (root 아닌 계정):
#     PG_BIN=/usr/lib/postgresql/16/bin PGB_TARBALL=/path/pgbouncer-1.26.2.tar.gz bash tests/test_pgbouncer.sh
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"; PG_BIN="${PG_BIN:?}"; PGB_TARBALL="${PGB_TARBALL:?}"
W=$(mktemp -d); export HOME="$W/home"; mkdir -p "$HOME"
export PGDATA="$W/data" PGPORT=55460 PGHOST=/tmp PGUSER=postgres
PGB_TEST_PORT=56432
cleanup() {
    [[ -f "$W/eng/pgbouncer/run/pgbouncer.pid" ]] && kill -INT "$(cat "$W/eng/pgbouncer/run/pgbouncer.pid")" 2>/dev/null
    "$PG_BIN/pg_ctl" -D "$PGDATA" stop -m immediate >/dev/null 2>&1; rm -rf "$W"
}
trap cleanup EXIT
pass=0; fail=0; ok() { echo "  [PASS] $1"; pass=$((pass+1)); }; bad() { echo "  [FAIL] $1"; fail=$((fail+1)); }

# ── 설치 lib 가 쓰는 변수 / 함수 ──
INSTALLER_DIR="$W/installer"; ENGINE_PATH="$W/eng"; LOG_PATH="$W/log"; LOG_INSTALL="$W/install.log"
PG_PORT=$PGPORT; SU_NAME=postgres; PGBOUNCER_PORT=$PGB_TEST_PORT
mkdir -p "$INSTALLER_DIR/pgbouncer" "$ENGINE_PATH" "$LOG_PATH"; cp "$PGB_TARBALL" "$INSTALLER_DIR/pgbouncer/"
ln -s "$PG_BIN" "$ENGINE_PATH/bin"
info() { echo "  [info] $*"; }; warn() { echo "  [warn] $*"; }
# shellcheck source=../lib/pgbouncer.sh
source "$HERE/lib/pgbouncer.sh"
PGBH="$ENGINE_PATH/pgbouncer"

echo "▶ 빌드"
fn_build_pgbouncer_local 2 > "$W/build.out"
[[ -x "$PGBH/bin/pgbouncer" ]] && ok "빌드 → $PGBH/bin/pgbouncer ($("$PGBH/bin/pgbouncer" --version | head -1))" || { bad "빌드 실패"; cat "$W/build.out"; tail -20 "$LOG_INSTALL"; exit 1; }
ls "$PGBH"/lib/libevent* >/dev/null 2>&1 && ok "libevent 동봉 ($PGBH/lib)" || bad "libevent 동봉 안 됨"
readelf -d "$PGBH/bin/pgbouncer" | grep -q 'RUNPATH.*\$ORIGIN/../lib' && ok "RUNPATH=\$ORIGIN/../lib" || bad "RUNPATH 없음"
fn_pgb_unit pgt pgt > "$W/unit"
grep -q "ConditionPathExists=$PGBH/conf/pgbouncer.ini" "$W/unit" && grep -q "^ExecStart=$PGBH/bin/pgbouncer $PGBH/conf/pgbouncer.ini" "$W/unit" \
    && ok "systemd unit (설정 없으면 시작 안 함)" || bad "unit 내용"

echo "▶ DB 준비 (scram 클러스터, log_statement=all 로 패스워드 노출 확인)"
"$PG_BIN/initdb" -D "$PGDATA" -U postgres --auth-local=scram-sha-256 --auth-host=scram-sha-256 \
    --pwfile=<(echo 'Sup3r.Pw-1') >/dev/null
echo "log_statement = 'all'" >> "$PGDATA/postgresql.conf"
"$PG_BIN/pg_ctl" -D "$PGDATA" -o "-k /tmp -p $PGPORT -c listen_addresses=127.0.0.1" -l "$W/pg.log" start -w >/dev/null
printf '*:*:*:postgres:Sup3r.Pw-1\n' > "$HOME/.pgpass"; chmod 600 "$HOME/.pgpass"
"$PG_BIN/psql" -Xqw -d postgres -c "CREATE ROLE appuser LOGIN PASSWORD 'App.Pw-77'" -c "CREATE DATABASE appdb OWNER appuser"

echo "▶ PGBOUNCER_USE=n (기본) → 설치만, 비활성"
PGBOUNCER_USE=n fn_pgb_single_setup > "$W/n.out" 2>&1
[[ -x "$PGBH/pgbouncer_setup.sh" ]] && ok "pgbouncer_setup.sh 생성" || bad "setup 스크립트 없음"
[[ -f "$PGBH/pgbouncer.service" ]] && ok "sudo 없음 → unit 파일을 PGB_HOME 에 남기고 안내" || bad "unit 파일 없음"
[[ ! -f "$PGBH/conf/pgbouncer.ini" ]] && ! ss -lnt | grep -q ":$PGB_TEST_PORT " && ok "설정 없음 + 미기동 (기본 비활성)" || bad "기본인데 켜짐"
grep -q "켜기: bash $PGBH/pgbouncer_setup.sh enable" "$W/n.out" && ok "켜는 방법 안내" || bad "안내 없음"
bash -n "$PGBH/pgbouncer_setup.sh" && ok "생성 스크립트 문법" || bad "생성 스크립트 문법 오류"

echo "▶ enable"
bash "$PGBH/pgbouncer_setup.sh" enable > "$W/en.out" 2>&1 || { bad "enable 실패"; cat "$W/en.out"; }
sleep 1
ss -lnt | grep -q ":$PGB_TEST_PORT " && ok "$PGB_TEST_PORT listen" || { bad "listen 안 함"; cat "$W/en.out" "$LOG_PATH/pgbouncer.log" 2>/dev/null | tail -20; }
[[ $(stat -c %a "$PGBH/conf/userlist.txt") == 600 && $(stat -c %a "$PGBH/conf/pgbouncer.ini") == 600 ]] && ok "설정 파일 0600" || bad "권한"
grep -q "^auth_type = scram-sha-256" "$PGBH/conf/pgbouncer.ini" && grep -q "^listen_addr = 0.0.0.0" "$PGBH/conf/pgbouncer.ini" \
    && ok "scram-sha-256 + 0.0.0.0 (VIP 수신)" || bad "ini 내용"
grep -q "접속 확인 OK" "$W/en.out" && ok "enable 내부 접속 확인" || bad "내부 접속 확인 실패: $(grep -i warn "$W/en.out")"
PW=$(sed -n 's/^"pgbouncer" "\(.*\)"$/\1/p' "$PGBH/conf/userlist.txt")
[[ ${#PW} -eq 24 ]] && ok "auth_user 패스워드 자동 생성 (24자)" || bad "패스워드 길이 ${#PW}"

echo "▶ pgbouncer 경유 접속"
r=$(PGPASSWORD='App.Pw-77' "$PG_BIN/psql" -Xw -At -h 127.0.0.1 -p $PGB_TEST_PORT -U appuser -d appdb -c "select current_user||'@'||current_database()" 2>&1)
[[ "$r" == "appuser@appdb" ]] && ok "일반 유저 scram 접속 (auth_query)" || bad "일반 유저 접속: $r"
PGPASSWORD='wrong' "$PG_BIN/psql" -Xw -At -h 127.0.0.1 -p $PGB_TEST_PORT -U appuser -d appdb -c 'select 1' >/dev/null 2>&1 \
    && bad "틀린 패스워드 통과" || ok "틀린 패스워드 거부"
PGPASSWORD='Sup3r.Pw-1' "$PG_BIN/psql" -Xw -At -h 127.0.0.1 -p $PGB_TEST_PORT -U postgres -d postgres -c 'select 1' >/dev/null 2>&1 \
    && bad "superuser 가 pgbouncer 로 접속됨" || ok "superuser 는 pgbouncer 로그인 제외"
PGPASSWORD='App.Pw-77' "$PG_BIN/psql" -Xw -At -h 127.0.0.1 -p $PGPORT -U appuser -d appdb -c "select * from pgbouncer.get_auth('postgres')" >/dev/null 2>&1 \
    && bad "일반 유저가 get_auth 실행 가능" || ok "get_auth 는 pgbouncer 계정만 실행"
PGPASSWORD="$PW" "$PG_BIN/psql" -Xw -At -h 127.0.0.1 -p $PGB_TEST_PORT -U pgbouncer -d pgbouncer -c 'SHOW POOLS' 2>/dev/null | grep -q appdb \
    && ok "관리 콘솔 SHOW POOLS (appdb 풀 생성)" || bad "관리 콘솔"
grep -q "$PW" "$W/pg.log" && bad "서버 로그에 auth 패스워드 노출" || ok "서버 로그(log_statement=all)에 패스워드 없음"

echo "▶ enable 재실행 → 같은 패스워드 재사용"
bash "$PGBH/pgbouncer_setup.sh" enable > "$W/en2.out" 2>&1
[[ "$(sed -n 's/^"pgbouncer" "\(.*\)"$/\1/p' "$PGBH/conf/userlist.txt")" == "$PW" ]] && ok "패스워드 유지" || bad "패스워드 바뀜"
grep -q "실행 중 → 설정 reload" "$W/en2.out" && ok "실행 중이면 reload" || bad "reload 안 함"
r=$(PGPASSWORD='App.Pw-77' "$PG_BIN/psql" -Xw -At -h 127.0.0.1 -p $PGB_TEST_PORT -U appuser -d appdb -c 'select 1' 2>&1)
[[ "$r" == "1" ]] && ok "재실행 후 접속 유지" || bad "재실행 후 접속: $r"

echo "▶ status / disable"
bash "$PGBH/pgbouncer_setup.sh" status > "$W/st.out" 2>&1
grep -q "listen     : 0.0.0.0:$PGB_TEST_PORT" "$W/st.out" && ok "status 에 listen 표시" || { bad "status"; cat "$W/st.out"; }
bash "$PGBH/pgbouncer_setup.sh" disable > "$W/dis.out" 2>&1; sleep 1
ss -lnt | grep -q ":$PGB_TEST_PORT " && bad "disable 후에도 listen" || ok "disable → 종료"
[[ -f "$PGBH/conf/pgbouncer.ini" ]] && ok "disable 해도 설정 유지" || bad "설정 삭제됨"

echo "▶ HA 모드 경로 (SSH + Patroni REST 로 Primary 찾기) — ssh 는 로컬 실행 대역, REST 는 가짜"
mkdir -p "$W/bin"
cat > "$W/bin/ssh" <<'EOF2'
#!/bin/bash
while [[ $# -gt 0 ]]; do case "$1" in -o|-p) shift 2 ;; -*) shift ;; *) break ;; esac; done
echo "$1" >> "${SSH_LOG:?}"; shift; exec bash -c "$*"
EOF2
chmod +x "$W/bin/ssh"; export SSH_LOG="$W/ssh.log"
python3 - "$W" <<'PY' &
import sys, http.server
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200 if self.path.startswith("/primary") else 404); self.end_headers()
    def log_message(self, *a): pass
http.server.HTTPServer(("127.0.0.1", 58008), H).serve_forever()
PY
REST_PID=$!; sleep 1
( HA_PRIMARY_HOST=127.0.0.9 HA_STANDBY_HOST=127.0.0.1 HA_VIP_USE=y HA_VIP=10.9.9.9 HA_SSH_PORT=22
  fn_gen_pgb_setup "$W/pgb_ha.sh" ha )
sed -i 's/^PATRONI_API_PORT="8008"/PATRONI_API_PORT="58008"/' "$W/pgb_ha.sh"
PATH="$W/bin:$PATH" bash "$W/pgb_ha.sh" enable > "$W/ha.out" 2>&1
grep -q "Primary: 127.0.0.1" "$W/ha.out" && ok "REST /primary=200 노드를 Primary 로 선택 (127.0.0.9 는 무응답)" || { bad "Primary 선택"; cat "$W/ha.out"; }
grep -q "^127.0.0.9$" "$SSH_LOG" && grep -q "^127.0.0.1$" "$SSH_LOG" && ok "모든 노드에 SSH 로 적용" || bad "노드 적용: $(sort -u "$SSH_LOG" | paste -sd' ')"
grep -q "앱 접속: 10.9.9.9:$PGB_TEST_PORT" "$W/ha.out" && ok "VIP:포트 안내" || bad "VIP 안내 없음"
r=$(PGPASSWORD='App.Pw-77' "$PG_BIN/psql" -Xw -At -h 127.0.0.1 -p $PGB_TEST_PORT -U appuser -d appdb -c 'select 1' 2>&1)
[[ "$r" == "1" ]] && ok "HA 경로 enable 후 접속" || bad "HA 경로 접속: $r"
PATH="$W/bin:$PATH" bash "$W/pgb_ha.sh" disable >/dev/null 2>&1; kill $REST_PID 2>/dev/null

echo "결과: PASS $pass / FAIL $fail"; [[ $fail -eq 0 ]]
