// SPDX-License-Identifier: GPL-2.0
/*
 * skiplist_v2.c - lazy skip list, 노드별 락
 *
 * Herlihy, Lev, Luchangco, Shavit,
 * "A Simple Optimistic Skiplist Algorithm" (SIROCCO 2007).
 * 설계는 docs/v2-design.md 에 있다.
 *
 * search 와 range 는 락을 잡지 않는다. insert 와 remove 는 포인터가
 * 바뀌는 노드만 잠근다.
 *
 * 규칙 (docs/v2-design.md 3장)
 *  - 노드 X의 next[]는 X의 락을 쥔 스레드만 바꾼다.
 *  - marked 는 그 노드의 락을 쥐고 false -> true 로 한 번만 바뀐다.
 *  - fully_linked 는 false -> true 로 한 번만 바뀐다.
 *  - key 와 height 는 노드를 공개한 뒤로 바뀌지 않는다.
 *  - 지운 노드의 next[]는 건드리지 않는다. 그 위에 서 있던 탐색이
 *    계속 앞으로 갈 수 있어야 한다.
 *  - 지운 노드는 destroy 전까지 kfree 하지 않는다.
 *  - 락은 아래층부터 잡는다. 키가 큰 노드부터 잡는 것과 같다.
 *    remove 는 지울 노드를 가장 먼저 잡는다.
 *
 * -DSL2_DEBUG 로 빌드하면 destroy 가 남은 노드와 지운 노드의 개수를
 * 한 줄로 남긴다. 측정 틀의 size, remove_ok 와 맞춰 본다.
 *
 * -DSL2_STATS 로 빌드하면 재시도와 대기 횟수를 세고 destroy 가 STAT 한 줄로
 * 남긴다. 세는 것 자체가 비용이므로 처리량을 재는 빌드에서는 켜지 않는다.
 */
#include <linux/compiler.h>
#include <linux/cpumask.h>
#include <linux/errno.h>
#include <linux/kernel.h>
#include <linux/overflow.h>
#include <linux/percpu.h>
#include <linux/printk.h>
#include <linux/processor.h>
#include <linux/random.h>
#include <linux/sched.h>
#include <linux/slab.h>
#include <linux/spinlock.h>
#include <linux/string.h>
#include <asm/barrier.h>

#include "ds_ops.h"

#ifdef DS_PATH_STATS
static u64 path_candidates;
static u64 path_moves;
#define PATH_VISIT(n) do { if (n) path_candidates++; } while (0)
#define PATH_MOVE() (path_moves++)
#else
#define PATH_VISIT(n) do { } while (0)
#define PATH_MOVE() do { } while (0)
#endif
#include "skiplist.h"

#define SL2_KEY_MAX	(~(u64)0)

/* 확인용 출력. 측정 빌드에서는 아무것도 남기지 않는다. */
#ifdef SL2_DEBUG
#define sl2_dbg(fmt, ...)	pr_info(fmt, ##__VA_ARGS__)
#else
#define sl2_dbg(fmt, ...)	no_printk(fmt, ##__VA_ARGS__)
#endif

/*
 * 분석용 카운터. CPU마다 따로 둬서 스레드끼리 같은 캐시 라인을 건드리지
 * 않게 한다. 옵션을 끄면 코드가 남지 않는다.
 *
 *  insert_retry       insert 가 앞 노드를 잠근 뒤 검증에 실패해 다시 찾은 횟수
 *  remove_retry       remove 가 앞 노드를 잠근 뒤 검증에 실패해 다시 찾은 횟수
 *  insert_wait_link   같은 키를 다른 스레드가 넣는 중이라 기다린 횟수
 *                     (기다린 뒤 -EEXIST 로 끝난다. 다시 찾지는 않는다)
 *  insert_wait_unlink 같은 키가 지워지는 중이라 다시 찾은 횟수
 *
 * 앞의 둘은 "검증 실패", 뒤의 둘은 "같은 키를 두고 기다림"이다.
 */
#ifdef SL2_STATS
struct sl2_stats {
	u64 insert_retry;
	u64 remove_retry;
	u64 insert_wait_link;
	u64 insert_wait_unlink;
};

