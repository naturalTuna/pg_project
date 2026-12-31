#!/bin/bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 naturalTuna — https://github.com/naturalTuna/pg_project
# =============================================================
# 외부 모듈(pgmon / pgtune) 받기 / 검증 / 오버라이드 테스트 (modules.sh)
#   사용: bash pg_installer/tests/test_modules.sh            네트워크 불필요 (가짜 릴리스)
#         bash pg_installer/tests/test_modules.sh --online   modules.lock 의 실제 릴리스도 받아서 확인
# =============================================================
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
pass=0; fail=0; ok(){ echo "  [PASS] $1"; pass=$((pass+1)); }; bad(){ echo "  [FAIL] $1"; fail=$((fail+1)); }

# pg_download.sh 와 같은 조건(set -e)의 새 셸에서 실행.  run '<bash 코드>' → $W/out, 종료 코드
run() {
    ( cd "$W" && ROOT="$ROOT" W="$W" bash -c '
        set -e
        SCRIPT_DIR="$W/repo"; LOCK_FILE=""; declare -A LOCK=()
        info(){ echo "INFO $*"; }; warn(){ echo "WARN $*"; }; error(){ echo -e "ERROR $*"; exit 1; }
        fn_sha256() { sha256sum "$1" | awk "{print \$1}"; }
        source "$ROOT/modules.sh"
        [[ -n "${REAL:-}" ]] || fn_module_download() { echo "$1" >> "$W/urls"; cp "$W/release/${1##*/}" "$2" 2>/dev/null; }
        '"$1" ) > "$W/out" 2>&1
}
expect_stop() {   # $1=설명 $2=나와야 하는 문구 $3=코드
    if run "$3; echo REACHED"; then bad "$1: 중단되지 않음"; cat "$W/out"
    elif grep -q REACHED "$W/out" || ! grep -q "$2" "$W/out"; then bad "$1"; cat "$W/out"
    else ok "$1"; fi
}

# 가짜 릴리스
mkdir -p "$W/repo" "$W/release" "$W/src/pgmon-9.9.9"/{conf,lib,docs,tests} "$W/src/pgtune-9.9.9/tests"
( cd "$W/src/pgmon-9.9.9"; touch pgmon.sh lib/a.sh docs/g.txt tests/t.sh README.md LICENSE CHANGELOG.md manifest.json conf/notify.conf.sample )
( cd "$W/src/pgtune-9.9.9"; touch pgtune.py README.md LICENSE setup.py tests/t.py )
for n in pgmon pgtune; do tar -czf "$W/release/$n-9.9.9.tar.gz" -C "$W/src" "$n-9.9.9"; done
S1=$(sha256sum "$W/release/pgmon-9.9.9.tar.gz" | cut -d' ' -f1); S2=$(sha256sum "$W/release/pgtune-9.9.9.tar.gz" | cut -d' ' -f1)
ZERO=$(printf '0%.0s' {1..64})
good() { printf '# 주석\npgmon=9.9.9 sha256=%s\npgtune=9.9.9 sha256=%s\n' "$S1" "$S2" > "$W/repo/modules.lock"; }

echo "== 1. 릴리스 받기 =="
good
run 'fn_module_prepare pgmon pgmon.sh; fn_module_prepare pgtune pgtune.py
     fn_module_install pgmon "$W/b/pgmon"; fn_module_install pgtune "$W/b/pg_tune"; fn_module_lock_lines' \
    && ok "받기 + sha256 확인 + 번들 복사" || { bad "정상 경로"; cat "$W/out"; }
[[ "$(head -1 "$W/urls")" == https://github.com/naturalTuna/pgmon/releases/download/v9.9.9/pgmon-9.9.9.tar.gz ]] && ok "릴리스 주소" || bad "주소: $(head -1 "$W/urls")"
[[ "$(cd "$W/b" && find . -type f | sort | tr '\n' ' ')" == "./pg_tune/README.md ./pg_tune/pgtune.py ./pgmon/conf/notify.conf.sample ./pgmon/lib/a.sh ./pgmon/pgmon.sh ./pgmon/tests/t.sh " ]] \
    && ok "번들에는 실행에 필요한 파일만" || { bad "번들 파일 목록"; ( cd "$W/b"; find . -type f | sort ); }
grep -qx "PGMON=9.9.9" "$W/out" && grep -qx "SHA256_PGTUNE=$S2" "$W/out" && ok "BUILD_LOCK 기록" || bad "BUILD_LOCK 기록"

echo "== 2. 중단해야 하는 경우 =="
sed -i "s/$S1/$ZERO/" "$W/repo/modules.lock"
expect_stop "sha256 불일치" "sha256 불일치" 'fn_module_prepare pgmon pgmon.sh'
expect_stop "SKIP_UPSTREAM_SHA256=1 이어도 불일치면 중단" "sha256 불일치" 'export SKIP_UPSTREAM_SHA256=1; fn_module_prepare pgmon pgmon.sh'
good; sed -i 's/pgmon=9.9.9/pgmon=9.9.8/' "$W/repo/modules.lock"
expect_stop "릴리스가 없거나 받기 실패" "다운로드 실패" 'fn_module_prepare pgmon pgmon.sh'
echo "pgmon=9.9.9" > "$W/repo/modules.lock";           expect_stop "modules.lock 에 sha256 없음" "형식이 잘못" 'fn_module_prepare pgmon pgmon.sh'
echo "pgmon=../x sha256=$S1" > "$W/repo/modules.lock"; expect_stop "버전 형식 오류" "버전 형식" 'fn_module_prepare pgmon pgmon.sh'
rm "$W/repo/modules.lock";                             expect_stop "modules.lock 없음" "modules.lock 이 없습니다" 'fn_module_prepare pgmon pgmon.sh'

echo "== 3. 로컬 오버라이드 (PGMON_SRC) =="
good; : > "$W/urls"; L="$W/local"; cp -r "$W/src/pgmon-9.9.9" "$L"
mkdir -p "$L/.git" "$L/.github" "$L/conf/run" "$L/scripts"; echo "REPO_PASS=secret" > "$L/conf/pgmon.conf"; touch "$L/.git/x" "$L/.github/x" "$L/conf/run/c.lock" "$L/scripts/x"
run 'export PGMON_SRC="$W/local"; fn_module_prepare pgmon pgmon.sh; fn_module_install pgmon "$W/l/pgmon"; fn_module_lock_lines' && [[ ! -s "$W/urls" ]] \
    && ok "받지 않고 로컬 폴더 사용" || { bad "오버라이드"; cat "$W/out"; }
diff -r "$W/b/pgmon" "$W/l/pgmon" && ok ".git / 비밀번호(pgmon.conf) / 로그는 번들에 안 들어감" || bad "로컬 번들 내용"
[[ -f "$L/conf/pgmon.conf" ]] && ok "로컬 원본은 그대로" || bad "원본이 지워짐"
grep -qx "PGMON=local" "$W/out" && ok "BUILD_LOCK 에 local 로 기록" || bad "local 기록"
expect_stop "PGMON_SRC 경로가 틀리면 중단" "pgmon.sh 가 없습니다" 'export PGMON_SRC=/nonexistent; fn_module_prepare pgmon pgmon.sh'

echo "== 4. --lock (BUILD_LOCK 재현) =="
printf 'pgmon=1.0.0 sha256=%s\n' "$ZERO" > "$W/repo/modules.lock"
run "LOCK_FILE=x; LOCK[PGMON]=9.9.9; LOCK[SHA256_PGMON]=$S1; fn_module_prepare pgmon pgmon.sh" && grep -q "pgmon 9.9.9: sha256 확인" "$W/out" && ok "BUILD_LOCK 의 버전이 modules.lock 보다 우선" || { bad "lock 우선"; cat "$W/out"; }
expect_stop "local 로 만든 BUILD_LOCK 은 소스 지정 없이는 중단" "로컬 소스로 만든" 'LOCK[PGMON]=local; fn_module_prepare pgmon pgmon.sh'
good; run 'LOCK_FILE=x; fn_module_prepare pgmon pgmon.sh' && grep -q "WARN.*예전 BUILD_LOCK" "$W/out" && ok "예전 BUILD_LOCK 은 안내 후 modules.lock 사용" || bad "예전 BUILD_LOCK"

if [[ "${1:-}" == --online ]]; then
    echo "== 5. 실제 릴리스 =="
    cp "$ROOT/modules.lock" "$W/repo/modules.lock"; export REAL=1
    run 'fn_module_prepare pgmon pgmon.sh; fn_module_prepare pgtune pgtune.py' && ok "modules.lock 의 릴리스 받기 + sha256" || bad "실제 릴리스"
    grep -E '확인|ERROR' "$W/out"
fi
echo; echo "결과: PASS $pass / FAIL $fail"; [[ $fail -eq 0 ]]
