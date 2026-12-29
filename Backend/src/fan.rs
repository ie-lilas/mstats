//! The authenticated helper owns one controller for the duration of a client connection.
use crate::smc::Smc;
use std::{
    ptr, thread,
    time::{Duration, Instant},
};

const AUTOMATIC: isize = -1;
const CONTROL_TIMEOUT_MS: u32 = 15_000;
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
    fn set_mode(&mut self, index: usize, manual: bool) -> bool;
    fn set_override(&mut self, enabled: bool) -> bool;
    fn set_target(&mut self, index: usize, rpm: u32) -> bool;
    fn pause(millis: u64);
}
impl Hardware for Smc {
    fn value(&self, key: &str) -> Option<f64> {
        self.value(key)
    }
    fn mode(&self, index: usize) -> Option<f64> {
        self.value(&format!("F{index}{}", self.mode_suffix()))
    }
    fn set_mode(&mut self, index: usize, manual: bool) -> bool {
        self.write(
            &format!("F{index}{}", self.mode_suffix()),
            u32::from(manual),
        )
    }
    fn set_override(&mut self, enabled: bool) -> bool {
        self.write("Ftst", u32::from(enabled))
    }
    fn set_target(&mut self, index: usize, rpm: u32) -> bool {
        self.target(index, rpm)
    }
    fn pause(millis: u64) {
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

    fn apply(&mut self, id: isize, rpm: isize, deadline: Instant) -> Result<(), FanResult> {
        if Instant::now() >= deadline {
            return Err(FanResult::Expired);
        }
        let index = self.index(id)?;
        if rpm == AUTOMATIC {
            return self.restore(index);
        }
        let limits = self.inspect(id)?;
        if rpm <= 0 || !(limits.minimum as isize..=limits.maximum as isize).contains(&rpm) {
            return Err(FanResult::Invalid);
        }

        if limits.target < 0 {
            if let Err(error) = self.enter_manual(index, deadline) {
                if self.hardware.mode(index) == Some(1.) {
                    self.restore(index)?;
                }
                self.release_override(false)?;
                return Err(error);
            }
        }
        if !self.controlled.contains(&index) {
            self.controlled.push(index);
        }
        let target = format!("F{id}Tg");
        let result = self.retry(deadline, 6, 40, |hw| {
            hw.set_target(index, rpm as u32)
                && hw.mode(index) == Some(1.)
                && hw
                    .value(&target)
                    .is_some_and(|v| (v - rpm as f64).abs() < 1.)
        });
        if !result {
            self.restore(index)?;
            return Err(if Instant::now() >= deadline {
                FanResult::Expired
            } else {
                FanResult::TargetRejected
            });
        }
        Ok(())
    }

    fn enter_manual(&mut self, index: usize, deadline: Instant) -> Result<(), FanResult> {
        let set = |hw: &mut H| hw.set_mode(index, true) && hw.mode(index) == Some(1.);
        if self.retry(deadline, 2, 40, set) {
            return Ok(());
        }
        // On M4 Max, macOS may take several seconds to yield a stopped fan after Ftst.
        match self.hardware.value("Ftst") {
            Some(0.) => {
                if !self.retry(deadline, 4, 50, |hw| hw.set_override(true)) {
                    return Err(FanResult::ModeRejected);
                }
                self.owns_override = true;
            }
            Some(1.) => {}
            _ => return Err(FanResult::ModeRejected),
        }
        if self.retry(deadline, MODE_ATTEMPTS, MODE_POLL_MS, set) {
            Ok(())
        } else if Instant::now() >= deadline {
            Err(FanResult::Expired)
        } else {
            Err(FanResult::ModeRejected)
        }
    }

    fn restore(&mut self, index: usize) -> Result<(), FanResult> {
        // Cleanup has its own budget even if the original command expired.
        let until = Instant::now() + Duration::from_millis(450);
        let mut mode = self.hardware.mode(index);
        if !is_automatic(mode)
            && !self.retry(until, 5, 50, |hw| {
                hw.set_mode(index, false);
                mode = hw.mode(index);
                is_automatic(mode)
            })
        {
            return Err(FanResult::RestoreFailed);
        }
        self.controlled.retain(|&i| i != index);
        // Once macOS has reclaimed the fan, its target belongs to the system.
        let cleared = mode == Some(3.) || self.retry(until, 4, 40, |hw| hw.set_target(index, 0));
        self.release_override(false)?;
        if cleared {
            Ok(())
        } else {
            Err(FanResult::RestoreFailed)
        }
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
        let until = Instant::now() + Duration::from_millis(300);
        if !self.retry(until, 5, 50, |hw| {
            hw.set_override(false);
            hw.value("Ftst") == Some(0.)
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
                H::pause(delay);
            }
        }
        false
    }

    #[cfg(test)]
    fn set(&mut self, id: isize, rpm: isize) -> bool {
        self.apply(id, rpm, Instant::now() + Duration::from_secs(5))
            .is_ok()
    }
}

pub struct Session(Controller<Smc>);
impl Drop for Session {
    fn drop(&mut self) {
        self.0.restore_all()
    }
}
#[unsafe(no_mangle)]
pub extern "C" fn ms_fans_create() -> *mut Session {
    Smc::open().map_or(ptr::null_mut(), |hw| {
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
    rpm: isize,
    remaining_ms: u32,
) -> FanResult {
    let deadline =
        Instant::now() + Duration::from_millis(remaining_ms.min(CONTROL_TIMEOUT_MS) as u64);
    match session.0.apply(id, rpm, deadline) {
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
        reject_mode: bool,
        reject_target: bool,
        writes: Vec<String>,
    }
    impl Hardware for Fake {
        fn value(&self, key: &str) -> Option<f64> {
            match key {
                "FNum" => Some(2.),
                "F0Ac" | "F1Ac" => Some(if self.stopped { 0. } else { 1010. }),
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
        fn set_mode(&mut self, i: usize, manual: bool) -> bool {
            self.mode_attempts += 1;
            if self.reject_mode
                || (manual
                    && (self.mode_attempts <= self.busy_attempts
                        || self.override_mode == Some(false)))
            {
                return false;
            }
            self.writes.push(format!("mode {i} {manual}"));
            self.manual[i] = manual;
            true
        }
        fn set_override(&mut self, enabled: bool) -> bool {
            self.writes.push(format!("override {enabled}"));
            if !self.ignore_writes {
                self.override_mode = Some(enabled);
            }
            true
        }
        fn set_target(&mut self, i: usize, rpm: u32) -> bool {
            if self.reject_target && rpm != 0 {
                return false;
            }
            self.writes.push(format!("target {i} {rpm}"));
            if !self.ignore_writes {
                self.target[i] = Some(rpm);
            }
            true
        }
        fn pause(_: u64) {}
    }
    fn mock() -> Controller<Fake> {
        Controller::new(Fake::default())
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
        assert_eq!(c.apply(0, 1200, Instant::now()), Err(FanResult::Expired));
        assert!(c.hardware.writes.is_empty());
    }

    #[test]
    fn ignored_target_is_not_a_success_and_rolls_back() {
        let mut c = mock();
        c.hardware.ignore_writes = true;
        assert_eq!(
            c.apply(0, 1200, Instant::now() + Duration::from_secs(5)),
            Err(FanResult::TargetRejected)
        );
        assert!(!c.hardware.manual[0]);
        assert!(c.controlled.is_empty());
    }

    #[test]
    fn finite_retry_on_rejected_mode() {
        let mut c = mock();
        c.hardware.override_mode = Some(false);
        c.hardware.reject_mode = true;
        assert_eq!(
            c.apply(0, 1300, Instant::now() + Duration::from_secs(5)),
            Err(FanResult::ModeRejected)
        );
        assert_eq!(c.hardware.mode_attempts, 2 + MODE_ATTEMPTS);
        assert_eq!(c.hardware.override_mode, Some(false));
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
        assert_eq!(c.hardware.target[0], Some(3000));
        c.restore_all();
        assert_eq!(c.hardware.override_mode, Some(false));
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
                "mode 0 false",
                "target 0 0"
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
        assert!(c.set(1, 1500));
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
        assert_eq!(c.hardware.target[0], Some(0));
    }
}
