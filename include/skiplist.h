/* SPDX-License-Identifier: GPL-2.0 */
#ifndef SKIPLIST_H
#define SKIPLIST_H

#include <linux/random.h>
#include <linux/types.h>

/* Number of levels: valid indices are 0 through 19. */
#define SL_MAX_LEVEL 20

/*
 * Geometric height distribution with promotion probability 1/2.
 * The same helper is used by V1 and V2 for fair comparisons.
 */
static inline unsigned int sl_random_height(void)
{
	u32 bits = get_random_u32();
	unsigned int height = 1;

	while (height < SL_MAX_LEVEL && (bits & 1U)) {
		height++;
		bits >>= 1;
	}

	return height;
}

/*
 * Shared node layout proposal for skip list v1 and v2.
 *
 * height is the number of levels, not the highest level index.
 * A node with height 3 has next[0], next[1], and next[2].
 *
 * Allocate space for height pointers in the flexible array.
 * sizeof(struct sl_node) alone does not include that space.
 *
 * V2 synchronization and node retirement fields will be agreed
 * with the V2 owner before extending this layout.
 */
struct sl_node {
	u64 key;
	unsigned int height;
	struct sl_node *next[];
};

#endif /* SKIPLIST_H */
