use crate::{
    Sample,
    platform::Host,
    silicon::{ORDER, Topology},
};

#[repr(C)]
#[derive(Debug, Default, Clone, Copy)]
pub struct Group {
    pub kind: u32,
    pub count: u32,
    pub usage: f64,
    pub mhz: f64,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
struct Ticks {
    user: u32,
    system: u32,
    idle: u32,
    nice: u32,
}

unsafe extern "C" {
    fn ms_cpu_ticks(host: u32, cores: *mut u32) -> *mut Ticks;
    fn ms_free_ticks(data: *mut Ticks, cores: u32);
}

#[derive(Default, Clone, Copy, Debug)]
struct Delta {
    user: u64,
    system: u64,
    idle: u64,
}
impl Delta {
    fn busy(self) -> u64 {
        self.user + self.system
    }
    fn total(self) -> u64 {
        self.busy() + self.idle
    }
    fn usage(self) -> f64 {
        self.busy() as f64 / self.total() as f64
    }
    fn add(&mut self, other: Self) {
        self.system += other.system;
        self.user += other.user;
        self.idle += other.idle;
    }
}
impl Ticks {
    fn delta(&self, before: Self) -> Delta {
        Delta {
            system: self.system.wrapping_sub(before.system) as u64,
            user: self.user.wrapping_sub(before.user) as u64
                + self.nice.wrapping_sub(before.nice) as u64,
            idle: self.idle.wrapping_sub(before.idle) as u64,
        }
    }
    fn aggregate(current: &[Self]) -> Self {
        let mut sum = Self::default();
        for core in current {
            sum.system = sum.system.wrapping_add(core.system);
            sum.user = sum.user.wrapping_add(core.user);
            sum.nice = sum.nice.wrapping_add(core.nice);
            sum.idle = sum.idle.wrapping_add(core.idle);
        }
        sum
    }
}

// Aggregate and per-core counters keep the same baseline across panel transitions.
#[derive(Default)]
pub struct Meter {
    previous: Option<Ticks>,
    usage: Option<f64>,
}

#[derive(Default)]
pub struct Detail {
    previous: Vec<Ticks>,
    loads: Vec<f64>,
    groups: Vec<Group>,
}

impl Detail {
    fn calculate(
        &mut self,
        current: &[Ticks],
        topology: &Topology,
        mhz: [f64; 3],
        out: &mut Sample,
    ) -> Option<f64> {
        self.loads.clear();
        self.groups.clear();
        let mut total = Delta::default();
        let ready = self.previous.len() == current.len();
        if ready {
            for (now, old) in current.iter().zip(&self.previous) {
                total.add(now.delta(*old))
            }
        }
        let valid = ready && total.total() > 0;
        for kind in ORDER {
            let indices = &topology.groups[kind as usize];
            if indices.is_empty() {
                continue;
            }
            let start = self.loads.len();
            let mut group = Delta::default();
            if valid {
                for &i in indices {
                    if let Some(ticks) = current.get(i) {
                        let d = ticks.delta(self.previous[i]);
                        group.add(d);
                        self.loads.push(if d.total() > 0 { d.usage() } else { 0.0 });
                    }
                }
            }
            self.groups.push(Group {
                kind: kind as u32,
                count: if valid {
                    self.loads.len() - start
                } else {
                    indices.len()
                } as u32,
                usage: group.usage(),
                mhz: mhz[kind as usize],
            });
        }
        if self.groups.is_empty() && valid {
            self.loads
                .extend(current.iter().zip(&self.previous).map(|(a, &b)| {
                    let d = a.delta(b);
                    if d.total() > 0 { d.usage() } else { 0.0 }
                }));
        }
        self.previous.clear();
        self.previous.extend_from_slice(current);
        out.groups = self.groups.as_ptr();
        out.group_count = self.groups.len();
        out.loads = self.loads.as_ptr();
        out.load_count = self.loads.len();
        if !valid {
            return None;
        }
        out.system_load = total.system as f64 / total.total() as f64;
        out.user_load = total.user as f64 / total.total() as f64;
        Some(out.system_load + out.user_load)
    }
}

impl Meter {
    fn aggregate(&mut self, ticks: Ticks) {
        if let Some(before) = self.previous {
            let delta = ticks.delta(before);
            if delta.total() > 0 {
                self.usage = Some(delta.usage());
            }
        }
        self.previous = Some(ticks);
    }

