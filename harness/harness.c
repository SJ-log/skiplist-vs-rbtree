// SPDX-License-Identifier: GPL-2.0
/*
 * harness.c - 측정 틀
 *
 * 구현 하나(bench_ds)와 함께 링크되어 모듈 하나가 된다.
 * insmod 하면 측정을 한 번 돌리고 결과를 한 줄로 남긴다.
 *
 *   sudo insmod bench_xx.ko nthreads=4 nkeys=100000 duration_ms=3000
 *                           search_pct=90 insert_pct=5
 *   dmesg | grep RESULT
 *   sudo rmmod bench_xx
 *
 * 작업 비율: 탐색 search_pct %, 삽입 insert_pct %, 나머지가 삭제.
 * 기본값은 탐색 100 %.
 *
 * 워커는 온라인 CPU에 하나씩, 번호가 큰 CPU부터 고정한다. 그래서
 * nthreads는 온라인 CPU 수를 넘을 수 없다. pin=0이면 고정하지 않는다
 * (고정 효과를 비교해 볼 때 쓴다).
 *
 * 출력 형식:
 *   RESULT,ds,threads,nkeys,search,insert,remove,scan_len,
 *          ops,scan_ops,elapsed_ns
 */
#include <linux/module.h>
#include <linux/kernel.h>
#include <linux/atomic.h>
#include <linux/cache.h>
#include <linux/completion.h>
#include <linux/cpumask.h>
#include <linux/delay.h>
#include <linux/err.h>
#include <linux/hash.h>
#include <linux/kthread.h>
#include <linux/ktime.h>
#include <linux/random.h>
#include <linux/sched.h>

#include "ds_ops.h"

#define BENCH_MAX_THREADS	64
#define BENCH_MAX_NKEYS		(1U << 24)
#define BENCH_MAX_DURATION_MS	60000
#define BENCH_SEED		0x5eedULL
#define BENCH_RESCHED_MASK	1023	/* 1024연산마다 CPU 양보 */

static unsigned int nthreads = 1;
module_param(nthreads, uint, 0444);
MODULE_PARM_DESC(nthreads, "number of worker threads");

static unsigned int nkeys = 100000;
module_param(nkeys, uint, 0444);
MODULE_PARM_DESC(nkeys, "number of keys to prefill");

static unsigned int duration_ms = 3000;
module_param(duration_ms, uint, 0444);
MODULE_PARM_DESC(duration_ms, "measurement time in milliseconds");

static unsigned int search_pct = 100;
module_param(search_pct, uint, 0444);
MODULE_PARM_DESC(search_pct, "percent of operations that search");

static unsigned int insert_pct;
module_param(insert_pct, uint, 0444);
MODULE_PARM_DESC(insert_pct, "percent that insert; the rest remove");

static bool pin = true;
module_param(pin, bool, 0444);
MODULE_PARM_DESC(pin, "pin each worker to its own CPU (default: Y)");

/* false sharing을 막는 정렬 (ds_ops.h 참고) */
struct bench_worker {
	struct rnd_state rnd;
	struct completion done;
	u64 ops;
	u64 ins_ok;	/* 성공한 삽입 */
	u64 rem_ok;	/* 성공한 삭제 */
	u64 errors;	/* ds_ops 규칙에 없는 반환값 */
} __aligned(BENCH_CACHE_ALIGN);

static struct bench_worker workers[BENCH_MAX_THREADS];

static DECLARE_COMPLETION(all_ready);	/* 워커 전원이 출발선에 섰다 */
static DECLARE_COMPLETION(start_gate);	/* 출발 신호 */
static atomic_t nready = ATOMIC_INIT(0);
static bool stop_flag __read_mostly;