static DEFINE_PER_CPU(struct sl2_stats, sl2_stats);

/* 스핀락 밖에서도 부른다. this_cpu_inc()는 선점돼도 안전하다. */
#define sl2_stat_inc(field)	this_cpu_inc(sl2_stats.field)

/* 워커가 모두 끝난 뒤 destroy 에서만 부른다. 합계를 남기고 0으로 되돌린다. */
static void sl2_stats_report(void)
{
	struct sl2_stats sum = {};
	struct sl2_stats *st;
	int cpu;

	for_each_possible_cpu(cpu) {
		st = per_cpu_ptr(&sl2_stats, cpu);
		sum.insert_retry += st->insert_retry;
		sum.remove_retry += st->remove_retry;
		sum.insert_wait_link += st->insert_wait_link;
		sum.insert_wait_unlink += st->insert_wait_unlink;
		memset(st, 0, sizeof(*st));
	}

	pr_info("STAT,sl2,insert_retry=%llu,remove_retry=%llu,insert_wait_link=%llu,insert_wait_unlink=%llu\n",
		sum.insert_retry, sum.remove_retry,
		sum.insert_wait_link, sum.insert_wait_unlink);
}
#else
#define sl2_stat_inc(field)	do { } while (0)
static inline void sl2_stats_report(void) { }
#endif

/* ---- 1. 노드 ---- */

/*
 * 공유 구조 struct sl_node 를 끝에 품는다. next[]가 가리키는 것은 base 이고,
 * 락이나 표시가 필요하면 to_sl2()로 바깥 구조체를 꺼낸다.
 * 이렇게 하면 &node->base 를 sl_validate()에 그대로 넘길 수 있다.
 *
 * marked 와 fully_linked 는 비트필드로 합치지 않는다. 서로 다른 스레드가
 * 따로 쓰므로 바이트가 달라야 한다.
 */
struct sl2_node {
	spinlock_t lock;	/* 이 노드의 next[]와 marked 를 지킨다 */
	bool marked;		/* 논리적으로 삭제됨 */
	bool fully_linked;	/* 모든 층에 연결 완료 */
	struct sl2_node *gc_next;	/* 지연 해제 목록. next[]와 따로 둔다 */
	struct sl_node base;	/* key, height, next[]. 반드시 마지막 멤버 */
};

#define to_sl2(n)	container_of(n, struct sl2_node, base)

static struct sl2_node *sl2_head;

/*
 * 지운 노드를 destroy 까지 모아 두는 목록. CPU마다 하나씩 둔다.
 * 전역 목록 하나에 락을 걸면 모든 remove 가 거기서 줄을 선다.
 */
static DEFINE_PER_CPU(struct sl2_node *, sl2_gc_head);

/*
 * 스핀락을 쥔 상태에서만 부른다. 선점이 꺼져 있어 도중에 다른 CPU로
 * 옮겨 가지 않으므로 락도 원자 연산도 필요 없다.
 */
static void sl2_gc_push(struct sl2_node *node)
{
	node->gc_next = __this_cpu_read(sl2_gc_head);
	__this_cpu_write(sl2_gc_head, node);
}

/* 잠들 수 있다. 스핀락을 잡기 전에 부른다. */
static struct sl2_node *sl2_alloc_node(u64 key, unsigned int height)
{
	struct sl2_node *node;

	if (!height || height > SL_MAX_LEVEL)
		return NULL;

	node = kzalloc(struct_size(node, base.next, height), GFP_KERNEL);
	if (!node)
		return NULL;

	spin_lock_init(&node->lock);
	node->base.key = key;
	node->base.height = height;
	return node;
}

/* ---- 2. 자리 찾기와 락 ---- */

/*
 * 락 없이 각 층의 앞 노드와 뒤 노드를 모은다.
 *
 * preds[level]: key보다 작은 마지막 노드. 없으면 머리 노드.
 * succs[level]: 그 다음 노드. 그 층의 끝이면 NULL.
 *
 * key를 찾았으면 처음 발견한 층 번호를, 못 찾았으면 -1을 돌려준다.
 * 결과는 돌려준 순간 이미 낡았을 수 있다. 쓰기 전에 락을 잡고 검증한다.
 */
