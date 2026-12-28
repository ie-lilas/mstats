//! ANE estimates follow mactop's power, residency and traffic signals.
//! https://github.com/metaspartan/mactop/blob/d4220426062691a8a4cb2170fbb099475c5da7a4/internal/app/metrics.go#L201-L326
use crate::{
    Sample,
    bandwidth::Bin,
    cf::Owned,
    report::{self, Channel, ChannelList, Report},
};
use std::time::Instant;

const FULL_POWER: f64 = 8.0;
const BANDWIDTH_FLOOR: f64 = 4.0;

#[derive(Clone, Copy, PartialEq, Debug)]
enum Signal {
    Residency,
    Combined,
    Direction,
}

fn signal(name: &str, group: &str) -> Option<Signal> {
    let suffix = name
        .strip_prefix("ANE")?
        .trim_start_matches(|ch: char| ch.is_ascii_digit());
    if group == "AF BW" {
        if suffix.ends_with(" RD+WR") || suffix.ends_with(" RW") {
            return Some(Signal::Combined);
        }
        if suffix.ends_with(" RD") || suffix.ends_with(" WR") {
            return Some(Signal::Direction);
        }
    }
    if suffix.is_empty()
        && ["Floor", "Fast-Die", "CE", "SOC", "Util"]
            .iter()
            .any(|key| group.contains(key))
    {
        return Some(Signal::Residency);
    }
    let floor = suffix.strip_prefix("-LNK").map_or(suffix, |s| {
        s.trim_start_matches(|ch: char| ch.is_ascii_digit())
    });
    (group.contains("Floor") && matches!(floor, "-DCS-BW" | "-AF-BW")).then_some(Signal::Residency)
}

fn active(label: &str) -> bool {
    !matches!(
        label.trim(),
        "" | "OFF" | "IDLE" | "DOWN" | "SLEEP" | "VMIN" | "F1" | "F2" | "0%"
    )
}

enum Measurement {
    Activity(Vec<(bool, i64)>),
    Bandwidth(Signal, Vec<Bin>),
}
impl Measurement {
    fn prepare(ch: Channel) -> Self {
        match signal(&ch.name(), &ch.subgroup()).unwrap() {
            Signal::Residency => Self::Activity(
                (0..ch.states())
                    .map(|i| (active(&ch.label(i)), ch.ticks(i)))
                    .collect(),
            ),
            kind => Self::Bandwidth(kind, Bin::prepare(ch)),
        }
    }
    fn read(&mut self, ch: Channel, readings: &mut Signals) {
        match self {
            Self::Activity(states) => {
                let mut all = 0;
                let mut busy = 0;
                for (i, (running, before)) in states.iter_mut().enumerate() {
                    let ticks = report::advance(before, ch.ticks(i));
                    all += ticks;
                    if *running {
                        busy += ticks
                    }
                }
                if all > 0 {
                    readings.record(busy as f64 / all as f64)
                }
            }
            Self::Bandwidth(kind, bins) => {
                if let Some(rate) = Bin::estimate(bins, |i| ch.ticks(i)) {
                    let field = if *kind == Signal::Combined {
                        &mut readings.combined
                    } else {
                        &mut readings.split
                    };
                    *field.get_or_insert(0.0) += rate;
                }
            }
        }
    }
}

#[derive(Default)]
struct Signals {
    activity: Option<f64>,
    split: Option<f64>,
    combined: Option<f64>,
    bytes: Option<f64>,
}
impl Signals {
    fn record(&mut self, value: f64) {
        // Several dies and floor requests can describe the same work.
        self.activity = Some(self.activity.unwrap_or(0.).max(value))
    }
    fn estimate(&self, reference: &mut f64) -> Option<(f64, u8)> {
        if let Some(usage) = self.activity.filter(|&v| v > 0.) {
            return Some((usage, 2));
        }
        let rate = self
            .bytes
            .filter(|&v| v > 0.)
            .or(self.split.filter(|&v| v > 0.))
            .or(self.combined);
        if let Some(rate) = rate.filter(|&v| v > 0.) {
            if rate > *reference * 1.03 {
                *reference = rate
            }
            return Some(((rate / reference.max(BANDWIDTH_FLOOR)).min(1.0), 3));
        }
        if self.activity.is_some() {
            Some((0., 2))
        } else if self.bytes.is_some() || self.split.is_some() || self.combined.is_some() {
            Some((0., 3))
        } else {
            None
        }
    }
}

fn die(group: &str) -> Vec<Owned> {
    report::channels(group, None, |ch| {
        let name = ch.name();
        name.starts_with("ANE") && signal(&name, &ch.subgroup()).is_some()
    })
}

#[derive(Default)]
pub struct Sources {
    pmp: ChannelList,
    amc: ChannelList,
}

