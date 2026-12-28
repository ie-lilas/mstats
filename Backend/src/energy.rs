use crate::{
    Sample,
    backend::Due,
    cf::Owned,
    platform::{Service, sys_string},
    report::{self, Channel, ChannelList, Report},
    sample::valid_power,
};
use std::time::Instant;

#[derive(Clone, Copy, PartialEq)]
pub enum Counter {
    Cpu,
    Gpu,
    Ane,
    Memory,
}
use Counter::*;

#[derive(Clone, Copy)]
enum Source {
    Primary,
    Fallback,
    GpuSram,
}

// Use one generation of counters per component. Both the aggregate and its
// constituent blocks can be present in the same Energy Model report.
fn identify(name: &str) -> Option<(Counter, Source)> {
    use Source::*;
    if name == "CPU Energy" || name.ends_with("_CPU Energy") {
        Some((Cpu, Primary))
    } else if name.ends_with("CPU Energy") || name.ends_with("CPUs Energy") {
        Some((Cpu, Fallback))
    } else if name.ends_with("GPU Energy") {
        Some((Gpu, Primary))
    } else if name == "GPU" {
        Some((Gpu, Fallback))
    } else if name.starts_with("GPU SRAM") {
        Some((Gpu, GpuSram))
    } else {
        let source = if name.contains("Energy") {
            Fallback
        } else {
            Primary
        };
        if name.contains("ANE") || name.contains("NPU") || name.contains("Neural") {
            Some((Ane, source))
        } else if name.starts_with("DRAM") {
            Some((Memory, source))
        } else {
            None
        }
    }
}

#[derive(Default)]
struct PowerCounters {
    primary: [Option<f64>; 4],
    fallback: [Option<f64>; 4],
    gpu_sram: Option<f64>,
}

impl PowerCounters {
    fn record(&mut self, kind: Counter, source: Source, value: f64) {
        let slot = match source {
            Source::Primary => &mut self.primary[kind as usize],
            Source::Fallback => &mut self.fallback[kind as usize],
            Source::GpuSram => &mut self.gpu_sram,
        };
        *slot.get_or_insert(0.0) += value;
    }

    fn watts(&self, kind: Counter) -> Option<f64> {
        let primary = self.primary[kind as usize];
        let value = primary
            .filter(|&w| valid_power(w))
            .or(self.fallback[kind as usize])
            .or(primary)
            .filter(|w| (0.0..=1000.0).contains(w));
        // A separately metered GPU SRAM rail belongs to the GPU row.
        if let Some(sram) = self.gpu_sram.filter(|&w| kind == Gpu && valid_power(w)) {
            return Some(value.unwrap_or_default() + sram);
        }
        value
    }
}

