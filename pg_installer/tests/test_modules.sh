#!/bin/bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 naturalTuna — https://github.com/naturalTuna/pgboxed
# =============================================================
# 외부 모듈(pgmonhub / pgplanwise / pgmover) 받기 / 검증 / 지원 PG 범위 / modules.lock 갱신 테스트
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
mkdir -p "$W/repo" "$W/release" "$W/src/pgmonhub-9.9.9"/{conf,lib,docs,tests} "$W/src/pgplanwise-9.9.9/tests"
( cd "$W/src/pgmonhub-9.9.9"; touch pgmonhub.sh lib/a.sh docs/g.txt tests/t.sh README.md LICENSE CHANGELOG.md manifest.json conf/notify.conf.sample )
( cd "$W/src/pgplanwise-9.9.9"; touch pgplanwise.py README.md LICENSE setup.py tests/t.py )
for n in pgmonhub pgplanwise; do tar -czf "$W/release/$n-9.9.9.tar.gz" -C "$W/src" "$n-9.9.9"; done
S1=$(sha256sum "$W/release/pgmonhub-9.9.9.tar.gz" | cut -d' ' -f1); S2=$(sha256sum "$W/release/pgplanwise-9.9.9.tar.gz" | cut -d' ' -f1)
ZERO=$(printf '0%.0s' {1..64})
good() { printf '# 주석\npgmonhub=9.9.9 sha256=%s\npgplanwise=9.9.9 sha256=%s\n' "$S1" "$S2" > "$W/repo/modules.lock"; }

echo "== 1. 릴리스 받기 =="
good
run 'fn_module_prepare pgmonhub pgmonhub.sh; fn_module_prepare pgplanwise pgplanwise.py
     fn_module_install pgmonhub "$W/b/pgmonhub"; fn_module_install pgplanwise "$W/b/pgplanwise"; fn_module_lock_lines' \
    && ok "받기 + sha256 확인 + 번들 복사" || { bad "정상 경로"; cat "$W/out"; }
