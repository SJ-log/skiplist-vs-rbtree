# skip list v2 설계 — lazy skip list, 노드별 락

> 담당: C 이우신 · 리뷰: B 이은찬
> 기준 논문: Herlihy, Lev, Luchangco, Shavit, _A Simple Optimistic Skiplist Algorithm_ (SIROCCO 2007)
> 상태: 구현을 마치고 `main`에 병합했다 (PR #15 ~ #19, 2026-11-30). 구현 전에 물었던 것은 이슈 #14에서 답을 받아 "9. 정한 것"에 적었다.
> 노드 구조는 `main`의 `include/skiplist.h`(PR #7)를 따른다.
> 층 수 함수, 예약 키 처리, 테스트 방식은 v1(`ds/skiplist_v1.c`, PR #8)과 맞춘다.

이 문서는 세 가지를 정한다: **의사코드**(우리 구조체 기준), **락 순서**, **메모리 순서**.
알고리즘은 논문 그대로 따르고, 커널에 맞추느라 바꾼 부분은 8장에 따로 모았다.

---

## 1. 무엇을 만드나

정렬된 키 집합에 여러 스레드가 동시에 넣고, 찾고, 지운다.

- rbtree와 v1은 자료구조 전체에 락 1개를 건다. 스레드가 8개여도 한 번에 1개만 일한다.
- v2는 **노드마다 락을 하나씩** 둔다. 삽입·삭제 때 **포인터가 바뀌는 노드만** 잠근다.
  서로 다른 구간을 건드리는 스레드는 기다리지 않는다.
- 탐색은 **락을 하나도 잡지 않는다.**

v1과 v2는 구조가 같고 락만 다르다. 그래서 둘의 차이가 곧 "락을 쪼갠 효과"다.

### 핵심 아이디어 세 가지

| 이름               | 한 줄 설명                                                                                                                 |
| ------------------ | -------------------------------------------------------------------------------------------------------------------------- |
| 낙관적(optimistic) | 락 없이 먼저 자리를 찾는다 → 필요한 노드만 잠근다 → **그 사이에 바뀌지 않았는지 검증**한다 → 바뀌었으면 풀고 다시 한다     |
| 게으른 삭제(lazy)  | 지울 때 먼저 `marked = true` 표시만 한다(논리 삭제). 이 순간부터 "없는 키"다. 포인터를 떼는 일(물리 삭제)은 그 다음에 한다 |
| 완성 표시          | 넣을 때 모든 층에 연결을 끝낸 뒤에 `fully_linked = true`로 바꾼다. 그 전까지는 "아직 없는 키"다                            |

표시 두 개 덕분에 탐색이 락 없이도 답을 낼 수 있다.
**키가 있다 = 노드를 찾았고, `fully_linked`이고, `marked`가 아니다.**

---

## 2. 자료구조

### 공유 구조 (B, `include/skiplist.h`)

```c
#define SL_MAX_LEVEL 20		/* 층 번호는 0 ~ 19 */

struct sl_node {
	u64 key;
	unsigned int height;	/* 층의 개수, 1 ~ SL_MAX_LEVEL */
	struct sl_node *next[];	/* height 칸 */
};
```

- `height`는 **층의 개수**다. 가장 높은 층 번호는 `height - 1`이다.
- 머리 센티넬은 키 0, `height == SL_MAX_LEVEL`이다.
- **꼬리 센티넬은 없다.** 모든 층은 `NULL`로 끝난다. 빈 리스트는 모든 층에서 `head->next[l] == NULL`이다.
- 사용자 키는 1 ~ 2 × nkeys다(`ds_ops.h` 규칙). 0과 `U64_MAX`는 쓰지 않는다.
- s1_skiplist에서도 같은 검사를 쓰기 위해서 사용하는 방식이다.

### v2 노드 — 공유 구조를 끝에 품는다

```c
struct sl2_node {
	spinlock_t	lock;		/* 이 노드의 next[]와 marked를 지킨다 */
	bool		marked;		/* 논리적으로 삭제됨 */
	bool		fully_linked;	/* 모든 층에 연결 완료 */
	struct sl2_node	*gc_next;	/* 지연 해제 목록용 */
	struct sl_node	base;		/* key, height, next[] — 반드시 마지막 선언해야하는 멤버 */
};

#define to_sl2(n)	container_of(n, struct sl2_node, base)

static struct sl2_node *head;	/* base.key = 0, base.height = SL_MAX_LEVEL */
```

- **왜 품는가.** B의 검사 함수 `sl_validate()`는 `struct sl_node`의 배치를 직접 읽는다.
  `next[]`가 구조체 끝이라서 `lock`이나 `marked`를 그 앞에 끼우면 배치가 어긋난다.
  v2 필드를 **앞쪽**에 두고 `struct sl_node`를 통째로 끝에 두면, `&node->base`는 검사 함수가 기대하는 모양 그대로다.
- **`next[]`가 가리키는 것은 `base`다.** 락이나 표시가 필요하면 `to_sl2()`로 바깥 구조체를 꺼낸다.
  커널 rbtree가 `rb_entry()`로 하는 것과 같은 방식이고, 주소에서 상수를 빼는 것뿐이라 비용이 없다.
- **할당.** `kmalloc(struct_size(n, base.next, height), GFP_KERNEL)`.
- **`marked`와 `fully_linked`는 비트필드로 만들지 않는다.** 비트필드는 한 바이트를 읽고-고치고-쓰기 때문에,
  두 스레드가 서로 다른 표시를 동시에 바꾸면 한쪽이 사라진다. `bool` 두 개로 따로 둔다.
- 유연 배열이 있는 구조체를 다른 구조체의 마지막 멤버로 두는 것은 GCC 확장이다.
  측정 VM(커널 5.4, aarch64)에서 경고 없이 빌드되는 것을 확인했다(9장).

### 이 문서의 표기

의사코드에서는 읽기 쉽게 `n->key`, `n->height`, `n->next[l]`, `n->marked`처럼 줄여 쓴다.
실제 코드에서 `key`·`height`·`next[]`는 `base`를 거치고, `next[l]`에서 꺼낸 포인터는 `NULL`이 아닐 때 `to_sl2()`로 바꾼다.

### 그림: 키 25(2층)를 넣을 때

```
L1  head ───────────► 19 ─────────────────► 31 ──► NULL
L0  head ──► 7 ──► 19 ──► 22 ──────────► 31 ──► NULL
                            ▲
                     25가 들어갈 자리

preds[1] = 19, succs[1] = 31      바뀌는 포인터: 19.next[1], 22.next[0]
preds[0] = 22, succs[0] = 31      잠그는 노드:   22, 19  (아래층부터)
```

7 근처나 31 뒤에서 일하는 스레드는 이 두 락과 상관없다.

---

## 3. 규칙 (불변식)

구현 전체가 아래 규칙에 기대고 있다. 하나라도 어기면 버그다.

1. **노드 X의 `next[l]`은 X의 락을 쥔 스레드만 바꾼다.**
2. **`marked`는 그 노드의 락을 쥐고 `false → true`로 한 번만 바뀐다.** 되돌리지 않는다.
3. **`fully_linked`는 `false → true`로 한 번만 바뀐다.**
4. **`key`와 `height`는 노드를 공개한 뒤로 바뀌지 않는다.**
5. **삭제된 노드의 `next[]`는 건드리지 않는다.** 그 노드 위에 서 있던 탐색이 계속 앞으로 갈 수 있어야 한다.
6. **삭제된 노드는 `destroy` 전까지 `kfree`하지 않는다.** (7장)
7. **L0에는 지워지지 않은 모든 키가 오름차순으로 있다.** 층 l의 노드는 층 l-1에도 있다.
8. **같은 키의 노드는 리스트에 최대 하나만 연결되어 있다.**

---

## 4. 의사코드

### 4.1 find — 자리 찾기 (락 없음)

각 층에서 "key보다 작은 마지막 노드"(`preds[l]`)와 "그 다음 노드"(`succs[l]`)를 모은다.
key를 찾았으면 **처음 발견한 층 번호**를, 못 찾았으면 -1을 돌려준다.
꼬리 센티넬이 없으므로 `succs[l]`은 `NULL`일 수 있다(그 층의 끝).

```
find(key, preds[], succs[]):
    found = -1
    pred = head
    for l = SL_MAX_LEVEL-1 downto 0:
        curr = READ_ONCE(pred->next[l])
        while curr != NULL and curr->key < key:
            pred = curr
            curr = READ_ONCE(pred->next[l])
        if found == -1 and curr != NULL and curr->key == key:
            found = l
        preds[l] = pred
        succs[l] = curr                      # NULL일 수 있다
    return found
```

- `preds[]`, `succs[]`는 포인터 20개짜리 배열 둘(320바이트)이라 커널 스택에 둬도 된다.
- 락 없이 읽은 결과라서 **돌려준 순간 이미 낡았을 수 있다.** 그래서 쓰기 전에는 반드시 검증한다.
- 지워진 노드를 밟고 지나갈 수 있다. 규칙 5·6 덕분에 안전하다.

### 4.2 search — 탐색 (락 없음)

```
search(key):
    pred = head
    for l = SL_MAX_LEVEL-1 downto 0:
        curr = READ_ONCE(pred->next[l])
        while curr != NULL and curr->key < key:
            pred = curr
            curr = READ_ONCE(pred->next[l])
        if curr != NULL and curr->key == key:
            return smp_load_acquire(&curr->fully_linked)
                   and not READ_ONCE(curr->marked)
    return false
```

`preds[]`/`succs[]`를 채울 필요가 없어서 find를 부르지 않고 따로 쓴다. 찾는 즉시 끝낸다.

### 4.3 insert — 삽입

```
insert(key):
    if key == 0 or key == U64_MAX: return -EINVAL    # 예약 키 (4.8절)
    height = sl_random_height()              # 1 ~ SL_MAX_LEVEL (4.7절)
    top = height - 1                         # 가장 높은 층 번호
    node = kmalloc(...)                      # 락을 잡기 전에 할당
    if node == NULL: return -ENOMEM
    node 초기화: key, height = top + 1, marked = false, fully_linked = false, 락 초기화

  retry:
    found = find(key, preds, succs)

    # (1) 이미 있는 키인가
    if found != -1:
        other = succs[found]
        if not READ_ONCE(other->marked):
            # 다른 스레드가 넣는 중일 수 있다. 다 넣을 때까지 기다린다
            while not smp_load_acquire(&other->fully_linked):
                cpu_relax()
            kfree(node)
            return -EEXIST
        # 지워지는 중이다. 다 떼어질 때까지 다시 시도한다
        cpu_relax()
        goto retry

    # (2) 아래층부터 preds를 잠그고 검증한다
    highest_locked = -1
    prev = NULL
    valid = true
    for l = 0 to top, valid인 동안:
        pred = preds[l]; succ = succs[l]
        if pred != prev:                     # 같은 노드를 두 번 잠그지 않는다
            spin_lock(&pred->lock)
            highest_locked = l
            prev = pred
        valid = not pred->marked
                and (succ == NULL or not READ_ONCE(succ->marked))
                and pred->next[l] == succ

    if not valid:
        unlock_preds(preds, highest_locked)
        retry 카운터 += 1                     # 분석용, 컴파일 옵션
        goto retry

    # (3) 연결한다. 새 노드를 먼저 채우고, 그 다음에 공개한다
    for l = 0 to top:
        node->next[l] = succs[l]             # 아직 아무도 못 보는 노드
    for l = 0 to top:
        smp_store_release(&preds[l]->next[l], node)     # 공개 (아래층부터)
    smp_store_release(&node->fully_linked, true)        # 이 순간부터 "있는 키"

    unlock_preds(preds, highest_locked)
    return 0
```

```
unlock_preds(preds[], highest_locked):
    prev = NULL
    for l = 0 to highest_locked:
        if preds[l] != prev:
            spin_unlock(&preds[l]->lock)
            prev = preds[l]
```

**검증이 확인하는 것** — find와 락 사이에 일어날 수 있는 일 세 가지를 막는다.

| 조건                    | 막는 상황                                                                     |
| ----------------------- | ----------------------------------------------------------------------------- |
| `!pred->marked`         | 앞 노드가 그새 지워졌다. 거기에 이으면 새 노드가 리스트에서 떨어져 나간다     |
| `!succ->marked`         | 뒤 노드가 지워지는 중이다. `succ`가 `NULL`(층의 끝)이면 이 조건은 통과로 본다 |
| `pred->next[l] == succ` | 그 사이에 다른 노드가 끼어들었다. 그대로 이으면 그 노드를 잃어버린다          |

pred의 락을 쥔 뒤에는 규칙 1·2 때문에 `pred->next[l]`과 `pred->marked`가 더는 바뀌지 않는다.
그래서 검증을 통과하면 연결을 끝낼 때까지 그 상태가 유지된다.

### 4.4 remove — 삭제

```
remove(key):
    victim = NULL
    is_marked = false
    top = -1

  retry:
    found = find(key, preds, succs)

    # (1) 지울 노드를 정하고 논리 삭제한다 (한 번만)
    if not is_marked:
        if found == -1: return -ENOENT
        victim = succs[found]
        # 다 연결됐고, 맨 위층에서 찾았고, 아직 안 지워진 노드만 지운다
        if not ( smp_load_acquire(&victim->fully_linked)
                 and victim->height - 1 == found
                 and not READ_ONCE(victim->marked) ):
            return -ENOENT
        top = victim->height - 1
        spin_lock(&victim->lock)
        if victim->marked:                   # 다른 스레드가 먼저 지웠다
            spin_unlock(&victim->lock)
            return -ENOENT
        WRITE_ONCE(victim->marked, true)     # 이 순간부터 "없는 키"
        is_marked = true

    # (2) 아래층부터 preds를 잠그고 검증한다
    highest_locked = -1
    prev = NULL
    valid = true
    for l = 0 to top, valid인 동안:
        pred = preds[l]
        if pred != prev:
            spin_lock(&pred->lock)
            highest_locked = l
            prev = pred
        valid = not pred->marked and pred->next[l] == victim

    if not valid:
        unlock_preds(preds, highest_locked)  # victim 락은 계속 쥔다
        retry 카운터 += 1
        cpu_relax()
        goto retry

    # (3) 위층부터 떼어낸다 (물리 삭제)
    for l = top downto 0:
        WRITE_ONCE(preds[l]->next[l], victim->next[l])
    # victim->next[]는 그대로 둔다 (규칙 5)

    gc_push(victim)                          # 지연 해제 목록에 넣는다 (7장)
    spin_unlock(&victim->lock)
    unlock_preds(preds, highest_locked)
    return 0
```

- **위층부터 뗀다.** L0에서 마지막에 떨어지므로, 다 떼어질 때까지 find가 그 노드를 볼 수 있다.
  그래서 insert의 "지워지는 중이면 다시 시도"가 규칙 8을 지켜 준다.
- **검증에 실패해도 `marked`는 되돌리지 않는다.** 이미 "없는 키"가 됐고, 떼는 일은 표시한 스레드만 한다.
  다시 find해서 새 preds로 재시도한다. victim 락을 쥔 채로 돌기 때문에 다른 스레드가 끼어들 수 없다.
- **`victim->height - 1 == found` 검사.** 넣는 중인 노드는 아래층부터 연결되므로 낮은 층에서만 보일 수 있다.
  `fully_linked` 검사와 함께, 반쯤 연결된 노드를 지우려 드는 일을 막는다.

### 4.5 range — 범위 세기 (락 없음)

```
range(lo, hi):
    # lo 바로 앞 노드까지 내려간다
    pred = head
    for l = SL_MAX_LEVEL-1 downto 0:
        curr = READ_ONCE(pred->next[l])
        while curr != NULL and curr->key < lo:
            pred = curr
            curr = READ_ONCE(pred->next[l])

    # L0을 따라가며 센다
    count = 0
    curr = READ_ONCE(pred->next[0])
    while curr != NULL and curr->key <= hi:
        if smp_load_acquire(&curr->fully_linked) and not READ_ONCE(curr->marked):
            count += 1
        curr = READ_ONCE(curr->next[0])
    return count
```

- 락을 잡지 않으므로 스캔 중에도 다른 스레드가 계속 넣고 지운다. 이게 가설 3("스캔 중에도 쓸 수 있나")의 근거다.
- 세는 동안 바뀐 키는 포함될 수도 빠질 수도 있다. `ds_ops.h`가 근사치를 허용한다.
- 스캔 길이가 100 ~ 1,000이라 루프 안에서 `cond_resched()`는 넣지 않는다.

### 4.6 init / destroy

```
init():
    head를 SL_MAX_LEVEL 층으로 할당 (kzalloc)
    head->key = 0, head->height = SL_MAX_LEVEL
    fully_linked = true, 락 초기화
    모든 층에서 head->next[l] = NULL          # kzalloc이 이미 0으로 채운다
    실패하면 -ENOMEM

destroy():                       # 한 스레드만 호출한다. 락이 필요 없다
    L0을 head부터 따라가며 모두 kfree (1024개마다 cond_resched)
    CPU별 지연 해제 목록을 모두 kfree
    (통계 옵션이 켜져 있으면) 재시도 횟수 등을 pr_info 한 줄로 출력
```

### 4.7 sl_random_height — 층 수 정하기

공유 헤더(`include/skiplist.h`)의 `sl_random_height()`를 v1과 **같이** 쓴다. 층 분포가 같아야 v1과 v2의 차이가 락 효과만 남는다.

```c
static inline unsigned int sl_random_height(void)
{
	u32 bits = get_random_u32();
	unsigned int height = 1;

	while (height < SL_MAX_LEVEL && (bits & 1U)) {
		height++;
		bits >>= 1;
	}

	return height;
}
```

- 난수 하나를 받아 **아래쪽 비트가 1인 동안** 층을 올린다(p = 1/2).
- 돌려주는 값은 층의 개수(1 ~ 20)다. 가장 높은 층 번호는 `height - 1`이다.
- 처음에는 v1 파일 안의 `static` 함수라서 가져다 쓸 수 없었고, v2에 `sl2_random_height()`라는 이름으로 복사해 두었다.
  PR #25(이은찬)가 함수를 공유 헤더로 옮기고 v2의 복사본을 지웠다. 내용은 같아서 층 분포는 바뀌지 않았다.

### 4.8 예약 키

측정 틀은 0과 `U64_MAX`를 넘기지 않는다. 그래도 v1과 반환값을 맞춘다.

| 연산 | 예약 키가 들어오면 |
|---|---|
| `insert`, `remove` | `-EINVAL` |
| `search` | `false` |
| `range` | `lo > hi`이면 0. `lo == 0`이면 1부터 센다 |

검사는 각 연산의 맨 앞, 락을 잡기 전에 한다.

---

## 5. 락 순서

**규칙: 항상 아래층부터 위층 순서로 잡는다. remove는 victim을 가장 먼저 잡는다.**

이 규칙이 교착 상태를 막는 이유는 "아래층부터"가 곧 "**키가 큰 노드부터**"이기 때문이다.

- find는 위층의 pred에서 출발해 아래층에서 오른쪽으로만 간다.
  그래서 `preds[0].key ≥ preds[1].key ≥ … ≥ preds[top].key`가 항상 성립한다.
- victim의 키는 모든 preds의 키보다 크다.
- 따라서 모든 스레드가 **키 내림차순**이라는 하나의 순서로 락을 잡는다.
  A가 X를 쥐고 Y를 기다리는 동안 B가 Y를 쥐고 X를 기다리는 원형 대기가 생길 수 없다.

부속 규칙

| 규칙                                                   | 이유                                                                                                     |
| ------------------------------------------------------ | -------------------------------------------------------------------------------------------------------- |
| 같은 노드는 한 번만 잠근다 (`pred != prev` 검사)       | 스핀락은 재진입이 안 된다. 두 번 잡으면 그 자리에서 멈춘다                                               |
| 풀 때도 같은 검사로 한 번만 푼다                       | 위와 짝                                                                                                  |
| 검증에 실패하면 **preds 락을 전부 풀고** 다시 find한다 | 락을 쥔 채로 다른 락을 기다리지 않게 한다                                                                |
| 락을 쥔 동안 잠들 수 있는 호출 금지                    | `kmalloc(GFP_KERNEL)`, `cond_resched()`, `pr_info` 반복 등. 할당은 락 전에, 해제(`kfree`)는 락을 푼 뒤에 |
| `spin_lock()`을 쓴다 (`_irqsave` 아님)                 | 워커는 전부 프로세스 문맥이고, 인터럽트 핸들러가 이 락을 잡지 않는다                                     |

`equal key ⇒ 같은 노드`인 이유: `preds[l-1]`은 `preds[l]` 자신이거나 거기서 오른쪽으로 간 노드다.
오른쪽으로 가면 키가 반드시 커지므로, 키가 같으면 같은 노드다. 그래서 `pred != prev` 비교 하나로 충분하다.

**lockdep.** 같은 종류의 스핀락을 최대 21개까지 겹쳐 잡는다(remove가 지울 노드 1개와 앞 노드 최대 20개를 잡을 때).
`CONFIG_PROVE_LOCKING`이 켜진 커널에서는 lockdep 경고가 난다. 측정 VM은 꺼져 있다.

### 기다리는 곳 두 군데

| 곳                            | 기다리는 대상                           | 금방 끝나는 이유                                                           |
| ----------------------------- | --------------------------------------- | -------------------------------------------------------------------------- |
| insert의 `fully_linked` 대기  | 다른 스레드의 insert가 연결을 끝내는 것 | 그 스레드는 스핀락을 쥐고 있어 선점되지 않는다. 포인터 몇 개만 쓰면 끝난다 |
| insert의 "지워지는 중" 재시도 | 다른 스레드의 remove가 떼기를 끝내는 것 | 그 스레드는 victim 락을 쥐고 있어 선점되지 않는다                          |

둘 다 `cpu_relax()`를 넣는다. VM에서는 vCPU 자체가 호스트에서 밀려날 수 있어서 가끔 길어질 수 있다(측정값이 튀는 원인 후보).

기다리는 곳이 사실상 하나 더 있다. insert의 검증이 "뒤 노드가 지워지는 중"이라서 실패하면, 그 삭제가 끝날 때까지 다시 찾기를 반복한다.
이 경로에는 `cpu_relax()`가 없다. 락을 쥔 스레드가 멈췄을 때 재시도 횟수가 크게 튀는 것을 측정에서 봤다(`docs/v2-contention.md` 4장).

---

## 6. 메모리 순서

탐색은 락 없이 읽는다. 그래서 **쓰는 쪽이 어떤 순서로 썼는지가 읽는 쪽에 그대로 보여야** 한다.
컴파일러와 CPU는 이 순서를 바꿀 수 있고, 막으려면 매크로를 써야 한다.

### 필드별 규칙

| 필드                                     | 쓰기                        | 읽기                                       | 비고                        |
| ---------------------------------------- | --------------------------- | ------------------------------------------ | --------------------------- |
| `key`, `height`                          | 공개 전에 일반 대입         | 일반 읽기                                  | 공개 후 불변                |
| 새 노드의 `next[l]` (공개 전)            | 일반 대입                   | —                                          | 아직 아무도 못 본다         |
| `pred->next[l]` ← 새 노드 (insert)       | `smp_store_release()`       | `READ_ONCE()`                              | **공개 지점**               |
| `pred->next[l]` ← victim의 다음 (remove) | `WRITE_ONCE()`              | `READ_ONCE()`                              | 이미 공개된 노드를 가리킨다 |
| `marked`                                 | `WRITE_ONCE()` (노드 락 안) | 락 밖 `READ_ONCE()` / 자기 락 안 일반 읽기 |                             |
| `fully_linked`                           | `smp_store_release()`       | `smp_load_acquire()`                       |                             |
| `gc_next`                                | 일반 대입                   | `destroy`에서만                            | 동시 접근 없음              |

락을 쥐고 **자기가 잠근 노드**의 필드를 읽을 때는 일반 읽기로 충분하다
(`pred->marked`, `pred->next[l]`의 검증). 그 값을 바꿀 수 있는 스레드가 없기 때문이다.

### 왜 필요한가

**1) `READ_ONCE` — 컴파일러가 두 번 읽지 못하게 한다.**

```c
curr = pred->next[l];		/* 컴파일러는 이 줄을 */
while (curr->key < key)		/* 여기서 pred->next[l]을 다시 읽는 코드로 바꿀 수 있다 */
```

두 번 읽으면 그 사이에 값이 바뀌어, 검사한 노드와 실제로 쓰는 노드가 달라진다.
`READ_ONCE`는 "정확히 한 번 읽어서 그 값을 쓴다"를 보장한다. `WRITE_ONCE`는 쓰기를 쪼개거나 합치지 못하게 한다.

**2) `smp_store_release` — 새 노드를 다 채운 뒤에 공개한다.**

```
insert 스레드                         탐색 스레드
node->key = 25
node->next[0] = succ
pred->next[0] = node   ← 공개         curr = pred->next[0]   (= node)
                                      curr->next[0] 를 읽는다
```

코드에서는 "채우고 → 공개" 순서지만, ARM64 CPU는 이 두 쓰기를 **다른 CPU에 뒤바뀐 순서로 보이게** 할 수 있다.
그러면 탐색 스레드가 `node`는 봤는데 `node->next[0]`은 아직 쓰레기 값인 순간이 생긴다 → 엉뚱한 주소를 따라가 커널이 죽는다.
`smp_store_release`는 "이 쓰기보다 앞선 쓰기가 먼저 보인다"를 보장한다.

읽는 쪽이 `READ_ONCE`로 충분한 이유: 포인터를 읽고 **그 포인터를 따라가서** 읽는 경우에는
CPU가 순서를 지킨다(주소 의존성). 커널의 `rcu_assign_pointer()` / `rcu_dereference()` 쌍이 정확히 이 조합이다.

**3) `fully_linked` — release / acquire 쌍.**