static int sl2_find(u64 key, struct sl_node **preds, struct sl_node **succs)
{
	struct sl_node *pred = &sl2_head->base;
	struct sl_node *curr;
	int found = -1;
	int level;

	for (level = SL_MAX_LEVEL - 1; level >= 0; level--) {
		curr = READ_ONCE(pred->next[level]);

		while (curr && curr->key < key) {
			pred = curr;
			curr = READ_ONCE(pred->next[level]);
		}

		if (found < 0 && curr && curr->key == key)
			found = level;

		preds[level] = pred;
		succs[level] = curr;
	}

	return found;
}

/*
 * 0층부터 top층까지 앞 노드를 잠그고, find가 본 상태가 그대로인지 검증한다.
 * 같은 노드가 여러 층의 앞 노드면 한 번만 잠근다. 같은 노드는 연속한
 * 층에서만 반복되므로 바로 앞 층과만 비교하면 된다.
 *
 * 실패해도 그때까지 잡은 락은 쥐고 있다. 호출한 쪽이
 * sl2_unlock_preds(preds, *highest_locked)로 푼다.
 */
static bool sl2_lock_preds_for_insert(struct sl_node **preds,
				      struct sl_node **succs, int top,
				      int *highest_locked)
{
	struct sl2_node *pred, *prev = NULL;
	struct sl_node *succ;
	bool valid = true;
	int level;

	*highest_locked = -1;

	for (level = 0; valid && level <= top; level++) {
		pred = to_sl2(preds[level]);
		succ = succs[level];

		if (pred != prev) {
			spin_lock(&pred->lock);
			*highest_locked = level;
			prev = pred;
		}

		/*
		 * pred 는 내가 잠갔으므로 marked 와 next[]를 그냥 읽는다.
		 * succ 는 잠그지 않았으므로 READ_ONCE()로 읽는다.
		 */
		valid = !pred->marked &&
			(!succ || !READ_ONCE(to_sl2(succ)->marked)) &&
			pred->base.next[level] == succ;
	}

	return valid;
}

/*
 * remove 용. victim 은 이미 잠겨 있고 marked 다.
 * 각 층에서 앞 노드가 아직 victim 을 가리키는지 검증한다.
 */
static bool sl2_lock_preds_for_remove(struct sl_node **preds,
				      const struct sl2_node *victim, int top,
				      int *highest_locked)
{
	struct sl2_node *pred, *prev = NULL;
	bool valid = true;
	int level;

	*highest_locked = -1;

	for (level = 0; valid && level <= top; level++) {
		pred = to_sl2(preds[level]);

		if (pred != prev) {
			spin_lock(&pred->lock);
			*highest_locked = level;
			prev = pred;
		}

		valid = !pred->marked &&
			pred->base.next[level] == &victim->base;
	}

	return valid;
}

static void sl2_unlock_preds(struct sl_node **preds, int highest_locked)
{
	struct sl2_node *pred, *prev = NULL;
	int level;

	for (level = 0; level <= highest_locked; level++) {
		pred = to_sl2(preds[level]);
		if (pred != prev) {
			spin_unlock(&pred->lock);
			prev = pred;
		}
	}
}

/* ---- 3. 연산 ---- */

/* 락을 잡지 않는다. 찾는 즉시 끝낸다. */
static bool sl2_search(u64 key)
{
	const struct sl_node *pred, *curr;
	const struct sl2_node *node;
	int level;

	if (!key || key == SL2_KEY_MAX)
		return false;

	pred = &sl2_head->base;

	for (level = SL_MAX_LEVEL - 1; level >= 0; level--) {
		curr = READ_ONCE(pred->next[level]);
		PATH_VISIT(curr);

		while (curr && curr->key < key) {
			PATH_MOVE();
			pred = curr;
			curr = READ_ONCE(pred->next[level]);
		PATH_VISIT(curr);
		}

		if (curr && curr->key == key) {
			node = to_sl2(curr);
			return smp_load_acquire(&node->fully_linked) &&
			       !READ_ONCE(node->marked);
		}
	}

	return false;
}