struct Fallback {
    pmp: Option<Report<Measurement>>,
    amc: Option<Report<i64>>,
    previous: Instant,
    reference: f64,
}
impl Fallback {
    fn new(sources: &Sources) -> Self {
        let pmp = sources.pmp.subscribe(|| {
            let mut channels = die("PMP0");
            channels.extend(die("PMP1"));
            if channels.is_empty() {
                channels = die("PMP")
            }
            channels
        });
        let amc = sources.amc.subscribe(|| {
            report::channels("AMC Stats", Some("Perf Counters"), |ch| {
                let name = ch.name();
                name.starts_with("ANE")
                    && !name.contains("DCS")
                    && (name.ends_with(" RD") || name.ends_with(" WR"))
                    && ch.unit() == "B"
            })
        });
        Self {
            pmp,
            amc,
            previous: Instant::now(),
            reference: 0.,
        }
    }
    fn sample(&mut self) -> Option<(f64, u8)> {
        let now = Instant::now();
        let elapsed = now.duration_since(self.previous).as_secs_f64();
        self.previous = now;
        let mut signals = Signals::default();
        if let Some(pmp) = &mut self.pmp {
            pmp.sample(Measurement::prepare, |state, ch| {
                state.read(ch, &mut signals)
            });
        }
        if let Some(amc) = &mut self.amc {
            amc.sample(
                |ch| ch.value(),
                |before, ch| {
                    *signals.bytes.get_or_insert(0.) +=
                        report::advance(before, ch.value()) as f64 / elapsed / 1e9;
                },
            );
        }
        signals.estimate(&mut self.reference)
    }
}

#[derive(Default)]
pub struct AneMeter {
    primed: bool,
    fallback: Option<Box<Fallback>>,
}
impl AneMeter {
    pub fn sample(
        &mut self,
        sources: &Sources,
        watts: Option<f64>,
        reported: bool,
        out: &mut Sample,
    ) {
        if reported {
            self.fallback = None;
            if let Some(watts) = watts {
                out.ane = (watts / FULL_POWER).clamp(0., 1.);
                out.ane_source = 1;
            }
        } else if self.primed {
            let fallback = self
                .fallback
                .get_or_insert_with(|| Box::new(Fallback::new(sources)));
            if let Some((value, source)) = fallback.sample() {
                out.ane = value;
                out.ane_source = source
            } else if watts == Some(0.) {
                out.ane = 0.;
                out.ane_source = 1
            }
        }
        self.primed = true;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn live_power_has_priority_and_idle_is_zero() {
        let mut meter = AneMeter::default();
        for (watts, usage) in [(1., 0.125), (4., 0.5), (8., 1.), (17., 1.), (0., 0.)] {
            let mut out = Sample::empty();
            meter.sample(&Sources::default(), Some(watts), true, &mut out);
            assert_eq!(out.ane, usage);
            assert_eq!(out.ane_source, 1);
            assert!(meter.fallback.is_none());
        }
    }
    #[test]
    fn unavailable_and_idle_are_distinct() {
        let mut peak = 0.;
        let mut signals = Signals::default();
        assert_eq!(signals.estimate(&mut peak), None);
        signals.bytes = Some(0.);
        assert_eq!(signals.estimate(&mut peak), Some((0., 3)));
        signals.record(0.);
        assert_eq!(signals.estimate(&mut peak), Some((0., 2)));
        signals.combined = Some(1.);
        assert_eq!(signals.estimate(&mut peak), Some((0.25, 3)));
    }
    #[test]
    fn filter_apple_silicon_state_channels() {
        for name in [
            "ANE",
            "ANE0",
            "ANE1-DCS-BW",
            "ANE-LNK0-AF-BW",
            "ANE0-LNK1-AF-BW",
        ] {
            assert_eq!(signal(name, "SOC Floor"), Some(Signal::Residency));
        }
        assert_eq!(signal("ANE1 L0 RD+WR", "AF BW"), Some(Signal::Combined));
        assert_eq!(signal("ANE0 L1 WR", "AF BW"), Some(Signal::Direction));
        assert_eq!(signal("ANE0 L1 WR", "DCS BW"), None);
        assert_eq!(signal("ANE0-AF-BW", "AF BW"), None);
        for s in ["F1", "F2", "VMIN", "OFF", "0%", "IDLE", "DOWN", "SLEEP"] {
            assert!(!active(s))
        }
        assert!(active("F3") && active("VNOM"));
    }
    #[test]
    fn residency_wins_then_bandwidth_uses_one_level_and_a_reference_floor() {
        let mut values = Signals {
            bytes: Some(2.),
            split: Some(1.),
            combined: Some(1.),
            ..Default::default()
        };
        let mut peak = 0.;
        values.record(0.625);
        values.record(0.25);
        assert_eq!(values.estimate(&mut peak), Some((0.625, 2)));
        values.activity = None;
        assert_eq!(values.estimate(&mut peak), Some((0.5, 3)));
        values.bytes = Some(8.);
        assert_eq!(values.estimate(&mut peak), Some((1., 3)));
        values.bytes = Some(8.2);
        assert_eq!(values.estimate(&mut peak), Some((1., 3)));
        values.bytes = Some(4.);
        assert_eq!(values.estimate(&mut peak), Some((0.5, 3)));
    }
}
