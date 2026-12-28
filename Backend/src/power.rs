use crate::{
    Sample,
    cf::{Owned, Raw, Value},
    platform::sysctl,
};
use std::{
    ffi::{c_char, c_void},
    sync::OnceLock,
    time::{SystemTime, UNIX_EPOCH},
};
unsafe extern "C" {
    fn IOPSCopyPowerSourcesInfo() -> Raw;
    fn IOPSCopyPowerSourcesList(sources: Raw) -> Raw;
    fn IOPSGetPowerSourceDescription(sources: Raw, source: Raw) -> Raw;
    fn dlopen(path: *const c_char, mode: i32) -> *mut c_void;
    fn dlsym(handle: *mut c_void, name: *const c_char) -> *mut c_void;
}
type Reader = unsafe extern "C" fn() -> Raw;
fn energy_graph() -> Option<Reader> {
    static GRAPH: OnceLock<Option<Reader>> = OnceLock::new();
    *GRAPH.get_or_init(|| unsafe {
        let lib = dlopen(c"/usr/lib/libsystemstats.dylib".as_ptr(), 1);
        if lib.is_null() {
            return None;
        }
        let address = dlsym(lib, c"systemstats_get_battery_charge_graph".as_ptr());
        if address.is_null() {
            return None;
        }
        Some(std::mem::transmute::<*mut c_void, Reader>(address))
    })
}

// System graph times are already ages in seconds. Stop at the most recent power-source change.
fn duration<T, U>(mut times: T, mut states: U, battery: bool) -> Option<f64>
where
    T: DoubleEndedIterator<Item = Option<f64>> + ExactSizeIterator,
    U: DoubleEndedIterator<Item = Option<bool>> + ExactSizeIterator,
{
    if times.len() != states.len() {
        return None;
    }
    let mut age = None;
    while let Some(state) = states.next_back() {
        if state? != battery {
            break;
        }
        age = times.next_back()?;
    }
    age
}

fn supply_seconds(battery: bool) -> Option<f64> {
    let read = energy_graph()?;
    let graph = unsafe { read().as_ref() }?;
    let times = graph.field("battery_times")?.items().map(Value::double);
    let states = graph
        .field("battery_states")?
        .items()
        .map(|v| v.double().map(|n| n != 0.));
    duration(times, states, battery)
}

fn internal_battery() -> Option<Owned> {
    let info = unsafe { Owned::take(IOPSCopyPowerSourcesInfo()) }?;
    let list = unsafe { Owned::take(IOPSCopyPowerSourcesList(info.raw())) }?;
    for item in list.items() {
        let Some(description) =
            (unsafe { IOPSGetPowerSourceDescription(info.raw(), item.raw()).as_ref() })
        else {
            continue;
        };
        if description.field("Type").and_then(Value::string).as_deref() == Some("InternalBattery") {
            return Some(description.retain());
        }
    }
    None
}

pub struct Clock {
    boot: f64,
    has_battery: bool,
}
impl Clock {
    pub fn new() -> Self {
        // Darwin arm64 timeval begins with a signed, 64-bit tv_sec.
        let boot = sysctl::<16>(c"kern.boottime").map_or(f64::NAN, |b| {
            i64::from_ne_bytes(b[..8].try_into().unwrap()) as f64
        });
        Self {
            boot,
            has_battery: internal_battery().is_some(),
        }
    }
    pub fn read(&self, out: &mut Sample) {
        if let Ok(elapsed) = SystemTime::now().duration_since(UNIX_EPOCH) {
            out.uptime = elapsed.as_secs_f64() - self.boot;
        }
        if !self.has_battery {
            return;
        }
        let Some(source) = internal_battery() else {
            return;
        };
        out.battery = true;
        out.on_battery = source
            .field("Power Source State")
            .and_then(Value::string)
            .as_deref()
            == Some("Battery Power");
        out.supply_seconds = supply_seconds(out.on_battery).unwrap_or(f64::NAN);
        if out.on_battery {
            out.remaining = source
                .field("Time to Empty")
                .and_then(Value::double)
                .filter(|&m| m > 0.0)
                .map_or(f64::NAN, |m| m * 60.0);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn period(times: &[f64], states: &[bool], on_battery: bool) -> Option<f64> {
        duration(
            times.iter().copied().map(Some),
            states.iter().copied().map(Some),
            on_battery,
        )
    }
    #[test]
    fn current_supply_duration_only() {
        assert_eq!(
            period(&[7200., 3000., 600.], &[false, true, true], true),
            Some(3000.)
        );
        assert_eq!(
            period(&[190000., 120000., 9000.], &[true, false, false], false),
            Some(120000.)
        );
        assert_eq!(
            period(&[600., 30., 0.], &[false, true, false], false),
            Some(0.)
        );
        assert_eq!(period(&[999., 1.], &[true, true], true), Some(999.));
        assert_eq!(period(&[], &[], true), None);
        assert_eq!(period(&[10.], &[false, true], true), None);
    }
    #[test]
    fn supply_change_never_reports_previous_source_time() {
        assert_eq!(period(&[377949.], &[false], true), None);
        assert_eq!(period(&[377949.], &[false], false), Some(377949.));
    }
}
