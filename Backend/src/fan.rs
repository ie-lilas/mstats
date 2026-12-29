//! The authenticated helper owns one controller for the duration of a client connection.
//! The handoff and target confirmation follow ie-lilas/fans, with independent fan settings.
use crate::smc::{Key, Smc, SmcError};
use std::{
    ffi::c_void,
    ptr, thread,
    time::{Duration, Instant},
};

const AUTOMATIC: isize = -1;
const CONTROL_TIMEOUT_MS: u32 = 15_000;
const VERIFY_MS: u32 = 3_000;
const MODE_POLL_MS: u64 = 100;
const MODE_ATTEMPTS: usize = (CONTROL_TIMEOUT_MS as u64 / MODE_POLL_MS) as usize;

// AppleSMC reports 0 for automatic and 3 when macOS owns the fan (e.g. M4 Max).
fn is_automatic(mode: Option<f64>) -> bool {
    matches!(mode, Some(0.0 | 3.0))
}

// Raw values are shared with FanResult in FanService.swift.
#[repr(i32)]
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum FanResult {
    Applied = 0,
    Invalid = 1,
    Unavailable = 2,
    ModeRejected = 3,
    TargetRejected = 4,
    RestoreFailed = 5,
    Expired = 6,
    InUse = 7,
    PreviousKept = 8,
}

#[repr(C)]
#[derive(Default)]
pub struct FanState {
    rpm: i32,
    minimum: i32,
    maximum: i32,
    target: i32,
}

trait Hardware {
    fn value(&self, key: &str) -> Option<f64>;
    fn mode(&self, index: usize) -> Option<f64>;
    fn set_mode(&mut self, index: usize, manual: bool) -> Result<(), SmcError>;
    fn set_override(&mut self, enabled: bool) -> bool;
    fn set_target(&mut self, index: usize, rpm: u32) -> bool;
    fn pause(&mut self, millis: u64);
}
struct Fans {
    smc: Smc,
    modes: Vec<Option<Key>>,
}

impl Fans {
    fn open() -> Option<Self> {
        let smc = Smc::open()?;
        let count = smc.value("FNum")? as usize;
        let modes = (0..count).map(|id| smc.mode_key(id)).collect();
        Some(Self { smc, modes })
    }
}

impl Hardware for Fans {
    fn value(&self, key: &str) -> Option<f64> {
        self.smc.value(key)
    }
    fn mode(&self, index: usize) -> Option<f64> {
        self.smc.read((*self.modes.get(index)?)?)
    }
    fn set_mode(&mut self, index: usize, manual: bool) -> Result<(), SmcError> {
        let key = self.modes[index].ok_or(SmcError::Rejected)?;
        self.smc.write_key(key, u32::from(manual))
    }
    fn set_override(&mut self, enabled: bool) -> bool {
        self.smc.write("Ftst", u32::from(enabled)).is_ok()
    }
    fn set_target(&mut self, index: usize, rpm: u32) -> bool {
        self.smc.target(index, rpm)
    }
    fn pause(&mut self, millis: u64) {
        thread::sleep(Duration::from_millis(millis))
    }
}

struct Controller<H: Hardware> {
    hardware: H,
    controlled: Vec<usize>,
    owns_override: bool,
}

impl<H: Hardware> Controller<H> {
    fn new(hardware: H) -> Self {
        Self {
            hardware,
            controlled: vec![],
            owns_override: false,
        }
    }

    fn index(&self, id: isize) -> Result<usize, FanResult> {
        let count = self.hardware.value("FNum").ok_or(FanResult::Unavailable)?;
        if !(0..count as isize).contains(&id) {
            return Err(FanResult::Invalid);
        }
        Ok(id as usize)
    }