static int worker_fn(void *arg)
{
	struct bench_worker *w = arg;
	u32 range = 2 * nkeys;
	u32 search_thr = search_pct;
	u32 insert_thr = search_pct + insert_pct;
	u64 ops = 0, ins_ok = 0, rem_ok = 0, errors = 0;

	if (atomic_inc_return(&nready) == (int)nthreads)
		complete(&all_ready);
	wait_for_completion(&start_gate);

	while (!READ_ONCE(stop_flag)) {
		u64 key = 1 + prandom_u32_state(&w->rnd) % range;
		u32 op = prandom_u32_state(&w->rnd) % 100;
		int ret;

		if (op < search_thr) {
			bench_ds.search(key);
		} else if (op < insert_thr) {
			ret = bench_ds.insert(key);
			if (!ret)
				ins_ok++;
			else if (ret != -EEXIST)
				errors++;
		} else {
			ret = bench_ds.remove(key);
			if (!ret)
				rem_ok++;
			else if (ret != -ENOENT)
				errors++;
		}
		ops++;
		/* 이게 없으면 정지 신호를 줄 스레드가 CPU를 못 얻는다 */
		if (!(ops & BENCH_RESCHED_MASK))
			cond_resched();
	}

	w->ops = ops;
	w->ins_ok = ins_ok;
	w->rem_ok = rem_ok;
	w->errors = errors;
	/* 커널 5.17부터는 kthread_complete_and_exit() */
	complete_and_exit(&w->done, 0);
}

/* 워커 n개를 멈추고 전원이 끝날 때까지 기다린다 */
static void __init stop_workers(unsigned int n)
{
	unsigned int i;

	WRITE_ONCE(stop_flag, true);
	complete_all(&start_gate);	/* 아직 출발 전이면 깨운다 */
	for (i = 0; i < n; i++)
		wait_for_completion(&workers[i].done);
}

/*
 * n번째(0부터) 온라인 CPU의 번호.
 * 온라인 CPU 번호가 0부터 이어져 있지 않아도 맞는 CPU를 고른다.
 */
static unsigned int __init nth_online_cpu(unsigned int n)
{
	unsigned int cpu;

	for_each_online_cpu(cpu) {
		if (!n--)
			return cpu;
	}
	return cpumask_first(cpu_online_mask);
}

static int __init start_workers(void)
{
	unsigned int ncpus = num_online_cpus();
	unsigned int i;

	for (i = 0; i < nthreads; i++) {
		struct bench_worker *w = &workers[i];
		struct task_struct *task;

		init_completion(&w->done);
		prandom_seed_state(&w->rnd,
				   BENCH_SEED + (i + 1) * GOLDEN_RATIO_64);

		task = kthread_create(worker_fn, w, "bench/%u", i);
		if (IS_ERR(task)) {
			pr_err("bench: cannot create worker %u\n", i);
			stop_workers(i);
			return PTR_ERR(task);
		}
		/*
		 * 워커마다 CPU 하나에 고정한다. 깨우기 전에 해야 한다.
		 * 번호가 큰 CPU부터 쓴다. CPU 0에는 다른 일이 몰리기 쉬워서
		 * CPU를 전부 쓸 때만 마지막으로 쓴다.
		 */
		if (pin)
			kthread_bind(task, nth_online_cpu(ncpus - 1 - i));
		wake_up_process(task);
	}
	return 0;
}

/*
 * 무작위 키로 정확히 nkeys개가 들어갈 때까지 넣는다.
 *
 * 키 공간이 2 * nkeys라서 절반이 찬 상태로 시작한다. 그래서 삽입과
 * 삭제가 각각 절반쯤 성공하고, 두 비율이 같으면 측정 중에도 원소 수가
 * 대략 nkeys로 유지된다. 씨앗이 고정이라 모든 구현이 같은 키 집합으로
 * 시작한다.
 */
