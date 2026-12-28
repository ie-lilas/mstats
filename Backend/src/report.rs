//! IOReport dictionaries are owned for the duration of one read. Retain numeric
//! baselines, not the full object graph or a second delta dictionary.
use crate::cf::{Owned, Raw, Value};
use std::{cell::OnceCell, ptr};

unsafe extern "C" {
    fn IOReportCopyChannelsInGroup(group: Raw, subgroup: Raw, a: u64, b: u64, c: u64) -> Raw;
    fn IOReportCreateSubscription(
        allocator: Raw,
        channels: Raw,
        selected: *mut Raw,
        flags: u64,
        options: Raw,
    ) -> Raw;
    fn IOReportCreateSamples(subscription: Raw, channels: Raw, options: Raw) -> Raw;
    fn IOReportChannelGetChannelName(channel: Raw) -> Raw;
    fn IOReportChannelGetSubGroup(channel: Raw) -> Raw;
    fn IOReportChannelGetUnitLabel(channel: Raw) -> Raw;
    fn IOReportSimpleGetIntegerValue(channel: Raw, index: i32) -> i64;
    fn IOReportStateGetCount(channel: Raw) -> i32;
    fn IOReportStateGetNameForIndex(channel: Raw, index: i32) -> Raw;
    fn IOReportStateGetResidency(channel: Raw, index: i32) -> i64;
    fn CFEqual(a: Raw, b: Raw) -> u8;
}

#[derive(Clone, Copy)]
pub struct Channel<'a>(&'a Value);
impl<'a> Channel<'a> {
    fn raw_name(self) -> Option<&'a Value> {
        unsafe { IOReportChannelGetChannelName(self.0).as_ref() }
    }
    pub fn name(self) -> String {
        self.raw_name().and_then(Value::string).unwrap_or_default()
    }
    pub fn subgroup(self) -> String {
        unsafe { IOReportChannelGetSubGroup(self.0).as_ref() }
            .and_then(Value::string)
            .unwrap_or_default()
    }
    pub fn unit(self) -> String {
        unsafe { IOReportChannelGetUnitLabel(self.0).as_ref() }
            .and_then(Value::string)
            .unwrap_or_default()
    }
    pub fn states(self) -> usize {
        unsafe { IOReportStateGetCount(self.0) }.max(0) as usize
    }
    pub fn label(self, index: usize) -> String {
        unsafe { IOReportStateGetNameForIndex(self.0, index as i32).as_ref() }
            .and_then(Value::string)
            .unwrap_or_default()
    }
    pub fn value(self) -> i64 {
        unsafe { IOReportSimpleGetIntegerValue(self.0, 0) }
    }
    pub fn ticks(self, index: usize) -> i64 {
        unsafe { IOReportStateGetResidency(self.0, index as i32) }
    }
}

pub fn channels(
    group: &str,
    subgroup: Option<&str>,
    mut include: impl FnMut(Channel) -> bool,
) -> Vec<Owned> {
    let group = Owned::text(group);
    let sub = subgroup.map(Owned::text);
    let raw = unsafe {
        IOReportCopyChannelsInGroup(
            group.raw(),
            sub.as_ref().map_or(ptr::null(), |v| v.raw()),
            0,
            0,
            0,
        )
    };
    let Some(dict) = (unsafe { Owned::take(raw) }) else {
        return vec![];
    };
    let Some(list) = dict.field("IOReportChannels") else {
        return vec![];
    };
    list.items()
        .filter(|v| include(Channel(v)))
        .map(Value::retain)
        .collect()
}

// Cache discovered channel descriptions for repeated subscriptions to the same source.
#[derive(Default)]
pub struct ChannelList(OnceCell<Vec<Owned>>);

impl ChannelList {
    pub fn subscribe<T>(&self, discover: impl FnOnce() -> Vec<Owned>) -> Option<Report<T>> {
        Report::subscribe(self.0.get_or_init(discover))
    }
}

pub struct Report<T> {
    subscription: Owned,
    keys: Owned,
    channels: Owned,
    states: Vec<(Owned, T)>,
}

impl<T> Report<T> {
    fn subscribe(selected: &[Owned]) -> Option<Self> {
        if selected.is_empty() {
            return None;
        }
        let mut array = Owned::array();
        for value in selected {
            array.push(value)
        }
        let mut channels = Owned::dict();
        channels.put("IOReportChannels", &array);
        let mut actual = ptr::null();
        let sub = unsafe {
            IOReportCreateSubscription(ptr::null(), channels.raw(), &mut actual, 0, ptr::null())
        };
        drop(unsafe { Owned::take(actual) });
        let subscription = unsafe { Owned::take(sub) }?;
        Some(Self {
            subscription,
            channels,
            keys: Owned::text("IOReportChannels"),
            states: Vec::with_capacity(selected.len()),
        })
    }

    pub fn sample(
        &mut self,
        mut prepare: impl FnMut(Channel) -> T,
        mut read: impl FnMut(&mut T, Channel),
    ) {
        self.sample_with(&mut (), |_, ch| prepare(ch), |_, s, ch| read(s, ch));
    }
    pub fn sample_with<C>(
        &mut self,
        context: &mut C,
        mut prepare: impl FnMut(&mut C, Channel) -> T,
        mut read: impl FnMut(&mut C, &mut T, Channel),
    ) {
        let raw = unsafe {
            IOReportCreateSamples(self.subscription.raw(), self.channels.raw(), ptr::null())
        };
        let Some(data) = (unsafe { Owned::take(raw) }) else {
            self.states.clear();
            return;
        };
        let Some(channels) = data.get(&self.keys) else {
            self.states.clear();
            return;
        };
        let mut count = 0;
        for item in channels.items() {
            let channel = Channel(item);
            let Some(name) = channel.raw_name() else {
                continue;
            };
            match self.states.get_mut(count) {
                Some((old, state)) if unsafe { CFEqual(old.raw(), name) } != 0 => {
                    read(context, state, channel)
                }
                Some(entry) => *entry = (name.retain(), prepare(context, channel)),
                None => self.states.push((name.retain(), prepare(context, channel))),
            }
            count += 1;
        }
        self.states.truncate(count);
    }
}

pub fn advance(previous: &mut i64, current: i64) -> i64 {
    let old = std::mem::replace(previous, current);
    current.saturating_sub(old).max(0)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn unavailable_groups_are_discovered_once_per_backend() {
        let list = ChannelList::default();
        assert!(list.subscribe::<()>(Vec::new).is_none());
        assert!(
            list.subscribe::<()>(|| panic!("repeated discovery"))
                .is_none()
        );
    }
}