    fn inspect(&self, id: isize) -> Result<FanState, FanResult> {
        let index = self.index(id)?;
        let read = |suffix: &str| {
            self.hardware
                .value(&format!("F{id}{suffix}"))
                .ok_or(FanResult::Unavailable)
        };
        let target = match self.hardware.mode(index) {
            mode if is_automatic(mode) => -1,
            Some(1.0) => read("Tg")?.round() as i32,
            _ => return Err(FanResult::Unavailable),
        };
        Ok(FanState {
            rpm: read("Ac")?.round() as i32,
            minimum: read("Mn")?.ceil() as i32,
            maximum: read("Mx")?.floor() as i32,
            target,
        })
    }

    fn apply(
        &mut self,
        id: isize,
        mut read_target: impl FnMut() -> isize,
        deadline: Instant,
    ) -> Result<(), FanResult> {
        if Instant::now() >= deadline {
            return Err(FanResult::Expired);
        }
        let index = self.index(id)?;
        let mut rpm = read_target();
        if rpm == AUTOMATIC {
            return self.restore(index);
        }
        let limits = self.inspect(id)?;
        let valid =
            |rpm| rpm > 0 && (limits.minimum as isize..=limits.maximum as isize).contains(&rpm);
        if !valid(rpm) {
            return Err(FanResult::Invalid);
        }
        let owned = self.controlled.contains(&index);
        if !owned && limits.target >= 0 {
            return Err(FanResult::InUse);
        }
        // macOS can raise Ftst after our first mode write and clear it shortly after release.
        if self.controlled.is_empty()
            && !self.owns_override
            && !self.retry(deadline, 11, MODE_POLL_MS, |hw| {
                hw.value("Ftst") != Some(1.)
            })
        {
            return Err(FanResult::InUse);
        }
        // Record ownership before changing mode so a failed cleanup can be retried at disconnect.
        if !owned {
            self.controlled.push(index);
        }
        if limits.target < 0 {
            let result = self.enter_manual(index, deadline, || {
                rpm = read_target();
                rpm == AUTOMATIC
            });
            if result.is_err() || rpm == AUTOMATIC {
                self.restore(index)?;
                return result;
            }
        }

        // Recheck the selection after the handoff, before committing it to the firmware.
        rpm = read_target();
        loop {
            if rpm == AUTOMATIC {
                return self.restore(index);
            }
            if !valid(rpm) {
                if limits.target < 0 {
                    self.restore(index)?;
                }
                return Err(FanResult::Invalid);
            }
            if self.commit(index, rpm as u32, deadline) {
                return Ok(());
            }
            if Instant::now() >= deadline || self.hardware.mode(index) != Some(1.) {
                break;
            }
            // A failed write may already have been replaced or cancelled during readback.
            let next = read_target();
            if next == rpm {
                if limits.target > 0 && self.commit(index, limits.target as u32, deadline) {
                    return Err(FanResult::PreviousKept);
                }
                break;
            }
            rpm = next;
        }
        self.restore(index)?;
        Err(if Instant::now() >= deadline {
            FanResult::Expired
        } else {
            FanResult::TargetRejected
        })
    }

    fn commit(&mut self, index: usize, rpm: u32, deadline: Instant) -> bool {
        if Instant::now() >= deadline || !self.hardware.set_target(index, rpm) {
            return false;
        }
        let target = format!("F{index}Tg");
        // Poll the mode and target, not the instantaneous speed of a spinning-up fan.
        self.retry(
            deadline,
            (VERIFY_MS as u64 / MODE_POLL_MS) as usize + 1,
            MODE_POLL_MS,
            |hw| {
                hw.mode(index) == Some(1.)
                    && hw
                        .value(&target)
                        .is_some_and(|v| (v - rpm as f64).abs() <= 0.5)
            },
        )
    }

