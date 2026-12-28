//! The selected interface and lookup keys live only as long as the active route.
//! Fetch link state, addresses and DNS together from the system's dynamic store.
use crate::cf::{Owned, Raw, Value};
use std::{
    ffi::{CStr, CString, c_char},
    net::IpAddr,
    ptr,
};

unsafe extern "C" {
    static kSCNetworkInterfaceTypeIEEE80211: Raw;
    static kSCNetworkInterfaceTypeEthernet: Raw;
    static kSCPropNetEthernetMediaSubType: Raw;
    fn SCNetworkInterfaceCopyAll() -> Raw;
    fn SCNetworkInterfaceGetBSDName(interface: Raw) -> Raw;
    fn SCNetworkInterfaceGetInterfaceType(interface: Raw) -> Raw;
    fn SCNetworkInterfaceGetHardwareAddressString(interface: Raw) -> Raw;
    fn SCNetworkInterfaceCopyMediaOptions(
        interface: Raw,
        current: *mut Raw,
        active: *mut Raw,
        available: *mut Raw,
        filter: u8,
    ) -> u8;
    fn SCDynamicStoreCopyMultiple(store: Raw, keys: Raw, patterns: Raw) -> Raw;
    fn CFEqual(a: Raw, b: Raw) -> u8;
}

fn lookup(name: &str) -> Option<Owned> {
    let all = unsafe { Owned::take(SCNetworkInterfaceCopyAll()) }?;
    let key = Owned::text(name);
    for interface in all.items() {
        let bsd = unsafe { SCNetworkInterfaceGetBSDName(interface) };
        if !bsd.is_null() && unsafe { CFEqual(bsd, key.raw()) } != 0 {
            return Some(interface.retain());
        }
    }
    None
}
fn ethernet_rate(media: &str) -> Option<f64> {
    let text = media.to_ascii_lowercase();
    let (rate, _) = text.split_once("base")?;
    if let Some(gbps) = rate.strip_suffix('g') {
        Some(gbps.parse::<f64>().ok()? * 1000.0)
    } else {
        rate.parse().ok()
    }
}
fn link_speed(interface: &Value) -> Option<f64> {
    let mut active = ptr::null();
    unsafe {
        SCNetworkInterfaceCopyMediaOptions(
            interface,
            ptr::null_mut(),
            &mut active,
            ptr::null_mut(),
            0,
        )
    };
    let media = unsafe { Owned::take(active) }?;
    let key = unsafe { kSCPropNetEthernetMediaSubType.as_ref() }?;
    ethernet_rate(&media.get(key)?.string()?)
}
fn address(state: &Value, key: &Value, field: &Value, ipv6: bool) -> Option<CString> {
    let addresses = state.get(key)?.get(field)?;
    addresses
        .items()
        .filter_map(Value::string)
        .find(|s| !ipv6 || !s.starts_with("fe80:"))
        .and_then(|s| CString::new(s).ok())
}
fn string_ptr(value: &Option<CString>) -> *const c_char {
    value.as_ref().map_or(ptr::null(), |s| s.as_ptr())
}

pub struct Interface {
    interface: Option<Owned>,
    keys: Owned,
    ipv4: Owned,
    ipv6: Owned,
    link: Owned,
    dns: Owned,
    addresses: Owned,
    servers: Owned,
    active: Owned,
    kind: u32,
    mac: Option<CString>,
    ip: Option<CString>,
    nameservers: Option<CString>,
}

