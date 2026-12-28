use crate::{
    cf::{Owned, Value},
    platform::{Service, sys_string},
};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u32)]
pub enum Kind {
    Super,
    Performance,
    Efficiency,
}
pub const ORDER: [Kind; 3] = [Kind::Super, Kind::Performance, Kind::Efficiency];

impl Kind {
    pub fn cluster(id: u8, has_super: bool) -> Option<Self> {
        match id {
            b'P' if has_super => Some(Self::Super),
            b'P' | b'M' => Some(Self::Performance),
            b'E' => Some(Self::Efficiency),
            _ => None,
        }
    }
}

pub struct Silicon {
    pub generation: u32,
    pub base: bool,
}
impl Silicon {
    pub fn new() -> Self {
        let model = sys_string(c"machdep.cpu.brand_string");
        let chip = model
            .strip_prefix("Apple M")
            .unwrap_or("")
            .split(' ')
            .next()
            .unwrap_or("");
        let generation = chip.parse().unwrap_or(0);
        Self {
            generation,
            base: model == format!("Apple M{generation}"),
        }
    }
}

pub struct Topology {
    pub groups: [Vec<usize>; 3],
    pub tables: [Vec<f64>; 3],
}
impl Topology {
    pub fn new(chip: &Silicon) -> Self {
        let mut clusters = Vec::new();
        if let Some(platform) = Service::matching(c"AppleARMPE") {
            let key = Owned::text("cluster-type");
            for node in platform.children() {
                let Some(index) = node
                    .name()
                    .and_then(|n| n.strip_prefix("cpu")?.parse::<usize>().ok())
                else {
                    continue;
                };
                if let Some(kind) = node
                    .property(&key)
                    .and_then(|v| v.bytes()?.first().copied())
                {
                    clusters.push((index, kind));
                }
            }
        }
        let has_super = clusters.iter().any(|&(_, kind)| kind == b'M')
            || sys_string(c"hw.perflevel0.name") == "Super";
        let mut groups: [Vec<usize>; 3] = Default::default();
        for (index, kind) in clusters {
            if let Some(t) = Kind::cluster(kind, has_super) {
                groups[t as usize].push(index)
            }
        }
        for group in &mut groups {
            group.sort_unstable();
        }
        let scale = if chip.generation >= 4 { 1e3 } else { 1e6 };
        let [efficiency, p, m] = voltage_tables([1, 5, 22], scale);
        let tables = if has_super {
            [p, m, efficiency]
        } else {
            [Vec::new(), p, efficiency]
        };
        Self { groups, tables }
    }
    pub fn channel_kind(&self, name: &str) -> Option<Kind> {
        if name.contains("MCPU") {
            Some(Kind::Performance)
        } else if name.contains("ECPU") {
            Some(Kind::Efficiency)
        } else if name.contains("PCPU") {
            Kind::cluster(b'P', !self.groups[0].is_empty())
        } else {
            None
        }
    }
}

pub fn voltage_tables<const N: usize>(ids: [u32; N], scale: f64) -> [Vec<f64>; N] {
    let mut tables = std::array::from_fn(|_| Vec::new());
    let keys = ids.map(|id| Owned::text(&format!("voltage-states{id}-sram")));
    for name in [c"pmgr", c"pmgr-child"] {
        for service in Service::named(name) {
            for (table, key) in tables.iter_mut().zip(&keys) {
                if let Some(data) = service.property(key) {
                    if let Some(bytes) = data.bytes() {
                        *table = bytes
                            .chunks_exact(8)
                            .map(|v| u32::from_le_bytes(v[..4].try_into().unwrap()) as f64 / scale)
                            .collect();
                    }
                }
            }
        }
    }
    tables
}

pub struct Accelerator {
    device: Option<Service>,
    stats: Owned,
    percent: Owned,
    memory: Owned,
}
impl Accelerator {
    pub fn new() -> Self {
        Self {
            device: None,
            stats: Owned::text("PerformanceStatistics"),
            percent: Owned::text("Device Utilization %"),
            memory: Owned::text("In use system memory"),
        }
    }
    pub fn read(&mut self) -> (f64, f64) {
        if self.device.is_none() {
            self.device = Service::matching(c"IOAccelerator");
        }
        let Some(stats) = self.device.as_ref().and_then(|d| d.property(&self.stats)) else {
            self.device = None;
            return (f64::NAN, f64::NAN);
        };
        let number = |key: &Value| stats.get(key).and_then(Value::double).unwrap_or(f64::NAN);
        (number(&self.percent) / 100.0, number(&self.memory))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn topology_recognizes_super_and_legacy_clusters() {
        assert_eq!(Kind::cluster(b'P', true), Some(Kind::Super));
        assert_eq!(Kind::cluster(b'P', false), Some(Kind::Performance));
        assert_eq!(Kind::cluster(b'M', true), Some(Kind::Performance));
        assert_eq!(Kind::cluster(b'E', false), Some(Kind::Efficiency));
    }
}
