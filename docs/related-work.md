# 관련 연구 — skip list, 동시성, 커널의 자료구조 전환

> - 담당: D 종주원 (2026-12-02 처음 씀, 2026-12-06에 수치를 최종 측정값으로 바꿈)
> - 쓰임: 발표의 "배경"과 "관련 연구", 질문 대비. maple tree는 소개만 하고 구현하지 않는다
> - 문장 끝의 [번호]는 맨 아래 참고 문헌이다
> - 우리 측정값은 최종 측정(2026-12-05, `results/bench_20261205_084023_summary.csv`와 `results/scan_20261205_111150_summary.csv`)의 평균이다. 따로 적지 않으면 원소 10만 개 조건이고, 배수는 평균끼리 나눈 값이다. 다른 날 잰 값은 날짜를 적었다

## 한 줄 요약

정렬된 키 집합을 여러 스레드가 함께 쓰게 하는 방법은 세 갈래다. 전부 잠그기(rbtree + 락), 읽기만 락 없이 하기(RCU: XArray, maple tree), 쓰기까지 동시에 하기(노드별 락이나 락 없는 skip list). 커널은 첫째에서 둘째로 옮겨 가는 중이고, 우리 실험은 셋째(v2)를 같은 틀에서 앞의 둘과 견준다.

## 1. 세 갈래와 우리 구현

| 갈래            | 읽기끼리          | 쓰기끼리            | 관련 연구와 커널의 예                               | 우리 구현          |
| --------------- | ----------------- | ------------------- | --------------------------------------------------- | ------------------ |
| 전부 잠근다     | 안 됨 (rwlock은 됨) | 안 됨               | 커널 rbtree + 쓰는 쪽의 락 [11]                     | `rb`, `rbw`, `sl1` |
| 읽기만 락 없이  | 됨 (RCU)          | 안 됨 (락 1개)      | XArray [12][14], maple tree [15][17], Bonsai [22]   | `xa`               |
| 쓰기도 동시에   | 됨                | 됨 (다른 구간이면)  | lazy skip list [3], 락 없는 skip list [5][6][7]     | `sl2`              |

`sl1`(skip list + 전역 락)은 대조군이다. `rb`와 견주면 자료구조의 차이가, `sl2`와 견주면 락의 차이가 나온다.

## 2. skip list: Pugh (1990)

- skip list는 정렬된 연결 리스트 위에 건너뛰는 포인터를 층층이 얹은 구조다. 노드의 층 수는 넣을 때 난수로 정한다(한 층 더 올라갈 확률 p). 균형을 규칙으로 강제하지 않고 확률에 맡기므로 회전 같은 재조정이 없다 [1]
- 기대 탐색 비용은 `L(n)/p + 1/(1−p)` 이하이고 `L(n) = log₁/ₚ n`이다 [1]. p = 1/2, n = 10만이면 약 35걸음이다. 팀 문서의 "rbtree 약 17칸, skip list 약 33칸"은 이 식의 앞 항(2·log₂ n)이다. **가설 4(1스레드에서는 rbtree가 이긴다)의 근거다.** 탐색 경로 카운터로 직접 센 값도 이 식과 맞는다. 성공한 탐색 한 번에 키를 확인한 노드가 `rb` 16.1개, `sl1` 31.5개, `sl2` 29.0개였다 (`docs/search-path-counters.md`)
- 최악의 경우는 나쁘지만 특정 입력이 계속 최악을 만들지는 못한다. 원소가 250개를 넘으면 탐색이 기대값의 3배보다 오래 걸릴 확률이 100만분의 1보다 작다 [1]
- 최대 층 수는 `L(N)`으로 잡으라고 한다. p = 1/2면 2¹⁶개에 16층이다 [1]. 우리는 p = 1/2에 `SL_MAX_LEVEL`이 20이라서 2²⁰ ≈ 105만 개까지, 즉 가장 큰 조건(100만 개)에 맞는다
- Pugh는 p = 1/4를 권했다. 탐색 시간은 1/2일 때와 같고 노드당 포인터가 평균 2개에서 1.33개로 준다. 실행 시간이 흔들리는 것이 걱정이면 1/2를 쓰라고 했다 [1]. 우리는 v1과 v2 모두 1/2다
- 1990년 측정(Sun-3/60, 2¹⁶개): 탐색은 AVL 트리와 비슷했고(skip list 0.051ms, AVL 0.046ms), 삽입과 삭제는 skip list가 1.5배쯤 빨랐다 [1]. 우리 측정에서는 1스레드에서 `sl2`가 빠른 쪽 rbtree의 0.61–0.77배였다(원소 1만에서는 0.73–0.84배, 100만에서는 0.80–1.02배). 더 벌어진 이유는 `docs/sl1-rbtree-analysis.md`에 있다. 탐색 경로가 길고, 지운 노드를 바로 해제하지 않는다
- skip list는 처음부터 동시 갱신과 함께 논의됐다. Pugh는 비슷한 시기의 기술 보고서에서 여러 프로세서가 skip list를 동시에 고치는 락 기반 방법을 내놓았다 [2]