#[repr(C)]
pub struct Info {
    mac: *const c_char,
    local_ip: *const c_char,
    dns: *const c_char,
    mbps: f64,
    kind: u32,
    enabled: bool,
}
impl Interface {
    fn new(name: &str) -> Self {
        let interface = lookup(name);
        let mut kind = 0;
        let mut mac = None;
        if let Some(device) = &interface {
            unsafe {
                let ty = SCNetworkInterfaceGetInterfaceType(device.raw());
                if CFEqual(ty, kSCNetworkInterfaceTypeIEEE80211) != 0 {
                    kind = 1
                } else if CFEqual(ty, kSCNetworkInterfaceTypeEthernet) != 0 {
                    kind = 2
                }
                mac = SCNetworkInterfaceGetHardwareAddressString(device.raw())
                    .as_ref()
                    .and_then(Value::string)
                    .and_then(|s| CString::new(s).ok());
            }
        }
        let key = |part: &str| Owned::text(&format!("State:/Network/Interface/{name}/{part}"));
        let (ipv4, ipv6, link, dns) = (
            key("IPv4"),
            key("IPv6"),
            key("Link"),
            Owned::text("State:/Network/Global/DNS"),
        );
        let mut keys = Owned::array();
        for item in [&ipv4, &ipv6, &link, &dns] {
            keys.push(item)
        }
        Self {
            interface,
            keys,
            ipv4,
            ipv6,
            link,
            dns,
            addresses: Owned::text("Addresses"),
            servers: Owned::text("ServerAddresses"),
            active: Owned::text("Active"),
            kind,
            mac,
            ip: None,
            nameservers: None,
        }
    }
    fn read(&mut self) -> Info {
        let state = unsafe {
            Owned::take(SCDynamicStoreCopyMultiple(
                ptr::null(),
                self.keys.raw(),
                ptr::null(),
            ))
        };
        self.ip = state.as_ref().and_then(|s| {
            address(s, &self.ipv4, &self.addresses, false)
                .or_else(|| address(s, &self.ipv6, &self.addresses, true))
        });
        let enabled = state
            .as_ref()
            .and_then(|s| s.get(&self.link)?.get(&self.active)?.double())
            .map_or(self.ip.is_some(), |n| n != 0.);
        self.nameservers = state.as_ref().and_then(|s| {
            let servers = s.get(&self.dns)?.get(&self.servers)?;
            let mut result = String::new();
            for address in servers.items().filter_map(Value::string) {
                if !result.is_empty() {
                    result.push('\n')
                }
                result.push_str(&address);
            }
            CString::new(result).ok()
        });
        let mbps = if self.kind == 2 {
            self.interface.as_deref().and_then(link_speed)
        } else {
            None
        };
        Info {
            mac: string_ptr(&self.mac),
            local_ip: string_ptr(&self.ip),
            dns: string_ptr(&self.nameservers),
            mbps: mbps.unwrap_or(f64::NAN),
            kind: self.kind,
            enabled,
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn ms_interface_create(name: *const c_char) -> *mut Interface {
    let name = unsafe { CStr::from_ptr(name) }.to_string_lossy();
    Box::into_raw(Box::new(Interface::new(&name)))
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ms_interface_destroy(handle: *mut Interface) {
    drop(unsafe { Box::from_raw(handle) });
}
#[unsafe(no_mangle)]
pub extern "C" fn ms_interface_read(handle: &mut Interface) -> Info {
    handle.read()
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn ms_valid_address(bytes: *const u8, len: usize) -> bool {
    if len == 0 {
        return false;
    }
    let value = unsafe { std::slice::from_raw_parts(bytes, len) };
    std::str::from_utf8(value).is_ok_and(|s| s.trim().parse::<IpAddr>().is_ok())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn link_media() {
        assert_eq!(ethernet_rate("1000baseT"), Some(1000.));
        assert_eq!(ethernet_rate("2.5Gbase-T"), Some(2500.));
        assert_eq!(ethernet_rate("10GBaseT"), Some(10000.));
        assert_eq!(ethernet_rate("autoselect"), None);
    }
    #[test]
    fn prefer_routable_ipv6_address() {
        let mut list = Owned::array();
        list.push(&Owned::text("fe80::1234"));
        list.push(&Owned::text("2001:db8::1"));
        let mut state = Owned::dict();
        let mut interface = Owned::dict();
        interface.put("Addresses", &list);
        state.put("Interface", &interface);
        let ip = address(
            &state,
            &Owned::text("Interface"),
            &Owned::text("Addresses"),
            true,
        )
        .unwrap();
        assert_eq!(ip.to_bytes(), b"2001:db8::1");
    }
}
