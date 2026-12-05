/* SPDX-License-Identifier: GPL-2.0 */
/*
 * path_probe.h - 검색 경로 카운터 측정 본문
 *
 * tests/path_rb.c, path_sl1.c, path_sl2.c 가 구현 파일을 include 한 뒤
 * 이 파일을 include 한다. 세 모듈의 본문은 완전히 같다.
 *
 * 키 1..nkeys 를 넣고 1..2*nkeys 범위의 난수 키로 nops 번 검색한다.
 * nkeys 를 넘는 키는 모두 실패하는데, 그 키들은 전부 최대 키보다 크므로
 * 매번 같은 경로 하나만 탄다. 그래서 결과를 쓸 때 실패 검색은 쓰지 않는다.
 * 자세한 내용은 docs/search-path-counters.md 에 있다.
 */
#ifndef PATH_PROBE_H
#define PATH_PROBE_H

#include <linux/errno.h>
#include <linux/init.h>
#include <linux/module.h>
#include <linux/random.h>
#include <linux/sched.h>

static unsigned int probe_keys = 100000;
static unsigned int probe_ops = 262144;
static unsigned int probe_seed = 24301;

module_param_named(nkeys, probe_keys, uint, 0444);
module_param_named(nops, probe_ops, uint, 0444);
module_param_named(seed, probe_seed, uint, 0444);

static int __init path_probe_init(void)
{
	struct rnd_state random;
	unsigned int i;
	unsigned int hit[2] = { 0, 0 };
	u64 candidates[2] = { 0, 0 };
	u64 moves[2] = { 0, 0 };
	u64 key;
	bool expected;
	bool actual;
	int ret;

	if (!probe_keys || probe_keys > 1000000 ||
	    !probe_ops || probe_ops > 10000000)
		return -EINVAL;

	ret = bench_ds.init();
	if (ret)
		return ret;

	for (i = 1; i <= probe_keys; i++) {
		ret = bench_ds.insert(i);
		if (ret)
			goto failed;
	}

	prandom_seed_state(&random, probe_seed);

	for (i = 0; i < probe_ops; i++) {
		key = 1 + prandom_u32_state(&random) % (2 * probe_keys);
		expected = key <= probe_keys;

		path_candidates = 0;
		path_moves = 0;
		actual = bench_ds.search(key);

		if (actual != expected) {
			pr_err("PATH: %s mismatch key=%llu\n",
			       bench_ds.name, (unsigned long long)key);
			ret = -EINVAL;
			goto failed;
		}

		hit[expected]++;
		candidates[expected] += path_candidates;
		moves[expected] += path_moves;

		if (!(i & 1023))
			cond_resched();
	}

	for (i = 0; i < 2; i++)
		pr_info("PATH,%s,%u,%u,%u,%llu,%llu\n",
			bench_ds.name, i, hit[i],
			probe_keys,
			(unsigned long long)candidates[i],
			(unsigned long long)moves[i]);

	ret = 0;
	goto done;

failed:
	pr_err("PATH: %s failed error=%d\n", bench_ds.name, ret);

done:
	bench_ds.destroy();
	return ret;
}

static void __exit path_probe_exit(void)
{
}

module_init(path_probe_init);
module_exit(path_probe_exit);

MODULE_LICENSE("GPL");
MODULE_DESCRIPTION("Skip list and rbtree search path counter");

#endif /* PATH_PROBE_H */