## 3. 동시에 쓰는 skip list

skip list가 동시 구조로 주목받은 이유는 전체를 다시 맞추는 재조정이 없어서 고치는 범위가 좁기 때문이다 [3][8].

### 3.1 lazy skip list: Herlihy, Lev, Luchangco, Shavit (2007) — v2의 기준 논문

- 락 기반인데 탐색은 락을 잡지 않는다. 삽입과 삭제는 락 없이 자리를 찾은 뒤 **바뀔 노드만 잠그고, 그 사이에 달라지지 않았는지 검증한다.** 검증이 실패하면 락을 풀고 다시 찾는다 [3]
- 플래그가 둘 있다. `marked`는 논리적으로 지워졌다는 표시이고, 포인터를 떼기 전에 먼저 켠다. `fullyLinked`는 모든 층에 연결이 끝났다는 표시다. 키가 "있다"는 것은 연결이 끝났고 표시되지 않은 노드가 있다는 뜻이다 [3]
- 락은 아래층부터 잡아서 교착이 생기지 않는다. `contains`는 락도 재시도도 없어서 wait-free다 [3]
- 연결 리스트용 lazy 알고리즘 [4]을 층마다 적용한 것이다 [3]
- 저자들이 내세운 장점은 단순함이다. 구조의 불변식이 항상 유지돼서 정확성을 따지기 쉽다고 한다. 앞선 Pugh의 락 기반 방법 [2]은 복잡하고 증명된 적이 없다고 평가했다 [3]
- 실험 [3]: 8코어(코어당 4스트랜드) Sun Fire T2000 등에서 락 없는 구현인 Java `ConcurrentSkipListMap` [7]과 견줬다. 작업 비율은 추가 · 삭제 · 탐색이 9·1·90 / 20·10·70 / 50·50·0이고 키 범위는 20만과 200만이다
  - 탐색이 많은 비율에서는 둘 다 잘 확장했고 lazy 쪽이 대체로 조금 빨랐다
  - 추가 50 · 삭제 50에서는 스레드 수가 하드웨어 스레드 수에 가까워질 때 lazy 쪽 처리량이 빠르게 떨어졌다
- 논문이 밝힌 한계 [3]: 경쟁을 조절하는 장치(백오프 등)가 없다. 재시도는 대부분 추가에서 나왔다. 증명은 노드가 회수되지 않는다고 가정한다(Java의 GC). GC가 없으면 hazard pointer 같은 기법이 필요하다

**우리와의 관계**

