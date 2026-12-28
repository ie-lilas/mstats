//! A tick reports a real operating point, chosen by active residency within that tick.
use crate::{
    Sample,
    report::{self, Channel, ChannelList, Report},
    silicon::{Topology, voltage_tables},
};
use std::{cell::OnceCell, sync::Arc};

#[derive(Default)]
struct Point {
    mhz: f64,
    ticks: [i64; 3],
}
#[derive(Default)]
struct Points(Vec<Point>);
impl Points {
    fn slot(&mut self, mhz: f64) -> usize {
        if let Some(index) = self.0.iter().position(|v| v.mhz == mhz) {
            return index;
        }
        self.0.push(Point {
            mhz,
            ..Default::default()
        });
        self.0.len() - 1
    }
    fn reset(&mut self) {
        for p in &mut self.0 {
            p.ticks = [0; 3]
        }
    }
    fn dominant(&self, group: usize) -> Option<f64> {
        let (mut highest, mut frequency) = (0, None);
        for p in &self.0 {
            let count = p.ticks[group];
            if count > highest || (count > 0 && count == highest && Some(p.mhz) > frequency) {
                highest = count;
                frequency = Some(p.mhz);
            }
        }
        frequency
    }
}

struct State {
    index: usize,
    slot: Option<usize>,
    previous: i64,
}
struct Core {
    group: usize,
    states: Vec<State>,
}
impl Core {
    fn cpu(channel: Channel, topology: &Topology, points: &mut Points) -> Option<Self> {
        let group = topology.channel_kind(&channel.name())? as usize;
        let table = &topology.tables[group];
        let offset = channel.states().checked_sub(table.len())?;
        let states = table
            .iter()
            .enumerate()
            .map(|(i, &mhz)| {
                let index = i + offset;
                State {
                    index,
                    slot: Some(points.slot(mhz)),
                    previous: channel.ticks(index),
                }
            })
            .collect();
        Some(Self { group, states })
    }
    fn gpu(channel: Channel, table: &[f64], points: &mut Points) -> Self {
        let states = (0..channel.states())
            .filter_map(|index| {
                let state = channel
                    .label(index)
                    .strip_prefix('P')?
                    .parse::<usize>()
                    .ok()?;
                let slot = table.get(state).map(|&mhz| points.slot(mhz));
                Some(State {
                    index,
                    slot,
                    previous: channel.ticks(index),
                })
            })
            .collect();
        Self { group: 0, states }
    }
}

pub struct Frequency {
    report: Report<Option<Core>>,
    points: Points,
    gpu_table: Option<Arc<[f64]>>,
}
impl Frequency {
    pub fn cpu(channels: &ChannelList) -> Option<Self> {
        let report = channels.subscribe(|| {
            report::channels("CPU Stats", Some("CPU Core Performance States"), |_| true)
        })?;
        Some(Self {
            report,
            points: Points::default(),
            gpu_table: None,
        })
    }
    pub fn gpu(channels: &ChannelList, tables: &OnceCell<Arc<[f64]>>) -> Option<Self> {
        let table = tables.get_or_init(|| {
            let [table] = voltage_tables([9], 1e6);
            table.into()
        });
        if table.is_empty() {
            return None;
        }
        let report = channels.subscribe(|| {
            report::channels("GPU Stats", Some("GPU Performance States"), |ch| {
                ch.name() == "GPUPH"
            })
        })?;
        Some(Self {
            report,
            points: Points::default(),
            gpu_table: Some(Arc::clone(table)),
        })
    }
    pub fn read(&mut self, topology: Option<&Topology>, out: &mut Sample) -> [f64; 3] {
        self.points.reset();
        let mut invalid = false;
        let mut measured = false;
        self.report.sample_with(
            &mut self.points,
            |points, ch| match &self.gpu_table {
                Some(table) => Some(Core::gpu(ch, table, points)),
                None => Core::cpu(ch, topology.unwrap(), points),
            },
            |points, core, ch| {
                let Some(core) = core else { return };
                measured = true;
                for state in &mut core.states {
                    let ticks = report::advance(&mut state.previous, ch.ticks(state.index));
                    if ticks == 0 {
                        continue;
                    }
                    if let Some(slot) = state.slot {
                        points.0[slot].ticks[core.group] += ticks
                    } else {
                        invalid = true
                    }
                }
            },
        );
        if self.gpu_table.is_some() {
            if measured && !invalid {
                out.gpu_mhz = self.points.dominant(0).unwrap_or(0.0)
            }
            [f64::NAN; 3]
        } else {
            std::array::from_fn(|i| self.points.dominant(i).unwrap_or(f64::NAN))
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn dominant_is_an_active_operating_point_from_this_interval() {
        let mut p = Points::default();
        p.slot(900.);
        assert_eq!(p.dominant(0), None);
        let low = p.slot(1200.);
        let high = p.slot(3600.);
        p.0[low].ticks[0] += 10;
        p.0[high].ticks[0] += 6;
        assert_eq!(p.dominant(0), Some(1200.));
        p.0[high].ticks[0] += 5;
        assert_eq!(p.dominant(0), Some(3600.));
        p.reset();
        assert_eq!(p.dominant(0), None);
    }

    #[test]
    fn shared_frequencies_keep_groups_independent_and_high_wins_ties() {
        let mut p = Points::default();
        let first = p.slot(2500.);
        let second = p.slot(3200.);
        assert_eq!(first, p.slot(2500.));
        p.0[first].ticks = [20, 35, 0];
        p.0[second].ticks = [20, 0, 0];
        assert_eq!(p.dominant(0), Some(3200.));
        assert_eq!(p.dominant(1), Some(2500.));
        assert_eq!(p.dominant(2), None);
    }
}