[[ "$(head -1 "$W/urls")" == https://github.com/naturalTuna/pgmonhub/releases/download/v9.9.9/pgmonhub-9.9.9.tar.gz ]] && ok "릴리스 주소" || bad "주소: $(head -1 "$W/urls")"
[[ "$(cd "$W/b" && find . -type f | sort | tr '\n' ' ')" == "./pgmonhub/conf/notify.conf.sample ./pgmonhub/lib/a.sh ./pgmonhub/manifest.json ./pgmonhub/pgmonhub.sh ./pgplanwise/README.md ./pgplanwise/pgplanwise.py " ]] \
    && ok "번들에는 실행에 필요한 파일만" || { bad "번들 파일 목록"; ( cd "$W/b"; find . -type f | sort ); }
grep -qx "PGMONHUB=9.9.9" "$W/out" && grep -qx "SHA256_PGPLANWISE=$S2" "$W/out" && ok "BUILD_LOCK 기록" || bad "BUILD_LOCK 기록"

echo "== 2. 중단해야 하는 경우 =="
sed -i "s/$S1/$ZERO/" "$W/repo/modules.lock"
expect_stop "sha256 불일치" "sha256 불일치" 'fn_module_prepare pgmonhub pgmonhub.sh'
expect_stop "SKIP_UPSTREAM_SHA256=1 이어도 불일치면 중단" "sha256 불일치" 'export SKIP_UPSTREAM_SHA256=1; fn_module_prepare pgmonhub pgmonhub.sh'
good; sed -i 's/pgmonhub=9.9.9/pgmonhub=9.9.8/' "$W/repo/modules.lock"
expect_stop "릴리스가 없거나 받기 실패" "다운로드 실패" 'fn_module_prepare pgmonhub pgmonhub.sh'
echo "pgmonhub=9.9.9" > "$W/repo/modules.lock";           expect_stop "modules.lock 에 sha256 없음" "형식이 잘못" 'fn_module_prepare pgmonhub pgmonhub.sh'
echo "pgmonhub=../x sha256=$S1" > "$W/repo/modules.lock"; expect_stop "버전 형식 오류" "버전 형식" 'fn_module_prepare pgmonhub pgmonhub.sh'
rm "$W/repo/modules.lock";                             expect_stop "modules.lock 없음" "modules.lock 이 없습니다" 'fn_module_prepare pgmonhub pgmonhub.sh'

echo "== 3. 로컬 오버라이드 (PGMONHUB_SRC) =="
good; : > "$W/urls"; L="$W/local"; cp -r "$W/src/pgmonhub-9.9.9" "$L"
mkdir -p "$L/.git" "$L/.github" "$L/conf/run" "$L/scripts"; echo "REPO_PASS=secret" > "$L/conf/pgmonhub.conf"; touch "$L/.git/x" "$L/.github/x" "$L/conf/run/c.lock" "$L/scripts/x"
run 'export PGMONHUB_SRC="$W/local"; fn_module_prepare pgmonhub pgmonhub.sh; fn_module_install pgmonhub "$W/l/pgmonhub"; fn_module_lock_lines' && [[ ! -s "$W/urls" ]] \
    && ok "받지 않고 로컬 폴더 사용" || { bad "오버라이드"; cat "$W/out"; }
diff -r "$W/b/pgmonhub" "$W/l/pgmonhub" && ok ".git / 비밀번호(pgmonhub.conf) / 로그는 번들에 안 들어감" || bad "로컬 번들 내용"
[[ -f "$L/conf/pgmonhub.conf" ]] && ok "로컬 원본은 그대로" || bad "원본이 지워짐"
grep -qx "PGMONHUB=local" "$W/out" && ok "BUILD_LOCK 에 local 로 기록" || bad "local 기록"
expect_stop "PGMONHUB_SRC 경로가 틀리면 중단" "pgmonhub.sh 가 없습니다" 'export PGMONHUB_SRC=/nonexistent; fn_module_prepare pgmonhub pgmonhub.sh'

echo "== 4. --lock (BUILD_LOCK 재현) =="
printf 'pgmonhub=1.0.0 sha256=%s\n' "$ZERO" > "$W/repo/modules.lock"
run "LOCK_FILE=x; LOCK[PGMONHUB]=9.9.9; LOCK[SHA256_PGMONHUB]=$S1; fn_module_prepare pgmonhub pgmonhub.sh" && grep -q "pgmonhub 9.9.9: sha256 확인" "$W/out" && ok "BUILD_LOCK 의 버전이 modules.lock 보다 우선" || { bad "lock 우선"; cat "$W/out"; }
expect_stop "local 로 만든 BUILD_LOCK 은 소스 지정 없이는 중단" "로컬 소스로 만든" 'LOCK[PGMONHUB]=local; fn_module_prepare pgmonhub pgmonhub.sh'
good; run 'LOCK_FILE=x; fn_module_prepare pgmonhub pgmonhub.sh' && grep -q "WARN.*예전 BUILD_LOCK" "$W/out" && ok "예전 BUILD_LOCK 은 안내 후 modules.lock 사용" || bad "예전 BUILD_LOCK"

good; run 'LOCK_FILE=x; LOCK[PGMON]=1.2.0; LOCK[PGTUNE]=0.3.1; fn_module_old_lock; fn_module_prepare pgmonhub pgmonhub.sh' && grep -q "WARN.*옛 이름의 도구(pgmon 1.2.0)" "$W/out" && grep -q "pgmonhub 9.9.9: sha256 확인" "$W/out" \
    && ok "옛 이름의 BUILD_LOCK 은 알리고 새 도구로" || { bad "옛 이름 BUILD_LOCK"; cat "$W/out"; }
: > "$W/urls"; ( export PGMON_SRC="$W/local"; run 'fn_module_prepare pgmonhub pgmonhub.sh' ) && [[ ! -s "$W/urls" ]] && ok "옛 환경변수 PGMON_SRC 도 동작" || { bad "PGMON_SRC"; cat "$W/out"; }

echo "== 5. 지원 PG 범위 / 의존성 (manifest.json) =="
M="$W/m"; mkdir -p "$M/pgmonhub" "$M/pgplanwise"
echo '{"requires":{"pg":{"min":15,"max":19},"rpm":[],"extensions":["hypopg","pg_hint_plan"]}}' > "$M/pgmonhub/manifest.json"
st() { run "fn_manifest_pg_status '$M/pgmonhub/manifest.json' $1" && cat "$W/out"; }
[[ "$(st 15) $(st 19)" == "ok|15|19 ok|15|19" ]] && ok "범위 안 (양 끝 포함)" || bad "범위 안"
[[ "$(st 14) $(st 20)" == "no|15|19 no|15|19" ]] && ok "범위 밖 (너무 낮음 / 너무 높음)" || bad "범위 밖"
SETUP="MODULE_DIR[pgmonhub]='$M/pgmonhub'; MODULE_VER[pgmonhub]=1.0.0; MODULE_SHA[pgmonhub]=x; MODULE_DIR[pgplanwise]='$M/pgplanwise'; MODULE_VER[pgplanwise]=1.0.0;"
run "$SETUP fn_module_check_pg pgmonhub 14 || echo SKIPPED; fn_module_lock_lines" && grep -q SKIPPED "$W/out" && grep -q "14 미지원 (지원 15~19)" "$W/out" && ! grep -q '^PGMONHUB=' "$W/out" \
    && ok "미지원이면 알리고 번들 / BUILD_LOCK 에서 제외" || { bad "미지원 제외"; cat "$W/out"; }
run "$SETUP fn_module_check_pg pgplanwise 14; fn_module_lock_lines" && grep -q "기록되지 않은 버전" "$W/out" && grep -q '^PGPLANWISE=' "$W/out" \
    && ok "manifest 없는 예전 버전은 안내 후 포함" || { bad "manifest 없음"; cat "$W/out"; }
run "fn_manifest_exts '$M/pgmonhub/manifest.json'" && [[ "$(tr '\n' ' ' < "$W/out")" == "hypopg pg_hint_plan " ]] && ok "필요한 extension 읽기" || bad "extension"
good; run 'fn_module_available pgmover && echo YES || echo NO' && grep -qx NO "$W/out" && ok "modules.lock 에 없는 모듈은 묻지 않음" || bad "available"

echo "== 6. pgmover =="
P="$W/pgmover"; mkdir -p "$P"/{conf,fdw,sql,test,bench}; touch "$P"/{pgmover.sh,README.txt,manifest.json} "$P"/conf/{pgmover.conf.example,pgmover.conf} "$P/sql/core.sql" "$P/test/t.sh" "$P/bench/b.txt"
printf 'echo "ARGS $*"; [ "$FAKE_AGREE" = y ] || exit 1; mkdir -p "$4"; touch "$4/build.sh"\n' > "$P/fdw/download.sh"
run 'export PGMOVER_SRC="$W/pgmover"; fn_module_prepare pgmover pgmover.sh; fn_module_install pgmover "$W/pb"' \
    && [[ "$(cd "$W/pb" && find . -type f | sort | tr '\n' ' ')" == "./README.txt ./conf/pgmover.conf.example ./fdw/download.sh ./pgmover.sh ./sql/core.sql " ]] \
    && ok "설정 예시만 넣고 접속 정보(pgmover.conf) / 테스트는 제외" || { bad "pgmover 번들"; cat "$W/out"; }
run 'export FAKE_AGREE=y; MODULE_DIR[pgmover]="$W/pgmover"; fn_pgmover_fdw_download 19; test -f "$MODULES_TMP/pgmover_fdw/build.sh"' && grep -q -- '--client 19' "$W/out" && ! grep -q accept "$W/out" \
    && ok "Oracle 파일 받기 (라이선스 동의를 대신 넘기지 않음)" || { bad "fdw 받기"; cat "$W/out"; }
expect_stop "Oracle 라이선스에 동의하지 않으면 중단" "동의하지 않았거나" 'MODULE_DIR[pgmover]="$W/pgmover"; fn_pgmover_fdw_download 23'

echo "== 7. modules.lock 자동 갱신 (scripts/update_modules_lock.sh) =="
R="$W/rel"; mkdir -p "$R"
cat > "$W/fetch.sh" <<'S'
#!/bin/bash
case "$1" in */releases/latest) n=${1%/releases/latest}; cp "$R/${n##*/}.json" "$2" ;; *) cp "$R/${1##*/}" "$2" ;; esac 2>/dev/null
S
chmod +x "$W/fetch.sh"
rel() {   # $1=이름 $2=버전 [$3=noasset]
    local f="$1-$2.tar.gz"; echo "$1 $2" > "$R/$f"; ( cd "$R" && sha256sum "$f" > "$f.sha256" )
    if [[ "${3:-}" == noasset ]]; then echo "{\"tag_name\":\"v$2\",\"assets\":[]}"
    else echo "{\"tag_name\":\"v$2\",\"assets\":[{\"name\":\"$f\"},{\"name\":\"$f.sha256\"}]}"; fi > "$R/$1.json"
}
sha() { cut -d' ' -f1 "$R/$1.sha256"; }
upd() { R="$R" FETCH_CMD="$W/fetch.sh" MODULES_LOCK_PATH="$W/u.lock" bash "$ROOT/scripts/update_modules_lock.sh" > "$W/u.out" 2> "$W/u.err"; }
rel pgmonhub 1.2.0; rel pgplanwise 0.3.0; rel pgmover 1.0.0 noasset
printf '# 주석\npgmonhub=1.1.0 sha256=%s\npgplanwise=0.3.0 sha256=%s\n' "$ZERO" "$(sha pgplanwise-0.3.0.tar.gz)" > "$W/u.lock"
upd && [[ "$(cat "$W/u.out")" == "pgmonhub 1.1.0 → 1.2.0" ]] && grep -qx "pgmonhub=1.2.0 sha256=$(sha pgmonhub-1.2.0.tar.gz)" "$W/u.lock" && grep -qx '# 주석' "$W/u.lock" \
    && ok "새 버전만 바꾸고 나머지 줄은 그대로" || { bad "갱신"; cat "$W/u.out" "$W/u.err"; }