- v2(`ds/skiplist_v2.c`)가 이 알고리즘을 커널 C로 옮긴 것이다 (`docs/v2-design.md`)
- 지운 노드를 `destroy`까지 모아 두는 것은 "노드가 회수되지 않는다"는 논문의 가정을 가장 단순하게 지키는 방법이다 (`docs/v2-design.md` 7 · 8장). 실제 커널 코드로 쓰려면 RCU로 회수해야 하고, 이것이 우리 한계다
- 우리 작업 비율(90·5·5, 50·25·25, 0·50·50)은 논문의 세 비율과 구성이 비슷해서 결과를 나란히 놓고 말할 수 있다
- 논문처럼 우리도 재시도를 셌다(이우신의 `SL2_STATS` 카운터, 2026-12-03). 논문에서는 재시도가 주로 추가에서 나왔는데 우리 값도 그랬다. 키를 일부러 적게 둔 조건(`nkeys` 32와 1,000)에서 삽입의 재시도가 삭제의 2.3–6.4배였다. 비교 측정과 같은 원소 10만 조건에서는 재시도가 시도 100만 번에 37번 이하였다 (`docs/v2-contention.md`)

### 3.2 락 없는(lock-free) skip list

- CAS만으로 만드는 skip list: Fraser의 박사 논문(2004) [5], Fomitchev와 Ruppert(2004) [6]
- Java 6의 `ConcurrentSkipListMap`(Doug Lea)이 표준 라이브러리에 들어간 구현이다 [7]. lazy skip list 논문의 비교 대상이 이것이다 [3]
- 교과서 *The Art of Multiprocessor Programming* 14장이 락 기반(`LazySkipList`)과 락 없는(`LockFreeSkipList`) 구현을 나란히 설명한다. 균형 트리의 재조정이 동시 구조에서는 병목이 될 수 있다는 것이 그 장의 출발점이다 [8]
- 우리는 락 없는 방식을 구현하지 않았다. 과제의 질문이 "락의 범위를 줄이면 얼마나 확장하는가"이고, 락 없는 방식은 커널에서 메모리 회수까지 함께 풀어야 한다 (우리 판단)

### 3.3 실제로 쓰이는 곳

- RocksDB: 메모리 테이블의 기본 구현이 skip list다. 여러 스레드의 동시 삽입을 지원하는 것도 skip list 구현뿐이다 [9]
- Redis: sorted set을 skip list와 해시 테이블로 구현한다 [10]
- Java: `ConcurrentSkipListMap` [7]

## 4. 커널의 흐름: rbtree에서 RCU 구조로

### 4.1 rbtree

- 커널의 기본 정렬 구조다. 커널 문서가 드는 쓰임은 I/O 스케줄러, 고해상도 타이머, ext3 디렉터리, VMA, epoll, 암호 키, 네트워크 패킷 스케줄러 등이다 [11]. 이 가운데 VMA는 6.1에서 maple tree로 바뀌었다 (4.3)
- 락은 rbtree가 아니라 쓰는 코드의 책임이다 [11]. 그래서 보통 락 하나로 트리 전체를 감싼다. 우리 `rb`(spinlock)와 `rbw`(rwlock)가 이 방식이다
- 락 없이 읽게 만들기 어렵다. 회전은 여러 노드의 포인터를 한꺼번에 바꾸는데, 읽는 쪽이 그 일부만 보면 있는 키를 놓칠 수 있다 [22][15]

### 4.2 radix tree → XArray (커널 4.20, 2018)

