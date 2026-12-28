// Keep the SDK's versioned, packed Mach and routing structs on the C side.
#include "mstats.h"
#include <mach/mach.h>
#include <net/if.h>
#include <net/if_mib.h>
#include <sys/sysctl.h>

_Static_assert(CPU_STATE_USER == 0 && CPU_STATE_SYSTEM == 1 && CPU_STATE_IDLE == 2 &&
               CPU_STATE_NICE == 3 && CPU_STATE_MAX == 4, "CPU tick order");

uint32_t *ms_cpu_ticks(mach_port_t host, uint32_t *cores) {
    processor_info_array_t info;
    mach_msg_type_number_t count;
    if (host_processor_info(host, PROCESSOR_CPU_LOAD_INFO, cores, &info, &count) != KERN_SUCCESS)
        return NULL;
    return (uint32_t *)info;
}

void ms_free_ticks(uint32_t *ticks, uint32_t cores) {
    vm_deallocate(mach_task_self(), (vm_address_t)ticks, cores * sizeof(processor_cpu_load_info_data_t));
}

bool ms_vm_pages(mach_port_t host, uint32_t *pages) {
    vm_statistics64_data_t vm;
    mach_msg_type_number_t count = HOST_VM_INFO64_COUNT;
    if (host_statistics64(host, HOST_VM_INFO64, (host_info64_t)&vm, &count) != KERN_SUCCESS)
        return false;
    pages[0] = vm.active_count;
    pages[1] = vm.inactive_count;
    pages[2] = vm.speculative_count;
    pages[3] = vm.external_page_count;
    pages[4] = vm.purgeable_count;
    pages[5] = vm.wire_count;
    pages[6] = vm.compressor_page_count;
    return true;
}

bool ms_swap(uint64_t *used, uint64_t *total) {
    struct xsw_usage usage;
    size_t size = sizeof(usage);
    if (sysctlbyname("vm.swapusage", &usage, &size, NULL, 0) != 0) return false;
    *used = usage.xsu_used;
    *total = usage.xsu_total;
    return true;
}

// Read only the active interface, with 64-bit counters and no routing table allocation.
bool ms_interface(uint32_t index, int64_t *tx, int64_t *rx) {
    int mib[] = {CTL_NET, PF_LINK, NETLINK_GENERIC, IFMIB_IFDATA, (int)index, IFDATA_GENERAL};
    struct ifmibdata data;
    size_t length = sizeof(data);
    if (sysctl(mib, 6, &data, &length, NULL, 0) != 0) return false;
    *tx = data.ifmd_data.ifi_obytes;
    *rx = data.ifmd_data.ifi_ibytes;
    return true;
}

size_t ms_sample_size(void) { return sizeof(MSSample); }
