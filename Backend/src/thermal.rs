use crate::{
    Sample,
    platform::Service,
    sample::valid_power,
    silicon::Silicon,
    smc::{Key, Smc},
};
use std::cell::OnceCell;

#[derive(Clone, Copy, Debug)]
#[repr(C)]
pub struct Fan {
    index: i32,
    rpm: i32,
    minimum: i32,
    maximum: i32,
    target: i32,
}
struct FanKeys {
    speed: Key,
    mode: Option<Key>,
    target: Option<Key>,
    index: i32,
    minimum: i32,
    maximum: i32,
}

fn sensors(chip: &Silicon) -> (&'static str, &'static str) {
    match chip.generation {
        1 => (
            "Tp09 Tp0T Tp01 Tp05 Tp0D Tp0H Tp0L Tp0P Tp0X Tp0b",
            "Tg05 Tg0D Tg0L Tg0T",
        ),
        2 => (
            "Tp1h Tp1t Tp1p Tp1l Tp01 Tp05 Tp09 Tp0D Tp0X Tp0b Tp0f Tp0j",
            "Tg0f Tg0j",
        ),
        3 => (
            "Te05 Te0L Te0P Te0S Tf04 Tf09 Tf0A Tf0B Tf0D Tf0E Tf44 Tf49 Tf4A Tf4B Tf4D Tf4E",
            "Tf14 Tf18 Tf19 Tf1A Tf24 Tf28 Tf29 Tf2A",
        ),
        4 => (
            "Te05 Te0S Te09 Te0H Tp01 Tp05 Tp09 Tp0D Tp0V Tp0Y Tp0b Tp0e",
            if chip.base {
                "Tg0K Tg0L Tg0d Tg0e Tg0j Tg0k Tg0G Tg0H"
            } else {
                "Tg0K Tg0L Tg0d Tg0e Tg0j Tg0k Tg1U Tg1k"
            },
        ),
        5 => (
            "Tp00 Tp04 Tp08 Tp0C Tp0G Tp0K Tp0O Tp0R Tp0U Tp0X Tp0a Tp0d Tp0g Tp0j Tp0m Tp0p Tp0u Tp0y",
            "Tg0U Tg0X Tg0d Tg0g Tg0j Tg1Y Tg1c Tg1g",
        ),
        6 => (
            "Tp0j Tp0g Tp09 Tp07 Tp0m Tp0L Tp0I Tp0d Tp0E Tp0G Tp0b Tp05 Te07 Te08 Te09 Te0c Te0h Te0i",
            "Tg1e Tg0d Tg0c Tg0b Tg1c Tg1d Tg07 Tg1f Tg09 Tg0a Tg1g Tg1h",
        ),
        18 => ("Te05 Te0S Tp05 Tp0D", "Tg05 Tg0D Tg0L Tg0e"),
        _ => ("", ""),
    }
}

pub struct Temperatures {
    pub board: bool,
    pub cpu: bool,
    pub gpu: bool,
    pub memory: bool,
}

struct SystemRails {
    keys: Vec<(Key, bool)>,
    desktop: bool,
}

pub struct Thermal {
    smc: Smc,
    board: OnceCell<Option<Key>>,
    cpu: OnceCell<Vec<Key>>,
    gpu: OnceCell<Vec<Key>>,
    ram: OnceCell<Vec<Key>>,
    dram: OnceCell<Vec<Key>>,
    pmtr: OnceCell<Option<Key>>,
    watts: OnceCell<SystemRails>,
    active_rail: Option<usize>,
    fans: OnceCell<Vec<FanKeys>>,
    readings: Vec<Fan>,
}

fn maximum(smc: &Smc, keys: &[Key]) -> Option<f64> {
    keys.iter()
        .filter_map(|&k| smc.read(k))
        .filter(|t| (10.0..=120.0).contains(t))
        .reduce(f64::max)
}

fn overall(board: f64, cpu: f64, gpu: f64) -> f64 {
    if board.is_finite() {
        board
    } else if cpu.is_finite() && gpu.is_finite() {
        cpu.max(gpu)
    } else {
        f64::NAN
    }
}

fn select_rail(
    cached: Option<usize>,
    desktop: bool,
    count: usize,
    read: impl Fn(usize) -> Option<f64>,
) -> Option<(usize, f64)> {
    // A notebook's DC input may include charging. Retry PSTR after every miss.
    let cached = cached.filter(|_| desktop);
    cached
        .into_iter()
        .chain((0..count).filter(|&i| Some(i) != cached))
        .find_map(|i| read(i).filter(|&w| valid_power(w)).map(|w| (i, w)))
}