// The macOS 27 Energy Model can stop updating. CLPC reports aggregate nanojoules.
// Hardware identifiers: https://github.com/exelban/stats/issues/3741
fn clpc(wanted: &[Counter]) -> Option<Vec<Owned>> {
    if !sys_string(c"kern.osproductversion").starts_with("27.") {
        return None;
    }
    let service = Service::matching(c"AppleCLPC")?;
    let driver = service.registry_id()?;
    let ids: [u32; 4] = match service.field("CFBundleIdentifier")?.string()?.as_str() {
        "com.apple.driver.AppleT6000CLPCv3" => [0x4747_9059, 0x4519_bf1e, 0x9aaa_17f8, 0xd6ca_0cfb],
        "com.apple.driver.AppleT6002CLPC" => [0xb501_816b, 0x9e2c_3e8b, 0x14d5_a574, 0x7670_4b08],
        "com.apple.driver.AppleT6020CLPC" => [0xe301_cd75, 0x8f34_cc7a, 0x7415_fb0f, 0x2624_4bb6],
        "com.apple.driver.AppleT6022CLPC" => [0x76f5_fd21, 0x9062_4499, 0x3c09_7307, 0xe8f2_ddf9],
        "com.apple.driver.AppleT6030CLPC" => [0xbe03_a01a, 0x472d_6c9c, 0xb899_0c38, 0x2380_9c0f],
        "com.apple.driver.AppleT6031CLPC" => [0xd81e_0084, 0x1085_f98b, 0x313a_3be1, 0x65ff_699d],
        "com.apple.driver.AppleT6032CLPC" => [0xf4a2_1308, 0x85e8_0513, 0x63dc_8e25, 0x63dc_aae5],
        "com.apple.driver.AppleT6041CLPC" => [0x263c_f1f0, 0x22e4_cf59, 0x7849_fb5c, 0xfe93_2624],
        "com.apple.driver.AppleT6050CLPC" => [0xd3ab_60bb, 0x27cd_4ce5, 0x8c0f_1c59, 0xf3c8_1737],
        "com.apple.driver.AppleT6050dCLPC" => [0x18b3_010e, 0xedec_a11a, 0x188b_d883, 0xa331_96f9],
        "com.apple.driver.AppleT8103CLPCv3" => [0x2cdd_31f2, 0x21be_cf42, 0x0667_fb81, 0xc0c2_0839],
        "com.apple.driver.AppleT8112CLPC" => [0xb543_5137, 0x638d_9d52, 0xea08_9c36, 0x8b6e_0faa],
        "com.apple.driver.AppleT8122CLPC" => [0x54b5_1c99, 0xce2d_d9dc, 0x960a_fe2f, 0x0b96_41d3],
        "com.apple.driver.AppleT8132CLPC" => [0x4a85_4d94, 0x3b3e_3b79, 0x1ff4_a9ec, 0x9a44_d225],
        "com.apple.driver.AppleT8140CLPC" => [0x9bf5_4436, 0xef70_589c, 0x569d_941b, 0x035f_5005],
        "com.apple.driver.AppleT8142CLPC" => [0x4370_8744, 0x6a01_0933, 0xbc5e_fdf0, 0xe136_33aa],
        "com.apple.driver.AppleT8152CLPC" => [0x485d_4bfc, 0x1178_4654, 0x9380_c6bb, 0xe17c_13bf],
        _ => return None,
    };
    let mut info = Owned::dict();
    info.put(
        "IOReportChannelUnit",
        &Owned::number((3 << 56) | (118 << 32)),
    );
    Some(
        wanted
            .iter()
            .map(|&kind| {
                let i = kind as usize;
                let mut legend = Owned::array();
                legend.push(&Owned::number(
                    ([16, 25, 24, 26][i] << 32) | u64::from(ids[i]),
                ));
                legend.push(&Owned::number((1 << 32) | (2 << 16) | 1));
                legend.push(&Owned::text(["CPU Energy", "GPU Energy", "ANE", "DRAM"][i]));
                let mut channel = Owned::dict();
                channel.put("DriverID", &Owned::number(driver));
                channel.put("DriverName", &Owned::text("AppleCLPC"));
                channel.put("IOReportGroupName", &Owned::text("CLPC"));
                channel.put("IOReportSubGroupName", &Owned::text("Energy Counters"));
                channel.put("IOReportChannelInfo", &info);
                channel.put("LegendChannel", &legend);
                channel
            })
            .collect(),
    )
}

fn scale(unit: &str) -> Option<f64> {
    match unit.trim().to_ascii_lowercase().as_str() {
        "j" => Some(1.),
        "mj" => Some(1e3),
        "uj" | "µj" | "μj" => Some(1e6),
        "nj" => Some(1e9),
        "pj" => Some(1e12),
        _ => None,
    }
}

#[derive(Clone, Copy)]
struct Baseline {
    value: i64,
    at: Instant,
}

impl Baseline {
    fn watts(&mut self, current: i64, now: Instant, units: f64) -> f64 {
        let elapsed = now.duration_since(self.at).as_secs_f64();
        self.at = now;
        report::advance(&mut self.value, current) as f64 / units / elapsed
    }
}

struct EnergyState {
    kind: Counter,
    source: Source,
    units: f64,
    component: Baseline,
    power: Baseline,
}

impl EnergyState {
    fn new(ch: Channel, at: Instant) -> Option<Self> {
        let (kind, source) = identify(&ch.name())?;
        let start = Baseline {
            value: ch.value(),
            at,
        };
        Some(Self {
            kind,
            source,
            units: scale(&ch.unit())?,
            component: start,
            power: start,
        })
    }
}

