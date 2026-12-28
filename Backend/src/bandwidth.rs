use crate::{
    Sample,
    cf::Owned,
    report::{self, Channel, ChannelList, Report},
};
use std::{collections::HashSet, time::Instant};

// Byte counters and histogram bins use decimal GB/s. Keep one level of the DCS hierarchy.
const NAMES: [&str; 12] = [
    "DCS",
    "DCS RD",
    "DCS WR",
    "TOTAL DCS",
    "TOTAL DCS RD",
    "TOTAL DCS WR",
    "PRIM DCS",
    "PRIM DCS RD",
    "PRIM DCS WR",
    "SEC DCS",
    "SEC DCS RD",
    "SEC DCS WR",
];
fn counter(name: &str) -> Option<usize> {
    NAMES.iter().position(|&n| n == name)
}
#[derive(Clone, Copy, Debug, PartialEq)]
enum Rate {
    Split(f64, f64),
    Total(f64),
}

impl Rate {
    fn total(self) -> f64 {
        match self {
            Self::Split(read, write) => read + write,
            Self::Total(total) => total,
        }
    }
    fn plus(self, other: Self) -> Self {
        match (self, other) {
            (Self::Split(r, w), Self::Split(r2, w2)) => Self::Split(r + r2, w + w2),
            _ => Self::Total(self.total() + other.total()),
        }
    }
    fn publish(self, out: &mut Sample) {
        out.bandwidth = self.total();
        if let Self::Split(read, write) = self {
            out.bandwidth_read = read;
            out.bandwidth_write = write;
        }
    }
}

