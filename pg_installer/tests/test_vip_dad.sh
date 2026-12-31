#!/bin/bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 naturalTuna — https://github.com/naturalTuna/pg_project
# shellcheck disable=SC2034,SC2329  # lib/vip.sh 가 읽는 입력 변수를 테스트에서 채움 / trap 으로 부르는 함수
# vip_check.sh VIP 중복(다른 MAC) 감지 + vip_watch 마커 전달 테스트
#   네트워크 네임스페이스로 같은 L2 에 노드 2대(A=primary, B=standby) + 감시 서버(루트 ns)를 만들고
#   가짜 Patroni REST(/primary, /cluster)로 리더 상태를 바꿔가며 생성된 vip_check.sh / vip_watch.sh 를 실제 실행.
#   필요: root (ip netns), iproute2, iputils arping, python3, curl
#   사용: sudo bash tests/test_vip_dad.sh
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
[[ $(id -u) -eq 0 ]] || { echo "root 로 실행 (ip netns 필요)"; exit 2; }
arping -V 2>&1 | grep -qi iputils || { echo "iputils arping 필요"; exit 2; }
W=$(mktemp -d); pass=0; fail=0
ok()  { echo "  [PASS] $1"; pass=$((pass+1)); }
bad() { echo "  [FAIL] $1"; fail=$((fail+1)); }
VIP=10.77.0.100; IPA=10.77.0.1; IPB=10.77.0.2
cleanup() {
    pkill -f "$W/rest.py" 2>/dev/null
    ip netns del tvA 2>/dev/null; ip netns del tvB 2>/dev/null; ip link del tvbr 2>/dev/null
    rm -rf "$W"
}
trap cleanup EXIT
cleanup 2>/dev/null; W=$(mktemp -d)

# ── 네트워크: 브리지(루트 ns 10.77.0.254) + 노드 ns 2개 ──
ip link add tvbr type bridge && ip addr add 10.77.0.254/24 dev tvbr && ip link set tvbr up
for n in A B; do
    ip netns add "tv$n"
    ip link add "tv${n}h" type veth peer name eth0 netns "tv$n"
    ip link set "tv${n}h" master tvbr up
    ip -n "tv$n" link set lo up; ip -n "tv$n" link set eth0 up
done
ip -n tvA addr add $IPA/24 dev eth0; ip -n tvB addr add $IPB/24 dev eth0
MACB=$(ip netns exec tvB cat /sys/class/net/eth0/address)

# ── 가짜 Patroni REST ──
cat > "$W/rest.py" <<'PY'
import sys, time, http.server
ip, d = sys.argv[1], sys.argv[2]
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        code = open(d + "/code").read().strip()
        if code == "hang":
            time.sleep(6); return
        if self.path.startswith("/cluster"):
            body = open(sys.argv[3]).read().encode(); c = 200
        else:
            body = b"{}"; c = int(code)
        self.send_response(c); self.send_header("Content-Length", str(len(body))); self.end_headers()
        self.wfile.write(body)
    def log_message(self, *a): pass
http.server.ThreadingHTTPServer((ip, 8008), H).serve_forever()
PY
echo '{"members":[{"name":"primary","api_url":"http://10.77.0.1:8008/patroni"},{"name":"standby","api_url":"http://10.77.0.2:8008/patroni"}]}' > "$W/cluster.json"
for n in A B; do mkdir -p "$W/$n"; echo 503 > "$W/$n/code"; done
ip netns exec tvA python3 "$W/rest.py" $IPA "$W/A" "$W/cluster.json" &
ip netns exec tvB python3 "$W/rest.py" $IPB "$W/B" "$W/cluster.json" &
sleep 1

# ── 설치 lib 로 vip_check.sh 생성 ──
gen() {   # gen <노드이름> <ip> <디렉토리>
    ( CLUSTER_NAME=tc HA_VIP=$VIP HA_VIP_PREFIX=24 HA_VIP_IFACE="" LOG_PATH="$3"
      # shellcheck source=../lib/vip.sh
      source "$HERE/lib/vip.sh"
      { echo '#!/bin/bash'; _vip_conf "$1" "$2" "$2"; _vip_common_body; _vip_check_body; } > "$3/vip_check.sh" )
}
gen primary $IPA "$W/A"; gen standby $IPB "$W/B"
code()   { echo "$2" > "$W/$1/code"; }
has()    { ip -n "tv$1" -o -4 addr show | grep -q "inet $VIP/"; }
add()    { ip -n "tv$1" addr add $VIP/24 dev eth0 2>/dev/null; }
del()    { ip -n "tv$1" addr del $VIP/24 dev eth0 2>/dev/null; }
check()  { ip netns exec "tv$1" bash "$W/$1/vip_check.sh" --once; }
reset_state() { rm -f "$W"/A/.pgvip_* "$W"/B/.pgvip_* "$W"/A/vip.log "$W"/B/vip.log; del A; del B; }

