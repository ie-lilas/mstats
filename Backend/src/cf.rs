//! Core Foundation handles. Get functions borrow, and Create/Copy functions transfer ownership.
use std::{
    ffi::{CStr, c_char, c_void},
    ops::Deref,
    ptr::{self, NonNull},
};

#[repr(C)]
pub struct Value {
    _opaque: [u8; 0],
}
pub type Raw = *const Value;
pub struct Owned(NonNull<Value>);
const UTF8: u32 = 0x08000100;

unsafe extern "C" {
    fn CFRelease(v: Raw);
    fn CFRetain(v: Raw) -> Raw;
    fn CFGetTypeID(v: Raw) -> usize;
    fn CFNumberGetTypeID() -> usize;
    fn CFBooleanGetTypeID() -> usize;
    fn CFBooleanGetValue(v: Raw) -> u8;
    fn CFNumberGetValue(v: Raw, kind: isize, out: *mut c_void) -> u8;
    fn CFNumberCreate(alloc: Raw, kind: isize, value: *const c_void) -> Raw;
    fn CFStringCreateWithBytes(
        alloc: Raw,
        bytes: *const u8,
        len: isize,
        enc: u32,
        external: u8,
    ) -> Raw;
    fn CFStringGetCStringPtr(v: Raw, encoding: u32) -> *const c_char;
    fn CFStringGetCString(v: Raw, buffer: *mut c_char, capacity: isize, encoding: u32) -> u8;
    fn CFStringGetTypeID() -> usize;
    fn CFArrayGetTypeID() -> usize;
    fn CFArrayGetCount(v: Raw) -> isize;
    fn CFArrayGetValueAtIndex(v: Raw, index: isize) -> Raw;
    fn CFArrayCreateMutable(alloc: Raw, capacity: isize, callbacks: *const u8) -> Raw;
    fn CFArrayAppendValue(array: Raw, value: Raw);
    static kCFTypeArrayCallBacks: u8;
    fn CFDictionaryGetTypeID() -> usize;
    fn CFDictionaryGetValue(dict: Raw, key: Raw) -> Raw;
    fn CFDictionaryCreateMutable(
        alloc: Raw,
        capacity: isize,
        keys: *const u8,
        values: *const u8,
    ) -> Raw;
    fn CFDictionarySetValue(dict: Raw, key: Raw, value: Raw);
    static kCFTypeDictionaryKeyCallBacks: u8;
    static kCFTypeDictionaryValueCallBacks: u8;
    fn CFDataGetTypeID() -> usize;
    fn CFDataGetLength(v: Raw) -> isize;
    fn CFDataGetBytePtr(v: Raw) -> *const u8;
}

impl Owned {
    // The caller transfers a +1 reference; null represents an unavailable property.
    pub unsafe fn take(raw: Raw) -> Option<Self> {
        NonNull::new(raw.cast_mut()).map(Self)
    }
    pub fn text(s: &str) -> Self {
        unsafe {
            Self::take(CFStringCreateWithBytes(
                ptr::null(),
                s.as_ptr(),
                s.len() as isize,
                UTF8,
                0,
            ))
            .unwrap()
        }
    }
    pub fn number(n: u64) -> Self {
        unsafe { Self::take(CFNumberCreate(ptr::null(), 4, ptr::from_ref(&n).cast())).unwrap() }
    }
    pub fn dict() -> Self {
        unsafe {
            Self::take(CFDictionaryCreateMutable(
                ptr::null(),
                0,
                &raw const kCFTypeDictionaryKeyCallBacks,
                &raw const kCFTypeDictionaryValueCallBacks,
            ))
            .unwrap()
        }
    }
    pub fn array() -> Self {
        unsafe {
            Self::take(CFArrayCreateMutable(
                ptr::null(),
                0,
                &raw const kCFTypeArrayCallBacks,
            ))
            .unwrap()
        }
    }
    pub fn put(&mut self, key: &str, value: &Value) {
        unsafe { CFDictionarySetValue(self.raw(), Self::text(key).raw(), value.raw()) }
    }
    pub fn push(&mut self, value: &Value) {
        unsafe { CFArrayAppendValue(self.raw(), value.raw()) }
    }
}
impl Deref for Owned {
    type Target = Value;
    fn deref(&self) -> &Value {
        unsafe { self.0.as_ref() }
    }
}
impl Drop for Owned {
    fn drop(&mut self) {
        unsafe { CFRelease(self.raw()) }
    }
}

impl Value {
    pub fn raw(&self) -> Raw {
        self
    }
    pub fn retain(&self) -> Owned {
        unsafe { Owned::take(CFRetain(self)).unwrap() }
    }
    pub fn get(&self, key: &Value) -> Option<&Self> {
        unsafe {
            if CFGetTypeID(self) != CFDictionaryGetTypeID() {
                return None;
            }
            CFDictionaryGetValue(self, key).as_ref()
        }
    }
    pub fn field(&self, key: &str) -> Option<&Self> {
        self.get(&Owned::text(key))
    }
    pub fn items(&self) -> impl DoubleEndedIterator<Item = &Self> + ExactSizeIterator {
        let count = unsafe {
            if CFGetTypeID(self) == CFArrayGetTypeID() {
                CFArrayGetCount(self)
            } else {
                0
            }
        };
        (0..count).map(|i| unsafe { &*CFArrayGetValueAtIndex(self, i) })
    }
    pub fn string(&self) -> Option<String> {
        unsafe {
            if CFGetTypeID(self) != CFStringGetTypeID() {
                return None;
            }
            let p = CFStringGetCStringPtr(self, UTF8);
            let mut buf = [0; 512];
            let ptr = if !p.is_null() {
                p
            } else if CFStringGetCString(self, buf.as_mut_ptr(), buf.len() as isize, UTF8) != 0 {
                buf.as_ptr()
            } else {
                return None;
            };
            Some(CStr::from_ptr(ptr).to_string_lossy().into_owned())
        }
    }
    pub fn double(&self) -> Option<f64> {
        unsafe {
            if CFGetTypeID(self) == CFBooleanGetTypeID() {
                return Some(CFBooleanGetValue(self) as f64);
            }
            if CFGetTypeID(self) != CFNumberGetTypeID() {
                return None;
            }
            let mut number = 0.0_f64;
            CFNumberGetValue(self, 6, ptr::from_mut(&mut number).cast());
            Some(number)
        }
    }
    pub fn bytes(&self) -> Option<&[u8]> {
        unsafe {
            if CFGetTypeID(self) != CFDataGetTypeID() {
                return None;
            }
            let len = CFDataGetLength(self) as usize;
            if len == 0 {
                return Some(&[]);
            }
            Some(std::slice::from_raw_parts(CFDataGetBytePtr(self), len))
        }
    }
}
