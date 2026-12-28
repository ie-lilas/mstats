//! The background timer supplies a mask of due modules. Read shared sensors once per tick.
use crate::{
    Sample,
    ane::{self, AneMeter},
    bandwidth::{self, Bandwidth},
    cpu,
    energy::Energy,
    frequency::Frequency,
    memory,
    platform::Host,
    power::Clock,
    silicon::{Accelerator, Silicon, Topology},
    thermal::{Temperatures, Thermal},
};
use std::cell::OnceCell;

const CPU: u32 = 1;
const GPU: u32 = 1 << 1;
const MEMORY: u32 = 1 << 2;
const POWER: u32 = 1 << 4;

#[derive(Clone, Copy)]
pub struct Due {
    pub cpu: bool,
    pub gpu: bool,
    pub memory: bool,
    pub power: bool,
}

impl From<u32> for Due {
    fn from(mask: u32) -> Self {
        Self {
            cpu: mask & CPU != 0,
            gpu: mask & GPU != 0,
            memory: mask & MEMORY != 0,
            power: mask & POWER != 0,
        }
    }
}

#[derive(Default)]
pub struct Backend {
    host: OnceCell<Host>,
    chip: OnceCell<Silicon>,
    topology: OnceCell<Topology>,
    gpu: OnceCell<Accelerator>,
    thermal: OnceCell<Option<Thermal>>,
    cpu: cpu::Meter,
    cpu_detail: cpu::Detail,
    cpu_frequency: OnceCell<Option<Frequency>>,
    gpu_frequency: OnceCell<Option<Frequency>>,
    ane: AneMeter,
    ane_sources: ane::Sources,
    bandwidth: OnceCell<Bandwidth>,
    bandwidth_sources: bandwidth::Sources,
    energy: OnceCell<Option<Energy>>,
    clock: OnceCell<Clock>,
}

