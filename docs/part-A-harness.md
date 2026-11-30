# A 파트 인수인계 — 측정 틀 + rbtree + PM (강성준)

> 새 세션에서 루트 `CLAUDE.md`와 이 문서만 읽고 바로 시작할 수 있게 정리했다.
> 전체 그림은 `docs/index.html`(팀 공유 페이지)에 있다.

## 한 줄 요약

모든 구현을 같은 조건에서 공정하게 재는 **측정 틀(harness)**과 비교 기준인 **rbtree(spinlock·rwlock)**를 만든다.
다른 사람의 결과가 전부 이 틀을 거친다. 팀 병목 중 ② 측정 틀과 ⑤ PR 확인·통합 쏠림이 A에게 걸려 있다.

## 지금 상태 (2026-11-30 기준)

- **1~5단계와 1차 비교 측정 완료.** 구현 5개 중 4개(`rb`, `rbw`, `sl1`, `sl2`)가 `main`에 있다. 남은 것은 xarray가 들어온 뒤의 6단계(통합)와 최종 측정이다
- `main`에 들어간 것
  - PR #1~#4: 팀 페이지와 규칙, 커널 5.4에 맞춘 계획, 1단계(`bench_dummy.ko`), 문서 맞춤
  - PR #5 첫 회의 결과, PR #6 `ds_ops`에 `range` 추가
  - PR #7·#8 (이은찬): 공유 노드 구조 `include/skiplist.h`, 정합성 검사 `sl_validate`, skip v1(`bench_sl1.ko`)과 테스트 모듈
  - PR #9 2단계(작업 비율), PR #10 3단계(`bench_rb.ko`, `bench_rbw.ko`)
  - PR #11·#12 (종주원): `scripts/run_bench.sh`(조건을 돌려 CSV로 모음), `scripts/plot.py`(그래프와 요약 표)
  - PR #13 4단계(CPU 고정, `pin`), PR #20 5단계(범위 탐색 스레드), PR #21 rbtree 지연 해제 변형(`bench_rbd`)
  - PR #15~#19 (이우신): skip v2 전체. 설계 문서, 탐색·삽입, 삭제·지연 해제, `range`·테스트 모듈, 재시도 카운터(`-DSL2_STATS`). 모듈은 `bench_sl2.ko`, RESULT의 이름은 `sl2`
