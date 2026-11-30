# A 파트 인수인계 — 측정 틀 + rbtree + PM (강성준)

> 새 세션에서 루트 `CLAUDE.md`와 이 문서만 읽고 바로 시작할 수 있게 정리했다.
> 전체 그림은 `docs/index.html`(팀 공유 페이지)에 있다.

## 한 줄 요약

모든 구현을 같은 조건에서 공정하게 재는 **측정 틀(harness)**과 비교 기준인 **rbtree(spinlock·rwlock)**를 만든다.
다른 사람의 결과가 전부 이 틀을 거친다. 팀 병목 중 ② 측정 틀과 ⑤ PR 확인·통합 쏠림이 A에게 걸려 있다.

## 지금 상태 (2026-11-30 기준)

- **1~5단계 완료.** 남은 것은 6단계(통합)다
- `main`에 들어간 것
  - PR #1~#4: 팀 페이지와 규칙, 커널 5.4에 맞춘 계획, 1단계(`bench_dummy.ko`), 문서 맞춤
  - PR #5 첫 회의 결과, PR #6 `ds_ops`에 `range` 추가
  - PR #7·#8 (이은찬): 공유 노드 구조 `include/skiplist.h`, 정합성 검사 `sl_validate`, skip v1(`bench_sl1.ko`)과 테스트 모듈
  - PR #9 2단계(작업 비율), PR #10 3단계(`bench_rb.ko`, `bench_rbw.ko`)
  - PR #11·#12 (종주원): `scripts/run_bench.sh`(조건을 돌려 CSV로 모음), `scripts/plot.py`(그래프와 요약 표)
  - PR #13 4단계(CPU 고정, `pin`)
  - 5단계(범위 탐색 스레드)와 rbtree 지연 해제 변형(`bench_rbd`)은 2026-11-30에 올렸다
- 팀 상태: B는 v1까지 끝났다. D의 측정·그래프 스크립트가 들어왔다 (xarray는 아직 없다). C는 v2 전체를 PR #15~#19로 올렸고 리뷰를 기다린다 (설계 문서, 탐색·삽입, 삭제·지연 해제, range·테스트, 재시도 카운터. 앞 PR 위에 다음 PR을 쌓은 구조)
- 이우신이 설계 문서 9장에서 물은 것은 이슈 #14에 답했다 (해제 방식, 메모리 실측, 커널 5.4 호환 유지, ARM64 테스트 담당, 통계 카운터 형식)
- 이제 `make` 뒤 `sudo bash scripts/run_bench.sh`로 1차 측정을 돌릴 수 있다. 커널 5.4에서 `-q`가 끝까지 도는 것을 확인했다
- 구현의 `.name`은 `plot.py`의 색 약속에 맞춘다: v2는 `sl2`, xarray는 `xa`
- 첫 측정값 (vCPU 4, nkeys=100000, 3초, **한 번씩, CPU 고정 전**이라 참고용. 단위는 만 ops/s, 칸은 스레드 1 / 2 / 4). `sl1`과 `rb`·`rbw`는 20분 간격으로 따로 쟀다. 아래 "측정 편차"에서 보듯 잰 시각이 다르면 값이 달라지므로 구현끼리의 비교는 참고만 한다

  | 탐색·삽입·삭제 | sl1 | rb | rbw |
  |---|---|---|---|
  | 100·0·0 | 549 / 322 / 294 | 706 / 436 / 415 | 728 / 1245 / 1077 |
  | 90·5·5 | 357 / 262 / 252 | 546 / 365 / 372 | 620 / 832 / 588 |
  | 50·25·25 | 309 / 226 / 207 | 528 / 397 / 327 | 530 / 448 / 344 |
  | 0·50·50 | 278 / 220 / 182 | 491 / 369 / 279 | 487 / 376 / 288 |

  - 전역 락 구현(`sl1`, `rb`)은 스레드를 늘리면 느려진다. `rbw`는 탐색만 할 때 2스레드까지 오르고, 쓰기가 25% 이상 섞이면 `rb`와 차이가 없다
  - rbtree가 모든 조건에서 v1보다 빠르다. v2는 단일 스레드 속도가 아니라 확장성으로 이겨야 한다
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
- 더미 기준선은 다시 재야 한다. 2단계부터 연산마다 난수를 두 번 뽑고 연산 종류를 골라서 측정 틀 자체 비용이 늘었다 (더미 4스레드 50·25·25에서 2.89억 ops/s, 연산당 13.9ns. 1단계 값 10.44억과는 비교할 수 없다). v1 연산 시간(1스레드 323ns)의 4% 정도이고 모든 구현에 똑같이 붙는다
- 워커 구조체는 128바이트로 정렬한다 (`BENCH_CACHE_ALIGN`). Apple Silicon의 캐시 라인이 128바이트라서 `____cacheline_aligned_in_smp`(arm64에서 64바이트)로는 false sharing이 났다 (1단계 더미 4스레드 3.16배 → 3.79배)
- 경과 시간은 3초보다 길게 나온다 (지금까지 3.006~3.262초. 타이머가 올림해서 깨우는 것으로 보인다). 처리량은 반드시 `elapsed_ns`로 나눈다
- **첫 회의를 했다 (2026-11-24).** ds_ops 규칙과 RESULT 형식은 제안대로, xarray 확정, 스레드 1·2·4·8, 최종 측정은 내 VM. 팀원 VM은 커널 5.15.0이고 코어는 8개까지 늘릴 수 있다
- 아직 안 정한 것
  - 범위 탐색의 쓰기 스레드 수(문서에는 1·2·4로 적었다), 주 1회 점검 시간
  - 가설 성립 기준(v2가 xarray를 앞서야 하는지, v2만 계속 오르면 되는지). 4스레드에서 넘어야 할 값은 위 표의 `rbw` 탐색 전용 1077, 쓰기 위주 279~344다
  - 스레드 수를 8까지 잴지 6까지 잴지. 호스트의 성능 코어가 6개라서(아래 "내 VM 정보") 더미로 1·2·4·6·8의 확장을 재 보고 정한다