/* 잠들 수 있는 문맥에서 부른다. 노드는 락을 잡기 전에 할당한다. */
static int sl2_insert(u64 key)
{
	struct sl_node *preds[SL_MAX_LEVEL];
	struct sl_node *succs[SL_MAX_LEVEL];
	struct sl2_node *node, *other;
	int top, found, highest_locked, level;

	if (!key || key == SL2_KEY_MAX)
		return -EINVAL;

	node = sl2_alloc_node(key, sl_random_height());
	if (!node)
		return -ENOMEM;
	top = node->base.height - 1;

	for (;;) {
		found = sl2_find(key, preds, succs);

		if (found >= 0) {
			other = to_sl2(succs[found]);

			if (!READ_ONCE(other->marked)) {
				/*
				 * 다른 스레드가 넣는 중일 수 있다. 그 스레드는
				 * 스핀락을 쥐고 있어 곧 끝난다.
				 */
				if (!smp_load_acquire(&other->fully_linked)) {
					sl2_stat_inc(insert_wait_link);
					while (!smp_load_acquire(&other->fully_linked))
						cpu_relax();
				}
				kfree(node);
				return -EEXIST;
			}

			/* 지워지는 중이다. 다 떼어질 때까지 다시 찾는다. */
			sl2_stat_inc(insert_wait_unlink);
			cpu_relax();
			continue;
		}

		if (!sl2_lock_preds_for_insert(preds, succs, top,
					       &highest_locked)) {
			sl2_unlock_preds(preds, highest_locked);
			sl2_stat_inc(insert_retry);
			continue;
		}

		/* 새 노드를 먼저 채운다. 아직 아무도 못 본다. */
		for (level = 0; level <= top; level++)
			node->base.next[level] = succs[level];

		/*
		 * 아래층부터 공개한다. smp_store_release()는 위에서 채운
		 * next[]가 먼저 보이게 한다. 읽는 쪽은 READ_ONCE()로 충분하다.
		 */
		for (level = 0; level <= top; level++)
			smp_store_release(&preds[level]->next[level],
					  &node->base);

		/* 이 순간부터 "있는 키"다. */
		smp_store_release(&node->fully_linked, true);

		sl2_unlock_preds(preds, highest_locked);
		return 0;
	}
}

/*
 * 두 단계로 지운다.
 *  1. victim 을 잠그고 marked 를 켠다 (논리 삭제). 이 순간부터 "없는 키"다.
 *  2. 앞 노드를 잠그고 검증한 뒤 포인터를 뗀다 (물리 삭제).
 *
 * 2에서 검증이 실패하면 앞 노드 락만 풀고 다시 찾는다. victim 락과
 * marked 는 그대로 둔다. 표시한 스레드만 그 노드를 뗄 수 있다.
 */
static int sl2_remove(u64 key)
{
	struct sl_node *preds[SL_MAX_LEVEL];
	struct sl_node *succs[SL_MAX_LEVEL];
	struct sl2_node *victim = NULL;
	bool is_marked = false;
	int top = -1;
	int found, highest_locked, level;

	if (!key || key == SL2_KEY_MAX)
		return -EINVAL;

	for (;;) {
		found = sl2_find(key, preds, succs);

		if (!is_marked) {
			if (found < 0)
				return -ENOENT;

			victim = to_sl2(succs[found]);

			/*
			 * 다 연결됐고, 맨 위층에서 찾았고, 아직 안 지워진
			 * 노드만 지운다. 넣는 중인 노드는 아래층부터 연결되므로
			 * 낮은 층에서만 보일 수 있다.
			 */
			if (!smp_load_acquire(&victim->fully_linked) ||
			    (int)victim->base.height - 1 != found ||
			    READ_ONCE(victim->marked))
				return -ENOENT;

			top = found;
			spin_lock(&victim->lock);

			/* 락을 잡는 사이에 다른 스레드가 먼저 지웠을 수 있다. */
			if (victim->marked) {
				spin_unlock(&victim->lock);
				return -ENOENT;
			}

			WRITE_ONCE(victim->marked, true);
			is_marked = true;
		}

		if (!sl2_lock_preds_for_remove(preds, victim, top,
					       &highest_locked)) {
			sl2_unlock_preds(preds, highest_locked);
			sl2_stat_inc(remove_retry);
			cpu_relax();
			continue;
		}

		/*
		 * 위층부터 뗀다. 0층에서 마지막에 떨어지므로 다 떼어질
		 * 때까지 find 가 이 노드를 본다. victim 의 next[]는 그대로 둔다.
		 */
		for (level = top; level >= 0; level--)
			WRITE_ONCE(preds[level]->next[level],
				   victim->base.next[level]);

		sl2_gc_push(victim);

		spin_unlock(&victim->lock);
		sl2_unlock_preds(preds, highest_locked);
		return 0;
	}
}

