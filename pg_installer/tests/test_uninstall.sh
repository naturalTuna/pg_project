#!/bin/bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 naturalTuna — https://github.com/naturalTuna/pg_project
# uninstall.sh 테스트 — 실제 PG18 으로 설치 흔적을 만들고 dry-run / 범위 옵션 / 정지 / 보호장치 확인
#   single : 이 서버 (실제 postmaster, crontab·systemd 는 대역)
#   ha     : etcd 서버(이 서버) + DB 노드 2대(ssh 대역 → 노드별 디렉토리), Leader 는 가짜 REST 로 판별
#   사용 (root 아닌 계정): PG_BIN=/usr/lib/postgresql/18/bin bash tests/test_uninstall.sh
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"; PG_BIN="${PG_BIN:?}"
U="$HERE/uninstall.sh"
W=$(mktemp -d); export LC_ALL=C.UTF-8
pass=0; fail=0; ok() { echo "  [PASS] $1"; pass=$((pass+1)); }; bad() { echo "  [FAIL] $1"; fail=$((fail+1)); }
PIDS=()
cleanup() {
    disown -a 2>/dev/null
    for d in "$W"/*/pgdata/data "$W"/*/*/pgdata/data; do
        [[ -f "$d/postmaster.pid" ]] && kill -9 "$(head -1 "$d/postmaster.pid")" 2>/dev/null
    done
    for p in "${PIDS[@]}"; do kill -9 "$p" 2>/dev/null; done
    pkill -9 -f "$W/" 2>/dev/null; rm -rf "$W"
}
trap cleanup EXIT
mkdir -p "$W/bin"
# crontab 대역: HOME 별 파일
cat > "$W/bin/crontab" <<'EOF'
#!/bin/bash
f="$HOME/.crontab_stub"
case "${1:-}" in -l) [[ -s "$f" ]] && cat "$f" || exit 1 ;; -) cat > "$f" ;; esac
EOF
chmod +x "$W/bin/crontab"
export PATH="$W/bin:$PATH" PGHOST=/tmp

# 설치 흔적 만들기  mkinst <루트> <포트> <ROLE> [ha]
mkinst() {
    local R="$1" P="$2" ROLE="$3" MODE="${4:-single}" E D
    E="$R/postgres/app"; D="$R/pgdata/data"
    mkdir -p "$E/bin" "$E/etc/backup/basebackup" "$R/pgdata/log" "$R/pgbackup/arc" "$R/pgbackup/back" "$R/pgbackup/dump" "$R/home/.pg_project"
    for b in postgres pg_ctl psql initdb; do ln -sf "$PG_BIN/$b" "$E/bin/$b"; done
    echo "#!/bin/bash" > "$E/etc/backup/basebackup/pg_basebackup.sh"
    "$E/bin/initdb" -D "$D" -U postgres -A trust >/dev/null
    echo "archive_command = 'test ! -f $R/pgbackup/arc/%f && cp %p $R/pgbackup/arc/%f'" >> "$D/postgresql.conf"
    echo "WAL" > "$R/pgbackup/arc/000000010000000000000001"; echo "B" > "$R/pgbackup/back/base.tar"
    cat > "$R/home/.postgresrc" <<RC
# PostgreSQL Environment
export PGHOME=$E
export PGDATA=$D
export PGPORT=$P
alias pglog='cd $R/pgdata/log'
alias pgback='cd $R/pgbackup/back'
alias pgdump='cd $R/pgbackup/dump'
RC
    printf 'export KEEP_ME=1\n\n# PostgreSQL Environment\nif [ -f ~/.postgresrc ]; then\n  . ~/.postgresrc\nfi\nalias ll="ls -l"\n' > "$R/home/.bashrc"
    printf '*:*:*:postgres:Pw1\n*:*:*:repl:Pw2\nother:5432:*:app:Keep\n' > "$R/home/.pgpass"; chmod 600 "$R/home/.pgpass"
    printf '0 2 * * * %s >> %s/pgdata/log/cron_backup.log 2>&1\n*/5 * * * * /usr/bin/true my-own-job\n' \
        "$E/etc/backup/basebackup/pg_basebackup.sh" "$R" > "$R/home/.crontab_stub"
    cat > "$R/home/.pg_project/install.conf" <<REC
INSTALL_MODE="${MODE}"
ROLE="${ROLE}"
CLUSTER_NAME="tc"
ENGINE_BASE="$R/postgres"
ENGINE_PATH="$E"
DATA_PATH="$D"
LOG_PATH="$R/pgdata/log"
PG_PORT="$P"
ARC_PATH="$R/pgbackup/arc"
BACK_PATH="$R/pgbackup/back"
DUMP_PATH="$R/pgbackup/dump"
PGPASS_USERS="postgres repl"
REC
}
pgstart() {   # 실제 postmaster (argv 경로 = 엔진 경로)
    setsid "$1/postgres/app/bin/postgres" -D "$1/pgdata/data" -k /tmp -p "$2" -c listen_addresses='' > "$1/pg.out" 2>&1 < /dev/null &
    for _ in $(seq 30); do "$PG_BIN/pg_isready" -q -h /tmp -p "$2" && return 0; sleep 0.3; done; return 1
}
running() { "$PG_BIN/pg_isready" -q -h /tmp -p "$1"; }
snap() { ( cd "$1" && find . \( -path ./pg.out -o -path ./pgdata/data \) -prune -o -print | sort; cat home/.crontab_stub home/.bashrc home/.pgpass ) | md5sum; }