echo "▶ 1. 리더 A 단독 보유 → 중복 없음, 유지"
reset_state; code A 200; code B 503; add A
check A; has A && ok "A VIP 유지" || bad "A VIP 사라짐"
[[ ! -f "$W/A/.pgvip_tc.conflict" ]] && ok "자기 MAC 은 중복으로 안 봄 (마커 없음)" || bad "오탐: $(cat "$W/A/.pgvip_tc.conflict")"
[[ ! -f "$W/A/.pgvip_tc.daderr" ]] && ok "arping -D 정상 실행 (확인 불가 아님)" || bad "arping 확인 불가: $(cat "$W/A/vip.log")"

echo "▶ 2. 리더 A + 리더 아닌 B 도 VIP 보유 (깨어난 구 Primary)"
reset_state; code A 200; code B 503; add A; add B
check A
has A && ok "A(리더, 피어 전부 503) VIP 유지" || bad "A 가 VIP 내려놓음"
grep -q "VIP_CONFLICT" "$W/A/vip.log" && ok "A vip.log 에 VIP_CONFLICT 알림" || bad "A 알림 없음"
grep -qi "$MACB" "$W/A/.pgvip_tc.conflict" 2>/dev/null && ok "마커에 상대(B) MAC 기록" || bad "마커 MAC: $(cat "$W/A/.pgvip_tc.conflict" 2>/dev/null)"
check B; has B && bad "B 가 VIP 유지" || ok "B(503) 즉시 제거 (기존 로직)"
check A; grep -q "VIP_CONFLICT 계속" "$W/A/vip.log" && bad "해소됐는데 계속 알림" || ok "중복 해소 후 추가 알림 없음"

echo "▶ 3. 같은 중복이 계속되면 알림은 10분 간격"
reset_state; code A 200; code B 503; add A; add B
check A; check A
[[ $(grep -c "ALERT \[CRIT\] VIP_CONFLICT" "$W/A/vip.log") -eq 1 ]] && ok "알림 1회 + 이후 '계속' 로그" || bad "알림 $(grep -c 'ALERT' "$W/A/vip.log")회"

echo "▶ 4. 둘 다 200 (리더 확정 불가) + 둘 다 VIP → 즉시 제거"
reset_state; code A 200; code B 200; add A; add B
check A
has A && bad "A 가 VIP 유지" || ok "A VIP 제거 (확정 불가 → 안전 쪽)"
grep -q "리더 확정 불가" "$W/A/vip.log" && ok "사유 로그" || bad "사유 로그 없음"

echo "▶ 5. REST 무응답 + 다른 MAC 응답 → 1회째에 바로 제거"
reset_state; code A hang; code B 200; add A; add B
check A
has A && bad "A 유지 (2회 기다림)" || ok "A 1회째 즉시 제거"
grep -q "REST 무응답 + VIP 중복" "$W/A/vip.log" && ok "사유 로그" || bad "사유 로그 없음"

echo "▶ 6. REST 무응답 + 중복 없음 → 기존대로 2회째에 제거"
reset_state; code A hang; add A
check A; has A && ok "1회째 유지" || bad "1회째 제거"
check A; has A && bad "2회째에도 유지" || ok "2회째 제거"

echo "▶ 7. 리더 A 에 VIP 없음 + B 가 200 으로 VIP 보유 → 추가 보류"
reset_state; code A 200; code B 200; add B
s=$(date +%s); check A; e=$(( $(date +%s) - s ))
has A && bad "A 가 VIP 추가 (중복)" || ok "A 추가 보류"
[[ $e -ge 5 ]] && ok "보류 후 5초 뒤 재확인 (${e}s)" || bad "재확인 안 함 (${e}s)"

