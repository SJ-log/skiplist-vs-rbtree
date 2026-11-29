// SPDX-License-Identifier: GPL-2.0
/*
 * V2 동시성 테스트.
 *
 * 앞의 세 단계는 tests/skiplist_v1_concurrent_test.c 와 같다. 워커 4개가
 * 같은 키 256개를 동시에 삽입 -> 삭제 -> 재삽입한다. 키마다 정확히 한
 * 워커만 성공해야 한다.
 *
 * 네 번째 단계(mixed)는 V2에만 있다. 워커들이 같은 키 범위에서 삽입,
 * 삭제, 탐색을 무작위로 섞는다. 끝난 뒤 구조와 개수를 검사한다.
 */
#include <linux/module.h>
#include <linux/completion.h>
#include <linux/err.h>
#include <linux/kthread.h>
#include <linux/random.h>

/* 실제 구현을 포함해 내부 상태까지 검사한다. */
#include "../ds/skiplist_v2.c"
#include "skiplist_v2_check.h"

#define TEST_THREADS	4
#define TEST_KEYS	256
#define TEST_MIXED_OPS	20000
#define TEST_SEED	0x5eedULL

enum test_mode {
	TEST_INSERT,
	TEST_REMOVE,
	TEST_MIXED,
};

struct test_worker {
	struct completion done;
	struct rnd_state rnd;
	unsigned int success;
	unsigned int expected_error;
	unsigned int unexpected_error;
	unsigned int ins_ok;		/* mixed 단계에서 성공한 삽입 */
	unsigned int rem_ok;		/* mixed 단계에서 성공한 삭제 */
};

static struct test_worker test_workers[TEST_THREADS];
static DECLARE_COMPLETION(test_gate);
static enum test_mode test_mode;

static void test_same_op(struct test_worker *worker)
{
	bool deleting = test_mode == TEST_REMOVE;
	int expected = deleting ? -ENOENT : -EEXIST;
	unsigned int key;
	int ret;

	for (key = 1; key <= TEST_KEYS; key++) {
		if (deleting)
			ret = bench_ds.remove(key);
		else
			ret = bench_ds.insert(key);

		if (!ret)
			worker->success++;
		else if (ret == expected)
			worker->expected_error++;
		else
			worker->unexpected_error++;

		if (!(key & 31))
			cond_resched();
	}
}

static void test_mixed_ops(struct test_worker *worker)
{
	unsigned int i;
	int ret;

	for (i = 1; i <= TEST_MIXED_OPS; i++) {
		u64 key = 1 + prandom_u32_state(&worker->rnd) % TEST_KEYS;
		u32 op = prandom_u32_state(&worker->rnd) % 3;

		if (op == 0) {
			ret = bench_ds.insert(key);
			if (!ret)
				worker->ins_ok++;
			else if (ret != -EEXIST)
				worker->unexpected_error++;
		} else if (op == 1) {
			ret = bench_ds.remove(key);
			if (!ret)
				worker->rem_ok++;
			else if (ret != -ENOENT)
				worker->unexpected_error++;
		} else {
			bench_ds.search(key);
		}

		if (!(i & 31))
			cond_resched();
	}
}

static int test_worker_fn(void *arg)
{
	struct test_worker *worker = arg;

	wait_for_completion(&test_gate);

	if (test_mode == TEST_MIXED)
		test_mixed_ops(worker);
	else
		test_same_op(worker);

	/* 커널 5.17부터는 kthread_complete_and_exit() */
	complete_and_exit(&worker->done, 0);
}

/*
 * 한 단계를 돌리고 검사한다.
 * live: 단계 시작 전 원소 수를 받아 끝난 뒤의 기대 원소 수로 고친다.
 */