- 팀 상태: B는 v1과 검사 함수까지, C는 v2까지 끝났다. D는 측정·그래프 스크립트가 들어왔고 xarray는 아직 올라오지 않았다. **최종 측정은 xarray를 기다린다**
- v2를 측정 VM(커널 5.4, ARM64)에서 확인했다 (2026-11-30): 빌드 경고 0, `sl2_test` 52개 통과, 동시 테스트 10번 연속 통과. 메모리는 가장 나쁜 조건(nkeys=100만, 8스레드, 0·50·50)에서 노드 약 500만 개에 606MB가 늘었다. 노드당 약 127바이트이고, 이 커널의 `kmalloc` 최소 단위가 128바이트다
- 이우신이 설계 문서 9장에서 물은 것은 이슈 #14에 답했다 (해제 방식, 메모리 실측, 커널 5.4 호환 유지, ARM64 테스트 담당, 통계 카운터 형식)
- 구현의 `.name`은 `plot.py`의 색 약속에 맞춘다: v2는 `sl2`, xarray는 `xa`
- **1차 비교 측정** (2026-11-30, 커밋 `a8bb17c`, vCPU 8, nkeys=100000, 3초, 조건마다 3번. 모든 구현을 한 바퀴 안에 섞어서 쟀고 225번이 모두 정상이었다)
  - 파일: `results/bench_20261130_014938.csv`(원본), `.info`(환경), `_summary.csv`(조건별 평균·표준편차·배수), `_nkeys100000_throughput.png`, `_nkeys100000_speedup.png`
  - 다시 재려면 `make` 뒤 `sudo bash scripts/run_bench.sh -n 100000 -t "1 2 4 6 8" -x "100:0 50:25 0:50" -r 3`, 그림은 `python3 scripts/plot.py results/<파일>.csv`
  - 처리량 평균. 단위는 만 ops/s, 칸은 스레드 1 / 2 / 4 / 6 / 8

  | 탐색·삽입·삭제 | rb | rbw | sl1 | sl2 |
  |---|---|---|---|---|
  | 100·0·0 | 655 / 464 / 368 / 347 / 215 | 654 / 1180 / 1039 / 1216 / 756 | 480 / 325 / 302 / 268 / 168 | 500 / 1016 / 1993 / 2821 / 3180 |
  | 50·25·25 | 525 / 396 / 293 / 264 / 164 | 534 / 460 / 322 / 296 / 217 | 285 / 231 / 182 / 172 / 111 | 301 / 561 / 1117 / 1634 / 1835 |
  | 0·50·50 | 475 / 406 / 264 / 230 / 151 | 488 / 395 / 262 / 231 / 171 | 265 / 233 / 160 / 144 / 102 | 267 / 509 / 927 / 1315 / 1508 |

  - 1스레드의 몇 배인가. 칸은 스레드 2 / 4 / 6 / 8. `dummy`는 자료구조 없이 측정 틀만 도는 값이라 이 VM에서 가능한 확장의 기준선이다

  | 탐색·삽입·삭제 | sl2 | dummy |
  |---|---|---|
  | 100·0·0 | 2.03 / 3.98 / 5.64 / 6.36 | 1.97 / 3.70 / 5.56 / 6.70 |
  | 50·25·25 | 1.87 / 3.71 / 5.43 / 6.10 | 1.97 / 3.82 / 5.55 / 6.63 |
  | 0·50·50 | 1.90 / 3.47 / 4.92 / 5.64 | 1.97 / 3.81 / 5.52 / 6.58 |

  - `sl2` ÷ 빠른 쪽 rbtree. 칸은 스레드 1 / 2 / 4 / 6 / 8

  | 탐색·삽입·삭제 | 배수 |
  |---|---|
  | 100·0·0 | 0.76 / 0.86 / 1.92 / 2.32 / 4.21 |
  | 50·25·25 | 0.56 / 1.22 / 3.47 / 5.52 / 8.47 |
  | 0·50·50 | 0.55 / 1.25 / 3.51 / 5.69 / 8.82 |

  - 스레드를 늘릴 때 계속 오르는 것은 `sl2`뿐이다. 6스레드에서 1스레드의 4.9~5.6배이고 같은 조건의 더미는 5.5~5.6배다. 탐색 전용에서 `sl2`가 더미보다 조금 높게 나온 것은 편차 안이다 (`sl2` 1스레드의 편차가 4.8%이고, 더미 4스레드에 낮은 값이 한 번 있었다)
  - 전역 락 구현(`rb`, `sl1`)은 스레드를 늘리면 느려진다. `rbw`는 탐색 전용에서만 2스레드에 1.8배로 오르고 그 뒤로는 늘지 않는다. 50·25·25에서는 `rb`보다 2~32% 높은 정도이고, 0·50·50에서는 8스레드를 빼면 `rb`와 차이가 없다
  - `sl2`가 rbtree를 앞서는 지점은 쓰기가 섞이면 2스레드, 탐색 전용이면 4스레드다
  - 1스레드에서는 rbtree가 빠르다 (`sl2`는 0.55~0.76배). 이은찬의 분석 주제다
  - `sl1`과 `sl2`는 1스레드에서 같다 (`sl2`가 1.01~1.05배). 8스레드에서는 `sl2`가 15~19배다
  - 편차(표준편차 ÷ 평균): `sl2`는 5% 이내다. 전역 락 구현은 대부분 10% 이내이고 8스레드 `sl1`에서 13%까지 나왔다
  - 한계: 원소 수 한 종류, 3번 반복, 90·5·5 없음, xarray 없음. 최종 수치가 아니다