- XArray는 radix tree의 자료구조는 그대로 두고 인터페이스를 바꾼 것이다. "아주 큰 포인터 배열"처럼 쓴다 [12][14]
- radix tree는 락을 쓰는 쪽이 알아서 해야 했고, XArray는 기본 API가 락을 처리한다 [12]. 고치는 연산은 내부 스핀락(`xa_lock`)을 잡고 읽는 연산은 RCU 읽기 락만 잡는다 [14]
- 가장 중요한 사용자는 페이지 캐시다. 인덱스가 촘촘하게 모여 있을 때 가장 잘 맞는다 [14]
- 2018년 10월에 4.20으로 들어갔다 [13]. 그래서 측정 커널(5.4)과 팀원 커널(5.15) 모두에 있다
- 우리 `xa`(`ds/xarray.c`)가 이 구조를 그대로 쓴다. 탐색과 범위 탐색은 RCU로 락 없이 하고, 삽입과 삭제는 `xa_lock` 하나에 줄을 선다. 우리 키는 1 이상 2·nkeys 이하의 촘촘한 정수라서 XArray에 유리한 조건이다
- XArray가 빠른 이유는 키를 비교하며 내려가지 않기 때문이다. 인덱스를 6비트씩 잘라서 층마다 64칸짜리 노드에서 다음 칸을 바로 고른다 [26]. 10만 개 조건(키 20만까지)이면 3층이고 100만 개 조건이면 4층이다. 같은 10만 개에서 rbtree는 약 17칸, skip list는 약 33칸을 지난다(2장). 대신 키가 정수 인덱스여야 하고, 인덱스가 듬성듬성하면 잘 맞지 않는다 [14]
- 최종 측정에서 1 · 2스레드는 어느 조건에서나 `xa`가 가장 빨랐다. 탐색 전용은 `xa`가 `sl2`의 19배다(원소 1만에서는 8–9배, 100만에서는 22–26배). 둘 다 스레드를 늘린 만큼 오르고(6스레드에서 1스레드의 5.6배와 5.7배. 읽기가 RCU라 락이 없다) 출발점이 다르다
- 쓰기가 섞이면 `xa`는 2스레드를 지나면서 떨어진다. 50·25·25에서 `xa`는 1스레드 2,082만 → 6스레드 705만 ops/s이고, 같은 조건의 `sl2`는 258만 → 1,433만 ops/s다. 쓰기가 `xa_lock` 하나에 줄을 서는 것과 맞는 모양이다. `sl2`가 `xa`를 앞서기 시작하는 곳은 50·25·25와 0·50·50의 4스레드다(1.2배와 2.0배. 6스레드에서는 2.0배와 3.4배). 읽기가 90%인 90·5·5에서는 8스레드까지 `xa`가 빠르다(`sl2`가 `xa`의 0.75배)

### 4.3 rbtree → maple tree (커널 6.1, 2022)

- 6.1 전까지 프로세스의 VMA는 세 구조로 관리했다: 보강된 rbtree, 순회용 연결 리스트, 최근 조회 캐시(vmacache). maple tree가 이 셋을 대신한다 [15][16]. 6.1 개발 주기에 들어갔다 [18]
- 바꾼 이유 [15]: rbtree는 범위를 잘 다루지 못하고, 재조정이 여러 항목을 건드려서 락 없이 다루기 어렵고, 순회가 느려서 리스트를 따로 둬야 했다
- maple tree는 B-tree 계열이다. 잎 노드에 16개, 내부 노드에 10개까지 들어가고 노드는 256바이트 이하다 [15]. 겹치지 않는 범위를 저장하도록 만들었고, RCU 모드에서는 읽기와 쓰기가 동시에 돈다. **쓰는 쪽끼리는 여전히 락으로 줄을 선다** [17]
- 목표는 `mmap_lock` 경쟁을 줄이는 것이다 [15][16]. 6.1에서는 자료구조만 바꾸고 락은 그대로 뒀다 [19]. 6.4에서 페이지 폴트를 VMA 단위의 락으로 처리하는 per-VMA lock이 들어갔다 [20][21]
- 6.4가 나온 직후 per-VMA lock 때문에 커널 자료구조가 깨지는 버그가 보고됐고 6.4.3에서 고쳤다 [21]. 락을 쪼개는 일이 얼마나 틀리기 쉬운지 보여 주는 사례다. 우리가 검사 함수와 스트레스 테스트를 먼저 만든 이유와 같다
- 학계의 앞선 연구: Bonsai tree(Clements, Kaashoek, Zeldovich, ASPLOS 2012) [22]. VMA 트리를 RCU로 읽을 수 있는 균형 트리로 바꿔서 페이지 폴트가 `mmap` · `munmap`과 동시에 돌게 했다. 80코어에서 응용 세 가지의 처리량이 1.7–3.4배가 됐다