    fn enter_manual(
        &mut self,
        index: usize,
        deadline: Instant,
        mut cancelled: impl FnMut() -> bool,
    ) -> Result<(), FanResult> {
        let until = deadline.min(Instant::now() + Duration::from_millis(CONTROL_TIMEOUT_MS.into()));
        let mut requested_handoff = false;
        for attempt in 0..=MODE_ATTEMPTS {
            if Instant::now() >= until {
                return Err(FanResult::Expired);
            }
            if cancelled() {
                return Ok(());
            }
            match self.hardware.set_mode(index, true) {
                Ok(()) => return Ok(()),
                Err(SmcError::Rejected) => return Err(FanResult::ModeRejected),
                Err(SmcError::Busy) => {}
            }
            // Ftst readback can lag behind an accepted write. Request the handoff once
            // and pace every busy response, including the first one after the request.
            if !requested_handoff && self.hardware.mode(index) == Some(3.) {
                if self.hardware.value("Ftst") != Some(1.) {
                    self.unlock()?;
                }
                requested_handoff = true;
            }
            if attempt < MODE_ATTEMPTS {
                self.hardware.pause(MODE_POLL_MS);
            }
        }
        Err(FanResult::ModeRejected)
    }

    fn unlock(&mut self) -> Result<(), FanResult> {
        let count = self.hardware.value("FNum").ok_or(FanResult::Unavailable)? as usize;
        if (0..count).any(|i| !self.controlled.contains(&i) && !is_automatic(self.hardware.mode(i)))
        {
            return Err(FanResult::InUse);
        }
        if self.hardware.value("Ftst") != Some(0.) || !self.hardware.set_override(true) {
            return Err(FanResult::ModeRejected);
        }
        self.owns_override = true;
        Ok(())
    }

    fn restore(&mut self, index: usize) -> Result<(), FanResult> {
        // Do not overwrite a target once macOS owns it again.
        if !is_automatic(self.hardware.mode(index)) {
            let until = Instant::now() + Duration::from_secs(2);
            let mut busy = true;
            if !self.retry(until, 21, MODE_POLL_MS, |hw| {
                if busy {
                    busy = hw.set_mode(index, false) == Err(SmcError::Busy);
                }
                is_automatic(hw.mode(index))
            }) {
                return Err(FanResult::RestoreFailed);
            }
        }
        self.controlled.retain(|&i| i != index);
        self.release_override(false)
    }

    fn restore_all(&mut self) {
        for id in self.controlled.clone() {
            let _ = self.restore(id);
        }
        let _ = self.release_override(true);
    }

    fn release_override(&mut self, disconnecting: bool) -> Result<(), FanResult> {
        if !self.owns_override || (!self.controlled.is_empty() && !disconnecting) {
            return Ok(());
        }
        let until = Instant::now() + Duration::from_secs(2);
        let mut accepted = false;
        if !self.retry(until, 21, MODE_POLL_MS, |hw| {
            if !accepted {
                accepted = hw.set_override(false);
            }
            accepted && hw.value("Ftst") == Some(0.)
        }) {
            return Err(FanResult::RestoreFailed);
        }
        self.owns_override = false;
        Ok(())
    }

    fn retry(
        &mut self,
        deadline: Instant,
        attempts: usize,
        delay: u64,
        mut write: impl FnMut(&mut H) -> bool,
    ) -> bool {
        for attempt in 0..attempts {
            if Instant::now() >= deadline {
                break;
            }
            if write(&mut self.hardware) {
                return true;
            }
            if attempt + 1 < attempts {
                self.hardware.pause(delay);
            }
        }
        false
    }

    #[cfg(test)]
    fn set(&mut self, id: isize, rpm: isize) -> bool {
        self.apply(id, || rpm, Instant::now() + Duration::from_secs(5))
            .is_ok()
    }
}