static int run_phase(const char *name, enum test_mode mode, u64 *live)
{
	unsigned int i, created = 0;
	unsigned int success = 0, expected_error = 0, unexpected_error = 0;
	unsigned int ins_ok = 0, rem_ok = 0;
	unsigned int missing_or_extra = 0;
	u64 expected_count, range_count, retired_before, retired_after;
	struct task_struct *task;
	int ret = 0, structure;

	test_mode = mode;
	retired_before = sl2_test_retired();
	reinit_completion(&test_gate);

	for (i = 0; i < TEST_THREADS; i++) {
		struct test_worker *worker = &test_workers[i];

		worker->success = 0;
		worker->expected_error = 0;
		worker->unexpected_error = 0;
		worker->ins_ok = 0;
		worker->rem_ok = 0;
		prandom_seed_state(&worker->rnd, TEST_SEED + i + 1);
		init_completion(&worker->done);

		task = kthread_run(test_worker_fn, worker, "sl2-test/%u", i);
		if (IS_ERR(task)) {
			ret = PTR_ERR(task);
			break;
		}
		created++;
	}

	complete_all(&test_gate);
	for (i = 0; i < created; i++)
		wait_for_completion(&test_workers[i].done);

	if (ret) {
		pr_err("sl2_concurrent: worker creation failed: %d\n", ret);
		return ret;
	}

	for (i = 0; i < TEST_THREADS; i++) {
		success += test_workers[i].success;
		expected_error += test_workers[i].expected_error;
		unexpected_error += test_workers[i].unexpected_error;
		ins_ok += test_workers[i].ins_ok;
		rem_ok += test_workers[i].rem_ok;
	}

	if (mode == TEST_INSERT) {
		expected_count = TEST_KEYS;
	} else if (mode == TEST_REMOVE) {
		expected_count = 0;
		rem_ok = success;
	} else {
		expected_count = *live + ins_ok - rem_ok;
	}

	structure = sl2_test_validate(expected_count);
	range_count = bench_ds.range(1, TEST_KEYS);
	retired_after = sl2_test_retired();

	if (mode != TEST_MIXED) {
		for (i = 1; i <= TEST_KEYS; i++) {
			if (bench_ds.search(i) != (mode == TEST_INSERT))
				missing_or_extra++;
		}
	}

	if (mode == TEST_MIXED)
		pr_info("sl2_concurrent: %s insert_ok=%u remove_ok=%u unexpected=%u\n",
			name, ins_ok, rem_ok, unexpected_error);
	else
		pr_info("sl2_concurrent: %s success=%u expected_error=%u unexpected=%u\n",
			name, success, expected_error, unexpected_error);
	pr_info("sl2_concurrent: structure=%d range=%llu expected=%llu key_errors=%u retired=+%llu\n",
		structure, (unsigned long long)range_count,
		(unsigned long long)expected_count, missing_or_extra,
		(unsigned long long)(retired_after - retired_before));

	*live = expected_count;

	if (unexpected_error || structure || missing_or_extra ||
	    range_count != expected_count)
		return -EINVAL;

	/* 지운 노드는 성공한 삭제마다 정확히 하나씩 목록에 들어간다. */
	if (retired_after - retired_before != rem_ok)
		return -EINVAL;

	if (mode != TEST_MIXED &&
	    (success != TEST_KEYS ||
	     expected_error != TEST_KEYS * (TEST_THREADS - 1)))
		return -EINVAL;

	return 0;
}

static int __init sl2_concurrent_init(void)
{
	u64 live = 0;
	int ret;

	ret = bench_ds.init();
	if (ret)
		return ret;

	ret = run_phase("insert", TEST_INSERT, &live);
	if (!ret)
		ret = run_phase("remove", TEST_REMOVE, &live);
	if (!ret)
		ret = run_phase("reinsert", TEST_INSERT, &live);
	if (!ret)
		ret = run_phase("mixed", TEST_MIXED, &live);

	bench_ds.destroy();

	if (sl2_head || sl2_test_retired())
		ret = -EINVAL;

	if (ret)
		pr_err("sl2_concurrent: FAIL ret=%d\n", ret);
	else
		pr_info("sl2_concurrent: PASS phases=4 threads=%d keys=%d\n",
			TEST_THREADS, TEST_KEYS);

	return ret;
}

static void __exit sl2_concurrent_exit(void)
{
}

module_init(sl2_concurrent_init);
module_exit(sl2_concurrent_exit);

MODULE_LICENSE("GPL");
MODULE_DESCRIPTION("Skip list V2 concurrent operation tests");
