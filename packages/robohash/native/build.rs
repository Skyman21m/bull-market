// Android 15+ devices with 16 KiB memory pages refuse to load shared libraries whose ELF segments are only 4 KiB
// aligned, and the NDK may still default to 4 KiB: the alignment is requested here, as bdk_dart's native/build.rs
// does (bitcoindevkit/bdk-dart at db0ec38), so that every Android link of the cdylib picks it up, whether driven by
// the Dart build hook or by a manual `cargo build --target <android-triple>`.
fn main() {
    println!("cargo:rerun-if-changed=build.rs");

    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("android") {
        for arg in ["-z", "max-page-size=16384", "-z", "common-page-size=16384"] {
            println!("cargo:rustc-cdylib-link-arg={arg}");
        }
    }
}
