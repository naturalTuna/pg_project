# pgboxed — 폐쇄망 PostgreSQL 설치 · HA · 백업 · 모니터링 · 튜닝

> 2027-01 에 이름을 바꿨습니다: pg_project → **pgboxed**, pgmon → pgmonhub, pgtune → pgplanwise, pgmig → pgmover.
> 이미 설치한 서버는 그대로 쓸 수 있습니다. 설치 기록 폴더(`~/.pg_project`)와 저장소 DB 이름(`pgmon`)은 바뀌지 않았습니다.

인터넷이 되는 서버에서 설치에 필요한 모든 것(소스, 의존 rpm, extension, HA 패키지, 모니터링/튜닝 툴)을
`postgresql/` 한 디렉토리로 모으고, 폐쇄망 서버로 옮겨서
**소스 빌드 → initdb → 튜닝 → 백업 → (HA) Patroni 구성**까지 스크립트 한 번으로 설치합니다.

| | |
|---|---|
| 대상 OS | RHEL 계열 8/9 (Rocky, Alma), x86_64 |
| 대상 PostgreSQL | 15 ~ 19 (CI 로 확인하는 범위, `pg_installer/manifest.json`) |
| 설치 모드 | `single` (1대) / `ha` (etcd 서버 + Primary + Standby, Patroni) |
| 백업 | `basebackup` (pg_basebackup + 아카이브) / `pgbackrest` (HA 는 etcd 서버가 저장소) |
| 운영 도구 | [**pgmonhub**](https://github.com/naturalTuna/pgmonhub) (터미널 모니터링 + 알림) · [**pgplanwise**](https://github.com/naturalTuna/pgplanwise) (규칙 기반 쿼리 튜너) · [**pgmover**](https://github.com/naturalTuna/pgmover) (Oracle → PG 이관, 선택) — 별도 레포, 릴리스를 받아 번들에 포함 |
| 문서 | 아래 [문서](#문서) |

## 문서

| 문서 | 내용 |
|---|---|
| [설치가이드](docs/설치가이드.txt) ([PDF](docs/설치가이드.pdf)) | 사전 준비, 다운로드, 반입, single / HA 설치, 무인 설치, 확인, 테스트, 문제 해결, 삭제 |
| [운영가이드](docs/운영가이드.txt) ([PDF](docs/운영가이드.pdf)) | 일상 점검, Patroni, VIP, 백업 / 복구, 장애 대응, 정기 작업 |
| [아키텍처 가이드](docs/아키텍처_가이드.pdf) ([HTML](docs/아키텍처_가이드.html)) | 그림으로 보는 구성, failover, 장애 유형별 동작 |
| [docs/comparison.md](docs/comparison.md) | Pigsty, Autobase, 직접 구성과 비교 |
| [docs/ai-guide.md](docs/ai-guide.md) | **생성형 AI 에 첨부하는 안내서**. 이 파일을 주고 설치와 운영을 물어보세요 |
| 도구별 | [pgmonhub](https://github.com/naturalTuna/pgmonhub) · [pgplanwise](https://github.com/naturalTuna/pgplanwise) · [pgmover](https://github.com/naturalTuna/pgmover) 의 README 와 `docs/` |

---

## 한눈에 보기

```mermaid
flowchart LR
    subgraph NET["인터넷 서버 (설치 서버와 같은 OS)"]
        D["bash pg_download.sh"] --> P["postgresql/<br/>PG 소스 · rpm · extension<br/>pgBackRest · etcd · Patroni<br/>pgmonhub · pgplanwise"]
    end
    P -->|"postgresql.tar.gz 반입"| I
    subgraph AIR["폐쇄망"]
        I["bash postgresql_install.sh"] --> S["single<br/>DB 서버 1대"]
        I --> H["ha<br/>etcd 서버에서 실행 →<br/>Primary / Standby 배포"]
        H --> A["add_node.sh<br/>3-node / DR"]
        H --> T["ha_test.sh<br/>동작 테스트 리포트"]
        S & H --> M["pgmonhub · pgplanwise"]
    end
```

### HA 구성

```mermaid
flowchart LR
    APP["앱 / 클라이언트"] -->|"VIP:5432"| PRI
    PRI["<b>Primary</b><br/>PostgreSQL · Patroni :8008<br/>VIP 스크립트 · softdog"]
    SBY["<b>Standby</b><br/>PostgreSQL · Patroni :8008<br/>VIP 스크립트 · softdog"]
    ETCD["<b>etcd 서버</b><br/>etcd :2379 · vip_watch<br/>pgBackRest 저장소 · pgmonhub"]
    PRI -->|"스트리밍 복제"| SBY
    PRI -.->|"leader key (ttl 30초)<br/>archive-push"| ETCD
    SBY -.->|"leader key"| ETCD
```

- Primary 가 죽으면 ttl(30초) 후 Standby 가 승격하고 VIP 가 따라옵니다 (약 30~40초).
- split-brain / 유실 방지: **watchdog**(멈춘 노드 리부트) · **failsafe_mode**(etcd 전체 장애에도 Primary 유지) · **synchronous_mode**(선택, 유실 0).
- 3-node etcd 를 고르면 DB 노드에도 etcd 가 올라가 etcd 서버 1대 장애에 영향이 없습니다.

그림으로 자세히: **[docs/아키텍처_가이드.pdf](docs/아키텍처_가이드.pdf)** (전체 흐름, HA 설치 단계, failover 시퀀스, 장애 유형별 동작, VIP 3중 관리, 백업 비교, pgmonhub / pgplanwise 구조, 포트 · 디렉토리)

---

## 빠른 시작

### 1) 패키지 받기 — 인터넷 서버

```bash
git clone https://github.com/naturalTuna/pgboxed.git && cd pgboxed
bash pg_download.sh                          # PG 버전 / single·ha / pgmonhub · pgmover 여부 질문
bash pg_download.sh --verify                 # (선택) 이 서버에서 시험 빌드까지 (설치 아님, 임시 경로에 빌드 후 삭제)
bash pg_download.sh --lock BUILD_LOCK.txt    # (선택) 예전과 같은 구성으로 다시 받기
tar -czf postgresql.tar.gz postgresql/
```

`pg_download.sh` 는 패키징만 하므로 root 로 돌려도 됩니다 (`--verify` 는 빌드용 -devel 을 dnf 로 설치).

### 2) 설치 — 폐쇄망 서버 (실행 계정, sudo NOPASSWD)

설치 / 노드 추가 / 테스트 / 삭제 스크립트는 **root 로 실행하면 안내만 출력하고 멈춥니다.** root 로 계정·sudo·최상위 디렉토리만 준비하고 그 계정으로 실행하세요 ([설치가이드 3장](docs/설치가이드.txt)).

```bash
tar -xzf postgresql.tar.gz && cd postgresql
bash postgresql_install.sh                   # 1) single  /  2) ha (etcd 서버에서)
bash postgresql_install.sh -c install.conf -y   # 응답 파일로 무인 설치
```

질문 순서: 모드 → (HA: 클러스터 / 노드 / etcd 구성 / VIP / watchdog · failsafe · sync) → 포트 · 경로 · Locale
→ **백업 선택 (pgbackrest / basebackup)** → Archive → Backup

HA 사전 조건(SSH 키, sudo, /etc/hosts, 포트)은 pre-flight 가 점검하고 조치 방법을 알려줍니다 → [설치가이드 3장](docs/설치가이드.txt)

삭제: `bash uninstall.sh` (미리보기) → `bash uninstall.sh --execute [--purge-data] [--purge-backup]` — single 은 그 서버, HA 는 etcd 서버에서 → [설치가이드 12장](docs/설치가이드.txt)

### 3) 확인 / 테스트

```bash
patronictl -c /postgres/app/etc/patroni/patroni.yml list   # (HA) Leader 1, Replica streaming
bash ~/pgvip/vip_watch.sh --once                            # (HA, etcd 서버) 리더 / VIP 위치
pgbackrest --stanza=<stanza> info                           # (pgBackRest) 백업 상태
bash ha_test.sh                                             # (HA) switchover / failover / VIP / etcd 정지 테스트 → 리포트
```

### 4) 모니터링 · 튜닝

```bash
bash postgresql_install.sh        # etcd 서버(또는 모니터링 서버)에 single 로 pgmonhub 저장소 DB
bash monitoring/pgmonhub/pgmonhub.sh    # 최초 실행 시 저장소 초기화 + 대상 DB 등록
bash monitoring/pgmonhub/pgmonhub_ctl.sh cron-install   # 재부팅 자동 시작 + watchdog
bash monitoring/pgmonhub/pgmonhub_check.sh              # 수집 정상 여부 리포트
bash monitoring/pgmonhub/pgmonhub_ctl.sh server-setup && bash monitoring/pgmonhub/pgmonhub_ctl.sh server-start   # (선택) 웹 화면 https://<서버>:8443
```

예전 번들(`monitoring/pgmon`)을 쓰고 있었다면 새로 설치하지 말고 `pgmonhub_ctl.sh upgrade --from <옛 경로>` 로 올립니다 (설정과 수집 데이터 유지).

pgmonhub `3) Statement` 에서 `t` → 번호를 고르면 pgplanwise 가 바로 튜닝합니다.

---

## 기능 요약

| 영역 | 내용 | 자세히 |
|---|---|---|
| 패키징 | 받은 PG 소스의 `configure` 를 읽어 지원 기능(lz4/zstd/uuid/systemd/io_uring)만 켜고 그에 맞는 -devel rpm 만 받음. extension 은 GitHub 최신 정식 태그(메이저 전용 태그 자동). `BUILD_LOCK.txt` 로 재현, `--verify` 로 시험 빌드 | 설치가이드 4 |
| 설치 | 소스 빌드 + contrib + extension(PGXS), CPU/MEM 기준 `postgresql.conf`, data-checksums, `pg_stat_statements` 기본, `~/.postgresrc` | 설치가이드 6·7 |
| HA | etcd(1/3-node) + Patroni, REST 로 Leader/Replica 확인하며 단계 진행, archive 설정을 DCS 에 넣어 첫 기동부터 아카이브 | 아키텍처 4~6 |
| 안전장치 | watchdog(softdog) / failsafe_mode / synchronous_mode / ttl(`HA_TTL`, 불안정한 VM 은 45~60) 을 설치 때 선택 | 아키텍처 7, 운영가이드 5 |
| VIP | Patroni callback(즉시) + vip_check(20초 보정, `arping -D` 로 VIP 중복 MAC 감지 → 즉시 정리 + 알림) + vip_watch(etcd 서버 감시·알림). systemd timer 로 주기 단축 가능 | 아키텍처 8, 운영가이드 4 |
| 재부팅 알림 | etcd 서버 `node_watch.sh` — 노드 boot_id 변화로 재부팅 감지(`NODE_REBOOTED`, 직전 역할·watchdog 힌트) | 운영가이드 5-5 |
| pgbouncer | 항상 포함, 기본 비활성(`PGBOUNCER_USE=n`). 켜면 scram auth_query 설정 생성 + VIP:6432 + 서비스 enable (`pgbouncer_setup.sh enable/disable/status`) | 운영가이드 12 |
| 백업 | basebackup: 백업 + WAL 정리 + `pitr_restore.sh` / pgBackRest: full·diff·보관 정책·`pgbr_restore.sh`, HA 저장소 = etcd 서버 | 아키텍처 9, 운영가이드 6 |
| 노드 추가 | `add_node.sh` — A) 3-node (failover 후보 선택) / B) DR standby cluster | 운영가이드 5-4 |
| 테스트 | `ha_test.sh` T0~T7 자동 + 리포트, `pgmonhub_check.sh` C1~C7 | 설치가이드 10 |
| 삭제 | `uninstall.sh` — 기본 `--dry-run`, `--execute` / `--purge-data` / `--purge-backup`(이름 확인). single 은 그 서버, HA 는 etcd 서버에서 전체 (Replica 먼저 정지, 정지 확인 후 삭제) | 설치가이드 12 |
| pgmonhub | 터미널 화면 + 웹 화면(HTTPS 8443, 클러스터별 권한). 대시보드 · 세션 · Statement · Vacuum · Object · Alert · Report · 복제. collector 상주(root 불필요), 알림 log/command/webhook | [pgmonhub 가이드](https://github.com/naturalTuna/pgmonhub/blob/main/docs/pgmonhub_가이드.txt) |
| pgplanwise | 규칙으로 쿼리 진단 → hypopg / pg_hint_plan 으로 검증 → 추천. Python 3.6+ 표준 라이브러리 + psql (EL8 / EL9 기본 python3 로 실행). 쓸 수 있는 명령은 `modules.lock` 의 버전에 따라 다름 | [pgplanwise](https://github.com/naturalTuna/pgplanwise#readme) |
| pgmover (선택) | Oracle → PostgreSQL 이관. 값까지 비교하고 틀린 부분만 다시 옮김. oracle_fdw 필요 | [pgmover](https://github.com/naturalTuna/pgmover#readme) |

### 백업 방식 비교

| | basebackup | pgBackRest |
|---|---|---|
| 백업 | 매번 전체 (tar.gz) | full / diff / incr, lz4 압축, 병렬 |
| 보관 정리 | 개수 + `wal_cleanup.sh` | `repo1-retention-full` (자동 expire) |
| 기본 크론 | 매일 02:00 | 일요일 02:00 full + 월~토 diff |
| HA 저장 위치 | 각 DB 노드 (백업은 선택한 노드) | **etcd 서버 한 곳** — failover 해도 WAL 이 안 끊김, 공유 스토리지 불필요 |
| 복구 | `pitr_restore.sh` | `pgbr_restore.sh --target-time / --set / --delta` |

---

## 디렉토리

```
pgboxed/
├── pg_download.sh            [인터넷 서버] 패키징
├── modules.lock              pgmonhub / pgplanwise / pgmover 버전 + sha256 고정
├── modules.sh                위 릴리스 받기 / 검증 (pg_download.sh 가 사용)
├── pg_installer/
│   ├── postgresql_install.sh [폐쇄망] 설치 진입점 (single / ha)
│   ├── add_node.sh           HA 노드 추가 / DR
│   ├── uninstall.sh          삭제 (dry-run 기본, 범위 옵션)
│   ├── ha_test.sh            HA 자동 테스트 + 리포트
│   ├── install.conf.sample   무인 설치 응답 파일
│   ├── manifest.json         rpm / configure 기능 목록
│   └── lib/                  common · input · backup · pgbackrest · vip · ha_safety
│                             · patroni_common · single · ha
├── extensions/manifest.json  extension 카탈로그
└── docs/
    ├── 아키텍처_가이드.pdf    그림으로 보는 구성 (+ .html)
    ├── 설치가이드.txt / .pdf  사전 준비 · 다운로드 · 설치 · 확인 · 테스트 · 문제 해결 · 재설치
    ├── 운영가이드.txt / .pdf  일상 점검 · Patroni · VIP · 안전장치 · 백업/복구 · 장애 대응
    ├── comparison.md         다른 배포 도구와 비교
    ├── ai-guide.md           생성형 AI 에 첨부하는 안내서
    └── src/                  PDF 생성기 (bash docs/src/build_docs.sh)
```

`pg_download.sh` 결과 (`postgresql/`):

```
postgresql/
├── postgresql_install.sh  lib/  add_node.sh  ha_test.sh  uninstall.sh  install.conf.sample
├── BUILD_LOCK.txt          구성 기록 (--lock 으로 재현)
├── PKG/                    의존 rpm
├── installer/
│   ├── postgresql-<버전>.tar.gz   build_features.txt
│   ├── extensions/         hypopg · pg_hint_plan · pgvector + 카탈로그
│   ├── pgbackrest/         pgBackRest 소스 + meson/ninja 휠
│   ├── pgbouncer/          pgbouncer 릴리스 소스 (설치 시 빌드, 서비스 기본 비활성)
│   └── etcd-*.tar.gz  patroni_pkgs.tar.gz   (ha)
├── monitoring/pgmonhub/       pgmonhub 릴리스
└── tools/pgplanwise/          pgplanwise 릴리스
```

### 도구(pgmonhub / pgplanwise / pgmover) 버전과 의존성

`modules.lock` 에 고정한 릴리스를 받아 sha256 을 확인한 뒤 넣습니다. 받지 못하거나 값이 다르면 번들을 만들지 않고 중단합니다.

```bash
# 버전 올리기 (아래 자동 PR 대신 직접 할 때): modules.lock 을 최신 릴리스로 수정
bash scripts/update_modules_lock.sh
# 특정 버전의 sha256 확인
curl -sL https://github.com/naturalTuna/pgmonhub/releases/download/vX.Y.Z/pgmonhub-X.Y.Z.tar.gz.sha256
# 개발용: 릴리스 대신 로컬 폴더 사용
PGMONHUB_SRC=~/work/pgmonhub PGPLANWISE_SRC=~/work/pgplanwise bash pg_download.sh
```

- **지원 PG 범위 / 의존성**: 각 도구의 `manifest.json` (`requires.pg` · `rpm` · `extensions`) 을 읽습니다. 고른 PG 버전에 맞는 rpm / extension 을 같이 받고, 지원하지 않는 도구는 긴 다운로드 전에 알린 뒤 번들에서 뺍니다.
- **자동 갱신**: `update-modules` 워크플로가 매달 1일 / 15일에 새 릴리스를 확인해 `modules.lock` 을 바꾸는 PR 을 만듭니다 (머지는 직접). 처음 한 번 Settings → Actions → General → *Allow GitHub Actions to create and approve pull requests* 를 켜야 합니다.
- **pgmover**: 기본값은 "안 받음". `modules.lock` 에 있을 때만 묻습니다. oracle_fdw + Oracle Instant Client 는 따로 묻고, Oracle 라이선스 동의는 `pgmover/fdw/download.sh` 가 직접 확인합니다. 결과는 `tools/pgmover/`, `tools/pgmover_fdw/`.

---

## extension 카탈로그 (`extensions/manifest.json`)

| source | 동작 |
|---|---|
| `contrib` | PG 소스에 포함 — 빌드 시 같이 설치 |
| `git` | GitHub 태그 tarball 을 받아 설치 때 PGXS 빌드. `git_ref: "auto"` = 최신 정식 릴리스, `ref_pattern` 으로 메이저 전용 태그 선택 (`{major}`) |
| `disabled` | 카탈로그에만 등재 |

기본으로 받는 것: `hypopg` (pgplanwise 인덱스 검증), `pg_hint_plan` (pgplanwise 실행계획 실험 / 힌트), `pgvector` (`CREATE EXTENSION vector`, 범용 빌드 `OPTFLAGS=`).
설치(빌드)만 되고 DB 에는 영향이 없습니다 — 쓰려면 `CREATE EXTENSION`. preload 가 필요한 건 `shared_preload_libraries` 에 넣고 재시작.

새 rpm / 빌드 기능은 해당 모듈의 `manifest.json` 에 한 줄 추가하면 됩니다 (`requires.rpm`, `features`).

---

## 보안 기본값

| 항목 | 지금 설치본 |
|---|---|
| pg_hba | 전부 **scram-sha-256** (trust 없음). 복제 허용은 노드 IP `/32` 만 |
| superuser / 복제 유저 비밀번호 | 설치 때 입력, 비우면 24자 자동 생성 → 설치 계정 `~/.pgpass` (0600). HA 는 각 노드에 배포 |
| Patroni REST API | 쓰기 API(switchover / restart / config) **인증 필요** (자동 생성). GET 헬스체크는 그대로 |
| patroni.yml | 로컬에서 생성해 0600 으로 전송 (비밀번호가 원격 셸에서 해석되지 않음) |
| ssh | `StrictHostKeyChecking=accept-new` (처음 본 호스트만 등록, 키가 바뀌면 중단) |
| 반입 패키지 | PG 소스 / etcd 는 업스트림 sha256 대조, 전체 `SHA256SUMS` 를 설치 시작 시 검증 |
| 임시 파일 | 고정 `/tmp` 파일명 없음 (개인 임시 디렉토리 / 원격 `mktemp -d`) |

운영 전 남은 것
- pgmonhub 저장소 role: 지금 설치본은 기본 비밀번호 없음 (`pgmon_writer` 만 로그인 가능, 비밀번호는 최초 실행 때 입력).
  **2026-11 이전 설치본**은 비밀번호 = role 이름일 수 있음 → 확인 / 변경 ([pgmonhub 가이드 9장 ②](https://github.com/naturalTuna/pgmonhub/blob/main/docs/pgmonhub_가이드.txt))
- 설치 계정 `sudo NOPASSWD: ALL` → 운영 중에는 축소 ([운영가이드 2-1](docs/운영가이드.txt))
- 방화벽: 8008 은 노드 / etcd 서버만, 2379·2380 은 etcd 노드끼리만 (etcd 자체 인증 / TLS 는 아직 미적용)

## 테스트

```bash
# 실제 PG18 바이너리로 (root 가 아닌 계정)
PG_BIN=/usr/lib/postgresql/18/bin bash pg_installer/tests/test_single_auth.sh     # single 설치 인증 흐름
PG_BIN=... ETCD_BIN=/path/etcd bash pg_installer/tests/test_ha_patroni.sh          # etcd + Patroni 2노드 (생성된 patroni.yml 그대로)
bash pg_installer/tests/test_checksums.sh                                          # 무결성 검증 (네트워크 불필요)
bash pg_installer/tests/test_modules.sh                                            # 도구 받기 · 검증 · 지원 PG 범위 · 자동 갱신 (--online: 실제 릴리스까지)
PG_BIN=... PGB_TARBALL=/path/pgbouncer-x.y.z.tar.gz bash pg_installer/tests/test_pgbouncer.sh  # pgbouncer 빌드 → 기본 비활성 → enable → scram 접속 → disable
bash pg_installer/tests/test_docs.sh                                               # AI 안내서의 항목 / 옵션이 스크립트와 같은지
bash pg_installer/tests/test_node_watch.sh                                         # 재부팅 감지 (ssh/curl 대역)
PG_BIN=... bash pg_installer/tests/test_uninstall.sh                               # 삭제: dry-run / 범위 / 정지 / 보호장치 / HA 순서
sudo bash pg_installer/tests/test_vip_dad.sh                                       # VIP 중복 감지 (netns 로 같은 L2 노드 2대, root 필요)
```

PR 을 올리거나 main 에 머지되면 GitHub Actions 가 위 테스트를 전부 자동으로 돌립니다 (`.github/workflows/ci.yml`, 실제 PG 테스트는 15 ~ 19).
Rocky 8 / 9 에서 번들을 만드는 것까지 자동으로 확인합니다. 실서버 HA 설치는 확인하지 않습니다. pgmonhub / pgplanwise / pgmover 자체 테스트는 각 레포의 CI 에서 돌립니다.

## 검증 상태

| 항목 | 상태 |
|---|---|
| single 설치, basebackup / pgBackRest 백업 · PITR | 로컬(PG16) 실제 설치·복구 확인 |
| HA 설치 (Rocky, 3대), VIP, switchover / failover, pgmonhub 수집 | 실서버 확인 |
| pgBackRest HA (etcd 서버 저장소), etcd 서버 single PG 보호 | 로컬 시뮬레이션 확인, **실서버 미검증** |
| watchdog 리부트(T7), 전원 OFF, 전체 재부팅, HA PITR | 실서버 확인 필요 |
| PG 마이너 업그레이드 | 자동화 안 됨 (운영가이드 11-2 수동 절차) |
| scram 인증 / REST 인증 / .pgpass | 로컬 테스트 (PG18.7 + Patroni 4.1 + etcd 3.5, 위 테스트 스크립트), **실서버 미검증** |
| VIP 중복 감지 / 재부팅 알림 / pgbouncer (2026-12 추가) | 로컬 테스트 (netns 2노드 + iputils arping, pgbouncer 1.26.2 + PG18.7), **실서버 미검증** |

## License

MIT License — Copyright (c) 2026 naturalTuna (https://github.com/naturalTuna/pgboxed)

저작권 표기와 라이선스 문구(`LICENSE`)를 남기면 누구나 사용·수정·재배포할 수 있습니다.
코드 파일 상단의 `SPDX-License-Identifier: MIT` / `Copyright (c) 2026 naturalTuna` 줄을 지우지 마세요.
