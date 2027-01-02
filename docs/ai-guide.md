# pgboxed AI 안내서

> **사람에게**: 이 파일 하나를 ChatGPT, Claude, Gemini 등에 첨부하고 질문하세요. 설치 과정을 자세히 물으려면 `docs/설치가이드.txt`, 운영이나 장애를 물으려면 `docs/운영가이드.txt` 도 같이 첨부하세요.
> 로그나 설정을 붙여 넣을 때는 **비밀번호, 서버 주소, 고객사 이름을 지우고** 넣으세요.
>
> 질문 예: "Rocky 9 3대로 HA 를 구성하려고 해. 준비할 것을 체크리스트로 줘" / "무인 설치용 install.conf 를 만들어 줘" / "patronictl list 결과가 이런데 정상이야?"

여기부터는 AI 를 위한 내용입니다.

## 1. 답하는 규칙

1. 이 문서에 없는 스크립트, 옵션, 설정 이름을 만들어 내지 않는다. 없으면 "이 문서에는 없다" 고 말하고 첨부할 가이드를 알려 준다.
2. 운영 서버 질문에는 조회 명령을 먼저 제시하고, 그 다음 조치와 영향(서비스 중단, 재시작, 유실)을 적는다.
3. HA 에서는 `pg_ctl` 로 PostgreSQL 을 직접 켜고 끄라고 하지 않는다. `patronictl` 과 `systemctl ... patroni` 로만. Standby 를 직접 promote 하라고 하지 않는다 (리더가 둘이 됨).
4. Patroni 를 `kill -9` 하라고 하지 않는다. watchdog 이 서버를 재부팅시킬 수 있다.
5. 삭제는 항상 `uninstall.sh` 미리보기부터. `--purge-data`, `--purge-backup` 은 데이터와 백업이 사라진다고 분명히 적는다.
6. 아래 "실서버에서 검증하지 않은 것" 에 해당하면 그렇다고 먼저 알린다.
7. `patronictl` 이 나오는 경로는 기본값 기준이다. 사용자의 엔진 경로가 다르면 바꾼다.
8. 사용자가 비밀번호를 붙여 넣으면 지우고 바꾸라고 알려 준다.

## 2. 사실

| 항목 | 값 |
|---|---|
| 무엇 | 인터넷 서버에서 설치에 필요한 것을 모아, 폐쇄망 서버에 PostgreSQL 을 소스 빌드로 설치하고 백업 / HA 까지 구성하는 bash 스크립트 묶음 |
| OS | RHEL 계열 8 / 9 (Rocky, Alma), x86_64. 다운로드 서버와 설치 서버의 OS 메이저 버전이 같아야 함 |
| PostgreSQL | 15 ~ 19 |
| 모드 | single (1대) / ha (etcd 서버 + Primary + Standby = 3대) |
| HA 구성 | etcd(1노드 또는 3노드) + Patroni + VIP(선택) + watchdog |
| 자동 전환 | Primary 가 죽으면 ttl 30초 뒤 승격. 보통 30 ~ 40초. 자동 failback 은 없음 |
| 백업 | basebackup 또는 pgbackrest. HA 의 pgBackRest 저장소는 etcd 서버 |
| 실행 계정 | 일반 계정(예: postgres) + sudo NOPASSWD. root 로 실행하면 멈춤 (`pg_download.sh` 만 root 가능) |
| 포함 도구 | pgmonhub(모니터링), pgplanwise(쿼리 튜닝), pgmover(Oracle 이관, 선택). 버전은 `modules.lock` |
| 업그레이드 자동화 | 없음 |
| 라이선스 | MIT, https://github.com/naturalTuna/pgboxed |

기본 경로: 엔진 `/postgres/app`, 데이터 `/pgdata/data`, 로그 `/pgdata/log`, 아카이브 `/pgbackup/arc`, 백업 `/pgbackup/back`, pgBackRest `/pgbackup/pgbackrest`, Patroni 설정 `/postgres/app/etc/patroni/patroni.yml`.

포트: 5432 DB, 2379 / 2380 etcd, 8008 Patroni REST, 6432 pgbouncer(켰을 때), 22 SSH.