**우리와의 관계**

- 커널 스스로 "rbtree + 큰 락"에서 "읽기는 락 없이"로 옮겨 갔다. 전역 락이 병목이라는 우리의 문제 제기와 같은 방향이다
- 하지만 XArray도 maple tree도 쓰기는 락 하나다. v2는 쓰기까지 동시에 한다. 발표의 세 정거장(rbtree → xarray → v2)이 이 순서다
- 세 정거장은 "동시에 할 수 있는 일"의 순서이지 빠르기의 순서가 아니다. 1 · 2스레드와 탐색 전용에서는 `xa`가 `sl2`보다 빠르다(4.2). v2가 `xa`를 앞서는 곳은 쓰기가 많고 스레드가 많은 조건이고, 원소 수에 따라서도 갈린다. 쓰기가 섞인 아홉 조건(원소 수 셋 × 비율 셋) 가운데 6스레드에서 `sl2`가 앞서는 것은 여섯이다
- 그래서 가설 성립 기준에는 `xa`를 넣지 않았다 (2026-12-05, `docs/part-A-harness.md`). 기준은 "쓰기가 섞인 작업에서 v2의 처리량이 6스레드까지 계속 오르고, 4스레드부터 rbtree(`rb` · `rbw` 중 빠른 쪽)보다 빠르다"이고 아홉 조건 모두에서 성립했다. `xa`는 추가 비교로 이기는 조건과 지는 조건을 그대로 보인다
- maple tree를 비교에 넣지 못한 이유: 6.1부터 있어서 측정 커널(5.4)과 팀원 커널(5.15)에 없다. 락 구조가 같은(읽기는 RCU, 쓰기는 락 1개) XArray로 대신했다

### 4.4 커널에 skip list를 넣으려던 시도

- LWN의 2013년 기사 두 편이 정리했다 [23][24]
  - 2.4 시절 Josh MacDonald의 캐시 친화적 skip list(메일링 리스트에서 논의 없이 끝남), BFS 스케줄러에 써 본 Con Kolivas(결과가 나빠서 되돌림), 2011년 Btrfs의 `extent_map`을 RCU skip list로 바꿔 본 Liu Bo(결과가 엇갈림) [23]
  - 2013년 Chris Mason의 범위용 skip list: 노드 하나에 키를 32개까지 넣어 캐시 효율을 높이고, 읽기는 RCU로 락 없이 하고, 쓰기는 노드 단위로 잠근다. Btrfs와 IOMMU를 겨냥했다 [23][24]
- Mason의 skip list와 rbtree를 견준 결과 [24]
  - 메모리 시험(10만 항목): 1스레드에서는 rbtree가 빨랐다(0.752초 대 2.615초). 4스레드에서는 skip list가 빨랐다(3.161초 대 6.660초)
  - IOMMU, 16스레드 무작위 쓰기: skip list 1,649MB/s, rbtree 33MB/s
- 기사는 이 패치를 아직 다듬는 중인 작업으로 소개했다 [24]. 지금 커널 문서의 자료구조 목록에는 XArray, maple tree, rbtree가 있고 skip list는 없다 [25]

**우리와의 관계**: "1스레드에서는 rbtree가 빠르고 스레드가 늘면 뒤집힌다"는 모양이 우리 측정과 같다(`sl2` ÷ 빠른 쪽 rbtree가 1스레드 0.61–0.77, 4스레드 1.6–3.6). 가설 1과 4를 뒷받침하는 선례다.

## 5. 우리 실험의 자리와 한계

