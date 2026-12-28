use crate::{cpu::Group, thermal::Fan};
use std::ptr::null;

pub(crate) fn valid_power(watts: f64) -> bool {
    watts > 0.0 && watts <= 1000.0
}

#[repr(C)]
pub struct Sample {
    pub cpu: f64,
    pub gpu: f64,
    pub used: f64,
    pub temperature: f64,
    pub system_load: f64,
    pub user_load: f64,
    pub loads: *const f64,
    pub load_count: usize,
    pub groups: *const Group,
    pub group_count: usize,
    pub gpu_memory: f64,
    pub gpu_mhz: f64,
    pub ane: f64,
    pub total: f64,
    pub app: f64,
    pub wired: f64,
    pub compressed: f64,
    pub swap_used: f64,
    pub swap_total: f64,
    pub pressure: f64,
    pub bandwidth: f64,
    pub bandwidth_read: f64,
    pub bandwidth_write: f64,
    pub cpu_temp: f64,
    pub gpu_temp: f64,
    pub memory_temp: f64,
    pub system_watts: f64,
    pub cpu_watts: f64,
    pub gpu_watts: f64,
    pub memory_watts: f64,
    pub ane_watts: f64,
    pub other_watts: f64,
    pub uptime: f64,
    pub supply_seconds: f64,
    pub remaining: f64,
    pub fans: *const Fan,
    pub fan_count: usize,
    pub estimated_temp: bool,
    pub estimated_bandwidth: bool,
    pub dc_input: bool,
    pub component_total: bool,
    pub battery: bool,
    pub on_battery: bool,
    pub ane_source: u8,
}
impl Sample {
    pub fn empty() -> Self {
        const NA: f64 = f64::NAN;
        Self {
            cpu: NA,
            gpu: NA,
            used: NA,
            temperature: NA,
            system_load: NA,
            user_load: NA,
            loads: null(),
            load_count: 0,
            groups: null(),
            group_count: 0,
            gpu_memory: NA,
            gpu_mhz: NA,
            ane: NA,
            total: NA,
            app: NA,
            wired: NA,
            compressed: NA,
            swap_used: NA,
            swap_total: NA,
            pressure: NA,
            bandwidth: NA,
            bandwidth_read: NA,
            bandwidth_write: NA,
            cpu_temp: NA,
            gpu_temp: NA,
            memory_temp: NA,
            system_watts: NA,
            cpu_watts: NA,
            gpu_watts: NA,
            memory_watts: NA,
            ane_watts: NA,
            other_watts: NA,
            uptime: NA,
            supply_seconds: NA,
            remaining: NA,
            fans: null(),
            fan_count: 0,
            estimated_temp: false,
            estimated_bandwidth: false,
            dc_input: false,
            component_total: false,
            battery: false,
            on_battery: false,
            ane_source: 0,
        }
    }

    // The board reading includes the components. During load changes the interval
    // counters can exceed that instantaneous reading. Match mactop's lower bound.
    pub fn total_power(&mut self) {
        // SMC can supply DRAM watts before the first energy delta or during a gap.
        let compute: f64 = [self.cpu_watts, self.gpu_watts, self.ane_watts]
            .into_iter()
            .filter(|&w| valid_power(w))
            .sum();
        if compute == 0.0 {
            return;
        }
        let parts = compute + self.memory_watts.max(0.0);
        self.component_total = !self.system_watts.is_finite() || parts > self.system_watts;
        self.system_watts = self.system_watts.max(parts);
        self.other_watts = self.system_watts - parts;
    }
}

#[cfg(test)]
#[test]
fn dram_alone_never_implies_whole_machine_or_other_power() {
    for board in [f64::NAN, 40.0] {
        let mut sample = Sample::empty();
        sample.system_watts = board;
        sample.memory_watts = 0.7;
        for idle in [f64::NAN, 0.0] {
            sample.gpu_watts = idle;
            sample.ane_watts = idle;
            sample.total_power();
            assert_eq!(sample.system_watts.to_bits(), board.to_bits());
            assert!(sample.other_watts.is_nan());
            assert!(!sample.component_total);
            assert_eq!(sample.memory_watts, 0.7);
        }
    }
}

#[cfg(test)]
#[test]
fn whole_machine_includes_components_exactly_once() {
    let mut sample = Sample::empty();
    sample.system_watts = 45.12;
    sample.total_power();
    assert!(sample.other_watts.is_nan());
    sample.cpu_watts = 4.99;
    sample.gpu_watts = 1.34;
    sample.ane_watts = 0.0;
    sample.memory_watts = 0.80;
    sample.total_power();
    assert!((sample.other_watts - 37.99).abs() < 1e-9);
    assert_eq!(sample.system_watts, 45.12);
    assert!(!sample.component_total);
    sample.ane_watts = 2.0;
    sample.total_power();
    assert!((sample.other_watts - 35.99).abs() < 1e-9);
    for board in [f64::NAN, 5.0] {
        sample.system_watts = board;
        sample.total_power();
        assert!(sample.component_total);
        assert_eq!(sample.other_watts, 0.0);
        assert!((sample.system_watts - 9.13).abs() < 1e-9);
    }
}

#[cfg(test)]
#[test]
fn snapshot_matches_swift_header() {
    unsafe extern "C" {
        fn ms_sample_size() -> usize;
    }
    assert_eq!(size_of::<Sample>(), unsafe { ms_sample_size() });
    assert_eq!(size_of::<Group>(), 24);
    assert_eq!(size_of::<Fan>(), 20);
}