S="$W/s"; PS=55471
echo "▶ root 실행 차단"
if [[ $(id -u) -ne 0 ]]; then
    out=$(sudo -n bash "$U" 2>&1); rc=$?
    if [[ $rc -eq 1 && "$out" == *"root 로 실행하지 않습니다"* ]]; then ok "root 거부"
    elif ! sudo -n true 2>/dev/null; then ok "(sudo 없음 — root 거부 확인 생략)"; else bad "root 거부: $out"; fi
fi

echo "▶ 설치 흔적 없음"
mkdir -p "$W/empty"; out=$(HOME="$W/empty" bash "$U" 2>&1)
[[ "$out" == *"설치 흔적 없음"* ]] && ok "기록/.postgresrc 없으면 '흔적 없음'" || bad "흔적 없음: $out"

mkinst "$S" $PS single; pgstart "$S" $PS || { bad "PG 기동 실패"; cat "$S/pg.out"; exit 1; }
echo "▶ dry-run (기본) — 아무것도 바꾸지 않음"
before=$(snap "$S")
out=$(HOME="$S/home" bash "$U" 2>&1)
[[ "$(snap "$S")" == "$before" ]] && running $PS && ok "변경 없음 + PG 그대로" || bad "dry-run 이 무언가 바꿈"
for pat in "[정지] PostgreSQL pid" "[제거] 0 2 * * *" "[삭제] 엔진 $S/postgres/app" "[유지] 데이터 $S/pgdata/data" "← --purge-data" \
           "[유지] 아카이브 $S/pgbackup/arc" "← --purge-backup" "[수정] $S/home/.bashrc" "[유지] ~/.pgpass 의 postgres" "실제 삭제:"; do
    [[ "$out" == *"$pat"* ]] && ok "표시: $pat" || bad "표시 없음: $pat"
done
[[ "$out" != *"my-own-job"* ]] && ok "남의 cron 줄은 대상 아님" || bad "남의 cron 줄이 대상"

echo "▶ 앱 접속이 남아 있으면 시작 전에 멈춤"
( "$PG_BIN/psql" -X -h /tmp -p $PS -U postgres -d postgres -c "select pg_sleep(60)" >/dev/null 2>&1 & echo $! > "$W/sess.pid" )
sleep 1; before=$(snap "$S")
out=$(HOME="$S/home" bash "$U" --execute -y 2>&1); rc=$?
[[ $rc -ne 0 && "$out" == *"앱 접속 1개"* ]] && ok "접속 1개 → 중단" || bad "접속 가드: rc=$rc $(echo "$out" | tail -3)"
[[ "$(snap "$S")" == "$before" ]] && running $PS && ok "중단 시 아무것도 안 바뀜 (cron 포함)" || bad "중단했는데 변경됨"