    pub fn sample(
        &mut self,
        host: &Host,
        detail: Option<(&mut Detail, &Topology, [f64; 3])>,
        out: &mut Sample,
    ) {
        let mut cores = 0;
        let data = unsafe { ms_cpu_ticks(host.0, &mut cores) };
        if data.is_null() {
            *self = Self::default();
            return;
        }
        let ticks = unsafe { std::slice::from_raw_parts(data, cores as usize) };
        let usage =
            detail.and_then(|(state, topology, mhz)| state.calculate(ticks, topology, mhz, out));
        if let Some(usage) = usage {
            self.usage = Some(usage);
            self.previous = Some(Ticks::aggregate(ticks));
        } else {
            self.aggregate(Ticks::aggregate(ticks));
        }
        out.cpu = self.usage.unwrap_or(f64::NAN);
        unsafe { ms_free_ticks(data, cores) };
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn ticks(busy: u32, total: u32) -> Ticks {
        Ticks {
            system: busy,
            idle: total - busy,
            ..Ticks::default()
        }
    }
    #[test]
    fn core_order_is_super_performance_efficiency_and_weighted_by_ticks() {
        let topology = Topology {
            groups: [vec![2], vec![1, 3], vec![0]],
            tables: Default::default(),
        };
        let mut d = Detail {
            previous: vec![Ticks::default(); 4],
            ..Default::default()
        };
        let mut s = Sample::empty();
        d.calculate(
            &[ticks(4, 10), ticks(8, 10), ticks(10, 10), ticks(1, 5)],
            &topology,
            [4000., 3300., 800.],
            &mut s,
        );
        assert_eq!(d.loads, [1., 0.8, 0.2, 0.4]);
        assert_eq!(d.groups[1].usage, 0.6);
        assert_eq!(d.groups[2].mhz, 800.0);
    }
    #[test]
    fn missing_clusters_have_no_rows() {
        let t = Topology {
            groups: [vec![], vec![0], vec![]],
            tables: Default::default(),
        };
        let mut d = Detail::default();
        assert!(
            d.calculate(&[Ticks::default()], &t, [0.; 3], &mut Sample::empty())
                .is_none()
        );
        assert_eq!(d.groups.len(), 1);
        assert_eq!(d.groups[0].kind, 1);
        assert_eq!(d.groups[0].count, 1);
        assert!(d.loads.is_empty());
        assert!(d.groups[0].usage.is_nan());
    }
    #[test]
    fn handles_wrap_and_offline_core() {
        let before = Ticks {
            user: 20,
            system: u32::MAX - 2,
            idle: 100,
            nice: 0,
        };
        let after = Ticks {
            user: 22,
            system: 1,
            idle: 114,
            nice: 0,
        };
        let mut d = Detail {
            previous: vec![before, before],
            ..Default::default()
        };
        let t = Topology {
            groups: [vec![], vec![0, 1], vec![]],
            tables: Default::default(),
        };
        let mut s = Sample::empty();
        d.calculate(&[after, before], &t, [0.; 3], &mut s);
        assert_eq!((s.system_load, s.user_load), (0.2, 0.1));
        assert_eq!(d.loads, [0.3, 0.]);
        assert!(d.calculate(&[after, before], &t, [0.; 3], &mut s).is_none());
        assert!(d.calculate(&[after], &t, [0.; 3], &mut s).is_none());
    }
    #[test]
    fn switch_and_unchanged_ticks_keep_current_cpu_usage() {
        let mut m = Meter::default();
        m.aggregate(ticks(20, 100));
        assert!(m.usage.is_none());
        m.aggregate(ticks(50, 200));
        m.aggregate(ticks(50, 200));
        assert_eq!(m.usage, Some(0.3));
        m.previous = None;
        m.usage = Some(0.5);
        m.aggregate(ticks(50, 200));
        assert_eq!(m.usage, Some(0.5));
        m.aggregate(ticks(50, 300));
        assert_eq!(m.usage, Some(0.0));
    }
}
