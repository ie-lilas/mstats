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
    fn call(&self, input: &Message) -> Option<Message> {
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
        (status == 0 && out.result == 0).then_some(out)
    }
    pub fn key(&self, name: &str) -> Option<Key> {
        let code = u32::from_be_bytes(name.as_bytes().try_into().ok()?);
        let result = self.call(&Message {
            key: code,
            command: 9,
            ..Message::default()
        })?;
        (result.size > 0).then_some(Key {
            code,
            kind: result.kind,
            size: result.size,
        })
    }
    pub fn read(&self, key: Key) -> Option<f64> {
        let out = self.call(&Message {
            key: key.code,
            size: key.size,
            kind: key.kind,
            command: 5,
            ..Message::default()
        })?;
        decode(key.kind, out.words[0]).filter(|v| v.is_finite())
    }
    pub fn value(&self, name: &str) -> Option<f64> {
        self.read(self.key(name)?)
    }
    pub fn mode_suffix(&self) -> &'static str {
        if self.key("F0md").is_some() {
            "md"
        } else {
            "Md"
        }
    }

    #[cfg(feature = "fan-helper")]
    pub fn write(&self, name: &str, word: u32) -> bool {
        let Some(k) = self.key(name) else {
            return false;
        };
        let mut msg = Message {
            key: k.code,
            size: k.size,
            command: 6,
            ..Message::default()
        };
        msg.words[0] = word;
        self.call(&msg).is_some()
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
        self.write(&name, word)
    }
}

fn decode(kind: u32, word: u32) -> Option<f64> {
    let half = u16::from_be(word as u16);
    match &kind.to_be_bytes() {
        b"flt " => Some(f32::from_bits(word) as f64),
        b"ui8 " => Some((word & 255) as f64),
        b"ui16" => Some(half as f64),
        b"ui32" => Some(u32::from_be(word) as f64),
        b"fpe2" => Some(half as f64 / 4.0),
        b"sp78" => Some(half as i16 as f64 / 256.0),
        _ => None,
    }
}

#[cfg(test)]
#[test]
fn smc_encoding() {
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