static int __init prefill(void)
{
	struct rnd_state rnd;
	u32 range = 2 * nkeys;
	/* 평균 1.4 * nkeys번이면 끝난다. 구현이 고장 나도 멈추게 한다 */
	u64 max_tries = 64ULL * nkeys + 1024;
	u64 tries;
	unsigned int filled = 0;
	int ret;

	prandom_seed_state(&rnd, BENCH_SEED);

	for (tries = 0; filled < nkeys; tries++) {
		u64 key = 1 + prandom_u32_state(&rnd) % range;

		if (tries == max_tries) {
			pr_err("bench: prefill stuck at %u of %u keys\n",
			       filled, nkeys);
			return -EIO;
		}

		ret = bench_ds.insert(key);
		if (!ret) {
			filled++;
		} else if (ret != -EEXIST) {
			pr_err("bench: prefill failed at key %llu: %d\n",
			       key, ret);
			return ret;
		}
		if (!(tries & BENCH_RESCHED_MASK))
			cond_resched();
	}
	return 0;
}

static int __init check_params(void)
{
	if (nthreads < 1 || nthreads > BENCH_MAX_THREADS) {
		pr_err("bench: nthreads must be 1..%d\n", BENCH_MAX_THREADS);
		return -EINVAL;
	}
	/* CPU보다 워커가 많으면 한 CPU를 나눠 쓰게 되어 측정 의미가 없다 */
	if (nthreads > num_online_cpus()) {
		pr_err("bench: nthreads=%u exceeds %u online CPUs\n",
		       nthreads, num_online_cpus());
		return -EINVAL;
	}
	if (nkeys < 1 || nkeys > BENCH_MAX_NKEYS) {
		pr_err("bench: nkeys must be 1..%u\n", BENCH_MAX_NKEYS);
		return -EINVAL;
	}
	if (duration_ms < 1 || duration_ms > BENCH_MAX_DURATION_MS) {
		pr_err("bench: duration_ms must be 1..%d\n",
		       BENCH_MAX_DURATION_MS);
		return -EINVAL;
	}
	if (search_pct > 100 || insert_pct > 100 - search_pct) {
		pr_err("bench: search_pct + insert_pct must be 0..100\n");
		return -EINVAL;
	}
	return 0;
}

static int __init bench_init(void)
{
	u64 t0, t1, ops = 0, ins_ok = 0, rem_ok = 0, errors = 0;
	unsigned int i;
	int ret;

	ret = check_params();
	if (ret)
		return ret;

	ret = bench_ds.init();
	if (ret) {
		pr_err("bench: %s: init failed: %d\n", bench_ds.name, ret);
		return ret;
	}

	ret = prefill();
	if (ret)
		goto err_destroy;

	ret = start_workers();
	if (ret)
		goto err_destroy;

	/* 전원이 출발선에 선 뒤에 시계를 누르고 동시에 출발시킨다 */
	wait_for_completion(&all_ready);
	t0 = ktime_get_ns();
	complete_all(&start_gate);

	msleep(duration_ms);

	stop_workers(nthreads);
	t1 = ktime_get_ns();

	for (i = 0; i < nthreads; i++) {
		ops += workers[i].ops;
		ins_ok += workers[i].ins_ok;
		rem_ok += workers[i].rem_ok;
		errors += workers[i].errors;
	}

	/* scan_len, scan_ops 칸은 5단계에서 채운다 */
	pr_info("RESULT,%s,%u,%u,%u,%u,%u,0,%llu,0,%llu\n",
		bench_ds.name, nthreads, nkeys, search_pct, insert_pct,
		100 - search_pct - insert_pct, ops, t1 - t0);
	/* 확인용. size = 끝났을 때 들어 있어야 할 원소 수 */
	pr_info("bench: %s: insert_ok=%llu remove_ok=%llu errors=%llu size=%llu\n",
		bench_ds.name, ins_ok, rem_ok, errors,
		nkeys + ins_ok - rem_ok);
	return 0;

err_destroy:
	bench_ds.destroy();
	return ret;
}

static void __exit bench_exit(void)
{
	bench_ds.destroy();
}

module_init(bench_init);
module_exit(bench_exit);

MODULE_LICENSE("GPL");
MODULE_DESCRIPTION("skip list vs rbtree benchmark harness");