- 측정 편차와 CPU 고정 (2026-11-29, `rb` 50·25·25, 만 ops/s)
  - 따로따로 잰 5회 묶음끼리는 차이가 컸다. 1스레드: 고정 없음 495~528, CPU 0 고정 425~565, CPU 3 고정 396~495. 4스레드: 고정 없음 266~321, 고정 313~320과 252~318
  - 같은 빌드에서 고정 켬·끔을 번갈아 8번씩 재니 차이가 없었다 (`pin=1` / `pin=0`). 1스레드 평균 496 / 496 (범위 478~516 / 475~506), 4스레드 314 / 312 (299~321 / 299~320)
  - 결론: 앞의 차이는 고정 때문이 아니라 잰 시각에 따른 VM 상태 차이였다. **서로 다른 시각에 잰 값은 비교하지 않는다.** 비교할 조건은 `run_bench.sh`처럼 한 바퀴 안에 섞어서 잰다
  - 고정은 기본으로 켜 둔다 (워커가 CPU 하나를 나눠 쓰지 않게 보장한다). CPU 0을 피하는 것도 이 VM에서는 차이가 없었고, 관례를 따라 그대로 뒀다
  - 4스레드에서 가끔 크게 낮은 값이 나온다 (평소 300 안팎인데 164, 252가 한 번씩). 원인은 모른다. 반복 측정은 평균과 함께 중앙값도 본다
- 해제 방식의 영향 (2026-11-30, vCPU 8, nkeys=100000, `rb`와 `rbd`를 번갈아 5번씩, 만 ops/s)

  | 조건 | `rb` (바로 해제) | `rbd` (destroy까지 모음) | 차이 |
  |---|---|---|---|
  | 50·25·25, 1스레드 | 435 | 292 | −33% |
  | 50·25·25, 4스레드 | 235 | 183 | −22% |
  | 0·50·50, 1스레드 | 399 | 280 | −30% |
  | 0·50·50, 4스레드 | 242 | 191 | −21% |

  - 20쌍 모두 `rbd`가 느렸다. 해제 방식 하나로 20~30%가 갈린다. 지운 노드를 모아 두는 v1·v2는 그만큼 불리한 조건에서 rbtree와 비교된다. 발표에서 한계로 밝힌다
  - rbtree에서 잰 값이라 skip list에서도 같은 크기인지는 모른다
  - `rbd`는 `make RBT_DEFER=1`로만 빌드된다. 빌드해 두면 `run_bench.sh`의 기본 대상에 `rbd`도 들어가므로, 끝나면 `make clean`한다