"모든 층 연결 → `fully_linked = true`" 순서가 읽는 쪽에도 그대로 보이게 한다.
여기는 포인터를 따라가는 관계가 아니라서 읽는 쪽도 `smp_load_acquire`로 맞춘다.

### x86과 ARM64

- **x86**은 쓰기 순서를 바꾸지 않는다. 위 매크로를 빼먹어도 대부분 멀쩡히 돈다.
- **ARM64**는 바꾼다. 최종 측정 머신이 ARM64(aarch64, 커널 5.4)라서 x86 VM에서 통과한 코드가 거기서만 죽을 수 있다.
  그래서 v2 PR마다 측정 VM에서 테스트를 한 번 더 돌린다(9장).
- 그래서 **"내 VM에서 돌아간다"를 근거로 매크로를 생략하지 않는다.** 위 표를 기준으로 코드 리뷰에서 한 줄씩 확인한다.

---

## 7. 지연 해제

remove가 떼어낸 노드를 바로 `kfree`하면, 그 노드를 지나가던 탐색이 해제된 메모리를 읽는다(use-after-free).
누가 아직 보고 있는지 알 방법이 없으므로 **`destroy`까지 해제를 미룬다.**

### CPU별 목록

전역 목록 하나에 락을 걸면 모든 remove가 그 락에서 줄을 선다. 노드별 락을 만든 의미가 없어진다.
그래서 **CPU마다 목록을 하나씩** 둔다.

