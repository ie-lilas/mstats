#ifndef MSTATS_FANS_H
#define MSTATS_FANS_H

#include <stdbool.h>
#include <stdint.h>

// Linked only by the signed fan helper. Destruction restores all owned fans.
typedef struct MSFanController MSFanController;
MSFanController *ms_fans_create(void);
typedef struct {
    int32_t rpm, minimum, maximum, target;
} MSFanState;

int32_t ms_fans_inspect(const MSFanController *, intptr_t id, MSFanState *);
int32_t ms_fans_set(MSFanController *, intptr_t id, intptr_t rpm, uint32_t remaining_ms);
void ms_fans_destroy(MSFanController *);

#endif
