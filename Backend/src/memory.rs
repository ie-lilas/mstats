use crate::{
    Sample,
    platform::{self, Host},
};
use std::sync::OnceLock;

unsafe extern "C" {
    static vm_page_size: usize;
    fn ms_vm_pages(host: u32, pages: *mut u32) -> bool;
    fn ms_swap(used: *mut u64, total: *mut u64) -> bool;
}
pub fn read(host: &Host, out: &mut Sample) {
    static TOTAL: OnceLock<f64> = OnceLock::new();
    let mut pages = [0; 7];
    if !unsafe { ms_vm_pages(host.0, pages.as_mut_ptr()) } {
        return;
    }
    let page = unsafe { vm_page_size as f64 };
    let [
        active,
        inactive,
        speculative,
        external,
        purgeable,
        wired,
        compressed,
    ] = pages.map(f64::from);
    out.app = (active + inactive + speculative - external - purgeable).max(0.0) * page;
    out.wired = wired * page;
    out.compressed = compressed * page;
    out.used = out.app + out.wired + out.compressed;
    out.total = *TOTAL.get_or_init(|| {
        platform::sysctl(c"hw.memsize").map_or(f64::NAN, |b| u64::from_ne_bytes(b) as f64)
    });
    if let Some(level) = platform::sysctl(c"kern.memorystatus_level") {
        out.pressure = 100.0 - i32::from_ne_bytes(level) as f64;
    }
    let (mut used, mut total) = (0, 0);
    if unsafe { ms_swap(&mut used, &mut total) } {
        out.swap_used = used as f64;
        out.swap_total = total as f64;
    }
}
