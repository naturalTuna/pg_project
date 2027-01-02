#!/bin/bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 naturalTuna — https://github.com/naturalTuna/pgboxed
# ============================================================
#  rehearsal.sh — 만들어 둔 번들로 폐쇄망 HA 설치를 처음부터 끝까지 해 보기
#
#  인터넷이 안 되는 docker 네트워크에 Rocky 서버 3대(systemd)를 띄우고
#    설치(3노드 etcd + Patroni + VIP) → ha_test.sh (T0~T6) → pgmonhub 수집 / 웹 → pgplanwise
#  사용:  bash pg_installer/tests/rehearsal.sh <8|9|8.8 처럼 마이너까지> <번들 폴더(postgresql/)>      (docker, root 또는 sudo 필요)
#  컨테이너라 실서버와 다른 것: 커널 / watchdog / 재부팅 / 실제 NIC 는 확인하지 못함
# ============================================================
set -uo pipefail
EL="${1:?Rocky 버전}"; BUNDLE="$(cd "${2:?번들 폴더}" && pwd)"
NET=pgboxed-rh; SUB=10.99.0; IMG=pgboxed-rh:el$EL; VIP=$SUB.100
pass=0; fail=0
ok()  { echo "  [PASS] $1"; pass=$((pass+1)); }
bad() { echo "  [FAIL] $1"; fail=$((fail+1)); }
on()  { local h=$1; shift; docker exec -i -u postgres -w /home/postgres "$h" bash -lc "$*"; }
cleanup() { docker rm -f etcd1 db1 db2 >/dev/null 2>&1; docker network rm $NET >/dev/null 2>&1; }
trap cleanup EXIT; cleanup

echo "== 1. 서버 3대 (Rocky $EL, 인터넷 없음) =="
docker build -q -t "$IMG" - <<D || exit 1
FROM rockylinux/rockylinux:$EL
RUN dnf install -y systemd openssh-server openssh-clients sudo cronie iproute iputils procps-ng hostname tar gzip which findutils diffutils python3 && dnf clean all
RUN useradd -m postgres && echo 'postgres ALL=(ALL) NOPASSWD: ALL' > /etc/sudoers.d/postgres && ssh-keygen -A && rm -f /run/nologin \
 && su postgres -c "mkdir -m700 ~/.ssh && ssh-keygen -q -t rsa -N '' -f ~/.ssh/id_rsa && cp ~/.ssh/id_rsa.pub ~/.ssh/authorized_keys && printf 'StrictHostKeyChecking no\nLogLevel ERROR\n' > ~/.ssh/config && chmod 600 ~/.ssh/*"
RUN for d in /postgres /pgdata /pgbackup; do mkdir -p \$d && chown postgres: \$d; done && systemctl enable sshd crond && chmod 400 /etc/shadow
CMD ["/usr/sbin/init"]
D
docker network create --internal --subnet $SUB.0/24 $NET >/dev/null || exit 1
n=10; for h in etcd1 db1 db2; do
    docker run -d --name $h --hostname $h --network $NET --ip $SUB.$n --privileged --cgroupns=host -v /sys/fs/cgroup:/sys/fs/cgroup:rw \
        --tmpfs /run --add-host etcd1:$SUB.10 --add-host db1:$SUB.11 --add-host db2:$SUB.12 "$IMG" >/dev/null || exit 1
    n=$((n+1)); done
for h in etcd1 db1 db2; do for _ in $(seq 30); do docker exec $h systemctl is-active -q sshd systemd-user-sessions 2>/dev/null && break; sleep 1; done; docker exec $h rm -f /run/nologin; done
for h in etcd1 db1 db2; do on etcd1 "ssh $h 'sudo -n true && hostname'" | grep -qx $h && ok "SSH / sudo: $h" || { bad "SSH / sudo: $h"; on etcd1 "ssh -v $h true" 2>&1 | tail -8; docker exec $h journalctl -u sshd -n 8 --no-pager; }; done
on etcd1 "timeout 5 bash -c '</dev/tcp/1.1.1.1/443'" 2>/dev/null && bad "인터넷이 됨 (폐쇄망 확인이 안 됨)" || ok "인터넷 안 됨"
docker cp "$BUNDLE" etcd1:/home/postgres/postgresql && docker exec etcd1 chown -R postgres: /home/postgres/postgresql

echo "== 2. 설치 =="
on etcd1 "cd postgresql && cat > install.conf && chmod 600 install.conf" <<C
DO_INSTALL=y
PROC_CONTINUE=n
MODE_SEL=2
CLUSTER_NAME=pg-cluster
HA_ETCD_HOST=etcd1
HA_PRIMARY_HOST=db1
HA_STANDBY_HOST=db2
ETCD_MODE_SEL=2
HA_VIP_USE=y
HA_VIP=$VIP
HA_VIP_PREFIX=24
HA_WATCHDOG_SEL=1
HA_FAILSAFE=y
PRI_CPU=2
PRI_MEM_GB=2
SBY_CPU=2
SBY_MEM_GB=2
SU_PASS=Rehearsal-2027
REPL_PASS_HA=Rehearsal-repl-2027
USE_ARCHIVE=y
USE_BACKUP=y
CONFIRM=y
C
t=$(date +%s); on etcd1 "cd postgresql && bash postgresql_install.sh -c install.conf -y" > install.log 2>&1; rc=$?
echo "  $(( $(date +%s) - t ))초, 종료 코드 $rc"
if [[ $rc -eq 0 ]]; then ok "설치 완료"; else
    bad "설치"; sed 's/\x1b\[[0-9;]*m//g' install.log | tail -60
    on etcd1 "for f in /pgdata/log/*.log ~/*.log; do [ -f \$f ] && echo \"--- \$f\" && tail -50 \$f; done"
    exit 1; fi
