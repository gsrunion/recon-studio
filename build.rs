use std::{env, path::PathBuf, process::Command};

fn main() {
    println!("cargo:rerun-if-changed=platform/macos/ObjectCaptureBridge.swift");

    if env::var("CARGO_CFG_TARGET_OS").as_deref() != Ok("macos") {
        panic!("Recon requires macOS and Apple's RealityKit Object Capture framework");
    }

    let out_dir = PathBuf::from(env::var_os("OUT_DIR").expect("OUT_DIR is set by Cargo"));
    let bridge = out_dir.join("recon-object-capture");
    let status = Command::new("swiftc")
        .args([
            "-O",
            "-parse-as-library",
            "-framework",
            "Foundation",
            "-framework",
            "RealityKit",
        ])
        .arg("platform/macos/ObjectCaptureBridge.swift")
        .arg("-o")
        .arg(&bridge)
        .status()
        .expect("failed to start swiftc; install Xcode or the Command Line Tools");

    if !status.success() {
        panic!("failed to compile the RealityKit bridge");
    }

    println!("cargo:rustc-env=RECON_CAPTURE_BRIDGE={}", bridge.display());
}
