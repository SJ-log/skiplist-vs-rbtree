// SPDX-License-Identifier: GPL-2.0
/*
 * Common correctness tests through ds_ops.
 * These tests do not measure throughput.
 */
#include <linux/completion.h>
#include <linux/err.h>
#include <linux/errno.h>
#include <linux/kthread.h>
#include <linux/init.h>
#include <linux/kernel.h>
#include <linux/module.h>
#include <linux/random.h>
#include <linux/sched.h>
#include <linux/string.h>

#include "ds_ops.h"

#define STRESS_KEYS 1024
#define SERIAL_OPS 16384

/* Call only when no worker can modify the data structure. */
static int check_model(const bool *present)
{
	unsigned int key;
	u64 count = 0;

	for (key = 1; key <= STRESS_KEYS; key++) {
		if (bench_ds.search(key) != present[key])
			return -EINVAL;
		if (bench_ds.range(key, key) != (u64)present[key])
			return -EINVAL;

		count += present[key];
		if (!(key & 31))
			cond_resched();
	}

	if (bench_ds.range(1, STRESS_KEYS) != count)
		return -EINVAL;

	return 0;
}

/*
 * The caller supplies an initialized empty data structure and must
 * destroy it afterwards, including when this function fails.
 */
static int run_serial_model(void)
{
	static bool present[STRESS_KEYS + 1];
	struct rnd_state random;
	unsigned int i, key = 0, op = 0;
	int actual = 0, expected = 0;

	memset(present, false, sizeof(present));
	prandom_seed_state(&random, 0x5eedULL);

	for (i = 0; i < SERIAL_OPS; i++) {
		key = 1 + prandom_u32_state(&random) % STRESS_KEYS;
		op = prandom_u32_state(&random) % 3;

		switch (op) {
		case 0:
			expected = present[key] ? -EEXIST : 0;
			actual = bench_ds.insert(key);
			if (actual != expected)
				goto mismatch;
			present[key] = true;
			break;
		case 1:
			expected = present[key];
			actual = bench_ds.search(key);
			if (actual != expected)
				goto mismatch;
			break;
		default:
			expected = present[key] ? 0 : -ENOENT;
			actual = bench_ds.remove(key);
			if (actual != expected)
				goto mismatch;
			present[key] = false;
			break;
		}

		if (!(i & 255))
			cond_resched();
	}

	actual = check_model(present);
	pr_info("ds_stress: %s serial ops=%u check=%d\n",
		bench_ds.name, SERIAL_OPS, actual);
	return actual;

mismatch:
	pr_err("ds_stress: %s serial step=%u key=%u op=%u got=%d want=%d\n",
		bench_ds.name, i, key, op, actual, expected);
	return -EINVAL;
}

#define MAX_STRESS_THREADS 8

static unsigned int stress_threads = 4;
module_param_named(nthreads, stress_threads, uint, 0444);
#define WORKER_OPS 262144

struct mixed_worker {
	struct completion ready;
	struct completion done;
	struct completion *start;
	unsigned int id;
	bool present[STRESS_KEYS + 1];
	unsigned int completed;
	unsigned int failed_key;
	unsigned int failed_op;
	int actual;
	int expected;
	int result;
} __aligned(BENCH_CACHE_ALIGN);

/*
 * Each worker owns interleaved keys in the same data structure.
 * Its private model needs no lock because no other worker writes it.
 * The caller must zero the state and initialize all completions.
 */
static int mixed_worker_fn(void *arg)
{
	struct mixed_worker *worker = arg;
	struct rnd_state random;
	unsigned int i, slot, key, op;
	int actual, expected;

	prandom_seed_state(&random, 0x5eedULL + worker->id);
	complete(&worker->ready);
	wait_for_completion(worker->start);

	for (i = 0; i < WORKER_OPS; i++) {
		slot = 1 + prandom_u32_state(&random) % STRESS_KEYS;
		key = (slot - 1) * stress_threads + worker->id + 1;
		op = prandom_u32_state(&random) % 3;

		switch (op) {
		case 0:
			expected = worker->present[slot] ? -EEXIST : 0;
			actual = bench_ds.insert(key);
			break;
		case 1:
			expected = worker->present[slot];
			actual = bench_ds.search(key);
			break;
		default:
			expected = worker->present[slot] ? 0 : -ENOENT;
			actual = bench_ds.remove(key);
			break;
		}

		if (actual != expected) {
			worker->failed_key = key;
			worker->failed_op = op;
			worker->actual = actual;
			worker->expected = expected;
			worker->result = -EINVAL;
			break;
		}

		if (op == 0)
			worker->present[slot] = true;
		else if (op == 2)
			worker->present[slot] = false;

		worker->completed++;
		if (!(i & 255))
			cond_resched();
	}

	/*
	 * The caller waits for done before inspecting or freeing state.
	 * Use the kernel 5.4/5.15 completion-and-exit API.
	 */
	complete_and_exit(&worker->done, 0);
}

