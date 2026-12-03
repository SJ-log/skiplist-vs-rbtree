// SPDX-License-Identifier: GPL-2.0
/*
 * rbtree_lock.c - 커널 rbtree + 전역 락 하나 (비교 기준)
 *
 * 기본은 spinlock이다 (bench_rb). RB_RWLOCK을 정의하면 rwlock을 써서
 * 탐색과 범위 탐색이 읽기 락을 잡는다 (bench_rbw). ds/rbtree_rw.c가
 * 이 파일을 그대로 포함한다.
 *
 * 삭제한 노드는 락을 푼 뒤 바로 kfree한다. 모든 접근이 전역 락 안에서
 * 일어나서, 락 밖에서 이 노드를 보고 있는 스레드가 없기 때문이다.
 *
 * RBT_DEFER_FREE를 정의하면 지운 노드를 destroy까지 모아 둔다
 * (bench_rbd, ds/rbtree_defer.c). skip list와 해제 방식을 맞췄을 때
 * 처리량이 얼마나 달라지는지 보는 비교 실험용이다.
 */
#include <linux/errno.h>
#include <linux/rbtree.h>
#include <linux/sched.h>
#include <linux/slab.h>
#include <linux/spinlock.h>
#include <linux/types.h>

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

#define RBT_RESCHED_MASK	1023

#ifdef RBT_DEFER_FREE
#define RBT_DEFER		1
#define RBT_SUFFIX		"d"
#else
#define RBT_DEFER		0
#define RBT_SUFFIX		""
#endif

struct rbt_key {
	union {
		struct rb_node node;
		/* 트리에서 뺀 뒤에만 쓴다 (RBT_DEFER_FREE) */
		struct rbt_key *retired_next;
	};
	u64 key;
};

static struct rb_root rbt_root = RB_ROOT;
/* 지운 뒤 해제를 미룬 노드. 쓰기 락 안에서만 건드린다 */
static struct rbt_key *rbt_retired;

#ifdef RB_RWLOCK
#define RBT_NAME		"rbw" RBT_SUFFIX
static DEFINE_RWLOCK(rbt_lock);
#define rbt_read_lock()		read_lock(&rbt_lock)
#define rbt_read_unlock()	read_unlock(&rbt_lock)
#define rbt_write_lock()	write_lock(&rbt_lock)
#define rbt_write_unlock()	write_unlock(&rbt_lock)
#else
#define RBT_NAME		"rb" RBT_SUFFIX
static DEFINE_SPINLOCK(rbt_lock);
#define rbt_read_lock()		spin_lock(&rbt_lock)
#define rbt_read_unlock()	spin_unlock(&rbt_lock)
#define rbt_write_lock()	spin_lock(&rbt_lock)
#define rbt_write_unlock()	spin_unlock(&rbt_lock)
#endif

/* 락을 잡은 채로 부른다 */
static struct rbt_key *rbt_find_locked(u64 key)
{
	struct rb_node *n = rbt_root.rb_node;

	while (n) {
		struct rbt_key *e = rb_entry(n, struct rbt_key, node);

		PATH_VISIT(n);
		if (key < e->key)
			n = n->rb_left;
		else if (key > e->key)
			n = n->rb_right;
		else
			return e;
		if (n)
			PATH_MOVE();
	}
	return NULL;
}

static int rbt_init(void)
{
	rbt_root = RB_ROOT;
	rbt_retired = NULL;
	return 0;
}

static int rbt_insert(u64 key)
{
	struct rb_node **link, *parent = NULL;
	struct rbt_key *new;

	/* 스핀락 안에서는 잠들 수 없으므로 락을 잡기 전에 할당한다 */
	new = kmalloc(sizeof(*new), GFP_KERNEL);
	if (!new)
		return -ENOMEM;
	new->key = key;

	rbt_write_lock();
	link = &rbt_root.rb_node;
	while (*link) {
		struct rbt_key *e = rb_entry(*link, struct rbt_key, node);

		parent = *link;
		if (key < e->key) {
			link = &parent->rb_left;
		} else if (key > e->key) {
			link = &parent->rb_right;
		} else {
			rbt_write_unlock();
			kfree(new);
			return -EEXIST;
		}
	}
	rb_link_node(&new->node, parent, link);
	rb_insert_color(&new->node, &rbt_root);
	rbt_write_unlock();
	return 0;
}

static bool rbt_search(u64 key)
{
	bool found;

	rbt_read_lock();
	found = rbt_find_locked(key) != NULL;
	rbt_read_unlock();
	return found;
}

static int rbt_remove(u64 key)
{
	struct rbt_key *e;

	rbt_write_lock();
	e = rbt_find_locked(key);
	if (e) {
		rb_erase(&e->node, &rbt_root);
		if (RBT_DEFER) {
			e->retired_next = rbt_retired;
			rbt_retired = e;
		}
	}
	rbt_write_unlock();

	if (!e)
		return -ENOENT;
	if (!RBT_DEFER)
		kfree(e);
	return 0;
}

static u64 rbt_range(u64 lo, u64 hi)
{
	struct rb_node *n, *first = NULL;
	u64 count = 0;

	if (lo > hi)
		return 0;

	rbt_read_lock();
	/* lower bound: 키가 lo 이상인 노드 중 가장 작은 것 */
	n = rbt_root.rb_node;
	while (n) {
		if (rb_entry(n, struct rbt_key, node)->key >= lo) {
			first = n;
			n = n->rb_left;
		} else {
			n = n->rb_right;
		}
	}
	for (n = first; n; n = rb_next(n)) {
		if (rb_entry(n, struct rbt_key, node)->key > hi)
			break;
		count++;
	}
	rbt_read_unlock();
	return count;
}

/* 한 스레드에서만 불린다. 락은 필요 없다 */
static void rbt_destroy(void)
{
	struct rbt_key *e, *tmp;
	unsigned long freed = 0;

	rbtree_postorder_for_each_entry_safe(e, tmp, &rbt_root, node) {
		kfree(e);
		if (!(++freed & RBT_RESCHED_MASK))
			cond_resched();
	}
	rbt_root = RB_ROOT;

	/* 해제를 미룬 노드. 기본 빌드에서는 비어 있다 */
	while (rbt_retired) {
		e = rbt_retired;
		rbt_retired = e->retired_next;
		kfree(e);
		if (!(++freed & RBT_RESCHED_MASK))
			cond_resched();
	}
}

struct ds_ops bench_ds = {
	.name    = RBT_NAME,
	.init    = rbt_init,
	.insert  = rbt_insert,
	.search  = rbt_search,
	.remove  = rbt_remove,
	.range   = rbt_range,
	.destroy = rbt_destroy,
};