- 측정 틀 자체의 비용은 연산당 8~13ns다 (1차 측정의 더미 1스레드. 50·25·25에서 7,682만 ops/s, 13.0ns). 같은 조건에서 `rb` 연산 시간(190ns)의 7%, `sl2`(332ns)의 4%이고 모든 구현에 똑같이 붙는다. 2단계부터 연산마다 난수를 두 번 뽑고 연산 종류를 고르므로 1단계의 더미 값(4스레드 10.44억 ops/s)과는 비교할 수 없다
- 워커 구조체는 128바이트로 정렬한다 (`BENCH_CACHE_ALIGN`). Apple Silicon의 캐시 라인이 128바이트라서 `____cacheline_aligned_in_smp`(arm64에서 64바이트)로는 false sharing이 났다 (1단계 더미 4스레드 3.16배 → 3.79배)
- 경과 시간은 3초보다 길게 나온다 (지금까지 3.006~3.262초. 타이머가 올림해서 깨우는 것으로 보인다). 처리량은 반드시 `elapsed_ns`로 나눈다
- **첫 회의를 했다 (2026-11-24).** ds_ops 규칙과 RESULT 형식은 제안대로, xarray 확정, 스레드 1·2·4·8, 최종 측정은 내 VM. 팀원 VM은 커널 5.15.0이고 코어는 8개까지 늘릴 수 있다
- 아직 안 정한 것
  - 범위 탐색의 쓰기 스레드 수(문서에는 1·2·4로 적었다), 주 1회 점검 시간
  - 가설 성립 기준(v2가 xarray를 앞서야 하는지, v2만 계속 오르면 되는지). rbtree는 1차 측정에서 이미 넘었다 (4스레드에서 `sl2` 1993 / 1117 / 927, 빠른 쪽 rbtree 1039 / 322 / 264. 순서는 100·0·0 / 50·25·25 / 0·50·50)
  - 8스레드를 주된 비교로 쓸지. 1차 측정에서 더미는 1→6스레드 동안 스레드 하나에 약 0.9배씩 올랐고(6스레드 5.5~5.6배), 6→8에서는 하나에 0.53~0.57배만 올랐다(8스레드 6.6~6.7배). 꺾이는 지점이 호스트의 성능 코어 수(6)와 같다. vCPU를 호스트 코어에 고정한 것이 아니라서 효율 코어 때문이라는 것은 추정이다
    - 전역 락 구현은 6→8에서 처리량이 26~38% 떨어진다. 그래서 `sl2` ÷ rbtree가 8스레드에서 크게 뛴다 (50·25·25에서 5.5배 → 8.5배). 이 차이에는 락 경쟁과 느린 코어가 섞여 있다
    - 제안: 1·2·4·6·8을 모두 재고, 6스레드를 주된 비교로 쓰고 8스레드는 따로 표시한다. 팀에서 정한다
