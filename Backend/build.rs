use std::{env, path::PathBuf, process::Command};

fn main() {
    assert_eq!(env::var("TARGET").unwrap(), "aarch64-apple-darwin");
    println!("cargo:rerun-if-changed=src/darwin.c");
    println!("cargo:rerun-if-changed=include/mstats.h");
    println!("cargo:rustc-link-lib=framework=IOKit");
    println!("cargo:rustc-link-lib=framework=CoreFoundation");
    if env::var_os("CARGO_FEATURE_MONITOR").is_none() {
        return;
    }
    let out = PathBuf::from(env::var_os("OUT_DIR").unwrap());
    let cc = Command::new("xcrun")
        .args([
            "--sdk",
            "macosx",
            "clang",
            "-arch",
            "arm64",
            "-mmacosx-version-min=12.0",
            "-Os",
            "-Wall",
            "-Werror",
            "-std=c11",
            "-Iinclude",
            "-c",
            "src/darwin.c",
            "-o",
        ])
        .arg(out.join("darwin.o"))
        .status()
        .unwrap();
    assert!(cc.success());
    let ar = Command::new("xcrun")
        .args(["ar", "rcs"])
        .arg(out.join("libdarwin.a"))
        .arg(out.join("darwin.o"))
        .status()
        .unwrap();
    assert!(ar.success());
    println!("cargo:rustc-link-search=native={}", out.display());
    println!("cargo:rustc-link-lib=static=darwin");
    println!("cargo:rustc-link-lib=IOReport");
    println!("cargo:rustc-link-lib=framework=SystemConfiguration");
}