```c
static DEFINE_PER_CPU(struct sl2_node *, sl_gc_head);

/* victim 락을 쥔 상태(선점 꺼짐)에서만 부른다 */
static void gc_push(struct sl2_node *n)
{
	n->gc_next = __this_cpu_read(sl_gc_head);
	__this_cpu_write(sl_gc_head, n);
}
```

- 스핀락을 쥐고 있으면 선점이 꺼져 있어서 도중에 다른 CPU로 옮겨 가지 않는다. 그래서 락도 원자 연산도 필요 없다.
- `destroy`는 `for_each_possible_cpu()`로 모든 목록을 돌며 해제한다.
- `next[]`는 건드리지 않는다(규칙 5). 그래서 연결용 필드 `gc_next`를 따로 둔다.

### 이 방식의 비용 (발표에서 한계로 말할 것)

1. **메모리가 측정 내내 늘어난다.** 측정 VM에서 가장 나쁜 조건(`nkeys` 100만, 8스레드, 0·50·50, 3초)으로
   재니 노드 약 500만 개에 606MB가 늘었다(2026-11-30). VM 메모리 7.8GiB 안에 들어온다.
   - 노드당 약 127바이트다. 측정 VM의 커널은 `kmalloc`의 최소 단위가 128바이트라서, 층 수가 낮은 노드도 128바이트를 차지한다.
     구조체 자체는 32 + 8 × 층 수 바이트다(계산값, 락 디버깅이 꺼진 빌드 기준. 층이 12개 이하면 128바이트 안에 든다).
   - 쌓이는 양은 성공한 remove 횟수에 비례한다. 측정 시간을 3초보다 늘리면 그만큼 더 는다.
   - 구현 전에는 "3초에 수백 MB, VM 메모리 4GB"로 어림했다. 위 실측값이 그 어림을 대신한다.