echo "▶ --execute --force (기본 범위)"
out=$(HOME="$S/home" bash "$U" --execute -y --force 2>&1); rc=$?
[[ $rc -eq 0 ]] && ok "종료코드 0" || { bad "rc=$rc"; echo "$out" | tail -15; }
running $PS && bad "PG 가 살아 있음" || ok "PostgreSQL 정지 (pg_ctl fast)"
[[ ! -e "$S/postgres/app" ]] && ok "엔진 삭제" || bad "엔진 남음"
[[ -d "$S/postgres" ]] && ok "최상위(/postgres) 는 남김" || bad "최상위까지 지움"
[[ -f "$S/pgdata/data/PG_VERSION" && -d "$S/pgdata/log" ]] && ok "데이터 / 로그 유지" || bad "데이터가 지워짐"
[[ -f "$S/pgbackup/arc/000000010000000000000001" && -f "$S/pgbackup/back/base.tar" ]] && ok "백업 / 아카이브 유지" || bad "백업이 지워짐"
grep -q pg_basebackup "$S/home/.crontab_stub" && bad "설치 cron 남음" || ok "설치 cron 줄 제거"
grep -q my-own-job "$S/home/.crontab_stub" && ok "남의 cron 줄 유지" || { bad "남의 cron 까지 지움"; cat "$S/home/.crontab_stub"; }
[[ ! -f "$S/home/.postgresrc" ]] && ok ".postgresrc 삭제" || bad ".postgresrc 남음"
! grep -q postgresrc "$S/home/.bashrc" && grep -q KEEP_ME "$S/home/.bashrc" && grep -q 'alias ll' "$S/home/.bashrc" \
    && ok ".bashrc: 블록만 제거, 나머지 유지" || { bad ".bashrc"; cat "$S/home/.bashrc"; }
[[ -f "$S/home/.bashrc.pg_uninstall.bak" ]] && ok ".bashrc 백업" || bad ".bashrc 백업 없음"
grep -q '^\*:\*:\*:postgres:' "$S/home/.pgpass" && ok ".pgpass 유지 (--purge-data 아님)" || bad ".pgpass 변경됨"
[[ ! -d "$S/home/.pg_project" ]] && ok "설치 기록 삭제" || bad "기록 남음"
[[ ! -f "$W/sess.pid" ]] || kill "$(cat "$W/sess.pid")" 2>/dev/null

echo "▶ --purge-data (기록 없이 ~/.postgresrc 로 추정하는 예전 설치본)"
rm -rf "$S"; mkinst "$S" $PS single; rm -rf "$S/home/.pg_project"; pgstart "$S" $PS
out=$(HOME="$S/home" bash "$U" --execute -y --purge-data 2>&1); rc=$?
[[ "$out" == *"설치 기록 없음"* ]] && ok "기록 없음 → .postgresrc 추정" || bad "추정 표시 없음"
[[ $rc -eq 0 && ! -e "$S/pgdata/data" && ! -e "$S/pgdata/log" ]] && ok "데이터 / 로그 삭제" || { bad "purge-data rc=$rc"; echo "$out" | tail -10; }
[[ -f "$S/pgbackup/arc/000000010000000000000001" ]] && ok "백업은 유지 (--purge-backup 아님)" || bad "백업까지 지움"
# 기록이 없으면 복제 계정 이름을 몰라 postgres 줄만 지움
! grep -q '^\*:\*:\*:postgres:' "$S/home/.pgpass" && grep -q '^\*:\*:\*:repl:' "$S/home/.pgpass" && grep -q ':app:Keep' "$S/home/.pgpass" \
    && ok ".pgpass: postgres 줄만 제거 (기록 없으면 복제 계정은 모름 → 유지)" || { bad ".pgpass"; cat "$S/home/.pgpass"; }

echo "▶ --purge-backup 확인 장치"
rm -rf "$S"; mkinst "$S" $PS single
out=$(HOME="$S/home" bash "$U" --execute -y --purge-backup 2>&1); rc=$?
[[ $rc -ne 0 && "$out" == *"--confirm=tc"* && -f "$S/pgbackup/back/base.tar" && -d "$S/postgres/app" ]] \
    && ok "-y 만으로는 거부, 아무것도 안 지움" || bad "확인 없이 진행: rc=$rc"
out=$(echo wrong | HOME="$S/home" bash "$U" --execute --purge-backup 2>&1)
[[ -f "$S/pgbackup/back/base.tar" ]] && ok "대화형: 이름 틀리면 취소" || bad "틀린 이름으로 진행"
out=$(HOME="$S/home" bash "$U" --execute -y --purge-data --purge-backup --confirm=tc 2>&1); rc=$?
[[ $rc -eq 0 && ! -e "$S/pgbackup/arc" && ! -e "$S/pgbackup/back" && ! -e "$S/pgbackup/dump" && -d "$S/pgbackup" ]] \
    && ok "--confirm=tc → 백업·아카이브·dump 삭제, 최상위 유지" || { bad "purge-backup rc=$rc"; echo "$out" | tail -8; }