fn byte_rate(counters: [Option<i64>; 12], elapsed: f64) -> Option<Rate> {
    let rate = |v: i64| v as f64 / elapsed / 1e9;
    let level = |i: usize| match (counters[i + 1], counters[i + 2]) {
        (Some(r), Some(w)) if r > 0 || w > 0 => Some(Rate::Split(rate(r), rate(w))),
        _ => counters[i].filter(|&v| v > 0).map(|v| Rate::Total(rate(v))),
    };
    let dies = [level(6), level(9)]
        .into_iter()
        .flatten()
        .reduce(Rate::plus);
    [level(0), level(3), dies]
        .into_iter()
        .flatten()
        .min_by_key(|r| matches!(r, Rate::Total(_)))
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Direction {
    Read,
    Write,
    Total,
}

fn histogram_name(name: &str) -> Option<(&str, Direction)> {
    let (prefix, measurement) = name.split_once(' ')?;
    let direction = match measurement {
        "RD" => Direction::Read,
        "WR" => Direction::Write,
        "RD+WR" => Direction::Total,
        _ => return None,
    };
    prefix
        .strip_prefix("AMCC")?
        .bytes()
        .all(|b| b.is_ascii_digit())
        .then_some((prefix, direction))
}
fn selected(names: &[String]) -> Vec<usize> {
    let available: HashSet<_> = names
        .iter()
        .filter_map(|name| histogram_name(name))
        .collect();
    let mut seen = HashSet::new();
    names
        .iter()
        .enumerate()
        .filter_map(|(i, name)| {
            let (prefix, direction) = histogram_name(name)?;
            // A controller's combined histogram describes the same traffic at different bin boundaries.
            let split = available.contains(&(prefix, Direction::Read))
                && available.contains(&(prefix, Direction::Write));
            (split == (direction != Direction::Total) && seen.insert(name)).then_some(i)
        })
        .collect()
}
fn controllers(group: &str) -> Vec<Owned> {
    let mut names = vec![];
    let entries = report::channels(group, Some("DCS BW"), |ch| {
        let name = ch.name();
        if histogram_name(&name).is_none() {
            return false;
        }
        names.push(name);
        true
    });
    selected(&names)
        .into_iter()
        .map(|i| entries[i].retain())
        .collect()
}
fn residence() -> Vec<Owned> {
    let mut channels = controllers("PMP0");
    channels.extend(controllers("PMP1"));
    if channels.is_empty() {
        channels = controllers("PMP")
    }
    channels
}

#[derive(Default)]
pub struct Sources {
    counters: ChannelList,
    bins: ChannelList,
}

pub(crate) struct Bin {
    rate: f64,
    previous: i64,
}
impl Bin {
    pub fn prepare(ch: Channel) -> Vec<Self> {
        (0..ch.states())
            .map(|index| {
                // The first bucket includes idle time. Keep it in the denominator only.
                let rate = if index == 0 {
                    0.0
                } else {
                    ch.label(index)
                        .trim()
                        .strip_suffix("GB/s")
                        .and_then(|s| s.trim().parse::<f64>().ok())
                        .unwrap_or(0.0)
                };
                Self {
                    rate,
                    previous: ch.ticks(index),
                }
            })
            .collect()
    }
    pub fn estimate(bins: &mut [Self], ticks: impl Fn(usize) -> i64) -> Option<f64> {
        let (mut time, mut transferred) = (0, 0.0);
        for (index, bin) in bins.iter_mut().enumerate() {
            let dt = report::advance(&mut bin.previous, ticks(index));
            time += dt;
            transferred += dt as f64 * bin.rate;
        }
        (time > 0).then(|| transferred / time as f64)
    }
}

#[derive(Default)]
struct Histogram {
    read: Option<f64>,
    write: Option<f64>,
    total: Option<f64>,
}

impl Histogram {
    fn record(&mut self, direction: Direction, rate: f64) {
        let value = match direction {
            Direction::Read => &mut self.read,
            Direction::Write => &mut self.write,
            Direction::Total => &mut self.total,
        };
        *value.get_or_insert(0.0) += rate;
    }
    fn rate(self) -> Option<Rate> {
        let split = self.read.zip(self.write).map(|(r, w)| Rate::Split(r, w));
        split
            .into_iter()
            .chain(self.total.map(Rate::Total))
            .reduce(Rate::plus)
    }
}

pub enum Bandwidth {
    Bytes(Report<(usize, i64)>, Option<Instant>),
    Residency(Option<Report<(Direction, Vec<Bin>)>>),
}
impl Bandwidth {
    pub fn new(sources: &Sources) -> Self {
        let counters = sources.counters.subscribe(|| {
            report::channels("AMC Stats", Some("Perf Counters"), |ch| {
                counter(&ch.name()).is_some() && ch.unit() == "B"
            })
        });
        match counters {
            Some(report) => Self::Bytes(report, None),
            None => Self::Residency(sources.bins.subscribe(residence)),
        }
    }
    pub fn read(&mut self, sources: &Sources, out: &mut Sample) {
        if let Self::Bytes(report, previous) = self {
            let now = Instant::now();
            let mut counters = [None; 12];
            report.sample(
                |ch| (counter(&ch.name()).unwrap(), ch.value()),
                |(i, old), ch| {
                    counters[*i] = counters[*i].max(Some(report::advance(old, ch.value())));
                },
            );
            let Some(last) = previous.replace(now) else {
                return;
            };
            if let Some(rate) = byte_rate(counters, now.duration_since(last).as_secs_f64()) {
                rate.publish(out);
                return;
            }
            *self = Self::Residency(sources.bins.subscribe(residence));
        }
        if let Self::Residency(Some(report)) = self {
            let mut histogram = Histogram::default();
            report.sample(
                |ch| (histogram_name(&ch.name()).unwrap().1, Bin::prepare(ch)),
                |(direction, bins), ch| {
                    if let Some(rate) = Bin::estimate(bins, |i| ch.ticks(i)) {
                        histogram.record(*direction, rate);
                    }
                },
            );
            if let Some(rate) = histogram.rate() {
                rate.publish(out);
                out.estimated_bandwidth = true
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn bytes_use_elapsed_time_and_one_counter_level() {
        let rate = |values: &[(&str, i64)], dt| {
            let mut counts = [None; 12];
            for &(name, gb) in values {
                counts[counter(name).unwrap()] = Some(gb * 1_000_000_000);
            }
            byte_rate(counts, dt)
        };
        assert_eq!(
            rate(
                &[
                    ("DCS RD", 1),
                    ("DCS WR", 2),
                    ("DCS", 3),
                    ("TOTAL DCS", 3),
                    ("PRIM DCS", 2),
                    ("SEC DCS", 1)
                ],
                1.5
            ),
            Some(Rate::Split(1. / 1.5, 2. / 1.5))
        );
        assert_eq!(
            rate(&[("DCS", 0), ("TOTAL DCS", 2)], 0.5),
            Some(Rate::Total(4.))
        );
        assert_eq!(
            rate(
                &[
                    ("DCS", 5),
                    ("PRIM DCS RD", 2),
                    ("PRIM DCS WR", 0),
                    ("SEC DCS RD", 0),
                    ("SEC DCS WR", 3)
                ],
                1.
            ),
            Some(Rate::Split(2., 3.))
        );
        assert_eq!(
            rate(&[("DCS RD", 2), ("DCS WR", 0)], 1.),
            Some(Rate::Split(2., 0.))
        );
        assert_eq!(
            rate(&[("DCS RD", 2), ("DCS", 5)], 1.),
            Some(Rate::Total(5.))
        );
        assert_eq!(rate(&[("DCS RD", 0)], 1.), None);
    }
    #[test]
    fn separate_channels_preferred_per_controller() {
        let pick =
            |names: &[&str]| selected(&names.iter().map(|s| s.to_string()).collect::<Vec<_>>());
        assert_eq!(
            pick(&[
                "AMCC0 RD+WR",
                "AMCC0 RD",
                "AMCC0 WR",
                "AMCC1 RD+WR",
                "AMCC1 WR",
                "AGX RD+WR",
                "AMCC0 RT RD+WR",
                "PACC0 RD+WR",
                "ANE0 L0 RD+WR"
            ]),
            vec![1, 2, 3]
        );
        assert_eq!(pick(&["AMCC RD", "AMCC WR", "AGX RD+WR"]), vec![0, 1]);
        assert_eq!(pick(&["AMCC WR", "AMCC RD+WR", "AMCC RD+WR"]), vec![1]);
        assert_eq!(pick(&["AMCC WR", "AMCC WR", "AMCC RD"]), vec![0, 2]);
        assert_eq!(pick(&["AMCC WR"]), Vec::<usize>::new());
    }
    #[test]
    fn separate_histograms_add_once_and_keep_idle_writes() {
        let mut histogram = Histogram::default();
        histogram.record(Direction::Read, 0.125);
        histogram.record(Direction::Write, 0.0);
        histogram.record(Direction::Read, 0.25);
        histogram.record(Direction::Write, 0.0);
        let mut out = Sample::empty();
        histogram.rate().unwrap().publish(&mut out);
        assert_eq!(out.bandwidth_read, 0.375);
        assert_eq!(out.bandwidth_write, 0.);
        assert_eq!(out.bandwidth, out.bandwidth_read + out.bandwidth_write);
    }
    #[test]
    fn combined_only_controller_does_not_invent_a_split() {
        let mut histogram = Histogram::default();
        histogram.record(Direction::Total, 3.);
        histogram.record(Direction::Read, 1.);
        histogram.record(Direction::Write, 2.);
        let mut out = Sample::empty();
        histogram.rate().unwrap().publish(&mut out);
        assert!(out.bandwidth_read.is_nan() && out.bandwidth_write.is_nan());
        assert_eq!(out.bandwidth, 6.);
        assert_eq!(Histogram::default().rate(), None);
    }
    #[test]
    fn idle_ticks_and_short_bursts_in_current_interval() {
        let mut bins = [0., 128., 192., 256.].map(|rate| Bin { rate, previous: 0 });
        let mut ticks = [0; 4];
        let mut estimate = |delta: [i64; 4]| {
            for i in 0..4 {
                ticks[i] += delta[i]
            }
            Bin::estimate(&mut bins, |i| ticks[i])
        };
        assert_eq!(estimate([0; 4]), None);
        assert_eq!(estimate([4000, 0, 0, 0]), Some(0.));
        assert_eq!(estimate([990, 10, 0, 0]), Some(1.28));
        assert_eq!(estimate([500, 250, 250, 0]), Some(80.));
        assert_eq!(estimate([0, 0, 0, 100]), Some(256.));
        assert_eq!(estimate([1, 0, 0, 0]), Some(0.));
    }
}