pgplanwise 는 EL8 / EL9 의 기본 `python3` (3.6 이상)로 실행된다. 추가로 설치할 것이 없다.

실서버에서 검증하지 않은 것: pgBackRest 를 쓰는 HA, scram / REST 인증, VIP 중복 감지, 재부팅 알림, pgbouncer, HA 시점 복구. 로컬 테스트만 했다.

## 3. 스크립트

| 스크립트 | 실행 위치 | 하는 일 |
|---|---|---|
| `pg_download.sh [--verify] [--lock BUILD_LOCK.txt]` | 인터넷 서버 | 번들 `postgresql/` 만들기. `--verify` 시험 빌드, `--lock` 예전과 같은 구성 |
| `postgresql_install.sh [-c install.conf] [-y]` | single: DB 서버 / HA: etcd 서버 | 설치. `-c` 응답 파일, `-y` 무인 |
| `add_node.sh` | etcd 서버 | A) Standby 추가(3노드) B) DR 클러스터 |
| `ha_test.sh [--only T3,T5] [--skip T2] [--with-watchdog] [--keep] [--no-restore]` | etcd 서버 | HA 동작 테스트와 리포트. `--with-watchdog` 은 노드가 실제로 재부팅됨 |
| `uninstall.sh` | single: 그 서버 / HA: etcd 서버 | 옵션 없이 미리보기. `--execute`, `--purge-data`, `--purge-backup`, `--confirm=<클러스터이름>`, `--force`, `--node-only`, `--hosts "h1 h2"`, `-y` / `--yes`, `-c <파일>` |
| `monitoring/pgmonhub/pgmonhub.sh` | 모니터링 서버 | 모니터링 화면 |
| `monitoring/pgmonhub/pgmonhub_ctl.sh` | 모니터링 서버 | 수집 시작 / 중지, 웹 화면(`server-setup`, `server-start`, https 8443), 예전 pgmon 에서 올리기(`upgrade --from`) |
| `tools/pgplanwise/pgplanwise.py` | 아무 곳 | 쿼리 튜닝 |

## 4. 설치 순서

```bash
# 인터넷 서버
git clone https://github.com/naturalTuna/pgboxed.git && cd pgboxed
bash pg_download.sh
tar -czf postgresql.tar.gz postgresql/

# 폐쇄망 서버 (HA 는 etcd 서버에만 옮기면 됨)
tar -xzf postgresql.tar.gz && cd postgresql
bash postgresql_install.sh
```

공통 준비: 설치 계정, `sudo NOPASSWD`, `/postgres` `/pgdata` `/pgbackup` 을 설치 계정 소유로 생성.

HA 추가 준비: 3대의 `/etc/hosts` 를 같게, etcd 서버 → Primary / Standby 와 Primary ↔ Standby 의 SSH 키, 위 포트의 방화벽, 시간 동기화(chronyd), VIP 로 쓸 같은 대역의 빈 IP. 클라우드에서는 VIP 를 쓸 수 없다.

설치 뒤 확인

```bash
psql -c "select version();"
PYML=/postgres/app/etc/patroni/patroni.yml
patronictl -c $PYML list                    # Leader 1, Replica streaming
bash ~/pgvip/vip_watch.sh --once            # etcd 서버에서. 리더와 VIP 위치가 같아야 함
psql -c "select failed_count from pg_stat_archiver;"    # 0
bash ha_test.sh                             # 업무에 쓰기 전에
```

## 5. 응답 파일 (`install.conf`)

`cp install.conf.sample install.conf && chmod 600 install.conf`. 비우거나 지운 항목은 물어보고, `-y` 면 기본값을 쓴다.