grep -q '^pgmover=' "$W/u.lock" && bad "파일 없는 릴리스를 추가함" || ok "tarball 이 없는 릴리스는 건너뜀"
rel pgmover 1.1.0; upd && grep -qx "pgmover=1.1.0 sha256=$(sha pgmover-1.1.0.tar.gz)" "$W/u.lock" && ok "없던 도구는 첫 릴리스 때 추가" || bad "추가"
cp "$W/u.lock" "$W/u.bak"; upd && [[ ! -s "$W/u.out" ]] && cmp -s "$W/u.lock" "$W/u.bak" && ok "바뀐 게 없으면 아무것도 안 함" || bad "변경 없음"
rel pgmonhub 1.1.9; upd && cmp -s "$W/u.lock" "$W/u.bak" && ok "낮은 버전으로는 안 바꿈" || bad "다운그레이드"
rel pgmonhub 1.2.0; echo x >> "$R/pgmonhub-1.2.0.tar.gz"; upd && bad "sha256 불일치를 통과시킴" || { grep -q "이 다름" "$W/u.err" && ok "tarball 과 .sha256 이 다르면 중단" || bad "불일치 문구"; }
( cd "$R" && sha256sum pgmonhub-1.2.0.tar.gz > pgmonhub-1.2.0.tar.gz.sha256 ); upd && bad "바뀐 릴리스를 통과시킴" || { grep -q "파일이 바뀜" "$W/u.err" && cmp -s "$W/u.lock" "$W/u.bak" && ok "같은 버전의 파일이 바뀌면 중단" || bad "교체 감지"; }

if [[ "${1:-}" == --online ]]; then
    echo "== 8. 실제 릴리스 =="
    cp "$ROOT/modules.lock" "$W/repo/modules.lock"; export REAL=1
    run 'fn_module_prepare pgmonhub pgmonhub.sh; fn_module_prepare pgplanwise pgplanwise.py; if fn_module_available pgmover; then fn_module_prepare pgmover pgmover.sh; fi' && ok "modules.lock 의 릴리스 받기 + sha256" || bad "실제 릴리스"
    grep -E '확인|ERROR' "$W/out"
fi
echo; echo "결과: PASS $pass / FAIL $fail"; [[ $fail -eq 0 ]]