/*
 * lo 이상 hi 이하인 키의 개수. 락을 잡지 않는다.
 *
 * 0층을 따라가며 "다 연결됐고 지워지지 않은" 노드만 센다. 세는 동안
 * 다른 스레드가 넣거나 지운 키는 포함될 수도 빠질 수도 있다.
 * ds_ops.h 가 근사치를 허용한다.
 */
static u64 sl2_range(u64 lo, u64 hi)
{
	const struct sl_node *pred, *curr = NULL;
	const struct sl2_node *node;
	u64 count = 0;
	int level;

	if (lo > hi || hi == 0 || lo == SL2_KEY_MAX)
		return 0;

	if (lo == 0)
		lo = 1;

	/* lo 바로 앞 노드까지 내려간다. 끝나면 curr 는 0층의 첫 후보다. */
	pred = &sl2_head->base;
	for (level = SL_MAX_LEVEL - 1; level >= 0; level--) {
		curr = READ_ONCE(pred->next[level]);

		while (curr && curr->key < lo) {
			pred = curr;
			curr = READ_ONCE(pred->next[level]);
		}
	}

	while (curr && curr->key <= hi) {
		node = to_sl2(curr);
		if (smp_load_acquire(&node->fully_linked) &&
		    !READ_ONCE(node->marked))
			count++;
		curr = READ_ONCE(curr->next[0]);
	}

	return count;
}

/* ---- 4. 만들기와 없애기 ---- */

static int sl2_init(void)
{
	if (sl2_head)
		return -EBUSY;

	sl2_head = sl2_alloc_node(0, SL_MAX_LEVEL);
	if (!sl2_head)
		return -ENOMEM;

	sl2_head->fully_linked = true;
	return 0;
}

/* 워커가 모두 끝난 뒤 한 스레드만 부른다. 락이 필요 없다. */
static void sl2_destroy(void)
{
	struct sl_node *node, *next;
	struct sl2_node *gc, *gc_next;
	unsigned int batch = 0;
	u64 live = 0, retired = 0;
	int cpu;

	if (!sl2_head)
		return;

	node = sl2_head->base.next[0];
	while (node) {
		next = node->next[0];
		kfree(to_sl2(node));
		node = next;
		live++;

		if (++batch == 1024) {
			cond_resched();
			batch = 0;
		}
	}

	/* 지운 노드는 워커가 모두 끝난 지금에야 해제한다. */
	for_each_possible_cpu(cpu) {
		gc = per_cpu(sl2_gc_head, cpu);
		per_cpu(sl2_gc_head, cpu) = NULL;

		while (gc) {
			gc_next = gc->gc_next;
			kfree(gc);
			gc = gc_next;
			retired++;

			if (++batch == 1024) {
				cond_resched();
				batch = 0;
			}
		}
	}

	kfree(sl2_head);
	sl2_head = NULL;

	sl2_dbg("sl2: destroy: live=%llu retired=%llu\n", live, retired);
	sl2_stats_report();
}

struct ds_ops bench_ds = {
	.name    = "sl2",
	.init    = sl2_init,
	.insert  = sl2_insert,
	.search  = sl2_search,
	.remove  = sl2_remove,
	.range   = sl2_range,
	.destroy = sl2_destroy,
};