- 정한 것 (이슈 #14)
  - 삭제한 노드의 해제 방식: v1·v2는 `destroy`까지 모으고, rbtree는 바로 `kfree`하는 것을 기본으로 둔다. 차이는 위 "해제 방식의 영향"의 수치로 밝힌다
  - skip list 높이 생성: `include/skiplist.h`의 함수 하나를 v1과 v2가 같이 쓴다 (옮기는 PR은 이은찬)
  - 커널 5.4 호환은 계속 지킨다. v2 PR마다 측정 VM에서 테스트를 한 번 더 돌린다
- 아직 안 한 PM 일: `main` 보호 규칙 (2026-11-29에 확인했을 때 설정이 없었다), 협업자 초대 확인
- 빌드 경고는 2~5단계 코드와 `rbd`까지 0으로 확인했다 (`grep -ciE "warning|error" /tmp/build.log`)
- 다음 할 일: PR #15~#19 리뷰 → 더미로 1·2·4·6·8 확장 확인 → `run_bench.sh`로 1차 측정 → 6단계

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
- 스레드 수는 1·2·4·8로 확정했었다. 그런데 호스트의 성능 코어가 6개라서 8스레드에서는 워커 일부가 느린 효율 코어에서 돈다. 더미가 6과 8에서 어떻게 오르는지 먼저 확인한다 (`run_bench.sh -m dummy -t "1 2 4 6 8"`)
- vCPU를 8개로 늘린 날(2026-11-30) `rb` 1스레드가 371~485로, 4개이던 전날(478~516)보다 많이 흔들렸다. vCPU 수 때문인지 부팅 직후라서인지는 모른다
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

- B·C·D 구현이 올라오면 Makefile에 쌍을 추가하고, B의 검사 함수로 모든 구현을 검증
- D와 함께 rbtree·v1로 1차 측정 → 같은 조건 5번의 편차를 확인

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