- 정한 것 (이슈 #14)
  - 삭제한 노드의 해제 방식: v1·v2는 `destroy`까지 모으고, rbtree는 바로 `kfree`하는 것을 기본으로 둔다. 차이는 위 "해제 방식의 영향"의 수치로 밝힌다
  - skip list 높이 생성: `include/skiplist.h`의 함수 하나를 v1과 v2가 같이 쓴다 (옮기는 PR은 이은찬)
  - 커널 5.4 호환은 계속 지킨다. v2 PR마다 측정 VM에서 테스트를 한 번 더 돌린다
- 아직 안 한 PM 일: `main` 보호 규칙 (2026-11-29에 확인했을 때 설정이 없었다), 협업자 초대 확인
- 빌드 경고는 2~5단계 코드, `rbd`, v2까지 0으로 확인했다 (`grep -ciE "warning|error" /tmp/build.log`)
- 다음 할 일: 스레드 수와 가설 기준을 팀에서 정함 → xarray PR 리뷰 (종주원) → `run_bench.sh`의 범위 탐색 옵션 리뷰 (종주원) → 6단계 → 최종 측정

## 내 VM 정보 (2026-11-23 확인)

다음 세션이 헤더 버전에 맞춰 코드를 쓰도록 VM에서 확인해 적어 둔다.

| 항목 | 명령 | 값 |
|---|---|---|
| 커널 버전 | `uname -r` | 5.4.214SJKang+ |
| 아키텍처 | `uname -m` | aarch64 |
| vCPU 수 | `nproc` | 8 (2026-11-30에 4에서 늘렸다) |
| 메모리 | `free -h` | 7.8GiB (2026-11-30) |
| 배포판 | `lsb_release -d` | Ubuntu 20.04.5 LTS |
| 호스트 | Mac에서 `sysctl` | Apple M2 Pro, 성능 코어 6 + 효율 코어 4, 메모리 16GB |

이 환경에서 주의할 점:

- 커널 5.4 → 워커 종료는 `complete_and_exit`를 쓴다 (`kthread_complete_and_exit`는 5.17부터)
- maple tree는 6.1부터 있어서 이 커널에서는 빌드할 수 없다 → D 파트는 xarray로 확정했다
- 스레드 수는 1·2·4·8로 확정했었다. 그런데 호스트의 성능 코어가 6개이고, 1차 측정에서 더미의 확장이 6스레드 뒤로 꺾였다. 6스레드를 주된 비교로 쓸지는 위 "아직 안 정한 것"에 적었다
- vCPU를 8개로 늘린 날(2026-11-30) `rb` 1스레드가 371~485로, 4개이던 전날(478~516)보다 많이 흔들렸다. 같은 날 1차 측정의 50·25·25에서는 평균 525(편차 4%)였다. 잰 시각에 따라 달라지는 것으로 보이고 원인은 모른다
- 팀원 VM은 커널 5.15.0이다. 코드는 5.4와 5.15에서 모두 빌드되어야 한다
- `/lib/modules/$(uname -r)/build`가 있어서 모듈 빌드는 바로 된다 (확인함)

---

## 0. PM으로 먼저 할 일

- [x] **첫 회의** (2026-11-24) — 아래를 확정했다
  1. `insert` 반환값 (0 / `-EEXIST` / `-ENOMEM`)
  2. `remove` 반환값 (0 / `-ENOENT`)
  3. `range(lo, hi)` 의미 ([lo, hi] 안의 키 개수, 동시 수정 중에는 근사치 허용)
  4. 키 범위 (사용자 키는 `[1, 2 × nkeys]`. 0과 `U64_MAX`는 센티넬용으로 비워 둔다)
  5. `init` · `destroy`는 한 스레드에서만 호출
  6. RESULT 형식은 아래 그대로. 최종 측정은 내 VM
  7. maple tree 대신 xarray. 팀원 VM의 커널은 5.15.0
  8. 스레드 수 1·2·4·8. 범위 탐색의 쓰기 스레드는 아직 안 정했다 (문서에는 1·2·4)
- [x] 회의 결과를 `include/ds_ops.h`에 반영하는 PR (`range` 추가, 반환값 주석) — PR #6
- [ ] GitHub: 협업자 초대, `main` 보호 규칙 (Settings → Branches: PR 필수, 승인 1명)
  - `.github/CODEOWNERS`가 모든 PR의 리뷰 요청을 나에게 보낸다
  - "Do not allow bypassing the above settings"는 켜지 않는다. 꺼 두면 저장소 관리자인 내 PR은 승인 없이 merge할 수 있다
  - "Require review from Code Owners"를 켜면 팀원의 PR에 내 승인이 꼭 필요해진다 (선택)
- [ ] **모든 PR 확인과 merge**: 내 코드 작업보다 리뷰 요청을 먼저 처리한다. 확인 기준은 PR 템플릿 체크리스트
- [ ] 주 1회 15분 점검: 각자 "끝낸 것 / 막힌 것 / 다음 할 것"만

## 1~6. 구현 단계

순서대로 진행하고 단계마다 `feat/harness` 브랜치에서 PR을 올린다. 내 PR은 리뷰 없이 직접 merge한다.

### 1단계 — 더미 구현 + 최소 측정 틀 (병목 ② 해소) — 완료 (PR #3)

- 파일: `harness/harness.c`, `ds/dummy.c`(아무 일도 안 하는 `ds_ops`), Makefile에 `bench_dummy`
- 파라미터: `nthreads`, `nkeys`, `duration_ms`
- 흐름: `module_init` → 파라미터 검증 → `bench_ds.init()` → 미리 채우기 → 워커 생성 → 동시 출발 → `duration_ms` 뒤 정지 → 전원 종료 대기 → RESULT 한 줄 출력 → `module_init`이 0 반환(모듈은 남음) → `module_exit`에서 `bench_ds.destroy()`
- 끝나면 **종주원(D)에게 알린다** — D가 스크립트를 이 더미로 연결해 본다
- 완료: `sudo insmod bench_dummy.ko nthreads=4` 후 `dmesg`에 RESULT가 한 줄 찍힌다

### 2단계 — 작업 비율 — 완료 (PR #9)

- 파라미터 `search_pct`, `insert_pct` (삭제 = 100 − 둘의 합). 합이 100을 넘으면 `-EINVAL`. 기본값은 탐색 100%
- 키: 스레드별 `struct rnd_state` + `prandom_u32_state()`, 키 = `1 + r % (2 × nkeys)`. 연산 종류는 난수를 한 번 더 뽑아 `% 100`으로 고른다
- 미리 채우기: 무작위 키로 `nkeys`개가 실제로 들어갈 때까지 넣는다 (`-EEXIST`면 다시). 씨앗이 고정이라 모든 구현이 같은 키 집합으로 시작한다. 구현이 고장 나도 `insmod`가 멈추지 않게 시도 횟수에 상한을 뒀다
- 삽입과 삭제 비율이 같으므로 원소 수는 대략 `nkeys`로 유지된다 (VM에서 99,420~100,491로 확인)
- 워커가 성공한 삽입·삭제와 규칙에 없는 반환값을 세고, 끝나면 확인용 줄로 찍는다 (아래 "RESULT 형식" 참고)

### 3단계 — rbtree (`ds/rbtree_lock.c`, `ds/rbtree_rw.c`) — 완료 (PR #10)

- spinlock 버전 → `bench_rb.ko`, RESULT의 이름은 `rb`
- rwlock 버전 → `bench_rbw.ko`, 이름은 `rbw`. 같은 소스를 두 번 쓰려면 `ds/rbtree_rw.c`에 `#define RB_RWLOCK` 후 `#include "rbtree_lock.c"` (오브젝트 이름이 달라야 해서)
- 커널의 `rb_` 이름과 겹치지 않게 내부 이름은 `rbt_`로 시작한다
- 노드 할당은 락 밖에서. 중복이면 락을 푼 뒤 `kfree`
- 삭제는 락 안에서 `rb_erase`, `kfree`는 락을 푼 뒤. 전역 락이라 락 밖에서 이 노드를 보는 스레드가 없어서 바로 해제해도 된다
- `range`: lower bound를 찾고 `rb_next`로 `hi`까지 센다 (spin은 락, rw는 읽기 락 안에서)
- `destroy`: `rbtree_postorder_for_each_entry_safe`로 전부 `kfree`

### 4단계 — 스레드 1~8, CPU 고정, false sharing — 완료 (2026-11-29)

- `nthreads > num_online_cpus()`면 거부한다 (측정 의미가 없어진다). vCPU가 4개인 동안은 `nthreads=8`이 거부된다
- 워커는 번호가 큰 온라인 CPU부터 하나씩 고정한다 (`kthread_bind`, 깨우기 전). vCPU 4개면 워커 0이 CPU 3, 워커 1이 CPU 2다. CPU 0은 CPU를 전부 쓸 때만 쓴다. 온라인 CPU 번호가 이어져 있지 않아도 맞는 CPU를 고른다
- `pin=0`을 주면 고정하지 않는다 (기본값은 고정). 고정 효과를 비교할 때 쓴다. 스레드 수 제한은 `pin`과 상관없이 적용된다
- 고정됐는지는 측정 중에 `ps -eo psr,comm | grep bench/`로 본다 (VM에서 `bench/0`이 CPU 3, `bench/1`이 CPU 2로 확인)
- 워커 구조체는 128바이트로 정렬한다 (`BENCH_CACHE_ALIGN`, 1단계에서 반영함). `____cacheline_aligned_in_smp`는 64바이트라 부족하다
- 1024연산마다 락 밖에서 `cond_resched()`

### 5단계 — 범위 탐색 스레드 — 완료 (2026-11-30)

- 파라미터 `scan_threads`(0 · 1), `scan_len`(100 · 1,000. 기본값 100)
- `scan_threads`는 0이나 1만 받는다. RESULT에 스캔 스레드 수를 적는 칸이 없기 때문이다
- 스캔 스레드는 무작위 `lo`에서 `range(lo, lo + scan_len - 1)`을 반복하고, 스캔 횟수를 따로 센다 (RESULT의 `scan_ops`). 구간이 키 공간 끝을 넘어가도 된다
- 스캔 스레드는 `nthreads`(워커 수)에 포함하지 않는다. 워커 다음 번호의 CPU에 고정된다
- `nthreads + scan_threads > num_online_cpus()`면 거부한다 (vCPU 8개면 쓰기 4 + 스캔 1은 통과한다)
- 스캔 스레드가 없으면 RESULT의 `scan_len`과 `scan_ops`는 0이다
- VM 확인: 키 공간의 절반이 차 있으므로 스캔 한 번에 평균 `scan_len / 2`개를 세어야 한다. `rb`·`rbw`·`sl1` 모두 50.0개(`scan_len=100`), 497개(`scan_len=1000`)였다
- 범위 탐색 실험은 쓰기 위주로 돌린다: `nthreads=<쓰기 스레드> scan_threads=1 scan_len=<100|1000> search_pct=0 insert_pct=50`. `run_bench.sh`에는 아직 이 옵션이 없다 (종주원)

### 6단계 — 통합

- `sl1`, `sl2`는 Makefile에 들어갔다. xarray(`ds/xarray.c`, 이름 `xa`)가 오면 쌍을 추가한다
- 정합성: skip list 구현은 B의 `sl_validate`로 검사한다. 모든 구현에 도는 혼합 스트레스 테스트는 이은찬이 맡는다
- 1차 측정은 끝났다 (위 "지금 상태"). 3번 반복에서 편차는 대부분 10% 이내였다
- 최종 측정: 원소 수 1만·10만·100만, 작업 비율 4종, 5번 반복, 그리고 범위 탐색 실험. 측정 전에 `make clean && make`로 `rbd` 같은 선택 모듈이 섞이지 않게 한다
- `run_bench.sh`의 기본 스레드 목록은 `1 2 4 8`이다. 6스레드도 재려면 `-t "1 2 4 6 8"`을 준다

## RESULT 형식 (2026-11-24 확정)

```
RESULT,ds,threads,nkeys,search,insert,remove,scan_len,ops,scan_ops,elapsed_ns
```

- 측정 틀이 실제로 출력하는 형식이고, 팀 페이지에도 같은 형식으로 적었다
- 처리량 = `ops / elapsed_ns × 1e9`, 평균 지연 ≈ `elapsed_ns × threads / ops`
- RESULT 다음에 확인용 줄이 하나 더 찍힌다 (2단계부터). `grep RESULT`에는 걸리지 않는다

  ```
  bench: <ds>: insert_ok=... remove_ok=... errors=... size=... scan_keys=...
  ```

  - `errors`: `ds_ops` 규칙에 없는 반환값 개수. 0이 아니면 그 측정은 버린다 (예: 메모리 부족으로 `-ENOMEM`)
  - `size`: 끝났을 때 들어 있어야 할 원소 수 (`nkeys + insert_ok − remove_ok`). 6단계에서 `sl_validate`의 기대 개수로 쓴다
  - `scan_keys`: 스캔 스레드가 센 키의 합 (5단계부터). `scan_keys / scan_ops`가 `scan_len / 2` 근처여야 한다
  - 더미는 삽입·삭제가 항상 성공하므로 더미의 `size`는 의미가 없다

## 설계 메모

### 측정 틀 뼈대

```c
struct worker {
	struct task_struct *task;
	struct rnd_state rnd;
	struct completion done;
	u64 ops;
	int id;
} __aligned(BENCH_CACHE_ALIGN);   /* 128바이트 */

static DECLARE_COMPLETION(start);   /* 출발 신호: complete_all() */
static bool stop;                   /* READ_ONCE / WRITE_ONCE */
```

- 워커: `wait_for_completion(&start)` → `while (!READ_ONCE(stop))` 루프 → `complete_and_exit(&w->done, 0)` (커널 5.4 기준. 5.17부터는 `kthread_complete_and_exit`)
- 메인: `kthread_create` → `kthread_bind` → `wake_up_process` (bind는 반드시 wake 전에) → 전원 준비 확인 → `t0 = ktime_get_ns()` → `complete_all(&start)` → `msleep(duration_ms)` → `WRITE_ONCE(stop, true)` → 각 워커의 `done` 대기 → `t1`
- 출발 신호를 busy-wait로 기다리면 메인 스레드가 CPU를 못 얻을 수 있다. completion으로 잠들어 기다린다
- 측정 루프에 `cond_resched()`가 없으면 vCPU 수 = 스레드 수일 때 `stop`을 거는 메인이 늦게 깬다
- `module_init` 안에서 측정을 끝내므로 `insmod`는 미리 채우기 + 측정 시간만큼 기다린다. D의 스크립트는 그 뒤 `dmesg`를 읽고 `rmmod`한다

### rbtree 삽입 뼈대

```c
struct rb_key {
	struct rb_node node;
	u64 key;
};

n = kmalloc(sizeof(*n), GFP_KERNEL);   /* 락 밖 */
spin_lock(&lock);
/* link를 따라 내려가며 위치 찾기, 같은 키면 unlock → kfree → -EEXIST */
rb_link_node(&n->node, parent, link);
rb_insert_color(&n->node, &root);
spin_unlock(&lock);
```

- 공정성: 모든 구현이 삽입마다 `kmalloc`을 하므로 할당 비용 조건이 같다. 나중에 바꾼다면 전부 `kmem_cache`로 같이 바꾼다

## 완료 기준

- `bench_rb.ko`, `bench_rbw.ko`가 nthreads=1·2·4·8에서 RESULT를 출력한다
- 같은 조건 5번의 처리량 편차가 10% 안팎이다
- `rmmod` 후 누수가 없다 (성공한 insert − remove 개수와 destroy에서 해제한 개수가 일치)
- 더미 구현으로 D의 스크립트가 처음부터 끝까지 돈다

## 함정 체크리스트

- [ ] 스핀락 안에서 `kmalloc(GFP_KERNEL)` 금지
- [ ] 반복문 안에서 `pr_info` 금지
- [ ] `kthread_bind`는 `wake_up_process` 전에
- [ ] 실험 전 VM 스냅샷, 다른 터미널에 `dmesg -w`, `insmod` 전에 `sync`
- [ ] 작은 `nkeys`부터 단계적으로 늘린다
- [ ] VM에서 브랜치를 받을 때 `git checkout feat/harness`는 예전 로컬 브랜치로 갈 수 있다. `git fetch origin` 뒤 `git checkout --detach origin/feat/harness`로 받고 `git log -1 --oneline`으로 커밋을 확인한다 (2단계 때 예전 코드를 빌드한 적이 있다)

## 발표 파트 (1분)

실험 환경과 방법: VM 사양(vCPU, 메모리, 커널 버전), 측정 방법(동시 출발, 3초, 5회 반복), 공정성 장치(CPU 고정, 같은 할당 방식, 같은 키 분포).

---

## 새 세션에서 붙여 넣을 말

```
skiplist-vs-rbtree 저장소의 CLAUDE.md와 docs/part-A-harness.md를 읽고,
최신 main에서 feat/harness 브랜치를 만들어 "지금 상태"의 다음 할 일부터 이어서 해 줘.
빌드와 실행은 내 VM에서 하고 결과를 붙여 줄게. VM 정보는 문서의 표에 적어 뒀어.
```