pub struct Session(Controller<Fans>);
impl Drop for Session {
    fn drop(&mut self) {
        self.0.restore_all()
    }
}
#[unsafe(no_mangle)]
pub extern "C" fn ms_fans_create() -> *mut Session {
    Fans::open().map_or(ptr::null_mut(), |hw| {
        Box::into_raw(Box::new(Session(Controller::new(hw))))
    })
}
#[unsafe(no_mangle)]
pub extern "C" fn ms_fans_inspect(session: &Session, id: isize, state: &mut FanState) -> FanResult {
    match session.0.inspect(id) {
        Ok(reading) => {
            *state = reading;
            FanResult::Applied
        }
        Err(error) => error,
    }
}
#[unsafe(no_mangle)]
pub extern "C" fn ms_fans_set(
    session: &mut Session,
    id: isize,
    remaining_ms: u32,
    context: *mut c_void,
    read_target: extern "C" fn(*mut c_void) -> isize,
) -> FanResult {
    let deadline = Instant::now()
        + Duration::from_millis(remaining_ms.min(CONTROL_TIMEOUT_MS + VERIFY_MS) as u64);
    match session.0.apply(id, || read_target(context), deadline) {
        Ok(()) => FanResult::Applied,
        Err(error) => error,
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ms_fans_destroy(session: *mut Session) {
    drop(unsafe { Box::from_raw(session) });
}

#[cfg(test)]
mod tests {
    use super::*;
    #[derive(Default)]
    struct Fake {
        override_mode: Option<bool>,
        manual: [bool; 2],
        idle_mode: u8,
        target: [Option<u32>; 2],
        stopped: bool,
        ignore_writes: bool,
        mode_attempts: usize,
        busy_attempts: usize,
        paused_ms: u64,
        reject_mode: bool,
        reject_restore: bool,
        busy_restore: bool,
        reject_target: bool,
        reject_rpm: Option<u32>,
        delayed_reads: std::cell::Cell<usize>,
        writes: Vec<String>,
    }
    impl Hardware for Fake {
        fn value(&self, key: &str) -> Option<f64> {
            match key {
                "FNum" => Some(2.),
                "F0Ac" | "F1Ac" => Some(if self.stopped { 0. } else { 1010. }),
                "F0Tg" if self.delayed_reads.get() != 0 => {
                    self.delayed_reads.set(self.delayed_reads.get() - 1);
                    Some(0.)
                }
                "F0Tg" => self.target[0].map(f64::from),
                "F1Tg" => self.target[1].map(f64::from),
                "F0Mn" => Some(if self.stopped { 0. } else { 1000. }),
                "F0Mx" => Some(4800.),
                "F1Mn" => Some(900.),
                "F1Mx" => Some(4600.),
                "Ftst" => self.override_mode.map(|v| u8::from(v) as f64),
                _ => None,
            }
        }
        fn mode(&self, i: usize) -> Option<f64> {
            Some(if self.manual[i] {
                1.
            } else {
                self.idle_mode.into()
            })
        }
        fn set_mode(&mut self, i: usize, manual: bool) -> Result<(), SmcError> {
            self.mode_attempts += 1;
            if !manual && std::mem::take(&mut self.busy_restore) {
                return Err(SmcError::Busy);
            }
            if self.reject_mode || (!manual && self.reject_restore) {
                return Err(SmcError::Rejected);
            }
            if manual
                && (self.mode_attempts <= self.busy_attempts || self.override_mode == Some(false))
            {
                return Err(SmcError::Busy);
            }
            self.writes.push(format!("mode {i} {manual}"));
            self.manual[i] = manual;
            Ok(())
        }
        fn set_override(&mut self, enabled: bool) -> bool {
            self.writes.push(format!("override {enabled}"));
            if !self.ignore_writes {
                self.override_mode = Some(enabled);
            }
            true
        }
        fn set_target(&mut self, i: usize, rpm: u32) -> bool {
            if self.reject_target || self.reject_rpm == Some(rpm) {
                return false;
            }
            self.writes.push(format!("target {i} {rpm}"));
            if !self.ignore_writes {
                self.target[i] = Some(rpm);
            }
            true
        }
        fn pause(&mut self, millis: u64) {
            self.paused_ms += millis;
        }
    }
    fn mock() -> Controller<Fake> {
        Controller::new(Fake {
            idle_mode: 3,
            ..Fake::default()
        })
    }

    #[test]
    fn system_mode_allows_probe_manual_full_speed_and_restore() {
        let mut c = mock();
        c.hardware.idle_mode = 3;
        c.hardware.override_mode = Some(false);
        for id in [0, 1] {
            assert_eq!(c.inspect(id).unwrap().target, -1);
        }
        assert!(c.hardware.writes.is_empty());
        assert!(c.set(0, 2200));
        assert_eq!(c.inspect(0).unwrap().target, 2200);
        assert!(c.set(1, 4600));
        assert_eq!(c.inspect(1).unwrap().target, 4600);
        assert!(c.set(0, AUTOMATIC));
        assert_eq!(c.inspect(0).unwrap().target, -1);
        assert_eq!(c.hardware.override_mode, Some(true));
        c.restore_all();
        assert_eq!(c.hardware.manual, [false, false]);
        assert_eq!(c.hardware.override_mode, Some(false));
        assert!(c.controlled.is_empty());
    }

    #[test]
    fn system_reclaimed_fan_needs_no_further_fan_writes() {
        let mut c = mock();
        assert!(c.set(0, 2300));
        c.hardware.manual[0] = false;
        c.hardware.idle_mode = 3;
        c.hardware.writes.clear();
        assert!(c.set(0, AUTOMATIC));
        assert!(c.hardware.writes.is_empty());
        assert!(c.controlled.is_empty());
    }

    #[test]
    fn ignored_override_release_is_reported_and_retried_on_disconnect() {
        let mut c = mock();
        c.hardware.idle_mode = 3;
        c.hardware.override_mode = Some(false);
        assert!(c.set(0, 2200));
        c.hardware.ignore_writes = true;
        assert_eq!(c.restore(0), Err(FanResult::RestoreFailed));
        assert!(c.owns_override);
        c.hardware.ignore_writes = false;
        c.restore_all();
        assert_eq!(c.hardware.override_mode, Some(false));
        assert!(!c.owns_override);
    }

    #[test]
    fn unknown_mode_cannot_start_manual_control() {
        let mut c = mock();
        c.hardware.idle_mode = 2;
        assert!(matches!(c.inspect(0), Err(FanResult::Unavailable)));
        assert!(!c.set(0, 2200));
        assert!(c.hardware.writes.is_empty());
    }

    #[test]
    fn probe_is_read_only_and_reports_the_correct_fan() {
        let mut c = mock();
        c.hardware.manual[1] = true;
        c.hardware.target[1] = Some(1400);
        let left = c.inspect(0).unwrap();
        let right = c.inspect(1).unwrap();
        assert_eq!(
            (left.minimum, left.maximum, left.rpm, left.target),
            (1000, 4800, 1010, -1)
        );
        assert_eq!(
            (right.minimum, right.maximum, right.rpm, right.target),
            (900, 4600, 1010, 1400)
        );
        assert!(c.inspect(-1).is_err());
        c.restore_all();
        assert!(c.hardware.writes.is_empty());
    }

    #[test]
    fn expired_command_cannot_write_even_when_delivered_late() {
        let mut c = mock();
        assert_eq!(c.apply(0, || 1200, Instant::now()), Err(FanResult::Expired));
        assert!(c.hardware.writes.is_empty());
    }

    #[test]
    fn ignored_target_is_not_a_success_and_rolls_back() {
        let mut c = mock();
        c.hardware.ignore_writes = true;
        assert_eq!(
            c.apply(0, || 1200, Instant::now() + Duration::from_secs(5)),
            Err(FanResult::TargetRejected)
        );
        assert!(!c.hardware.manual[0]);
        assert!(c.controlled.is_empty());
    }

    #[test]
    fn rejected_mode_never_enables_diagnostic_override() {
        let mut c = mock();
        c.hardware.override_mode = Some(false);
        c.hardware.reject_mode = true;
        assert_eq!(
            c.apply(0, || 1300, Instant::now() + Duration::from_secs(5)),
            Err(FanResult::ModeRejected)
        );
        assert_eq!(c.hardware.mode_attempts, 1);
        assert!(c.hardware.writes.is_empty());
        assert_eq!(c.hardware.override_mode, Some(false));
    }

    #[test]
    fn firmware_raised_flag_does_not_block_replacements_or_second_fan() {
        let mut c = mock();
        assert!(c.set(0, 3000));
        c.hardware.override_mode = Some(true);
        assert!(c.set(0, 3400));
        assert!(c.set(1, 3200));
        c.hardware.busy_restore = true;
        c.restore_all();
        assert_eq!(c.hardware.manual, [false, false]);
        assert_eq!(c.hardware.override_mode, Some(true));
    }

    #[test]
    fn cancellation_after_rejected_replacement_does_not_replay_old_target() {
        let mut c = mock();
        assert!(c.set(0, 3000));
        c.hardware.writes.clear();
        c.hardware.reject_rpm = Some(3200);
        let mut commands = [3200, 3200, AUTOMATIC].into_iter();
        c.apply(
            0,
            || commands.next().unwrap(),
            Instant::now() + Duration::from_secs(5),
        )
        .unwrap();
        assert_eq!(c.hardware.writes, ["mode 0 false"]);
        assert!(c.controlled.is_empty());
    }

    #[test]
    fn confirm_delayed_target_with_one_write() {
        let mut c = mock();
        c.hardware.delayed_reads.set(19);
        assert!(c.set(0, 2500));
        assert_eq!(c.hardware.writes, ["mode 0 true", "target 0 2500"]);
        c.hardware.idle_mode = 0;
        assert!(c.set(0, AUTOMATIC));
        assert_eq!(c.hardware.writes.last().unwrap(), "mode 0 false");
    }

    #[test]
    fn failed_replacement_preserves_both_previous_targets() {
        let mut c = mock();
        assert!(c.set(0, 2100) && c.set(1, 3200));
        c.hardware.writes.clear();
        c.hardware.reject_rpm = Some(2900);
        let result = c.apply(0, || 2900, Instant::now() + Duration::from_secs(5));
        assert_eq!(result, Err(FanResult::PreviousKept));
        assert_eq!(c.hardware.target, [Some(2100), Some(3200)]);
        assert_eq!(c.hardware.manual, [true, true]);
        assert_eq!(c.hardware.writes, ["target 0 2100"]);
    }

    #[test]
    fn external_manual_control_prevents_global_override() {
        let mut c = mock();
        c.hardware.manual[1] = true;
        c.hardware.target[1] = Some(2200);
        c.hardware.override_mode = Some(false);
        for id in [0, 1] {
            let result = c.apply(id, || 2800, Instant::now() + Duration::from_secs(5));
            assert_eq!(result, Err(FanResult::InUse));
        }
        c.restore_all();
        assert!(c.hardware.writes.is_empty());
        assert_eq!(c.hardware.manual, [false, true]);
    }

    #[test]
    fn reapply_after_firmware_handoff_preserves_the_other_fan() {
        for cleared in [false, true] {
            let mut c = mock();
            c.hardware.override_mode = Some(false);
            assert!(c.set(0, 2100) && c.set(1, 3200));
            c.hardware.manual[0] = false;
            c.hardware.override_mode = Some(!cleared);
            c.hardware.writes.clear();
            assert!(c.set(0, 2100));
            assert!(c.hardware.manual[1]);
            assert_eq!(c.hardware.target[1], Some(3200));
            assert!(
                !c.hardware
                    .writes
                    .iter()
                    .any(|w| w.starts_with("mode 1") || w.starts_with("target 1"))
            );
            assert!(c.set(0, AUTOMATIC));
            assert_eq!(c.hardware.override_mode, Some(true));
            c.restore_all();
            assert_eq!(c.hardware.override_mode, Some(false));
        }
    }

    #[test]
    fn pending_handoff_does_not_exhaust_the_budget_before_ftst_is_visible() {
        let mut c = mock();
        c.hardware.override_mode = Some(false);
        c.hardware.ignore_writes = true;
        c.hardware.stopped = true;
        let result = c.apply(0, || 3100, Instant::now() + Duration::from_secs(18));
        assert_eq!(result, Err(FanResult::ModeRejected));
        assert_eq!(c.hardware.writes, ["override true", "override false"]);
        assert_eq!(c.hardware.paused_ms, u64::from(CONTROL_TIMEOUT_MS));
    }

    #[test]
    fn system_can_take_more_than_five_seconds_to_yield_a_stopped_fan() {
        let mut c = mock();
        c.hardware.idle_mode = 3;
        c.hardware.stopped = true;
        c.hardware.override_mode = Some(false);
        c.hardware.busy_attempts = 72;
        assert!(c.set(0, 3000));
        assert_eq!(c.hardware.mode_attempts, 73);
        assert_eq!(c.hardware.paused_ms, 7200);
        assert_eq!(c.hardware.target[0], Some(3000));
        c.restore_all();
        assert_eq!(c.hardware.override_mode, Some(false));
    }

    #[test]
    fn slow_start_commits_only_the_latest_target() {
        let mut c = mock();
        c.hardware.override_mode = Some(false);
        c.hardware.busy_attempts = 3;
        let mut targets = [1200, 1200, 1200, 2200, 3000, 4800].into_iter();
        let until = Instant::now() + Duration::from_secs(5);
        c.apply(0, || targets.next().unwrap(), until).unwrap();
        assert_eq!(
            c.hardware.writes,
            ["override true", "mode 0 true", "target 0 4800"]
        );
    }

    #[test]
    fn cancelling_slow_start_releases_temporary_override() {
        let mut c = mock();
        c.hardware.override_mode = Some(false);
        c.hardware.busy_attempts = 72;
        let mut targets = [1200, 1200, 1200, 1200, AUTOMATIC].into_iter();
        let until = Instant::now() + Duration::from_secs(5);
        c.apply(0, || targets.next().unwrap(), until).unwrap();
        assert_eq!(c.hardware.mode_attempts, 3);
        assert_eq!(c.hardware.writes, ["override true", "override false"]);
        assert!(!c.owns_override);
    }

    #[test]
    fn cancelling_after_system_reclaimed_fan_releases_override() {
        let mut c = mock();
        c.hardware.idle_mode = 3;
        c.hardware.override_mode = Some(false);
        assert!(c.set(0, 1800));
        c.hardware.manual[0] = false;
        c.hardware.writes.clear();
        c.hardware.busy_attempts = 72;
        let mut targets = [1200, 1200, AUTOMATIC].into_iter();
        let until = Instant::now() + Duration::from_secs(5);
        c.apply(0, || targets.next().unwrap(), until).unwrap();
        assert_eq!(c.hardware.writes, ["override false"]);
        assert!(c.controlled.is_empty());
    }

    #[test]
    fn failed_cancellation_is_retried_on_disconnect() {
        let mut c = mock();
        c.hardware.reject_restore = true;
        let mut targets = [1200, 1200, AUTOMATIC].into_iter();
        let until = Instant::now() + Duration::from_secs(5);
        assert_eq!(
            c.apply(0, || targets.next().unwrap(), until),
            Err(FanResult::RestoreFailed)
        );
        c.hardware.reject_restore = false;
        c.restore_all();
        assert!(!c.hardware.manual[0]);
    }

    #[test]
    fn cancelling_slow_start_keeps_other_fan_controlled() {
        let mut c = mock();
        c.hardware.override_mode = Some(false);
        assert!(c.set(1, 1800));
        c.hardware.writes.clear();
        c.hardware.busy_attempts = 72;
        let mut targets = [1200, 1200, 1200, 1200, AUTOMATIC].into_iter();
        let until = Instant::now() + Duration::from_secs(5);
        c.apply(0, || targets.next().unwrap(), until).unwrap();
        assert!(c.hardware.writes.is_empty());
        assert_eq!(c.inspect(1).unwrap().target, 1800);
        assert!(c.owns_override);
        assert!(c.set(1, AUTOMATIC));
        assert_eq!(c.hardware.override_mode, Some(false));
    }

    #[test]
    fn changed_target_is_checked_after_manual_mode_is_acquired() {
        for (rpm, result) in [(AUTOMATIC, Ok(())), (4801, Err(FanResult::Invalid))] {
            let mut c = mock();
            c.hardware.idle_mode = 3;
            c.hardware.override_mode = Some(false);
            let mut targets = [1200, 1200, 1200, rpm].into_iter();
            let until = Instant::now() + Duration::from_secs(5);
            assert_eq!(c.apply(0, || targets.next().unwrap(), until), result);
            assert_eq!(
                c.hardware.writes,
                [
                    "override true",
                    "mode 0 true",
                    "mode 0 false",
                    "override false"
                ]
            );
            assert!(c.controlled.is_empty());
        }
    }

    #[test]
    fn no_writes_before_a_command() {
        let mut c = mock();
        c.restore_all();
        assert!(c.hardware.writes.is_empty());
    }
    #[test]
    fn only_installed_fans_and_supported_range() {
        let mut c = mock();
        for id in [-1, 2, isize::MAX] {
            assert!(!c.set(id, 2000))
        }
        for rpm in [-2, 0, 999, 4801, isize::MAX] {
            assert!(!c.set(0, rpm))
        }
        assert!(!c.set(1, 4800));
        assert!(c.hardware.writes.is_empty());
    }
    #[test]
    fn manual_full_speed_and_auto() {
        let mut c = mock();
        assert!(c.set(0, 1200) && c.set(0, 4800) && c.set(0, AUTOMATIC));
        assert_eq!(
            c.hardware.writes,
            [
                "mode 0 true",
                "target 0 1200",
                "target 0 4800",
                "mode 0 false"
            ]
        );
    }
    #[test]
    fn restore_only_owned_fans() {
        let mut c = mock();
        c.hardware.manual[1] = true;
        assert!(c.set(0, 1200));
        c.restore_all();
        assert_eq!(c.hardware.manual, [false, true]);
        assert_eq!(c.hardware.target[1], None);
    }
    #[test]
    fn keep_override_until_last_fan_restored() {
        let mut c = mock();
        c.hardware.override_mode = Some(false);
        assert!(c.set(0, 1200) && c.set(1, 1400));
        assert_eq!(c.hardware.override_mode, Some(true));
        assert!(c.set(0, AUTOMATIC));
        assert_eq!(c.hardware.override_mode, Some(true));
        c.restore_all();
        assert_eq!(c.hardware.override_mode, Some(false));
        assert!(!c.hardware.manual[1]);
    }
    #[test]
    fn release_override_on_disconnect_after_failure() {
        let mut c = mock();
        c.hardware.override_mode = Some(false);
        assert!(c.set(0, 1400));
        c.hardware.reject_mode = true;
        c.restore_all();
        assert_eq!(c.hardware.override_mode, Some(false));
        assert_eq!(c.hardware.writes.last().unwrap(), "override false");
    }
    #[test]
    fn stopped_fan_can_enter_manual_mode() {
        let mut c = mock();
        c.hardware.stopped = true;
        assert!(!c.set(0, 0));
        assert!(c.set(0, 2400));
        assert_eq!(c.hardware.target[0], Some(2400));
    }
    #[test]
    fn existing_override_is_left_alone() {
        let mut c = mock();
        c.hardware.override_mode = Some(true);
        assert!(!c.set(1, 1500));
        assert!(c.hardware.writes.is_empty());
        c.restore_all();
        assert_eq!(c.hardware.override_mode, Some(true));
    }
    #[test]
    fn failed_manual_mode_releases_override() {
        let mut c = mock();
        c.hardware.override_mode = Some(false);
        c.hardware.reject_mode = true;
        assert!(!c.set(0, 1400));
        assert_eq!(c.hardware.override_mode, Some(false));
        assert_eq!(c.hardware.target[0], None);
    }
    #[test]
    fn failed_target_restores_automatic() {
        let mut c = mock();
        c.hardware.reject_target = true;
        assert!(!c.set(0, 1400));
        assert!(!c.hardware.manual[0]);
        assert_eq!(c.hardware.target[0], None);
    }
}