2. **공정성.** v1도 지운 노드를 `destroy`까지 모아 두므로 v1과 v2 사이는 조건이 같다.
   rbtree(`ds/rbtree_lock.c`)는 락을 푼 뒤 바로 `kfree`한다. rbtree만 측정 중에 해제 비용을 내지만,
   skip list 쪽은 해제된 메모리를 재사용하지 못해 매번 새(캐시에 없는) 메모리를 받는다.
   - 어느 쪽이 큰지 rbtree에서 직접 쟀다(`ds/rbtree_defer.c`, `bench_rbd`, 2026-11-30, `nkeys` 10만).
     해제를 `destroy`까지 미룬 rbtree는 바로 해제하는 rbtree보다 21 ~ 33% 느렸다
     (50·25·25와 0·50·50, 1·4스레드, 20쌍 모두).
   - 즉 v1·v2는 그만큼 불리한 조건에서 rbtree와 비교된다. rbtree에서 잰 값이라 skip list에서도 같은 크기인지는 모른다.
   - 정한 것(9장): 해제 방식은 그대로 두고, 발표에서 이 수치로 한계를 밝힌다.

메모리가 감당이 안 될 때의 대안은 RCU다: 각 연산을 `rcu_read_lock()`으로 감싸고 `kfree_rcu()`로 해제한다.
실측으로는 감당되므로 `destroy`에서 일괄 해제하는 방식을 유지한다(9장).