- 더하는 것: 세 갈래를 **같은 틀**(커널 모듈, 같은 키 분포와 작업 비율, 같은 VM)에서 나란히 잰다. 관련 연구의 수치는 기계와 조건이 제각각이라 서로 견줄 수 없다
- 자료구조의 효과(`rb` ↔ `sl1`)와 락의 효과(`sl1` ↔ `sl2`)를 나눠서 본다
- 범위 탐색 실험(가설 3): 스캔 스레드 하나가 도는 동안 쓰기 처리량이 얼마나 줄어드는지를 잰다. 전역 락 구현은 스캔이 락을 쥔 동안 쓰기가 멈춘다. `xa`는 RCU로, `sl2`는 맨 아래층을 락 없이 훑으므로 쓰기가 계속 돈다. 최종 범위 탐색 측정(0·50·50, 쓰기 스레드 1 · 2 · 4개, 조건마다 5번)에서 스캔 스레드가 붙자 전역 락 구현(`rb`, `rbw`, `sl1`)의 쓰기는 스캔 길이 100에서 50–88%, 1,000에서 87–98% 떨어졌다. `sl2`는 그대로였고(0에서 +6%) `xa`는 8–20% 떨어졌다. 스캔 자체가 빠른 것은 아니다. 스캔 길이 1,000에서 키 하나당 `sl2` 43–45ns, `rb` 38–41ns, `xa` 11–12ns였다. v2의 이점은 스캔이 쓰기를 막지 않는 데 있다. 대신 `xa`와 `sl2`의 범위 결과는 동시에 고치는 중에는 근사치다 (`include/ds_ops.h`)
- 한계
  - 키가 1 이상 2·nkeys 이하의 촘촘한 정수다. XArray에 가장 유리한 분포이고, 듬성듬성한 키로는 재지 않았다
  - 락 없는 skip list, maple tree, RCU로 읽는 skip list는 비교에 없다
  - v2는 지운 노드를 측정이 끝날 때까지 해제하지 않는다. 논문의 가정과 같지만 [3] rbtree는 바로 해제하므로 조건이 다르다. rbtree에 같은 지연 해제를 넣은 변형(`rbd`)은 쓰기가 섞인 조건의 1스레드에서 33–39% 느렸다(2026-12-03의 1스레드 측정. 11/30에 잰 4스레드에서는 21–22%. `docs/part-A-harness.md`). v1과 v2는 그만큼 불리한 조건에서 재는 셈이다. 그 `rbd`와 견주면 `sl2`는 1스레드에서 0.93–1.10배다. 다만 rbtree에서 잰 값이라 skip list에서도 같은 크기인지는 모른다
  - VM 한 대(ARM64, 호스트의 성능 코어 6개)의 결과다

## 6. 발표에 쓸 한 장

**슬라이드 문구 (초안)**

|                    | 읽기         | 쓰기         | 예                                              |
| ------------------ | ------------ | ------------ | ----------------------------------------------- |
| ① 전부 잠근다      | 한 번에 하나 | 한 번에 하나 | rbtree + 락 (커널의 기본)                       |
| ② 읽기만 락 없이   | 동시에       | 한 번에 하나 | XArray (4.20), maple tree (6.1)                 |
| ③ 쓰기도 동시에    | 동시에       | 동시에       | lazy skip list (Herlihy 외 2007) ← 우리 v2      |

아래 한 줄: skip list (Pugh 1990)는 재조정이 없어서 고칠 곳이 좁다 → 락을 잘게 쪼개기 쉽다

**말할 내용 (약 30초)**

