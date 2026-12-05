/* SPDX-License-Identifier: GPL-2.0 */
/*
 * ds_path.h - 검색 경로 카운터 (진단용)
 *
 * 탐색 한 번에 키를 확인한 후보 노드 수와 실제로 넘어간 횟수를 센다.
 *
 * DS_PATH_STATS 는 Makefile 의 ccflags-y 로 켜지 않는다. 그렇게 하면
 * bench_* 모듈까지 카운터가 박힌 채 빌드되고, 모든 스레드가 같은 전역
 * 변수 두 개를 고쳐 쓰게 되어 처리량이 달라진다. tests/path_*.c 가
 * 구현 파일을 include 하기 전에 스스로 #define 한다.
 */
#ifndef DS_PATH_H
#define DS_PATH_H

#ifdef DS_PATH_STATS

#include <linux/types.h>

static u64 path_candidates;
static u64 path_moves;

#define PATH_VISIT(n)	do { if (n) path_candidates++; } while (0)
#define PATH_MOVE()	(path_moves++)

#else

#define PATH_VISIT(n)	do { } while (0)
#define PATH_MOVE()	do { } while (0)

#endif /* DS_PATH_STATS */

#endif /* DS_PATH_H */
