/* SPDX-License-Identifier: GPL-2.0 */
/*
 * V2 테스트 공통 검사.
 *
 * ds/skiplist_v2.c 를 포함한 뒤에 포함한다. 그 파일의 내부 상태
 * (sl2_head, sl2_gc_head)를 직접 본다.
 *
 * 워커가 모두 끝난 뒤, 스핀락을 쥐지 않은 프로세스 문맥에서만 부른다.
 */
#ifndef SKIPLIST_V2_CHECK_H
#define SKIPLIST_V2_CHECK_H

#include "skiplist_validate.h"

/*
 * sl_validate()는 V2의 표시와 락을 모른다. 먼저 0층을 돌며
 *  - 연결된 노드가 모두 fully_linked 이고 marked 가 아닌지
 *  - 풀리지 않은 노드 락이 없는지
 * 를 보고, 그다음 공통 구조 검사를 부른다.
 */
static int sl2_test_validate(u64 expected_count)
{
	struct sl_node *base;
	struct sl2_node *node;
	unsigned int steps = 0;

	if (!sl2_head)
		return -EINVAL;

	if (!sl2_head->fully_linked || sl2_head->marked ||
	    spin_is_locked(&sl2_head->lock))
		return -EINVAL;

	for (base = sl2_head->base.next[0]; base; base = base->next[0]) {
		node = to_sl2(base);

		if (!node->fully_linked || node->marked)
			return -EINVAL;
		if (spin_is_locked(&node->lock))
			return -EINVAL;

		if (!(++steps & 1023))
			cond_resched();
	}

	return sl_validate(&sl2_head->base, expected_count);
}

/*
 * 지연 해제 목록에 있는 노드 수. 모든 CPU의 목록을 합친다.
 * 목록의 노드가 marked 가 아니면 U64_MAX 를 돌려준다.
 */
static u64 sl2_test_retired(void)
{
	struct sl2_node *node;
	unsigned int steps = 0;
	u64 count = 0;
	int cpu;

	for_each_possible_cpu(cpu) {
		for (node = per_cpu(sl2_gc_head, cpu); node;
		     node = node->gc_next) {
			if (!node->marked)
				return ~(u64)0;
			count++;

			if (!(++steps & 1023))
				cond_resched();
		}
	}

	return count;
}

#endif /* SKIPLIST_V2_CHECK_H */