fn dram_watts(
    mut per_die: impl Iterator<Item = Option<f64>>,
    energy: f64,
    pmtr: impl FnOnce() -> Option<f64>,
) -> f64 {
    // One missing die makes the sum incomplete. Use the aggregate for this tick.
    per_die
        .try_fold(0.0, |sum, w| Some(sum + w.filter(|&w| valid_power(w))?))
        .filter(|&w| valid_power(w))
        .or_else(|| valid_power(energy).then_some(energy))
        .or_else(|| pmtr().filter(|&w| valid_power(w)))
        .unwrap_or(f64::NAN)
}

impl Thermal {
    pub fn open() -> Option<Self> {
        let smc = Smc::open()?;
        Some(Self {
            board: OnceCell::new(),
            smc,
            cpu: OnceCell::new(),
            gpu: OnceCell::new(),
            ram: OnceCell::new(),
            dram: OnceCell::new(),
            pmtr: OnceCell::new(),
            watts: OnceCell::new(),
            active_rail: None,
            fans: OnceCell::new(),
            readings: Vec::new(),
        })
    }

    fn temperature(&self, cache: &OnceCell<Vec<Key>>, names: &str) -> f64 {
        let keys = cache.get_or_init(|| {
            names
                .split_ascii_whitespace()
                .filter_map(|n| self.smc.key(n))
                .collect()
        });
        maximum(&self.smc, keys).unwrap_or(f64::NAN)
    }

    // Both cards can use different energy intervals, but share the instantaneous rail reads.
    pub fn memory_power(
        &self,
        prefer_rails: bool,
        memory: Option<&mut f64>,
        power: Option<&mut f64>,
    ) {
        let rails = OnceCell::new();
        let pmtr = OnceCell::new();
        for energy in memory.into_iter().chain(power) {
            if !prefer_rails && valid_power(*energy) {
                continue;
            }
            let measured = *rails.get_or_init(|| {
                let keys = self.dram.get_or_init(|| {
                    (1..=8)
                        .map_while(|i| self.smc.key(&format!("PZD{i}")))
                        .filter(|key| key.is_scaled())
                        .collect()
                });
                dram_watts(keys.iter().map(|&key| self.smc.read(key)), f64::NAN, || {
                    None
                })
            });
            *energy = dram_watts(std::iter::once(Some(measured)), *energy, || {
                *pmtr.get_or_init(|| {
                    self.pmtr
                        .get_or_init(|| self.smc.key("PMTR"))
                        .and_then(|key| self.smc.read(key))
                })
            });
        }
    }

    pub fn read(&self, chip: &OnceCell<Silicon>, request: Temperatures, out: &mut Sample) {
        let board = if request.board {
            let key = self.board.get_or_init(|| self.smc.key("Tm0P"));
            maximum(&self.smc, key.as_slice()).unwrap_or(f64::NAN)
        } else {
            f64::NAN
        };
        // Share chip readings with the board fallback when both cards are due.
        let fallback = request.board && board.is_nan();
        let mut cpu = f64::NAN;
        let mut gpu = f64::NAN;
        if request.cpu || fallback {
            cpu = self.temperature(&self.cpu, sensors(chip.get_or_init(Silicon::new)).0);
        }
        if request.gpu || fallback {
            gpu = self.temperature(&self.gpu, sensors(chip.get_or_init(Silicon::new)).1);
        }
        if request.board {
            out.temperature = overall(board, cpu, gpu);
            out.estimated_temp = fallback && out.temperature.is_finite();
        }
        if request.cpu {
            out.cpu_temp = cpu;
        }
        if request.gpu {
            out.gpu_temp = gpu;
        }
        if request.memory {
            out.memory_temp =
                self.temperature(&self.ram, "Tm0p Tm1p Tm2p Tm3p Tm02 Tm06 Tm08 Tm09");
        }
    }

    pub fn system_power(&mut self, out: &mut Sample) {
        let rails = self.watts.get_or_init(|| {
            let desktop = Service::matching(c"AppleSmartBattery")
                .and_then(|s| s.field("BatteryInstalled")?.double())
                == Some(0.0);
            let mut keys: Vec<_> = ["PSTR", "PDTR", "PD0R"]
                .into_iter()
                .filter_map(|name| self.smc.key(name).map(|key| (key, name != "PSTR")))
                .collect();
            keys.sort_by_key(|(key, dc)| (!desktop && *dc, !key.is_scaled()));
            SystemRails { keys, desktop }
        });
        let selected = select_rail(self.active_rail, rails.desktop, rails.keys.len(), |i| {
            self.smc.read(rails.keys[i].0)
        });
        self.active_rail = selected.map(|(i, _)| i);
        if let Some((i, watts)) = selected {
            out.dc_input = rails.keys[i].1;
            out.system_watts = watts;
        }
    }

