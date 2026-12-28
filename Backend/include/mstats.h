#ifndef MSTATS_MSTATS_H
#define MSTATS_MSTATS_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <CoreFoundation/CFDictionary.h>
#include <CoreFoundation/CFArray.h>

// Copy borrowed arrays before the next backend read or reader destruction.
// Missing measurements use NaN. Byte counts and timestamps are never rounded here.
typedef struct MSBackend MSBackend;
typedef struct MSNetwork MSNetwork;

typedef struct {
    uint32_t kind;
    uint32_t count;
    double usage;
    double mhz;
} MSGroup;

typedef struct {
    int32_t index, rpm, minimum, maximum, target;
} MSFan;

typedef struct {
    double cpu, gpu, used, temperature;
    double system_load, user_load;
    const double *loads;
    size_t load_count;
    const MSGroup *groups;
    size_t group_count;
    double gpu_memory, gpu_mhz, ane;
    double total, app, wired, compressed, swap_used, swap_total, pressure;
    double bandwidth, bandwidth_read, bandwidth_write; // GB/s
    double cpu_temp, gpu_temp, memory_temp;
    // system_watts is the whole machine. other_watts excludes all measured components.
    double system_watts, cpu_watts, gpu_watts, memory_watts, ane_watts, other_watts;
    double uptime, supply_seconds, remaining;
    const MSFan *fans;
    size_t fan_count;
    bool estimated_temp, estimated_bandwidth, dc_input, component_total, battery, on_battery;
    uint8_t ane_source; // 0 missing, 1 energy, 2 residency, 3 bandwidth
} MSSample;

MSBackend *ms_backend_create(void);
void ms_backend_destroy(MSBackend *);
// One bit per due section. The power card has its own energy interval.
void ms_read_modules(MSBackend *, uint32_t mask, MSSample *components, MSSample *power);

typedef struct {
    int64_t uploaded, downloaded; // Bytes since launch or manual reset.
    int64_t up, down; // Bytes per second.
    bool valid;
} MSNetworkReading;

MSNetwork *ms_network_create(void);
void ms_network_destroy(MSNetwork *);
// The selected interface name is borrowed until the next route update.
const char *ms_network_route(MSNetwork *, CFDictionaryRef state, CFArrayRef keys, bool reset);
MSNetworkReading ms_network_read(MSNetwork *);
void ms_network_clear_totals(MSNetwork *);

// Strings are borrowed until the next read or interface destruction.
typedef struct MSInterface MSInterface;
typedef struct {
    const char *mac, *local_ip, *dns;
    double mbps;
    uint32_t kind;
    bool enabled;
} MSInterfaceInfo;
MSInterface *ms_interface_create(const char *name);
void ms_interface_destroy(MSInterface *);
MSInterfaceInfo ms_interface_read(MSInterface *);
bool ms_valid_address(const uint8_t *bytes, size_t length);

typedef struct { int64_t digits; uint8_t style; } MSRate;
MSRate ms_rate(int64_t bytes);

#endif