impl PowerCounters {
    fn publish(&self, out: &mut Sample) {
        out.cpu_watts = self.watts(Cpu).filter(|&x| x > 0.).unwrap_or(f64::NAN);
        out.gpu_watts = self.watts(Gpu).unwrap_or(f64::NAN);
        out.memory_watts = self.watts(Memory).filter(|&x| x > 0.).unwrap_or(f64::NAN);
        out.ane_watts = self.watts(Ane).unwrap_or(f64::NAN);
    }
}

pub struct Energy {
    report: Report<Option<EnergyState>>,
    pub clpc: bool,
    pub ane_reported: bool,
}

impl Energy {
    pub fn new() -> Option<Self> {
        let direct =
            ChannelList::default().subscribe(|| clpc(&[Cpu, Gpu, Ane, Memory]).unwrap_or_default());
        let clpc = direct.is_some();
        let report = direct.or_else(|| {
            ChannelList::default().subscribe(|| {
                report::channels("Energy Model", None, |ch| identify(&ch.name()).is_some())
            })
        })?;
        Some(Self {
            report,
            clpc,
            ane_reported: false,
        })
    }

    // The per-component cards and the power breakdown have independent deadlines.
    // A single report supplies both deltas without advancing a sleeping card's baseline.
    pub fn read(&mut self, due: Due, modules: &mut Sample, power: &mut Sample) {
        let now = Instant::now();
        let mut components = PowerCounters::default();
        let mut breakdown = PowerCounters::default();
        self.report.sample(
            |ch| EnergyState::new(ch, now),
            |state, ch| {
                let Some(s) = state else { return };
                let active = match s.kind {
                    Cpu => due.cpu,
                    Gpu | Ane => due.gpu,
                    Memory => due.memory,
                };
                let current = ch.value();
                if active {
                    let watts = s.component.watts(current, now, s.units);
                    if s.kind == Ane && (watts > 0. || (self.clpc && current > 0)) {
                        self.ane_reported = true;
                    }
                    components.record(s.kind, s.source, watts);
                }
                if due.power {
                    let watts = s.power.watts(current, now, s.units);
                    breakdown.record(s.kind, s.source, watts);
                }
            },
        );
        components.publish(modules);
        if due.power {
            breakdown.publish(power);
        }
    }
}

#[cfg(test)]
#[test]
fn fast_card_does_not_shorten_the_power_interval() {
    use std::time::Duration;
    let at = Instant::now();
    let mut component = Baseline { value: 1000, at };
    let mut power = component;
    assert_eq!(
        component.watts(3000, at + Duration::from_secs(1), 1000.),
        2.
    );
    assert_eq!(power.watts(15000, at + Duration::from_secs(5), 1000.), 2.8);
    assert_eq!(
        component.watts(15000, at + Duration::from_secs(5), 1000.),
        3.
    );
    assert_eq!(power.watts(16000, at + Duration::from_secs(6), 1000.), 1.);
    assert_eq!(
        component.watts(16000, at + Duration::from_secs(6), 1000.),
        1.
    );
}

#[cfg(test)]
#[test]
fn power_channels_do_not_double_count_aliases() {
    let mut counters = PowerCounters::default();
    for (name, watts) in [
        ("CPU Energy", 6.0),
        ("PCPU Energy", 4.0),
        ("eCPUs Energy", 2.0),
        ("GPU Energy", 1.5),
        ("GPU", 1.5),
        ("GPU SRAM", 0.25),
        ("ANE0_0", 0.0),
        ("ANE Energy", 0.5),
        ("DRAM0", 0.25),
        ("DRAM1", 0.5),
        ("DRAM Energy", 0.75),
    ] {
        let (kind, source) = identify(name).unwrap();
        counters.record(kind, source, watts);
    }
    assert_eq!(counters.watts(Cpu), Some(6.0));
    assert_eq!(counters.watts(Gpu), Some(1.75));
    assert_eq!(counters.watts(Ane), Some(0.5));
    assert_eq!(counters.watts(Memory), Some(0.75));
}

#[cfg(test)]
#[test]
fn energy_scales() {
    for (n, unit) in [
        (1.0, "J"),
        (1e3, "mJ"),
        (1e6, "uJ"),
        (1e6, "µJ"),
        (1e6, "μJ"),
        (1e9, "nJ"),
        (1e12, "pJ"),
    ] {
        assert_eq!(scale(unit), Some(n));
    }
    assert_eq!(scale("B"), None);
}
