// SPDX-License-Identifier: GPL-2.0
/*
 * rbtree_rw.c - 커널 rbtree + 전역 rwlock 하나
 *
 * 본체는 rbtree_lock.c다. 모듈마다 오브젝트 파일 이름이 달라야 해서
 * 파일을 따로 두고 그대로 포함한다.
 */
#define RB_RWLOCK
#include "rbtree_lock.c"