echo "▶ 8. 7 에서 B 가 내려놓으면(503 + VIP 제거) A 가 가져감"
code B 503; del B; check A
has A && ok "A VIP 추가" || bad "A 추가 안 함"

echo "▶ 9. 리더 A 에 VIP 없음 + 리더 아닌 B 가 보유 → A 추가 + GARP"
reset_state; code A 200; code B 503; add B
check A; has A && ok "A 추가 (피어 전부 503)" || bad "A 추가 안 함"

echo "▶ 10. VIP_DAD=n 이면 중복 감지 안 함 (기존 동작)"
reset_state; sed -i 's/^VIP_DAD="y"/VIP_DAD="n"/' "$W/A/vip_check.sh"
code A 200; code B 200; add A; add B
check A; has A && ok "VIP_DAD=n → 유지" || bad "VIP_DAD=n 인데 제거"
sed -i 's/^VIP_DAD="n"/VIP_DAD="y"/' "$W/A/vip_check.sh"

echo "▶ 11. vip_watch: 노드 마커를 읽어 VIP_CONFLICT 알림 (1회만)"
reset_state; code A 200; code B 503; add A; add B; check A
mkdir -p "$W/watch" "$W/bin"
# ssh 대역: 호스트 IP → 해당 netns 에서 명령 실행
cat > "$W/bin/ssh" <<EOF
#!/bin/bash
while [[ \$# -gt 0 ]]; do case "\$1" in -o|-p) shift 2 ;; -*) shift ;; *) break ;; esac; done
h="\$1"; shift
case "\$h" in $IPA) ns=tvA; d=A ;; $IPB) ns=tvB; d=B ;; *) exit 255 ;; esac
c="\$*"; c="\${c//\/NODELOG/$W/\$d}"     # 노드마다 다른 LOG_PATH 흉내 (netns 는 파일시스템을 공유)
exec ip netns exec "\$ns" bash -c "\$c"
EOF
chmod +x "$W/bin/ssh"
( CLUSTER_NAME=tc HA_VIP=$VIP LOG_PATH="$W/A" ENGINE_PATH="$W/eng" HA_PRIMARY_HOST=$IPA HA_PRIMARY_IP=$IPA \
  HA_STANDBY_HOST=$IPB HA_STANDBY_IP=$IPB HA_SSH_PORT=22 HOME_DIR="$W/home"
  source "$HERE/lib/vip.sh"
  { echo '#!/bin/bash'; echo "CLUSTER_NAME=tc"; echo "VIP=$VIP"
    echo "NODES=(\"primary|$IPA|$IPA\" \"standby|$IPB|$IPB\")"; echo 'PATRONI_API_PORT="8008"'
    echo "NODE_CHECK=$W/none"; echo 'NODE_CONFLICT="/NODELOG/.pgvip_tc.conflict"'
    echo 'SSH_OPTS=""'; echo "WATCH_HOME=\"$W/watch\""; echo 'VIP_PING="n"'; echo 'PGMON_HOME=""'
    _vip_watch_body; } > "$W/watch/vip_watch.sh" )
# 감시 스크립트는 cron 용으로 시스템 경로를 PATH 맨 앞에 둔다 → 진짜 ssh 가 깔린 서버에서도 대역이 먼저 잡히게 함
sed -i "s|^export PATH=\"|export PATH=\"$W/bin:|" "$W/watch/vip_watch.sh"
grep -q "^export PATH=\"$W/bin:" "$W/watch/vip_watch.sh" || { bad "ssh 대역 준비"; }
PATH="$W/bin:$PATH" bash "$W/watch/vip_watch.sh" --once >/dev/null
grep -q "ALERT FIRED \[CRIT\] VIP_CONFLICT: primary($IPA)" "$W/watch/vip_watch.log" && ok "vip_watch 가 노드 마커로 알림" || { bad "vip_watch 알림 없음"; cat "$W/watch/vip_watch.log" 2>/dev/null; }
PATH="$W/bin:$PATH" bash "$W/watch/vip_watch.sh" --once >/dev/null
[[ $(grep -c "VIP_CONFLICT" "$W/watch/vip_watch.log") -eq 1 ]] && ok "같은 마커는 다시 알리지 않음" || bad "중복 알림"

echo "결과: PASS $pass / FAIL $fail"; [[ $fail -eq 0 ]]
