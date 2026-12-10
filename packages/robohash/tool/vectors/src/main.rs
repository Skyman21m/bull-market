// The test vectors of packages/robohash, computed by the ORIGINAL `robohash` crate of RoboSats/robo-identities at
// 6ef2059980d9002b56dbe25db9dfe55f24166861 (a git dependency of this tool, unmodified), the sources the official
// Android app's librobohash.so was built from.
//
// For each hash id and each size of the official app (80 and 256), the original draws the avatar exactly as the
// official Android app asks it to (`RoboHashBuilder::new(hash).with_background(&true).with_size(size, size)`, then
// `assemble_base64`); this tool decodes that base64 PNG and writes one line:
//     <hash id> <size> <SHA-256 of the RGBA pixels> <SHA-256 of the PNG bytes>
// The hash ids are, in order:
//   - edge cases: all `0`, all `f`, `0123456789abcdef` four times;
//   - coverage: for every one of the 5 parts and every index it can take, for every background, and for the hues
//     0, 1, 180 and 359, the first hash id of the sequence sha256("robohash coverage <n>"), n = 0, 1, ..., that
//     selects it (the selection below is only used to pick inputs; the vectors themselves are the original's);
//   - 1000 hash ids sha256("robohash vector <i>"), i = 0 to 999, as lowercase hexadecimal.
// It also writes, whole, the PNG of the first two hash ids of the 1000 at both sizes (`full-<i>-<size>.png`).
//
// Usage (from this directory, with network for the first `cargo fetch` only):
//   cargo run --release --locked -- <output directory>          writes vectors.txt and the four PNG files
//   cargo run --release --locked -- --check <directory>         writes nothing; exits 1 unless the files of the
//                                                               directory are exactly what it would write
// The original crate depends on `prefer-dynamic`, whose build script copies the toolchain's `libstd-*.so` from
// $RUSTUP_HOME/toolchains/$RUSTUP_TOOLCHAIN/lib: where that folder lacks it (as in the bull-tools container, where it is
// under lib/rustlib/<host>/lib), point RUSTUP_HOME at a folder of that shape holding a copy, and call the toolchain's
// cargo directly. The vectors of 2026-12-10 were written so, with Rust 1.85.1, in 73 s.
// The committed output is packages/robohash/test/fixtures/; packages/robohash/test/vectors_test.dart pins the
// SHA-256 of vectors.txt and checks that our crate draws the same pixels and the same PNG bytes.

use std::collections::BTreeMap;
use std::fs;
use std::path::Path;
use std::process::ExitCode;

use base64::{engine::general_purpose, Engine as _};
use robohash::RoboHashBuilder;
use sha2::{Digest, Sha256, Sha512};

const SIZES: [u32; 2] = [80, 256];
const RANDOM_COUNT: usize = 1000;
const FULL_IMAGES: usize = 2;
const PARTS_LENGTH: [i64; 5] = [11, 10, 10, 12, 13];
const BACKGROUNDS: i64 = 21;
const HUES: [i64; 4] = [0, 1, 180, 359];

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

fn sha256_hex(bytes: &[u8]) -> String {
    hex(&Sha256::digest(bytes))
}

/// The 11 integers of the original's `split_hash` (hash.rs), for picking coverage inputs only.
fn hash_array(hash_id: &str) -> Vec<i64> {
    let digest = hex(&Sha512::digest(hash_id.as_bytes()));
    (0..11)
        .map(|i| i64::from_str_radix(&digest[i * 11..(i + 1) * 11], 16).unwrap())
        .collect()
}

fn hash_ids() -> Vec<String> {
    let mut ids = vec!["0".repeat(64), "f".repeat(64), "0123456789abcdef".repeat(4)];

    // What each input of the coverage sequence must select: (slot of the hash array, modulus, value).
    let mut wanted: Vec<(usize, i64, i64)> = Vec::new();
    for (part, length) in PARTS_LENGTH.iter().enumerate() {
        for value in 0..*length {
            wanted.push((part, *length, value));
        }
    }
    for value in 0..BACKGROUNDS {
        wanted.push((6, BACKGROUNDS, value));
    }
    for value in HUES {
        wanted.push((7, 360, value));
    }
    let mut found: BTreeMap<usize, String> = BTreeMap::new();
    let mut n: u64 = 0;
    while found.len() < wanted.len() {
        let id = sha256_hex(format!("robohash coverage {n}").as_bytes());
        let array = hash_array(&id);
        for (k, (slot, modulus, value)) in wanted.iter().enumerate() {
            if !found.contains_key(&k) && array[*slot] % modulus == *value {
                found.insert(k, id.clone());
            }
        }
        n += 1;
    }
    for id in found.into_values() {
        if !ids.contains(&id) {
            ids.push(id);
        }
    }

    for i in 0..RANDOM_COUNT {
        ids.push(sha256_hex(format!("robohash vector {i}").as_bytes()));
    }
    ids
}

/// The PNG the original draws, as the official Android app asks for it.
fn original_png(hash_id: &str, size: u32) -> Vec<u8> {
    let robo = RoboHashBuilder::new(hash_id)
        .with_background(&true)
        .with_size(size, size)
        .build()
        .expect("the original builds every hash id");
    let base64 = robo.assemble_base64().expect("the original draws every hash id");
    general_purpose::STANDARD.decode(base64).expect("the original returns base64")
}

fn outputs() -> Vec<(String, Vec<u8>)> {
    let ids = hash_ids();
    let first_random = ids.len() - RANDOM_COUNT;
    let mut text = String::new();
    text.push_str("# robohash test vectors, written by packages/robohash/tool/vectors with the original robohash crate\n");
    text.push_str("# of RoboSats/robo-identities at 6ef2059980d9002b56dbe25db9dfe55f24166861 (see its src/main.rs).\n");
    text.push_str("# <hash id> <size> <SHA-256 of the RGBA pixels> <SHA-256 of the PNG bytes>\n");
    let mut files: Vec<(String, Vec<u8>)> = Vec::new();
    for (index, id) in ids.iter().enumerate() {
        for size in SIZES {
            let png = original_png(id, size);
            let rgba = image::load_from_memory_with_format(&png, image::ImageFormat::Png)
                .expect("the original's PNG decodes")
                .to_rgba8();
            assert_eq!(rgba.dimensions(), (size, size));
            text.push_str(&format!(
                "{id} {size} {} {}\n",
                sha256_hex(rgba.as_raw()),
                sha256_hex(&png)
            ));
            if index >= first_random && index < first_random + FULL_IMAGES {
                files.push((format!("full-{}-{size}.png", index - first_random), png));
            }
        }
    }
    files.insert(0, ("vectors.txt".to_string(), text.into_bytes()));
    files
}

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let (check, dir) = match args.as_slice() {
        [dir] if !dir.starts_with('-') => (false, dir.clone()),
        [flag, dir] if flag == "--check" => (true, dir.clone()),
        _ => {
            eprintln!("usage: robohash_vectors [--check] <directory>");
            return ExitCode::from(2);
        }
    };
    let dir = Path::new(&dir);
    let files = outputs();
    let mut same = true;
    for (name, bytes) in &files {
        let path = dir.join(name);
        if check {
            match fs::read(&path) {
                Ok(existing) if existing == *bytes => {}
                _ => {
                    eprintln!("differs: {}", path.display());
                    same = false;
                }
            }
        } else {
            fs::write(&path, bytes).expect("writes the output");
        }
        println!("{} {name}", sha256_hex(bytes));
    }
    if same {
        ExitCode::SUCCESS
    } else {
        ExitCode::from(1)
    }
}
