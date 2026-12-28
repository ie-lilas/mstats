use crate::cf::{Raw, Value};
use std::{
    ffi::{CString, c_char},
    ptr,
    time::Instant,
};

unsafe extern "C" {
    fn if_nametoindex(name: *const c_char) -> u32;
    fn ms_interface(index: u32, tx: *mut i64, rx: *mut i64) -> bool;
}

#[derive(Default, Clone, Copy, PartialEq, Debug)]
#[repr(C)]
pub struct Reading {
    uploaded: i64,
    downloaded: i64,
    up: i64,
    down: i64,
    valid: bool,
}

type Counters = (i64, i64);

#[derive(Default)]
struct Meter {
    baseline: Option<(Counters, f64)>,
    counted_from: Option<Counters>,
    totals: Counters,
}

fn delta((up, down): Counters, (old_up, old_down): Counters) -> Option<Counters> {
    (up >= old_up && down >= old_down).then(|| (up - old_up, down - old_down))
}

impl Meter {
    fn rebase(&mut self) {
        self.baseline = None;
        self.counted_from = None;
    }

    fn clear_totals(&mut self, current: Option<Counters>) {
        // A reset can fall between two speed samples. Keep the rate interval intact.
        self.totals = (0, 0);
        self.counted_from = current;
    }

    fn read(&mut self, current: Option<Counters>, time: f64) -> Reading {
        let mut value = Reading::default();
        if let Some(now) = current {
            if let Some((up, down)) = self.counted_from.and_then(|previous| delta(now, previous)) {
                self.totals.0 += up;
                self.totals.1 += down;
            }
            if let Some((previous, start)) = self.baseline {
                let elapsed = time - start;
                if let Some((up, down)) = delta(now, previous).filter(|_| elapsed > 0.0) {
                    value.up = (up as f64 / elapsed).round() as i64;
                    value.down = (down as f64 / elapsed).round() as i64;
                }
            }
            value.valid = true;
        }
        self.baseline = current.map(|counters| (counters, time));
        self.counted_from = current;
        (value.uploaded, value.downloaded) = self.totals;
        value
    }
}

pub struct Network {
    epoch: Instant,
    index: u32,
    name: Option<CString>,
    meter: Meter,
}

impl Network {
    fn change_route(&mut self, index: u32) {
        self.index = index;
        self.meter.rebase();
    }

    fn counters(&self) -> Option<Counters> {
        if self.index == 0 {
            return None;
        }
        let (mut tx, mut rx) = (0, 0);
        unsafe { ms_interface(self.index, &mut tx, &mut rx) }.then_some((tx, rx))
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn ms_network_create() -> *mut Network {
    Box::into_raw(Box::new(Network {
        epoch: Instant::now(),
        index: 0,
        name: None,
        meter: Meter::default(),
    }))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn ms_network_destroy(ptr: *mut Network) {
    drop(unsafe { Box::from_raw(ptr) });
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn ms_network_route(
    net: &mut Network,
    state: Raw,
    keys: &Value,
    reset: bool,
) -> *const c_char {
    // The keys are ordered IPv4, then IPv6. Read both from the same store snapshot.
    let name = unsafe { state.as_ref() }.and_then(|state| {
        keys.items().find_map(|key| {
            let name = state.get(key)?.field("PrimaryInterface")?.string()?;
            CString::new(name).ok()
        })
    });
    let index = name
        .as_ref()
        .map_or(0, |s| unsafe { if_nametoindex(s.as_ptr()) });
    if reset || net.index != index || net.name != name {
        net.change_route(index);
        net.name = name;
    }
    net.name.as_ref().map_or(ptr::null(), |s| s.as_ptr())
}

#[unsafe(no_mangle)]
pub extern "C" fn ms_network_read(net: &mut Network) -> Reading {
    let total = net.counters();
    net.meter.read(total, net.epoch.elapsed().as_secs_f64())
}

#[unsafe(no_mangle)]
pub extern "C" fn ms_network_clear_totals(net: &mut Network) {
    net.meter.clear_totals(net.counters());
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn rates_use_elapsed_seconds_and_reset_after_missing_data() {
        let mut m = Meter::default();
        assert_eq!(m.read(Some((100, 40)), 5.0).up, 0);
        let v = m.read(Some((1600, 4540)), 6.5);
        assert_eq!(
            (v.up, v.down, v.uploaded, v.downloaded),
            (1000, 3000, 1500, 4500)
        );
        let missing = m.read(None, 7.5);
        assert!(!missing.valid);
        assert_eq!((missing.uploaded, missing.downloaded), (1500, 4500));
        assert_eq!((missing.up, missing.down), (0, 0));
        let v = m.read(Some((80000, 60000)), 8.5);
        assert_eq!((v.up, v.down), (0, 0));
        assert!(v.valid);
        let v = m.read(Some((1, 62000)), 9.5);
        assert_eq!((v.up, v.down), (0, 0));
        assert_eq!((v.uploaded, v.downloaded), (1500, 4500));
    }

    #[test]
    fn route_reset_and_wake_discard_the_previous_interval() {
        let mut n = unsafe { Box::from_raw(ms_network_create()) };
        n.meter.read(Some((100, 0)), 1.0);
        n.change_route(0);
        assert!(!ms_network_read(&mut n).valid);
        assert_eq!(n.meter.read(Some((5000, 0)), 2.0).up, 0);
        n.change_route(0);
        assert_eq!(n.meter.read(Some((1000000, 0)), 3000.0).up, 0);
    }
    #[test]
    fn totals_count_exact_byte_deltas_independent_of_refresh_period() {
        let mut m = Meter::default();
        let first = m.read(Some((800_000, 9_000_000)), 1.0);
        assert_eq!((first.uploaded, first.downloaded), (0, 0));
        let second = m.read(Some((800_001, 9_000_002)), 6.0);
        assert_eq!((second.up, second.down), (0, 0));
        assert_eq!((second.uploaded, second.downloaded), (1, 2));
        let next = m.read(Some((800_201, 9_000_303)), 7.0);
        assert_eq!((next.uploaded, next.downloaded), (201, 303));
    }

    #[test]
    fn clearing_between_ticks_leaves_the_rate_unchanged() {
        let mut m = Meter::default();
        m.read(Some((10, 20)), 0.0);
        m.read(Some((110, 220)), 1.0);
        m.clear_totals(Some((310, 470)));
        m.clear_totals(Some((410, 520)));
        assert_eq!(m.totals, (0, 0));
        let value = m.read(Some((610, 1220)), 6.0);
        assert_eq!((value.up, value.down), (100, 200));
        assert_eq!((value.uploaded, value.downloaded), (200, 700));
    }

    #[test]
    fn switching_interfaces_preserves_totals_and_offline_reset_starts_at_zero() {
        let mut n = unsafe { Box::from_raw(ms_network_create()) };
        n.meter.read(Some((100, 200)), 1.0);
        n.meter.read(Some((130, 250)), 2.0);
        n.change_route(1);
        let baseline = n.meter.read(Some((9000, 8000)), 3.0);
        assert_eq!((baseline.uploaded, baseline.downloaded), (30, 50));
        let connected = n.meter.read(Some((9007, 8100)), 5.0);
        assert_eq!((connected.uploaded, connected.downloaded), (37, 150));
        n.change_route(0);
        ms_network_clear_totals(&mut n);
        let first = n.meter.read(Some((500, 700)), 6.0);
        assert_eq!((first.uploaded, first.downloaded), (0, 0));
        let next = n.meter.read(Some((510, 700)), 7.0);
        assert_eq!((next.uploaded, next.downloaded), (10, 0));
    }
}