> 정렬된 자료를 여러 스레드가 같이 쓰는 방법은 세 단계로 볼 수 있습니다. 커널이 오래 써 온 방식은 rbtree 전체를 락 하나로 잠그는 것입니다. 커널도 이것이 병목이라는 것을 알고, 페이지 캐시는 XArray로, 메모리 영역 관리는 6.1에서 maple tree로 바꿨습니다. 둘 다 읽기는 락 없이 하지만 쓰기는 여전히 한 번에 하나입니다. 저희 v2는 2007년에 Herlihy 등이 발표한 lazy skip list이고, 쓰기까지 동시에 합니다. skip list는 트리와 달리 재조정이 없어서 고치는 범위가 좁고, 그래서 노드 단위로 잠글 수 있습니다.

**예상 질문**

1. **커널은 이미 maple tree로 갔는데 왜 skip list인가.** maple tree는 읽기만 락 없이 하고 쓰기는 락 하나다 [17]. 우리는 쓰기까지 동시에 할 때 얼마나 달라지는지를 본다. maple tree는 5.4에 없어서 락 구조가 같은 XArray로 견줬다
2. **XArray가 더 빠른데 왜 skip list인가.** 탐색만 하면 XArray가 가장 빠르다(`sl2`의 19배. 원소 수에 따라 8–26배). 키를 비교하지 않고 인덱스로 바로 내려가는 구조이고 우리 키가 촘촘한 정수라서다 [14][26]. 대신 정수 인덱스에만 쓸 수 있고, 쓰기는 락 하나라서 쓰기가 섞이면 스레드를 늘릴수록 처리량이 내려간다. 쓰기가 절반 이상이면 4스레드부터 `sl2`가 앞서고(6스레드에서 2.0배와 3.4배), 읽기가 90%이면 8스레드까지 XArray가 빠르다. 우리 가설은 전역 락과 노드별 락의 비교라서 기준선은 rbtree이고, XArray는 이기는 조건과 지는 조건을 그대로 보인다
3. **왜 락 없는 방식이 아니라 락 기반인가.** 기준 논문의 실험에서 탐색이 많은 비율은 락 없는 구현과 비슷했고, 구조가 단순해서 검증하기 쉽다 [3]. 과제의 질문도 락의 범위다
4. **커널에 skip list가 없는 이유는.** 여러 번 시도됐다 [23]. 그때 지적된 문제는 1스레드 성능과, 크기가 제각각인 노드의 메모리 · 캐시 관리였다. 2013년의 시도는 스레드가 많을 때 rbtree를 크게 앞섰지만 [24] 지금 커널의 자료구조 목록에는 없다 [25]. VMA에는 B-tree 계열인 maple tree가 들어갔다
5. **1스레드에서 지는데 의미가 있나.** 탐색 한 번에 키를 확인하는 노드가 이론상 두 배쯤이고 [1] 세어 본 값도 1.8–2배였다(2장). 여기에 지연 해제의 손해가 더해진다(6번). 2013년 커널 시험도 같은 결과였다 [24]. 이 구조의 값어치는 스레드가 늘 때 나온다. 쓰기가 섞이면 4스레드에서 rbtree의 2.2–3.6배, 6스레드에서 3.4–5.9배다
6. **지운 노드를 해제하지 않는 것은 유리한 조건 아닌가.** 반대다. rbtree에 같은 방식을 넣으면 쓰기가 섞인 조건의 1스레드에서 33–39% 느려졌다. 기준 논문도 노드가 회수되지 않는다고 가정한다 [3]

## 참고 문헌