impl Backend {
    fn sample(&mut self, due: Due, modules: &mut Sample, power: &mut Sample) {
        if !due.cpu && !due.gpu && !due.memory && !due.power {
            return;
        }
        self.energy.get_or_init(Energy::new);
        let energy = self.energy.get_mut().unwrap().as_mut();
        let mut prefer_dram_rails = false;
        let mut ane_reported = false;
        if let Some(meter) = energy {
            meter.read(due, modules, power);
            prefer_dram_rails = meter.clpc;
            ane_reported = meter.ane_reported;
        }
        if due.cpu {
            let topology = self
                .topology
                .get_or_init(|| Topology::new(self.chip.get_or_init(Silicon::new)));
            self.cpu_frequency
                .get_or_init(|| Frequency::cpu(&Default::default()));
            let mhz = self
                .cpu_frequency
                .get_mut()
                .unwrap()
                .as_mut()
                .map_or([f64::NAN; 3], |f| f.read(Some(topology), modules));
            self.cpu.sample(
                self.host.get_or_init(Host::new),
                Some((&mut self.cpu_detail, topology, mhz)),
                modules,
            );
        }
        if due.gpu {
            self.gpu.get_or_init(Accelerator::new);
            (modules.gpu, modules.gpu_memory) = self.gpu.get_mut().unwrap().read();
            self.gpu_frequency
                .get_or_init(|| Frequency::gpu(&Default::default(), &Default::default()));
            if let Some(f) = self.gpu_frequency.get_mut().unwrap() {
                f.read(None, modules);
            }
            let watts = modules.ane_watts.is_finite().then_some(modules.ane_watts);
            self.ane
                .sample(&self.ane_sources, watts, ane_reported, modules);
        }
        if due.memory {
            memory::read(self.host.get_or_init(Host::new), modules);
            self.bandwidth
                .get_or_init(|| Bandwidth::new(&self.bandwidth_sources));
            self.bandwidth
                .get_mut()
                .unwrap()
                .read(&self.bandwidth_sources, modules);
        }
        self.thermal.get_or_init(Thermal::open);
        if let Some(sensors) = self.thermal.get_mut().unwrap() {
            let request = Temperatures {
                board: due.power,
                cpu: due.cpu || due.power,
                gpu: due.gpu || due.power,
                memory: due.memory || due.power,
            };
            sensors.read(&self.chip, request, modules);
            if due.memory || due.power {
                sensors.memory_power(
                    prefer_dram_rails,
                    due.memory.then_some(&mut modules.memory_watts),
                    due.power.then_some(&mut power.memory_watts),
                );
            }
            if due.power {
                power.temperature = modules.temperature;
                power.estimated_temp = modules.estimated_temp;
                power.cpu_temp = modules.cpu_temp;
                power.gpu_temp = modules.gpu_temp;
                power.memory_temp = modules.memory_temp;
                sensors.system_power(power);
                sensors.fans(power);
            }
        }
        if due.power {
            self.clock.get_or_init(Clock::new).read(power);
            power.total_power();
        }
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn ms_backend_create() -> *mut Backend {
    Box::into_raw(Box::default())
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ms_backend_destroy(ptr: *mut Backend) {
    drop(unsafe { Box::from_raw(ptr) })
}

#[unsafe(no_mangle)]
pub extern "C" fn ms_read_modules(
    backend: &mut Backend,
    mask: u32,
    modules: &mut Sample,
    power: &mut Sample,
) {
    *modules = Sample::empty();
    *power = Sample::empty();
    backend.sample(mask.into(), modules, power);
}

#[cfg(test)]
mod tests {
    use super::*;

    fn read(backend: &mut Backend, mask: u32) -> (Sample, Sample) {
        let (mut modules, mut power) = (Sample::empty(), Sample::empty());
        ms_read_modules(backend, mask, &mut modules, &mut power);
        (modules, power)
    }
    #[test]
    fn only_due_sources_are_started() {
        for mask in [
            0,
            CPU,
            GPU,
            MEMORY,
            1 << 3,
            POWER,
            CPU | MEMORY,
            CPU | GPU | MEMORY | POWER,
        ] {
            let mut b = Backend::default();
            let (s, power) = read(&mut b, mask);
            assert_eq!(b.host.get().is_some(), mask & (CPU | MEMORY) != 0);
            assert_eq!(b.topology.get().is_some(), mask & CPU != 0);
            assert_eq!(b.cpu_frequency.get().is_some(), mask & CPU != 0);
            assert_eq!(b.gpu.get().is_some(), mask & GPU != 0);
            assert_eq!(b.gpu_frequency.get().is_some(), mask & GPU != 0);
            assert_eq!(b.bandwidth.get().is_some(), mask & MEMORY != 0);
            assert_eq!(s.total.is_finite(), mask & MEMORY != 0);
            assert_eq!(b.clock.get().is_some(), mask & POWER != 0);
            assert_eq!(power.uptime.is_finite(), mask & POWER != 0);
            assert_eq!(
                b.thermal.get().is_some(),
                mask & (CPU | GPU | MEMORY | POWER) != 0
            );
            assert_eq!(b.energy.get().is_some(), b.thermal.get().is_some());
        }
    }
    #[test]
    fn hardware_with_different_periods_leaves_other_modules_untouched() {
        let mut b = Backend::default();
        read(&mut b, u32::MAX);
        for mask in [CPU, GPU, MEMORY, POWER] {
            let (s, power) = read(&mut b, mask);
            if mask != CPU {
                assert!(s.cpu.is_nan() && s.groups.is_null() && s.cpu_watts.is_nan());
            }
            if mask != GPU {
                assert!(s.gpu.is_nan() && s.gpu_memory.is_nan() && s.ane.is_nan());
                assert!(s.ane_watts.is_nan() && s.gpu_watts.is_nan());
            }
            if mask != MEMORY {
                assert!(s.used.is_nan() && s.pressure.is_nan() && s.bandwidth.is_nan());
                assert!(s.memory_watts.is_nan());
            }
            if mask != POWER {
                assert!(
                    power.fans.is_null() && power.uptime.is_nan() && power.system_watts.is_nan()
                );
                assert!(power.cpu_watts.is_nan() && power.temperature.is_nan());
            }
        }
    }

    #[test]
    fn simultaneous_ticks_share_temperatures_and_power() {
        let mut b = Backend::default();
        read(&mut b, u32::MAX);
        std::thread::sleep(std::time::Duration::from_millis(100));
        let (s, power) = read(&mut b, u32::MAX);
        for (a, b) in [
            (s.cpu_temp, power.cpu_temp),
            (s.gpu_temp, power.gpu_temp),
            (s.memory_temp, power.memory_temp),
            (s.cpu_watts, power.cpu_watts),
            (s.gpu_watts, power.gpu_watts),
            (s.ane_watts, power.ane_watts),
            (s.memory_watts, power.memory_watts),
        ] {
            assert_eq!(a.to_bits(), b.to_bits());
        }
        assert!(s.cpu.is_finite() && s.used.is_finite() && power.uptime > 0.);
    }
}
