# 다른 PostgreSQL 배포 도구와 비교

2027-01-02 에 각 도구의 공식 문서를 보고 정리했습니다. 직접 설치해 비교하지는 않았습니다. 고르기 전에 최신 문서를 확인하세요.

## 어떤 상황에 무엇을 쓰나

| 상황 | 맞는 도구 |
|---|---|
| 폐쇄망 EL8 / EL9 서버 1 ~ 3대에 표준 PostgreSQL 을 설치. 에이전트나 자동화 서버를 두기 어려움 | **pgboxed** |
| 여러 대를 코드로 관리하고 Grafana 까지 한 번에. 확장이 많이 필요 | Pigsty |
| Ansible 로 여러 클러스터를 반복 배포, 메이저 업그레이드 자동화 | Autobase |
| 제조사 기술 지원 계약이 필요 | EDB 등 상용 배포판 |
| 클라우드에서 운영 부담을 줄이고 싶음 | 관리형 서비스 (RDS, Cloud SQL 등) |

## 기능 비교

O 있음 / △ 일부 / `-` 없거나 문서에서 확인하지 못함

| | pgboxed | [Pigsty](https://github.com/pgsty/pigsty) | [Autobase](https://github.com/autobase-tech/autobase) |
|---|---|---|---|
| 방식 | bash 스크립트 | Ansible | Ansible (웹 콘솔은 별도 라이선스) |
| PostgreSQL 설치 | 소스 빌드 | 패키지 | 패키지 |
| 지원 OS | RHEL 계열 8 / 9, x86_64 | EL, Debian, Ubuntu. x86_64 / arm64 | EL 8 ~ 10, Debian, Ubuntu. x86_64 / arm64 |
| PostgreSQL | 15 ~ 19 | 여러 버전 | 12 ~ 19 |
| 폐쇄망 | 번들을 만들어 반입 (기본 방식) | 오프라인 패키지. OS 마이너 버전이 맞아야 함. EL8 용은 직접 만들어야 함 | 문서에서 확인하지 못함 |
| HA | Patroni + etcd | Patroni + etcd | Patroni + etcd 또는 Consul |
| 접속 지점 | VIP (Patroni callback) | HAProxy, VIP | HAProxy 등 |
| 백업 | pg_basebackup 또는 pgBackRest | pgBackRest | pgBackRest 또는 WAL-G |
| 커넥션 풀러 | pgbouncer (기본 꺼짐) | pgbouncer | pgbouncer |
| 모니터링 | pgmonhub (터미널 + 웹) | Grafana 등 | △ |
| 쿼리 튜닝 도구 | pgplanwise | - | - |
| Oracle 이관 도구 | pgmover (선택) | - | - |
| HA 자동 테스트 | O (`ha_test.sh`) | - | - |
| 메이저 업그레이드 자동화 | **없음** | - | O |
| 확장 | hypopg, pg_hint_plan, pgvector + 목록에 추가 | 638개 | △ |
| 규모 | 클러스터 1개를 사람이 설치 | 여러 클러스터 | 여러 클러스터 |
| 라이선스 | MIT | Apache-2.0 | MIT (자동화 부분) |

## 직접 구성하는 것과의 차이

| | 직접 구성 | pgboxed |
|---|---|---|
| 의존 rpm | 하나씩 찾아 반입 | OS 와 PG 버전에 맞춰 한 번에 모으고, `--verify` 로 미리 시험 빌드 |
| 같은 구성 재현 | 문서에 의존 | `BUILD_LOCK.txt` 로 같은 버전을 다시 받음 |
| 인증 | 놓치기 쉬움 | 전부 scram-sha-256, 비밀번호 자동 생성 |
| 장애 전환 확인 | 수동 | `ha_test.sh` 가 시간을 재고 리포트 작성 |
| 삭제 | 흔적을 직접 찾음 | `uninstall.sh` 로 미리 보고 지움 |

## pgboxed 가 못하는 것

- 메이저 / 마이너 버전 업그레이드 자동화 (마이너는 운영가이드 11-2 의 수동 절차)
- Debian / Ubuntu / arm64, 클라우드의 VIP (ARP 를 쓸 수 없는 환경)
- 웹 화면, 여러 클러스터를 한곳에서 관리
- etcd 인증과 TLS 설정 (방화벽으로 막을 것)
- 기술 지원 계약. 검증하지 않은 항목은 [README 의 검증 상태](../README.md#검증-상태) 를 볼 것
