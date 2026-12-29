use crate::service::{Service, mach_task_self_};
use std::ffi::c_void;

unsafe extern "C" {
    fn IOServiceOpen(service: u32, task: u32, kind: u32, connection: *mut u32) -> i32;
    fn IOServiceClose(connection: u32) -> i32;
    fn IOConnectCallStructMethod(
        connection: u32,
        selector: u32,
        input: *const c_void,
        input_size: usize,
        output: *mut c_void,
        output_size: *mut usize,
    ) -> i32;
}

// AppleSMC user-client layout. Keep all reserved fields initialized.
#[repr(C)]
#[derive(Default)]
struct Message {
    key: u32,
    version_and_limits: [u32; 6],
    size: u32,
    kind: u32,
    attributes: u32,
    result: u8,
    status: u8,
    command: u8,
    reserved: u8,
    index: u32,
    words: [u32; 8],
}
const _: () = assert!(size_of::<Message>() == 80);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SmcError {
    Busy,
    Rejected,
}

fn check_result(status: i32, result: u8) -> Result<(), SmcError> {
    match (status, result) {
        (0, 0) => Ok(()),
        (0, 0x82 | 0x86) => Err(SmcError::Busy),
        _ => Err(SmcError::Rejected),
    }
}

#[derive(Clone, Copy)]
pub struct Key {
    code: u32,
    size: u32,
    kind: u32,
}

#[cfg(feature = "monitor")]
impl Key {
    pub fn is_scaled(self) -> bool {
        matches!(&self.kind.to_be_bytes(), b"flt " | b"fpe2" | b"sp78")
    }
}

pub struct Smc(u32);
impl Drop for Smc {
    fn drop(&mut self) {
        unsafe {
            IOServiceClose(self.0);
        }
    }
}

impl Smc {
    pub fn open() -> Option<Self> {
        let service = Service::matching(c"AppleSMC")?;
        let mut handle = 0;
        let status = unsafe { IOServiceOpen(service.0, mach_task_self_, 0, &mut handle) };
        (status == 0).then(|| Self(handle))
    }
    fn call(&self, input: &Message) -> Result<Message, SmcError> {
        let mut len = size_of::<Message>();
        let mut out = Message::default();
        let status = unsafe {
            IOConnectCallStructMethod(
                self.0,
                2,
                std::ptr::from_ref(input).cast(),
                len,
                std::ptr::from_mut(&mut out).cast(),
                &mut len,
            )
        };
        check_result(status, out.result)?;
        Ok(out)
    }
    fn lookup(&self, name: &str) -> Result<Key, SmcError> {
        let code = u32::from_be_bytes(name.as_bytes().try_into().map_err(|_| SmcError::Rejected)?);
        let result = self.call(&Message {
            key: code,
            command: 9,
            ..Message::default()
        })?;
        (result.size > 0)
            .then_some(Key {
                code,
                kind: result.kind,
                size: result.size,
            })
            .ok_or(SmcError::Rejected)
    }
    pub fn key(&self, name: &str) -> Option<Key> {
        self.lookup(name).ok()
    }
    pub fn read(&self, key: Key) -> Option<f64> {
        let out = self
            .call(&Message {
                key: key.code,
                size: key.size,
                kind: key.kind,
                command: 5,
                ..Message::default()
            })
            .ok()?;
        decode(key.kind, out.words[0]).filter(|v| v.is_finite())
    }
    pub fn value(&self, name: &str) -> Option<f64> {
        self.read(self.key(name)?)
    }
    pub fn mode_key(&self, index: usize) -> Option<Key> {
        ["md", "Md"].into_iter().find_map(|suffix| {
            self.key(&format!("F{index}{suffix}"))
                .filter(|&key| self.read(key).is_some())
        })
    }

    #[cfg(feature = "fan-helper")]
    pub fn write(&self, name: &str, word: u32) -> Result<(), SmcError> {
        self.write_key(self.lookup(name)?, word)
    }
    #[cfg(feature = "fan-helper")]
    pub fn write_key(&self, key: Key, word: u32) -> Result<(), SmcError> {
        let mut msg = Message {
            key: key.code,
            size: key.size,
            command: 6,
            ..Message::default()
        };
        msg.words[0] = word;
        self.call(&msg).map(|_| ())
    }
    #[cfg(feature = "fan-helper")]
    pub fn target(&self, id: usize, rpm: u32) -> bool {
        let name = format!("F{id}Tg");
        let Some(key) = self.key(&name) else {
            return false;
        };
        let word = match &key.kind.to_be_bytes() {
            b"flt " => (rpm as f32).to_bits(),
            b"fpe2" if rpm <= u16::MAX as u32 / 4 => ((rpm * 4) as u16).to_be() as u32,
            _ => return false,
        };
        self.write_key(key, word).is_ok()
    }
}

fn decode(kind: u32, word: u32) -> Option<f64> {
    let half = u16::from_be(word as u16);
    match &kind.to_be_bytes() {
        b"flt " => Some(f32::from_bits(word) as f64),
        b"ui8 " | b"flag" => Some((word & 255) as f64),
        b"ui16" => Some(half as f64),
        b"ui32" => Some(u32::from_be(word) as f64),
        b"fpe2" => Some(half as f64 / 4.0),
        b"sp78" => Some(half as i16 as f64 / 256.0),
        _ => None,
    }
}

#[cfg(test)]
#[test]
fn only_smc_busy_codes_after_successful_io_are_retryable() {
    assert_eq!(check_result(0, 0), Ok(()));
    for code in [0x82, 0x86] {
        assert_eq!(check_result(0, code), Err(SmcError::Busy));
        assert_eq!(check_result(-1, code), Err(SmcError::Rejected));
    }
    assert_eq!(check_result(-1, 0), Err(SmcError::Rejected));
    assert_eq!(check_result(0, 0x84), Err(SmcError::Rejected));
}

#[cfg(test)]
#[test]
fn smc_encoding() {
    assert_eq!(decode(u32::from_be_bytes(*b"flag"), 0xFF03), Some(3.0));
    assert_eq!(
        decode(u32::from_be_bytes(*b"flt "), 12.5_f32.to_bits()),
        Some(12.5)
    );
    assert_eq!(
        decode(u32::from_be_bytes(*b"fpe2"), (999u16 * 4).to_be() as u32),
        Some(999.0)
    );
    assert_eq!(
        decode(u32::from_be_bytes(*b"sp78"), 0x0080_feff),
        Some(-1.0 / 128.0)
    );
}
