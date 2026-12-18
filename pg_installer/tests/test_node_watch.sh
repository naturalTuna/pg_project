#!/bin/bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 naturalTuna — https://github.com/naturalTuna/pg_project
# shellcheck disable=SC2034  # lib/node_watch.sh 가 읽는 입력 변수를 테스트에서 채움
# node_watch.sh (노드 재부팅 감지) 테스트 — ssh / curl 을 가짜로 바꿔 boot_id · 역할을 조작
#   사용 (root 아닌 계정 권장): bash tests/test_node_watch.sh
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
pass=0; fail=0; ok() { echo "  [PASS] $1"; pass=$((pass+1)); }; bad() { echo "  [FAIL] $1"; fail=$((fail+1)); }
mkdir -p "$W/bin" "$W/hosts" "$W/home"
# 가짜 ssh: 마지막 인자 앞의 호스트 → $W/hosts/<호스트> 내용 (없으면 접속 실패 255)
cat > "$W/bin/ssh" <<EOF
#!/bin/bash
while [[ \$# -gt 0 ]]; do case "\$1" in -o|-p) shift 2 ;; -*) shift ;; *) break ;; esac; done
[[ -f "$W/hosts/\$1" ]] && cat "$W/hosts/\$1" || exit 255
EOF
# 가짜 curl: http://<호스트>:8008/patroni → $W/hosts/<호스트>.role
cat > "$W/bin/curl" <<EOF
#!/bin/bash
for a; do u="\$a"; done; h="\${u#http://}"; h="\${h%%:*}"
[[ -f "$W/hosts/\$h.role" ]] && echo "{\"role\":\"\$(cat "$W/hosts/\$h.role")\",\"state\":\"running\"}" || exit 7
EOF
chmod +x "$W/bin/ssh" "$W/bin/curl"
boot() { echo "$2 ${3:-12345.6}" > "$W/hosts/$1"; }
B1=11111111-1111-1111-1111-111111111111; B2=22222222-2222-2222-2222-222222222222; B3=33333333-3333-3333-3333-333333333333

( CLUSTER_NAME=tc HA_PRIMARY_HOST=n1 HA_PRIMARY_IP=10.0.0.1 HA_STANDBY_HOST=n2 HA_STANDBY_IP=10.0.0.2 \
  HA_SSH_PORT=22 HOME_DIR="$W/home" HA_NODE_WATCH=y
  info() { :; }
  # shellcheck source=../lib/node_watch.sh
  source "$HERE/lib/node_watch.sh"
  boot n1 $B1; boot n2 $B2; echo primary > "$W/hosts/n1.role"; echo replica > "$W/hosts/n2.role"
  PATH="$W/bin:$PATH"
  crontab() { :; }    # 테스트 계정 crontab 은 건드리지 않음
  fn_deploy_node_watch >/dev/null )
NW="$W/home/pgha/node_watch.sh"; L="$W/home/pgha/node_watch.log"
run() { PATH="$W/bin:$PATH" bash "$NW"; }

echo "▶ 배포 직후 첫 실행: 기준값만 기록, 알림 없음"
[[ -x "$NW" ]] && ok "node_watch.sh 생성" || bad "생성 안 됨"
grep -q "기준 boot_id 기록" "$L" && ! grep -q ALERT "$L" && ok "기준 기록 + 알림 없음" || bad "첫 실행 동작: $(cat "$L")"
grep -q "etcd(local) 기준" "$L" && ok "etcd 서버 자신도 감시" || bad "로컬 감시 없음"

echo "▶ 변화 없음 → 알림 없음"
run; ! grep -q ALERT "$L" && ok "알림 없음" || bad "오탐"

echo "▶ Primary(n1) 재부팅 (boot_id 변경, uptime 42s)"
boot n1 $B3 42.1; echo replica > "$W/hosts/n1.role"
run
grep -q "NODE_REBOOTED: primary(n1) 재부팅 감지" "$L" && ok "NODE_REBOOTED 알림" || bad "재부팅 알림 없음"
grep -q "uptime 42s" "$L" && ok "uptime 포함" || bad "uptime 없음"
grep -q "직전 역할=primary/running 현재=replica/running — 직전 역할이 Primary: watchdog 펜싱 가능성" "$L" \
    && ok "직전/현재 역할 + 펜싱 힌트" || bad "역할 정보: $(grep NODE_REBOOTED "$L")"
grep -q "NODE_REBOOTED: standby" "$L" && bad "standby 오탐" || ok "다른 노드는 알림 없음"

echo "▶ 같은 boot_id 로 다시 실행 → 중복 알림 없음"
run; [[ $(grep -c NODE_REBOOTED "$L") -eq 1 ]] && ok "1회만 알림" || bad "중복 알림"

echo "▶ Standby(n2) SSH 불가 1분 → 알림 없음, 2분 → NODE_UNREACHABLE"
rm -f "$W/hosts/n2"
run; ! grep -q NODE_UNREACHABLE "$L" && ok "1회 실패는 알림 없음" || bad "1회 실패에 알림"
run; grep -q "FIRED \[WARN\] NODE_UNREACHABLE: standby(n2)" "$L" && ok "2회 연속 실패 알림" || bad "UNREACHABLE 알림 없음"
run; [[ $(grep -c "FIRED \[WARN\] NODE_UNREACHABLE" "$L") -eq 1 ]] && ok "계속 실패해도 1회만" || bad "UNREACHABLE 반복"

echo "▶ n2 가 재부팅돼서 돌아옴 → RESOLVED + NODE_REBOOTED"
boot n2 $B1 75
run
grep -q "RESOLVED \[OK\] NODE_UNREACHABLE: standby(n2) SSH 복구" "$L" && ok "RESOLVED" || bad "RESOLVED 없음"
grep -q "NODE_REBOOTED: standby(n2)" "$L" && ok "다운 중 재부팅도 감지" || bad "재부팅 감지 못함"

echo "▶ 잘못된 출력(boot_id 형식 아님)은 SSH 실패로 취급"
echo "garbage" > "$W/hosts/n1"; run; run
grep -q "NODE_UNREACHABLE: primary(n1)" "$L" && ok "형식 오류 → 실패 처리" || bad "형식 오류 처리"

echo "결과: PASS $pass / FAIL $fail"; [[ $fail -eq 0 ]]