echo "▶ 정지 안 되는 postmaster → immediate → kill -9"
rm -rf "$S"; mkinst "$S" $PS single
# 시그널을 무시하는 프로세스를 postmaster 처럼 보이게 (무시 설정은 exec 후에도 유지됨)
setsid bash -c "trap '' TERM INT QUIT; exec -a '$S/postgres/app/bin/postgres -D $S/pgdata/data' sleep 600" > /dev/null 2>&1 < /dev/null & PIDS+=($!); sleep 0.5
out=$(HOME="$S/home" bash "$U" --execute -y 2>&1); rc=$?
[[ "$out" == *"immediate 실패 → 남은 프로세스 kill -9"* && "$out" == *"정지 확인"* && $rc -eq 0 ]] && ok "fast → immediate → kill -9 → 정지 확인" || { bad "강제 정지: rc=$rc"; echo "$out" | grep -E "Postgre|중단"; }
[[ -n "$(ps -eo pid=,args= | awk -v e="$S/postgres/app/bin/postgres" '$2==e')" ]] && bad "프로세스 남음" || ok "프로세스 없음"

echo "▶ 보호 경로는 지우지 않음"
rm -rf "$S"; mkinst "$S" $PS single
sed -i "s|^LOG_PATH=.*|LOG_PATH=\"$HOME\"|; s|^DUMP_PATH=.*|DUMP_PATH=\"/usr\"|" "$S/home/.pg_project/install.conf"
sed -i "s|^LOG_PATH=.*|LOG_PATH=\"$S/home\"|" "$S/home/.pg_project/install.conf"
out=$(HOME="$S/home" bash "$U" --execute -y --purge-data --purge-backup --confirm=tc 2>&1)
[[ -d /usr/bin && "$out" == *"보호 경로"* ]] && ok "/usr, \$HOME 은 건너뜀" || bad "보호 경로 처리: $(echo "$out" | grep -i 보호)"
[[ -d "$S/home" ]] && ok "HOME 그대로" || bad "HOME 지워짐"

# ============================================================
echo "▶ HA: etcd 서버에서 DB 노드 2대 (ssh 대역), Replica 먼저 / Leader 마지막"
E="$W/etcd"; N1=127.0.0.2; N2=127.0.0.3; P1=55472; P2=55473
for h in $N1 $N2; do mkdir -p "$W/n_$h"; done
mkinst "$W/n_$N1" $P1 db ha; mkinst "$W/n_$N2" $P2 db ha
pgstart "$W/n_$N1" $P1; pgstart "$W/n_$N2" $P2
# 노드마다 포트가 달라 기록의 PG_PORT 대신 ~/.postgresrc 를 쓰게 노드 기록은 그대로 두고, etcd 기록은 경로 템플릿으로
mkdir -p "$E/home/.pg_project" "$E/home/pgvip" "$E/home/pgha" "$E/postgres/app/etc/backup/pgbackrest" "$E/pgbackup/pgbackrest"
printf '* * * * * bash %s/home/pgvip/vip_watch.sh\n* * * * * bash %s/home/pgha/node_watch.sh\n0 1 * * * /x/pgbackrest --stanza=tc --type=full backup\n5 5 * * * /usr/bin/true my-own-job\n' "$E" "$E" > "$E/home/.crontab_stub"
cat > "$E/home/.pg_project/install.conf" <<REC
INSTALL_MODE="ha"
ROLE="etcd"
CLUSTER_NAME="tc"
ENGINE_PATH="$E/postgres/app"
PGBR_REPO="$E/pgbackup/pgbackrest"
PGBR_STANZA="tc"
HA_PRIMARY_HOST="$N1"
HA_STANDBY_HOST="$N2"
HA_EXTRA_HOSTS=""
REC
# 가짜 patroni 프로세스 (N1 = Replica, N2 = Leader) + REST
for h in $N1 $N2; do
    y="$W/n_$h/postgres/app/etc/patroni/patroni.yml"; mkdir -p "${y%/*}"; touch "$y"
    ( exec -a "python3 /usr/local/bin/patroni $y" sleep 600 ) & PIDS+=($!)
