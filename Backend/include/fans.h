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
// read_target is called synchronously until the target is committed. No context is retained.
int32_t ms_fans_set(MSFanController *, intptr_t id, uint32_t remaining_ms,
                    void *context, intptr_t (*read_target)(void *));
void ms_fans_destroy(MSFanController *);

#endif
