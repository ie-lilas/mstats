//! SDK bindings shared by the collectors. IOKit references and Mach ports are released on drop.
use crate::cf::{Owned, Raw, Value};
pub use crate::service::Service;
use crate::service::mach_task_self_;
use std::{
    ffi::{CStr, c_char, c_void},
    ptr,
};

unsafe extern "C" {
    fn mach_host_self() -> u32;
    fn mach_port_deallocate(task: u32, port: u32) -> i32;
    fn IOServiceGetMatchingServices(port: u32, matching: Raw, iterator: *mut u32) -> i32;
    fn IOServiceNameMatching(name: *const c_char) -> Raw;
    fn IOIteratorNext(object: u32) -> u32;
    fn IORegistryEntryGetChildIterator(entry: u32, plane: *const c_char, iterator: *mut u32)
    -> i32;
    fn IORegistryEntryGetName(entry: u32, name: *mut c_char) -> i32;
    fn IORegistryEntryCreateCFProperty(entry: u32, key: Raw, allocator: Raw, options: u32) -> Raw;
    fn IORegistryEntryGetRegistryEntryID(entry: u32, id: *mut u64) -> i32;
    fn sysctlbyname(
        name: *const c_char,
        out: *mut c_void,
        size: *mut usize,
        input: *const c_void,
        in_len: usize,
    ) -> i32;
}

pub struct Host(pub u32);
impl Host {
    pub fn new() -> Self {
        Self(unsafe { mach_host_self() })
    }
}
impl Drop for Host {
    fn drop(&mut self) {
        unsafe {
            mach_port_deallocate(mach_task_self_, self.0);
        }
    }
}

struct Services(Service);
impl Iterator for Services {
    type Item = Service;
    fn next(&mut self) -> Option<Service> {
        let value = unsafe { IOIteratorNext(self.0.0) };
        (value != 0).then(|| Service(value))
    }
}
impl Service {
    pub fn named(name: &CStr) -> impl Iterator<Item = Self> {
        let mut it = 0;
        let status = unsafe {
            IOServiceGetMatchingServices(0, IOServiceNameMatching(name.as_ptr()), &mut it)
        };
        (status == 0)
            .then(|| Services(Self(it)))
            .into_iter()
            .flatten()
    }
    pub fn children(&self) -> impl Iterator<Item = Self> {
        let mut it = 0;
        let status =
            unsafe { IORegistryEntryGetChildIterator(self.0, c"IOService".as_ptr(), &mut it) };
        (status == 0)
            .then(|| Services(Self(it)))
            .into_iter()
            .flatten()
    }
    pub fn property(&self, key: &Value) -> Option<Owned> {
        unsafe {
            Owned::take(IORegistryEntryCreateCFProperty(
                self.0,
                key.raw(),
                ptr::null(),
                0,
            ))
        }
    }
    pub fn field(&self, key: &str) -> Option<Owned> {
        self.property(&Owned::text(key))
    }
    pub fn registry_id(&self) -> Option<u64> {
        let mut id = 0;
        (unsafe { IORegistryEntryGetRegistryEntryID(self.0, &mut id) } == 0).then_some(id)
    }
    pub fn name(&self) -> Option<String> {
        let mut name = [0; 128];
        if unsafe { IORegistryEntryGetName(self.0, name.as_mut_ptr()) } != 0 {
            return None;
        }
        unsafe { CStr::from_ptr(name.as_ptr()) }
            .to_str()
            .ok()
            .map(str::to_owned)
    }
}

pub fn sysctl<const N: usize>(name: &CStr) -> Option<[u8; N]> {
    let mut bytes = [0; N];
    let mut len = N;
    (unsafe {
        sysctlbyname(
            name.as_ptr(),
            bytes.as_mut_ptr().cast(),
            &mut len,
            ptr::null(),
            0,
        )
    } == 0)
        .then_some(bytes)
}

pub fn sys_string(name: &CStr) -> String {
    sysctl::<128>(name)
        .and_then(|b| {
            CStr::from_bytes_until_nul(&b)
                .ok()
                .map(|s| s.to_string_lossy().into_owned())
        })
        .unwrap_or_default()
}