on etcd1 'psql --version' 2>/dev/null || on db1 'psql --version'
list() { on db1 "sudo env PATH=\$PATH:/usr/local/bin patronictl -c /etc/patroni/patroni.yml list" 2>&1; }
list; [[ $(list | grep -cE 'running|streaming') -eq 2 ]] && ok "Leader / Replica 정상" || bad "클러스터 상태"

echo "== 3. ha_test.sh =="
on etcd1 "cd postgresql && bash \$(ls pg_installer/ha_test.sh ha_test.sh ~/pgha/ha_test.sh 2>/dev/null | head -1)" > ha.log 2>&1; rc=$?
sed 's/\x1b\[[0-9;]*m//g' ha.log | grep -E 'PASS|FAIL|WARN|SKIP|T[0-9]' | tail -70
[[ $rc -eq 0 ]] && ok "ha_test.sh" || { bad "ha_test.sh (종료 코드 $rc)"; tail -40 ha.log; }

echo "== 4. pgmonhub (가이드대로: etcd 서버에 single PG 를 저장소로, 두 노드 감시) =="
on etcd1 "cd postgresql && cat > single.conf && chmod 600 single.conf && bash postgresql_install.sh -c single.conf -y" > single.log 2>&1 <<'C'
DO_INSTALL=y
PROC_CONTINUE=n
MODE_SEL=1
CPU_CORES=2
MEM_GB=2
SU_PASS=Rehearsal-2027
USE_ARCHIVE=n
USE_BACKUP=n
CONFIRM=y
C
rc=$?; [[ $rc -eq 0 ]] && ok "etcd 서버 single 설치" || { bad "etcd 서버 single 설치 (종료 코드 $rc)"; sed 's/\x1b\[[0-9;]*m//g' single.log | tail -40; }
on etcd1 bash -s -- $VIP <<'H' > hub.log 2>&1
set -e; VIP=$1; export PATH=$PATH:/postgres/app/bin PGPASSWORD=Rehearsal-2027
q() { psql -XAtq -h "$VIP" -U postgres -d postgres -c "$1"; }      # 대상 클러스터
rq() { psql -XAtq -h 127.0.0.1 -U postgres -d pgmon -c "$1"; }      # 저장소
q "create role mon login password 'mon-2027'"; q "grant pg_monitor, pg_read_server_files to mon"; q "grant execute on function pg_read_file(text) to mon"
cd ~/postgresql/monitoring/pgmonhub; export PGMONHUB_HOME=$PWD
{ printf 'REPO_HOST=127.0.0.1\nREPO_PORT=5432\nREPO_DBNAME=pgmon\nREPO_USER=pgmon_writer\nREPO_PASS=w-2027-x\nTARGET_COUNT=2\n'
  i=1; for h in db1 db2; do printf 'TARGET_%s_NICKNAME=%s\nTARGET_%s_HOST=%s\nTARGET_%s_PORT=5432\nTARGET_%s_DBNAME=postgres\nTARGET_%s_USER=mon\nTARGET_%s_PASS=mon-2027\n' $i $h $i $h $i $i $i $i; i=$((i+1)); done; } > conf/pgmonhub.conf; chmod 600 conf/pgmonhub.conf
( source conf/pgmonhub.conf; source lib/init.sh; init_repo_db postgres "$PGPASSWORD" )
for h in db1 db2; do rq "with r as (insert into pgmon.registered_db (nickname,host,port,dbname,username) values ('$h','$h',5432,'postgres','mon') returning db_id) insert into pgmon.collection_config (db_id,metric_name,interval_sec) select db_id,m,15 from r, unnest(array['dashboard','session','statement','vacuum','object','lock','replication']) m"; done
bash pgmonhub_ctl.sh start all; sleep 60
rq "select r.nickname||' role='||coalesce(s.ha_role,'')||' cpu='||(s.cpu_usage_pct is not null)||' mem='||coalesce(s.mem_usage_pct,0) from pgmon.registered_db r cross join lateral (select * from pgmon.snap_server_info where db_id=r.db_id order by collected_at desc limit 1) s order by 1"
H
rc=$?; tail -4 hub.log; [[ $rc -eq 0 ]] && grep -qE 'role=primary' hub.log && grep -qE 'role=standby' hub.log && ok "두 노드 수집, 역할 구분" || { bad "pgmonhub 수집"; tail -40 hub.log; }
on etcd1 'cd ~/postgresql/monitoring/pgmonhub && export PATH=$PATH:/postgres/app/bin && PGMONHUB_SUPER_PASS=Rehearsal-2027 PGMONHUB_ADMIN_PASS=Rehearsal-Web-2027 bash pgmonhub_ctl.sh server-setup && bash pgmonhub_ctl.sh server-start && sleep 3 && curl -sk -o /dev/null -w "HTTP %{http_code}\n" https://127.0.0.1:8443/login' > web.log 2>&1
grep -q 'HTTP 200' web.log && ok "웹 화면 (https 8443)" || { bad "웹 화면"; tail -25 web.log; }

echo "== 5. pgplanwise (OS 기본 python3) =="
on etcd1 "export PATH=\$PATH:/postgres/app/bin; python3 postgresql/tools/pgplanwise/pgplanwise.py health --dsn 'host=$VIP user=postgres password=Rehearsal-2027 dbname=postgres'" > pw.log 2>&1
grep -q 'DB 상태 점검' pw.log && ok "health" || { grep -qi 'health' pw.log && ok "health (영어 화면)" || { bad "pgplanwise"; tail -20 pw.log; }; }

echo; echo "결과: PASS $pass / FAIL $fail"; [[ $fail -eq 0 ]]