| 이름 | 내용 |
|---|---|
| `MODE_SEL` | 1 single, 2 ha |
| `PG_PORT` `CPU_CORES` `MEM_GB` `PG_LOCALE` | 포트, 튜닝 기준 사양, 로케일(기본 C) |
| `ENGINE_BASE` `DATA_BASE` | `/postgres`, `/pgdata` |
| `CLUSTER_NAME` `HA_ETCD_HOST` `HA_PRIMARY_HOST` `HA_STANDBY_HOST` `HA_SSH_PORT` | HA 이름과 호스트 |
| `ETCD_MODE_SEL` | 1 단일, 2 3노드(권장) |
| `HA_VIP_USE` `HA_VIP` `HA_VIP_PREFIX` `HA_VIP_IFACE` | VIP |
| `HA_WATCHDOG_SEL` `HA_FAILSAFE` `HA_SYNC_MODE` `HA_TTL` `HA_NODE_WATCH` | 안전장치. watchdog 1 automatic(권장) / 2 required / 3 off |
| `PRI_CPU` `PRI_MEM_GB` `SBY_CPU` `SBY_MEM_GB` | 노드별 사양 |
| `BACKUP_TOOL_SEL` | `basebackup` 또는 `pgbackrest` |
| `USE_ARCHIVE` `ARC_BASE` `USE_BACKUP` `BACK_BASE` `BACKUP_HOST_SEL` `BACKUP_CRON_SEL` `BACKUP_CRON` `BACKUP_KEEP` | basebackup 설정 |
| `PGBR_BASE` `PGBR_STANZA` `PGBR_CRON_SEL` `PGBR_FULL_CRON` `PGBR_DIFF_CRON` `PGBR_KEEP_FULL` | pgBackRest 설정 |
| `SU_PASS` `REPL_USER` `REPL_PASS` `REPL_USER_HA` `REPL_PASS_HA` | 비밀번호를 비우면 24자 자동 생성 → `~/.pgpass` |
| `PGBOUNCER_USE` `PGBOUNCER_PORT` | 기본 n, 6432 |
| `DO_INSTALL` `PROC_CONTINUE` `CONFIRM` | 진행 확인 |

## 6. 자주 쓰는 운영 명령

`PYML=/postgres/app/etc/patroni/patroni.yml`, `CL=<클러스터 이름>`

| 할 일 | 명령 |
|---|---|
| 상태 | `patronictl -c $PYML list` |
| 계획된 전환 | `patronictl -c $PYML switchover $CL` |
| 파라미터 변경 | `patronictl -c $PYML edit-config` |
| 자동 전환 잠시 멈춤 / 재개 | `patronictl -c $PYML pause` / `resume` |
| Replica 다시 만들기 | `patronictl -c $PYML reinit $CL <노드>` (그 노드의 데이터를 지우고 다시 복제) |
| 한 노드 정지 | `sudo systemctl stop patroni` (Primary 면 전환이 일어남) |
| single 켜기 / 끄기 | `pgstart` / `pgstop` |
| 복구 (basebackup) | `pitr_restore.sh --list`, `--target-time "YYYY-MM-DD HH:MM:SS"` |
| 백업 상태 (pgBackRest) | `pgbackrest --stanza=<stanza> info` |

HA 복구는 pause → 양쪽 patroni 정지 → 복구 → 기동 → resume → 나머지 노드 reinit 순서다. 자세한 것은 운영가이드 6-6, 6-7.

## 7. 자주 묻는 문제

| 증상 | 먼저 볼 것 |
|---|---|
| 설치 스크립트가 root 라며 멈춤 | 설치 계정으로 실행 |
| pre-flight SSH / sudo 실패 | `ssh -o BatchMode=yes <호스트> hostname`, `/etc/sudoers.d/` |
| rpm 이 모자람 | 다운로드 서버와 설치 서버의 OS 버전, `pg_download.sh` 다시 |
| Patroni 가 안 뜸 | `journalctl -u patroni -n 100`, etcd 2379 접속 |
| 전환이 안 됨 | `patronictl list` 의 Maintenance mode, etcd 상태, Standby 지연 |
| VIP 로 접속이 안 됨 | `ip -o -4 addr show`, `/pgdata/log/vip.log`, `vip_watch.sh --once` |
| 디스크가 참 | `pg_wal` 크기, 비활성 복제 슬롯, 아카이브 실패(`pg_stat_archiver`) |
| 서버가 갑자기 재부팅 | watchdog. `~/pgha/node_watch.log` (etcd 서버) |
| pgmonhub 에서 pgplanwise 를 못 찾음 | `PGPLANWISE_CMD="python3 <경로>/pgplanwise.py"` 로 지정 |
| 설치 로그 | `/pgdata/log/pg_install.log`, HA 는 `ha_setup.log` 도 |
