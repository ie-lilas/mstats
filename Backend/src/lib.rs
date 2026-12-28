//! The app and privileged helper link different feature sets. No control API is built into the app.
#![deny(unsafe_op_in_unsafe_fn)]

#[cfg(feature = "fan-helper")]
mod fan;
mod service;
mod smc;

#[cfg(feature = "monitor")]
mod ane;
#[cfg(feature = "monitor")]
mod backend;
#[cfg(feature = "monitor")]
mod bandwidth;
#[cfg(feature = "monitor")]
mod cf;
#[cfg(feature = "monitor")]
mod cpu;
#[cfg(feature = "monitor")]
mod energy;
#[cfg(feature = "monitor")]
mod frequency;
#[cfg(feature = "monitor")]
mod interface;
#[cfg(feature = "monitor")]
mod memory;
#[cfg(feature = "monitor")]
mod network;
#[cfg(feature = "monitor")]
mod platform;
#[cfg(feature = "monitor")]
mod power;
#[cfg(feature = "monitor")]
mod report;
#[cfg(feature = "monitor")]
mod sample;
#[cfg(feature = "monitor")]
mod silicon;
#[cfg(feature = "monitor")]
mod thermal;
#[cfg(feature = "monitor")]
mod traffic;
#[cfg(feature = "monitor")]
use sample::Sample;