    pub fn fans(&mut self, out: &mut Sample) {
        let smc = &self.smc;
        let keys = self.fans.get_or_init(|| {
            let count = smc.value("FNum").unwrap_or_default() as i32;
            let suffix = smc.mode_suffix();
            (0..count)
                .filter_map(|i| {
                    let key = |tail: &str| smc.key(&format!("F{i}{tail}"));
                    let speed = key("Ac")?;
                    let mode = key(suffix).filter(|&k| smc.read(k).is_some());
                    let target = key("Tg");
                    let maximum = key("Mx").and_then(|k| smc.read(k)).map_or(-1, |v| v as i32);
                    let minimum = mode
                        .and_then(|_| smc.read(key("Mn")?))
                        .map_or(-1, |v| v.ceil() as i32);
                    Some(FanKeys {
                        speed,
                        mode,
                        target,
                        index: i,
                        minimum,
                        maximum,
                    })
                })
                .collect()
        });
        self.readings.clear();
        for fan in keys {
            let Some(speed) = smc.read(fan.speed) else {
                continue;
            };
            let manual = fan.mode.and_then(|k| smc.read(k)) == Some(1.0);
            let target = if manual {
                fan.target.and_then(|k| smc.read(k))
            } else {
                None
            };
            self.readings.push(Fan {
                index: fan.index,
                rpm: speed.round() as i32,
                minimum: fan.minimum,
                maximum: fan.maximum,
                target: target.map_or(-1, |v| v.round() as i32),
            });
        }
        out.fans = self.readings.as_ptr();
        out.fan_count = self.readings.len();
    }
}

#[cfg(test)]
#[test]
fn system_rail_uses_one_read_until_the_cached_sensor_stops_reporting() {
    let initial = [0., 0., 45.12];
    assert_eq!(
        select_rail(None, true, 3, |i| Some(initial[i])),
        Some((2, 45.12))
    );
    assert_eq!(
        select_rail(Some(2), true, 3, |i| {
            assert_eq!(i, 2);
            Some(45.)
        }),
        Some((2, 45.))
    );
    let changed = [0., 40., 2000.];
    assert_eq!(
        select_rail(Some(2), true, 3, |i| Some(changed[i])),
        Some((1, 40.))
    );
    assert_eq!(select_rail(None, true, 3, |_| None), None);
}

#[cfg(test)]
#[test]
fn notebook_prefers_system_power_when_it_recovers() {
    let initial = [0., 0., 60.];
    let fallback = select_rail(None, false, 3, |i| Some(initial[i]));
    assert_eq!(fallback, Some((2, 60.)));
    let recovered = [22., 0., 60.];
    assert_eq!(
        select_rail(fallback.map(|r| r.0), false, 3, |i| Some(recovered[i])),
        Some((0, 22.))
    );
}

#[cfg(test)]
#[test]
fn dram_adds_per_die_power_or_uses_the_aggregate() {
    let dies = [Some(0.375), Some(0.5)];
    assert_eq!(dram_watts(dies.into_iter(), 1., || unreachable!()), 0.875);
    for lost in [None, Some(0.), Some(2000.)] {
        let partial = [Some(0.42), lost];
        assert_eq!(
            dram_watts(partial.into_iter(), 0.86, || unreachable!()),
            0.86
        );
        assert_eq!(
            dram_watts(partial.into_iter(), f64::NAN, || Some(1.25)),
            1.25
        );
        assert!(dram_watts(partial.into_iter(), f64::NAN, || None).is_nan());
    }
    assert!(dram_watts(std::iter::empty(), f64::NAN, || None).is_nan());
}

#[cfg(test)]
#[test]
fn use_board_or_the_hotter_chip_sensor() {
    assert_eq!(overall(32., 54., 38.), 32.);
    assert_eq!(overall(f64::NAN, 54., 38.), 54.);
    assert!(overall(f64::NAN, 54., f64::NAN).is_nan());
}

#[cfg(test)]
#[test]
fn component_reading_resolves_only_its_own_sensor_keys() {
    for i in 0..3 {
        let Some(thermal) = Thermal::open() else {
            return;
        };
        let request = Temperatures {
            board: false,
            cpu: i == 0,
            gpu: i == 1,
            memory: i == 2,
        };
        let mut sample = Sample::empty();
        sample.memory_watts = 0.75;
        thermal.read(&OnceCell::new(), request, &mut sample);
        thermal.memory_power(false, Some(&mut sample.memory_watts), None);
        assert_eq!(thermal.cpu.get().is_some(), i == 0);
        assert_eq!(thermal.gpu.get().is_some(), i == 1);
        assert_eq!(thermal.ram.get().is_some(), i == 2);
        assert!(thermal.board.get().is_none() && thermal.dram.get().is_none());
        assert!(thermal.pmtr.get().is_none());
        assert!(thermal.watts.get().is_none() && thermal.fans.get().is_none());
        assert_eq!(sample.memory_watts, 0.75);
    }
}
