// SPDX-License-Identifier: GPL-2.0
/*
 * rbtree_defer.c - 커널 rbtree + 전역 spinlock, 지운 노드는 destroy까지 모은다
 *
 * 비교 실험용이다 (bench_rbd, RESULT 이름 rbd). skip list v1·v2는 지운
 * 노드를 destroy까지 모아 두는데 rbtree는 바로 해제한다. 이 차이가
 * 처리량에 얼마나 영향을 주는지 보려고 rbtree도 모아 두게 한 변형이다.
 * 기본 빌드에는 들어가지 않는다: make RBT_DEFER=1
 *
 * 본체는 rbtree_lock.c다.
 */
#define RBT_DEFER_FREE
#include "rbtree_lock.c"