done
python3 - $N2 <<'PY' & PIDS+=($!)
import sys, http.server
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self): self.send_response(200); self.end_headers()
    def log_message(self, *a): pass
http.server.HTTPServer((sys.argv[1], 8008), H).serve_forever()
PY
sleep 0.5
# ssh 대역: 호스트별 HOME, 엔진 경로는 그 노드 것으로 바꿔 실행 (etcd 기록의 경로 → 노드 기록 경로)
cat > "$W/bin/ssh" <<EOF
#!/bin/bash
while [[ \$# -gt 0 ]]; do case "\$1" in -o|-p) shift 2 ;; -*) shift ;; *) break ;; esac; done
h="\$1"; shift; [[ -d "$W/n_\$h" ]] || exit 255
echo "\$h \$(date +%s%N)" >> "$W/ssh_order.log"
export HOME="$W/n_\$h/home"
if [[ "\$*" == "true" ]]; then exit 0; fi
# 노드에는 각자 기록이 있으므로 etcd 쪽 경로 변수를 비워 노드가 ~/.postgresrc 로 추정하게
sed -e 's|^declare -- ENGINE_PATH=.*|declare -- ENGINE_PATH=""|' -e 's|^declare -- PG_PORT=.*|declare -- PG_PORT=""|' | exec bash -s
EOF
chmod +x "$W/bin/ssh"
out=$(HOME="$E/home" bash "$U" 2>&1)
[[ "$out" == *"── DB 노드 $N1"* && "$out" == *"── DB 노드 $N2"* && "$out" == *"── etcd 서버"* ]] && ok "dry-run: 노드 2대 + etcd 서버" || { bad "HA dry-run"; echo "$out" | head -30; }
[[ "$out" == *"[$N1]   [정지] PostgreSQL"* && "$out" == *"[$N2]   [정지] Patroni"* ]] && ok "원격 노드 프로세스 조회" || bad "원격 조회"
[[ "$out" == *"[제거] * * * * * bash $E/home/pgvip/vip_watch.sh"* && "$out" == *"--stanza=tc --type=full"* ]] && ok "etcd 서버 cron(vip_watch / pgbackrest) 대상" || bad "etcd cron"
running $P1 && running $P2 && ok "dry-run 후 그대로" || bad "dry-run 이 정지시킴"
out=$(HOME="$W/n_$N1/home" bash "$U" 2>&1); rc=$?
[[ $rc -ne 0 && "$out" == *"etcd 서버"*"--node-only"* ]] && ok "DB 노드에서 실행하면 etcd 서버로 안내" || bad "DB 노드 실행 가드"

: > "$W/ssh_order.log"
out=$(HOME="$E/home" bash "$U" --execute -y 2>&1); rc=$?
[[ $rc -eq 0 ]] && ok "HA --execute rc=0" || { bad "HA rc=$rc"; echo "$out" | tail -20; }
[[ "$out" == *"정지 (순서: $N1 $N2, Leader=$N2)"* ]] && ok "Replica($N1) 먼저, Leader($N2) 마지막" || bad "순서: $(echo "$out" | grep '정지 (순서')"
running $P1 || running $P2 && bad "PG 남음" || ok "두 노드 PostgreSQL 정지"
ps -eo args | grep -q "[p]atroni $W/" && bad "patroni 남음" || ok "Patroni 정지 (TERM)"
[[ ! -e "$W/n_$N1/postgres/app" && ! -e "$W/n_$N2/postgres/app" && -f "$W/n_$N1/pgdata/data/PG_VERSION" ]] && ok "노드 엔진 삭제, 데이터 유지" || bad "노드 삭제 범위"
grep -q my-own-job "$E/home/.crontab_stub" && ! grep -qE "vip_watch|node_watch|stanza=tc" "$E/home/.crontab_stub" && ok "etcd 서버 cron 정리 (남의 줄 유지)" || { bad "etcd cron"; cat "$E/home/.crontab_stub"; }
[[ ! -e "$E/home/pgvip" && ! -e "$E/home/pgha" && ! -e "$E/postgres/app" && -d "$E/pgbackup/pgbackrest" ]] && ok "etcd 서버: 감시 도구 / 엔진 삭제, pgBackRest 저장소 유지" || bad "etcd 서버 삭제 범위"

echo "결과: PASS $pass / FAIL $fail"; [[ $fail -eq 0 ]]