수치의 출처는 `docs/part-A-harness.md`의 "지금 상태"다.

---

## 8. 논문과 다른 점

| 항목        | 논문 (Java)              | 우리 (커널 C)                                                         | 이유                                        |
| ----------- | ------------------------ | --------------------------------------------------------------------- | ------------------------------------------- |
| 메모리 해제 | 가비지 컬렉터            | CPU별 지연 해제 목록, `destroy`에서 해제                              | 커널에는 GC가 없다                          |
| 락          | 재진입 가능한 락         | `spinlock_t` + 같은 노드 중복 잠금 방지                               | 스핀락은 재진입이 안 된다                   |
| 가시성      | `volatile` 필드          | `READ_ONCE` / `WRITE_ONCE` / `smp_store_release` / `smp_load_acquire` | C에는 Java의 `volatile` 보장이 없다         |
| 메모리 할당 | 재시도 루프 안에서 `new` | 락 전에 한 번 할당, 중복 키면 `kfree`                                 | 스핀락 안에서는 잠들 수 없다                |
| 재시도      | 즉시                     | `cpu_relax()` 후. insert의 검증 실패만 바로 다시 찾는다                                                      | 커널 스핀 대기 관례                         |
| contains    | find 후 판정             | 전용 탐색, 찾는 즉시 종료                                             | `preds[]`/`succs[]`를 채우지 않아도 된다    |
| 추가 연산   | 없음                     | `range`                                                               | 과제 요건(traverse)                         |
| 양 끝       | 머리·꼬리 센티넬         | 머리 센티넬만, 끝은 `NULL`                                            | v1과 같은 노드 구조와 검사 함수를 쓰기 위해 |
| 노드        | 한 덩어리                | 공유 `struct sl_node`를 끝에 품은 `struct sl2_node`                   | 위와 같음                                   |

