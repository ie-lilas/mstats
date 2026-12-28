use std::ffi::{CStr, c_char, c_void};

unsafe extern "C" {
    pub static mach_task_self_: u32;
    fn IOServiceMatching(class: *const c_char) -> *mut c_void;
    fn IOServiceGetMatchingService(port: u32, matching: *mut c_void) -> u32;
    fn IOObjectRelease(object: u32) -> i32;
}

pub struct Service(pub u32);

impl Service {
    pub fn matching(class: &CStr) -> Option<Self> {
        let id = unsafe { IOServiceGetMatchingService(0, IOServiceMatching(class.as_ptr())) };
        if id == 0 { None } else { Some(Self(id)) }
    }
}

impl Drop for Service {
    fn drop(&mut self) {
        unsafe {
            IOObjectRelease(self.0);
        }
    }
}
