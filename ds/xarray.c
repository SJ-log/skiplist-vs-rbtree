// SPDX-License-Identifier: GPL-2.0
/*
 * xarray.c - 커널 XArray (읽기는 락 없이, 쓰기는 락 하나)
 *
 * 커널이 페이지 캐시에 쓰는 구조다. 키를 인덱스로 쓰고, 키마다 작은
 * 객체를 하나 할당해 그 포인터를 넣는다. 다른 구현처럼 삽입마다
 * kmalloc 을 한 번 하게 해서 할당 비용 조건을 맞춘다.
 *
 * 동시성
 *  - search 와 range 는 RCU 읽기 구간에서 락 없이 읽는다.
 *  - insert 와 remove 는 XArray 안의 스핀락(xa_lock) 하나로 줄을 선다.
 *    읽기끼리는 동시에 되고 쓰기끼리는 안 된다.
 *
 * 지운 객체는 바로 kfree 한다. 읽는 쪽은 꺼낸 포인터가 NULL 인지만 보고
 * 따라가지 않으므로, 해제된 뒤에 그 포인터 값을 쥐고 있어도 문제가 없다.
 * XArray 내부 노드는 XArray 가 RCU 로 미뤄서 해제한다.
 *
 * range 는 xas_for_each 로 한 번 내려간 뒤 옆으로 이어 가며 센다.
 * xa_find / xa_find_after 는 항목마다 뿌리에서 다시 내려가서 느리다.
 *
 * 키는 u64 이고 XArray 인덱스는 unsigned long 이다. 둘의 크기가 같은
 * 64비트 커널에서만 맞으므로 init 에서 빌드할 때 확인한다.
 *
 * -DBENCH_XA_DEBUG 로 빌드하면 destroy 가 남아 있던 키의 개수를 한 줄로
 * 남긴다. 측정 틀의 size 와 맞춰 본다.
 */
#include <linux/build_bug.h>
#include <linux/errno.h>
#include <linux/gfp.h>
#include <linux/printk.h>
#include <linux/rcupdate.h>
#include <linux/sched.h>
#include <linux/slab.h>
#include <linux/types.h>
#include <linux/xarray.h>

#include "ds_ops.h"

#define BXA_RESCHED_MASK	1023

/* 확인용 출력. 측정 빌드에서는 아무것도 남기지 않는다. */
#ifdef BENCH_XA_DEBUG
#define bxa_dbg(fmt, ...)	pr_info(fmt, ##__VA_ARGS__)
#else
#define bxa_dbg(fmt, ...)	no_printk(fmt, ##__VA_ARGS__)
#endif

/* 키 하나에 객체 하나. XArray 에는 이 객체의 포인터가 들어간다 */
struct bxa_item {
	u64 key;
};

static struct xarray bxa_array;

static int bxa_init(void)
{
	/* 키(u64)를 그대로 인덱스(unsigned long)로 쓴다 */
	BUILD_BUG_ON(sizeof(unsigned long) != sizeof(u64));

	xa_init(&bxa_array);
	return 0;
}

static int bxa_insert(u64 key)
{
	struct bxa_item *item;
	int ret;

	/* XArray 의 락을 잡기 전에 할당한다 */
	item = kmalloc(sizeof(*item), GFP_KERNEL);
	if (!item)
		return -ENOMEM;
	item->key = key;

	/* 자리가 비어 있을 때만 넣는다. 이미 있으면 -EBUSY 가 온다 */
	ret = xa_insert(&bxa_array, key, item, GFP_KERNEL);
	if (ret) {
		kfree(item);
		return ret == -EBUSY ? -EEXIST : ret;
	}
	return 0;
}

static bool bxa_search(u64 key)
{
	return xa_load(&bxa_array, key) != NULL;
}

static int bxa_remove(u64 key)
{
	struct bxa_item *item;

	item = xa_erase(&bxa_array, key);
	if (!item)
		return -ENOENT;

	/* 읽는 쪽은 이 포인터를 따라가지 않는다. 바로 해제해도 된다 */
	kfree(item);
	return 0;
}

static u64 bxa_range(u64 lo, u64 hi)
{
	XA_STATE(xas, &bxa_array, lo);
	void *entry;
	u64 count = 0;

	if (lo > hi)
		return 0;

	rcu_read_lock();
	xas_for_each(&xas, entry, hi) {
		/* 쓰는 쪽이 노드를 바꾸는 중이면 그 자리부터 다시 본다 */
		if (xas_retry(&xas, entry))
			continue;
		count++;
	}
	rcu_read_unlock();
	return count;
}

/* 한 스레드에서만 불린다. 락은 필요 없다 */
static void bxa_destroy(void)
{
	unsigned long index, live = 0;
	void *entry;

	xa_for_each(&bxa_array, index, entry) {
		kfree(entry);
		if (!(++live & BXA_RESCHED_MASK))
			cond_resched();
	}
	/* 내부 노드를 모두 해제하고 빈 XArray 로 되돌린다 */
	xa_destroy(&bxa_array);

	bxa_dbg("xa: destroy: live=%lu\n", live);
}

struct ds_ops bench_ds = {
	.name    = "xa",
	.init    = bxa_init,
	.insert  = bxa_insert,
	.search  = bxa_search,
	.remove  = bxa_remove,
	.range   = bxa_range,
	.destroy = bxa_destroy,
};