알고리즘(검증 조건, 락 순서, 표시 순서)은 논문 그대로다.

---

## 9. 정한 것

구현 전에 물었던 일곱 가지와 그 답이다. 이슈 #14에서 정했고(2026-11-30), 수치는 `docs/part-A-harness.md`에 있다.

| # | 질문 | 누구와 | 답 |
| --- | --- | --- | --- |
| 1 | v2가 `struct sl_node`를 끝에 품는 방식으로 가나 | B | 2장대로 구현했다. B의 헤더와 검사 함수는 고치지 않았고, `sl_validate(&sl2_head->base, …)`를 그대로 부른다. 측정 VM(커널 5.4, aarch64)에서 빌드 경고 0 |
| 2 | 층 수 함수를 공유 헤더로 옮기나 | B | 옮겼다. `include/skiplist.h`의 `sl_random_height()` 하나를 v1과 v2가 같이 쓴다 (PR #25, 이은찬. 4.7절) |
| 3 | 해제 시점이 구현마다 다른 것을 어떻게 하나 | A | 그대로 둔다. v1·v2는 `destroy`까지 모으고 rbtree는 바로 `kfree`한다. 차이는 `bench_rbd` 실측(미루면 21 ~ 33% 느림)으로 발표에서 밝힌다(7장) |
| 4 | 지연 해제의 메모리 사용량이 감당되나 | A | 감당된다. 100만 키 · 8스레드 · 0·50·50에서 606MB(7장). `kfree_rcu`로 바꾸지 않는다 |
| 5 | 커널 5.4 빌드 호환을 계속 지키나 | A | 지킨다. 측정 VM이 5.4다 |
| 6 | ARM64에서 스트레스 테스트를 누가 돌리나 | A | 이우신이 자기 VM에서 먼저 돌리고, v2 PR마다 강성준이 측정 VM(ARM64, 커널 5.4)에서 한 번 더 돌린다. 그대로 따라 돌릴 수 있게 PR 설명에 빌드 옵션, `insmod` 순서, 기대 출력을 적는다 |
| 7 | 통계 카운터의 옵션 이름과 출력 형식 | A, D | 옵션은 `make SL2_STATS=1`(`-DSL2_STATS`와 같다). 형식은 `STAT,<ds>,<이름>=<값>,...`로 통일하고, v2는 `destroy`에서 `STAT,sl2,insert_retry=,remove_retry=,insert_wait_link=,insert_wait_unlink=` 한 줄을 남긴다. 검증 실패(앞 둘)와 같은 키 대기(뒤 둘)를 따로 센다. 옵션을 끄면 카운터 코드가 남지 않는다. STAT 줄을 모으는 일은 이우신이 맡았다(`scripts/sl2_stats.sh`, 별도 PR). `run_bench.sh`는 STAT 줄을 읽지 않는다 |

7번에서 답과 다르게 구현한 것이 하나 있다. 답은 "스레드별 카운터를 `BENCH_CACHE_ALIGN`(128바이트)으로 정렬"이었는데,
구현은 CPU별 변수(`DEFINE_PER_CPU`)를 쓴다. CPU마다 메모리 영역이 따로라서 서로 같은 캐시 라인을 건드리지 않으므로
정렬의 목적(false sharing 방지)은 같다. `ds_ops`에는 구현에 스레드별 자리를 넘겨줄 방법이 없어서 이 방식을 골랐다.

### 알려진 제약

- **lockdep.** 같은 종류의 스핀락을 최대 21개까지 겹쳐 잡는다(5장). lockdep이 켜진 커널은 이걸 경고하고,
  `spin_lock_nested()`의 하위 분류도 8개뿐이라 깔끔히 풀 수 없다. 우분투 기본 커널은 lockdep이 꺼져 있어 문제없다.
- **1스레드 비용.** 경쟁이 없어도 insert 한 번에 락을 평균 2개 잡고 푼다. 그래서 v1(1개)보다 느릴 것으로 봤는데,
  1차 측정(2026-11-30, `nkeys` 10만)에서는 1스레드에서 v1과 같았다(`sl2`가 `sl1`의 1.01 ~ 1.05배).
- **노드 크기.** 락·표시·`gc_next` 때문에 v1보다 노드가 크다. 캐시에 들어가는 노드 수가 줄어든다.

---

## 10. 구현 순서와 확인 방법

PR은 단계 하나씩 작게 올린다. 각 단계는 앞 단계가 통과한 뒤에 시작한다.

| 단계 | 내용 | 확인 방법 |
|---|---|---|
| 0 | 이 문서 | B 리뷰, 9장 확정 |
| 1 | `init` / `destroy` / `search` / `insert` + Makefile의 `bench_sl2` | 측정 틀 기본값(탐색 100%): 미리 채우기가 insert를, 워커가 search를 부른다. `nthreads=1,2,4,8`에서 RESULT 출력, `rmmod` 정상 |
| 2 | `remove` + 지연 해제 | 측정 틀에 `search_pct=50 insert_pct=25`를 줘서 삭제를 섞는다. `errors=0`인지 본다 |
| 3 | `range` | 단일 스레드 테스트에서 넣은 개수와 `range` 결과가 같은지 확인 |
| 4 | v2 테스트 모듈 | 아래 "테스트 모듈". 같은 키가 겹치는 동시성 테스트 10번 연속 통과 |
| 5 | 통계 카운터 (`make SL2_STATS=1`) | 1스레드에서 네 값이 모두 0, 8스레드·키 64개에서 0보다 큰지 확인. 옵션을 끈 빌드에서 처리량이 그대로인지 확인 |

확인 결과 (2026-11-30, 측정 VM: 커널 5.4, aarch64. 출처는 `docs/part-A-harness.md`)

- 빌드 경고 0, 단일 스레드 테스트 52개 통과, 동시성 테스트 10번 연속 통과.
- 메모리는 가장 나쁜 조건에서 606MB가 늘었다(7장).
- 1차 비교 측정에서 225번이 모두 정상이었다. 처리량 표도 같은 문서에 있다.

매 단계 공통

- `nkeys=1000`부터 시작해 1만 → 10만 → 100만으로 올린다.
- 다른 터미널에 `dmesg -w`를 띄우고, `insmod` 전에 `sync`. 실험 전 VM 스냅샷.

### 측정 틀로 확인하는 것

측정 틀(PR #9)은 RESULT 다음에 확인용 줄을 하나 더 남긴다.

```
bench: sl2: insert_ok=... remove_ok=... errors=... size=...
```

- `errors`는 `ds_ops` 규칙에 없는 반환값의 개수다. **항상 0이어야 한다.**
- `size`는 끝났을 때 들어 있어야 할 원소 수(`nkeys + insert_ok − remove_ok`)다.
  측정 틀이 세어 주므로 v2가 성공 횟수를 따로 셀 필요가 없다.
- 측정 틀은 구조 검사를 부르지 않는다. 구조가 깨졌는지는 아래 테스트 모듈로 본다.

### 테스트 모듈 (v1과 같은 방식)

v1 테스트는 구현 파일을 통째로 포함해 내부 상태를 검사 함수에 넘긴다. v2도 같은 방식으로 만든다.

```c
/* tests/skiplist_v2_test.c */
#include "skiplist_validate.h"
#include "../ds/skiplist_v2.c"		/* 내부의 head에 접근하려고 포함한다 */
```

| 파일 | 내용 | 본뜬 것 |
|---|---|---|
| `tests/skiplist_v2_test.c` | 단일 스레드: 넣기·중복·찾기·지우기·range, 단계마다 구조 검사 | `tests/skiplist_v1_test.c` |
| `tests/skiplist_v2_concurrent_test.c` | 스레드 4개가 같은 키 256개를 동시에 삽입 → 삭제 → 재삽입 | `tests/skiplist_v1_concurrent_test.c` |

- Makefile에는 v1처럼 옵션으로 넣는다: `make SL_V2_TEST=1 SL_V2_CONCURRENT_TEST=1`.
  테스트 모듈에는 `ds/skiplist_v2.o`를 따로 연결하지 않는다(포함했으므로). `tests/skiplist_validate.o`만 연결한다.
- **구조 검사.** `sl_validate(&head->base, expected_count)`를 부른다. L0 오름차순, 층 포함 관계, 개수를 확인해 준다.
- **표시 검사.** `sl_validate`는 `marked`·`fully_linked`를 모른다. L0을 돌며 연결된 노드가 모두
  `fully_linked`이고 `marked`가 아닌지 보는 `sl2_check_flags()`를 테스트 파일에 둔다.
- **전제 조건(B 문서).** 워커가 모두 끝난 뒤, 스핀락을 쥐지 않은 프로세스 문맥에서 부른다.
- v1의 동시성 테스트는 단계마다 같은 종류의 연산만 경쟁시킨다. 삽입·삭제·탐색이 섞이는 경우는
  측정 틀의 작업 비율(위)과 키를 1 ~ 64로 좁힌 실행(`nkeys=32`)으로 보완한다.