1. W. Pugh, "Skip Lists: A Probabilistic Alternative to Balanced Trees", _Communications of the ACM_ 33(6), 668–676, 1990. <https://doi.org/10.1145/78973.78977>
2. W. Pugh, "Concurrent Maintenance of Skip Lists", Univ. of Maryland CS-TR-2222 (UMIACS-TR-90-80), 1989–1990. <https://drum.lib.umd.edu/handle/1903/542>
3. M. Herlihy, Y. Lev, V. Luchangco, N. Shavit, "A Simple Optimistic Skiplist Algorithm", SIROCCO 2007, LNCS 4474, 124–138. <https://doi.org/10.1007/978-3-540-72951-8_11> (저자 공개본: <https://people.csail.mit.edu/shanir/publications/LazySkipList.pdf>)
4. S. Heller 외, "A Lazy Concurrent List-Based Set Algorithm", OPODIS 2005, LNCS 3974. <https://doi.org/10.1007/11795490_3>
5. K. Fraser, "Practical lock-freedom", Univ. of Cambridge Computer Laboratory, UCAM-CL-TR-579, 2004. <https://www.cl.cam.ac.uk/techreports/UCAM-CL-TR-579.html>
6. M. Fomitchev, E. Ruppert, "Lock-free linked lists and skip lists", PODC 2004, 50–59. <https://doi.org/10.1145/1011767.1011776>
7. Java `ConcurrentSkipListMap` (Java 6부터, Doug Lea). <https://gee.cs.oswego.edu/dl/jsr166/dist/docs/java.base/java/util/concurrent/ConcurrentSkipListMap.html>
8. M. Herlihy, N. Shavit, _The Art of Multiprocessor Programming_, Morgan Kaufmann, 14장 "Skiplists and Balanced Search"
9. RocksDB Wiki, "MemTable". <https://github.com/facebook/rocksdb/wiki/MemTable>
10. Redis, "Redis Sorted Sets". <https://redis.io/glossary/redis-sorted-sets/>
11. 커널 문서, "Red-black Trees (rbtree) in Linux". <https://docs.kernel.org/core-api/rbtree.html>
12. J. Corbet, "The XArray data structure", LWN, 2018-01-24. <https://lwn.net/Articles/745073/>
13. L. Torvalds, "Re: [GIT PULL] XArray for 4.20", LKML, 2018-10-28. <https://lkml.iu.edu/hypermail/linux/kernel/1810.3/02851.html>
14. 커널 문서, "XArray". <https://docs.kernel.org/core-api/xarray.html>
15. M. Rybczyńska, "Introducing maple trees", LWN, 2021-02-12. <https://lwn.net/Articles/845507/>
16. L. Howlett, "Introducing the Maple Tree" 패치 설명, 2022. <https://lwn.net/Articles/907388/>
17. 커널 문서, "Maple Tree". <https://docs.kernel.org/core-api/maple_tree.html>
18. J. Corbet, "The next steps for the maple tree", LWN, 2024-05-27. <https://lwn.net/Articles/974860/>
19. L. Howlett, maple tree 발표 자료, Linux Foundation Mentorship 웨비나, 2024. <https://events.linuxfoundation.org/wp-content/uploads/2024/10/LF-Maple-Tree-Presentation-Liam-Howlett-Mentorship-Webinar-11-9-24.pdf>
20. J. Corbet, "Concurrent page-fault handling with per-VMA locks", LWN, 2022-09-05. <https://lwn.net/Articles/906852/>
21. J. Corbet, "Stabilizing per-VMA locking", LWN, 2023-07-13. <https://lwn.net/Articles/937943/>
22. A. T. Clements, M. F. Kaashoek, N. Zeldovich, "Scalable Address Spaces Using RCU Balanced Trees", ASPLOS 2012, 199–210. <https://dspace.mit.edu/handle/1721.1/73006>
23. A. Shewmaker, "A kernel skiplist implementation (Part 1)", LWN, 2013-05-30. <https://lwn.net/Articles/551896/>
24. A. Shewmaker, "Skiplists II: API and benchmarks", LWN, 2013-06-12. <https://lwn.net/Articles/553047/>
25. 커널 문서, "Core API Documentation". <https://docs.kernel.org/core-api/index.html>
26. 커널 소스 `include/linux/xarray.h`: `XA_CHUNK_SHIFT`가 6이라 노드 하나에 64칸이다 (5.4와 5.15의 헤더에서 확인했다. `CONFIG_BASE_SMALL`을 켠 커널은 16칸)