/*
 * Call once at a time, with an initialized empty data structure.
 * The caller must destroy the data structure after this returns.
 */
static int run_parallel_model(void)
{
	static struct mixed_worker workers[MAX_STRESS_THREADS];
	struct completion start;
	struct task_struct *task;
	unsigned int i, slot, key, created = 0;
	unsigned int completed = 0;
	u64 count = 0;
	bool present;
	int ret = 0;

	memset(workers, 0, sizeof(workers));
	init_completion(&start);

	for (i = 0; i < stress_threads; i++) {
		workers[i].id = i;
		workers[i].start = &start;
		init_completion(&workers[i].ready);
		init_completion(&workers[i].done);

		task = kthread_run(mixed_worker_fn, &workers[i],
						   "ds_mix_%u", i);
		if (IS_ERR(task)) {
			ret = PTR_ERR(task);
			pr_err("ds_stress: %s worker=%u create error=%d\n",
				   bench_ds.name, i, ret);
			break;
		}
		created++;
	}

	for (i = 0; i < created; i++)
		wait_for_completion(&workers[i].ready);

	/* Release and join every created worker, including on failure. */
	complete_all(&start);
	for (i = 0; i < created; i++)
		wait_for_completion(&workers[i].done);

	if (ret)
		return ret;

	for (i = 0; i < stress_threads; i++) {
		completed += workers[i].completed;
		if (workers[i].result) {
			pr_err("ds_stress: %s worker=%u step=%u key=%u op=%u\n",
				   bench_ds.name, i, workers[i].completed,
				   workers[i].failed_key, workers[i].failed_op);
			pr_err("ds_stress: got=%d want=%d\n",
				   workers[i].actual, workers[i].expected);
			return workers[i].result;
		}
		if (workers[i].completed != WORKER_OPS)
			return -EINVAL;
	}

	/* No worker is modifying the structure during these checks. */
	for (slot = 1; slot <= STRESS_KEYS; slot++) {
		for (i = 0; i < stress_threads; i++) {
			key = (slot - 1) * stress_threads + i + 1;
			present = workers[i].present[slot];

			if (bench_ds.search(key) != present ||
				bench_ds.range(key, key) != (u64)present) {
				pr_err("ds_stress: %s final key=%u want=%u\n",
					   bench_ds.name, key, (unsigned int)present);
				return -EINVAL;
			}
			count += present;
		}
		if (!(slot & 31))
			cond_resched();
	}

	if (bench_ds.range(1, STRESS_KEYS * stress_threads) != count) {
		pr_err("ds_stress: %s final total mismatch\n", bench_ds.name);
		return -EINVAL;
	}

	pr_info("ds_stress: %s parallel threads=%u ops=%u count=%llu check=0\n",
			bench_ds.name, stress_threads, completed,
			(unsigned long long)count);
	return 0;
}

static int __init ds_mixed_stress_init(void)
{
	int ret;

	if (!stress_threads || stress_threads > MAX_STRESS_THREADS) {
		pr_err("ds_stress: invalid nthreads=%u max=%u\n",
			stress_threads, MAX_STRESS_THREADS);
		return -EINVAL;
	}

	ret = bench_ds.init();
	if (ret)
		goto failed;

	ret = run_serial_model();
	bench_ds.destroy();
	if (ret)
		goto failed;

	/* Start the parallel phase with a fresh, empty structure. */
	ret = bench_ds.init();
	if (ret)
		goto failed;

	ret = run_parallel_model();
	bench_ds.destroy();
	if (ret)
		goto failed;

	pr_info("ds_stress: %s PASS serial and parallel models\n",
		bench_ds.name);
	return 0;

failed:
	pr_err("ds_stress: %s FAIL error=%d\n", bench_ds.name, ret);
	return ret;
}

static void __exit ds_mixed_stress_exit(void)
{
	/* All workers and data nodes were cleaned up during init. */
}

module_init(ds_mixed_stress_init);
module_exit(ds_mixed_stress_exit);

MODULE_LICENSE("GPL");
MODULE_DESCRIPTION("Common ds_ops mixed-operation correctness tests");
