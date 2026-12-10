// The robot avatars of RoboSats, behind a C interface for dart:ffi.
//
// Derived from the `robohash` crate of RoboSats/robo-identities at commit 6ef2059980d9002b56dbe25db9dfe55f24166861
// (robohash/src/lib.rs, hash.rs and image.rs), under the MIT licence:
//   Copyright (c) 2022 kyco (robohash/LICENSE, here LICENSE-robohash)
//   Copyright (c) 2023 Reckless_Satoshi (LICENSE, here LICENSE-robo-identities)
// Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated
// documentation files (the "Software"), to deal in the Software without restriction, including without limitation
// the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to
// permit persons to whom the Software is furnished to do so, subject to the following conditions: The above copyright
// notice and this permission notice shall be included in all copies or substantial portions of the Software.
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE
// WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR
// COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR
// OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
//
// robot_parts.rs and backgrounds.rs are the files of that commit, byte for byte (their SHA-256 is checked by
// packages/robohash/test/provenance_test.dart). The images they embed are the Robohash "set1" artwork and backgrounds
// by Zikri Kader (CC-BY 4.0) and robot parts by RedPurdy, recompressed to WebP and recoloured by hue rotation:
// see NOTICE.md at the root of the repository.
//
// What changed from the original, and nothing else: no JNI, no imageproc, no walkdir; SHA-512 by `sha2` instead of
// `ring`; the PNG is returned as bytes instead of base64 text, and the pixels can be returned raw (RGBA); the input
// is checked (a hash id of 64 lowercase hexadecimal characters, a size of 80 or 256) and no panic crosses into the
// caller. The steps, their order and the `image` 0.24.9 calls that make the pixels are those of the original.

mod backgrounds;
mod robot_parts;

use std::io::Cursor;
use std::panic::{catch_unwind, AssertUnwindSafe};

use base64::{engine::general_purpose, Engine as _};
use image::{imageops, DynamicImage, ImageBuffer, Rgba, RgbaImage};
use sha2::{Digest, Sha512};

/// The two sizes the official app asks for (`small` and `large`).
const SIZES: [u32; 2] = [80, 256];

/// Results of `robohash_render`.
pub const ROBOHASH_OK: i32 = 0;
pub const ROBOHASH_INVALID_HASH_ID: i32 = 1;
pub const ROBOHASH_INVALID_SIZE: i32 = 2;
pub const ROBOHASH_INVALID_FORMAT: i32 = 3;
pub const ROBOHASH_INVALID_ARGUMENT: i32 = 4;
pub const ROBOHASH_RENDER_FAILED: i32 = 5;
pub const ROBOHASH_PANICKED: i32 = 6;

/// Output formats of `robohash_render`.
pub const ROBOHASH_FORMAT_RGBA: u32 = 0;
pub const ROBOHASH_FORMAT_PNG: u32 = 1;

/// Draws the avatar of the robot whose hash id is the `hash_id_len` bytes at `hash_id`, `size` pixels square.
///
/// On success writes into `*out_ptr` and `*out_len` a buffer that only `robohash_free` may release, and returns
/// `ROBOHASH_OK`; otherwise writes a null pointer and 0 and returns one of the other codes. Never unwinds.
///
/// # Safety
/// `hash_id` must point to `hash_id_len` readable bytes (it is not read when the length is not 64), and `out_ptr`
/// and `out_len` must be valid for writes.
#[no_mangle]
pub unsafe extern "C" fn robohash_render(
    hash_id: *const u8,
    hash_id_len: usize,
    size: u32,
    format: u32,
    out_ptr: *mut *mut u8,
    out_len: *mut usize,
) -> i32 {
    if out_ptr.is_null() || out_len.is_null() {
        return ROBOHASH_INVALID_ARGUMENT;
    }
    *out_ptr = std::ptr::null_mut();
    *out_len = 0;
    if hash_id.is_null() || hash_id_len != 64 {
        return ROBOHASH_INVALID_HASH_ID;
    }
    let input = std::slice::from_raw_parts(hash_id, hash_id_len).to_vec();
    let outcome = catch_unwind(AssertUnwindSafe(|| render(&input, size, format)));
    match outcome {
        Ok(Ok(bytes)) => {
            let boxed: Box<[u8]> = bytes.into_boxed_slice();
            *out_len = boxed.len();
            *out_ptr = Box::into_raw(boxed) as *mut u8;
            ROBOHASH_OK
        }
        Ok(Err(code)) => code,
        Err(_) => ROBOHASH_PANICKED,
    }
}

/// Releases a buffer returned by `robohash_render`. Does nothing on a null pointer.
///
/// # Safety
/// `ptr` and `len` must be exactly what one `robohash_render` call wrote, and the buffer must not be released twice.
#[no_mangle]
pub unsafe extern "C" fn robohash_free(ptr: *mut u8, len: usize) {
    if ptr.is_null() {
        return;
    }
    let _ = catch_unwind(AssertUnwindSafe(|| {
        drop(Box::from_raw(std::ptr::slice_from_raw_parts_mut(ptr, len)));
    }));
}

/// The avatar in the asked format, or the code of what is wrong with the input.
pub fn render(hash_id: &[u8], size: u32, format: u32) -> Result<Vec<u8>, i32> {
    let text = validate_hash_id(hash_id).ok_or(ROBOHASH_INVALID_HASH_ID)?;
    if !SIZES.contains(&size) {
        return Err(ROBOHASH_INVALID_SIZE);
    }
    if format != ROBOHASH_FORMAT_RGBA && format != ROBOHASH_FORMAT_PNG {
        return Err(ROBOHASH_INVALID_FORMAT);
    }
    let image = assemble(text, size).map_err(|_| ROBOHASH_RENDER_FAILED)?;
    if format == ROBOHASH_FORMAT_RGBA {
        return Ok(image.into_raw());
    }
    let mut bytes: Vec<u8> = Vec::new();
    image
        .write_to(&mut Cursor::new(&mut bytes), image::ImageFormat::Png)
        .map_err(|_| ROBOHASH_RENDER_FAILED)?;
    Ok(bytes)
}

/// The hash id as text, when it is 64 lowercase hexadecimal characters.
fn validate_hash_id(bytes: &[u8]) -> Option<&str> {
    if bytes.len() != 64 || !bytes.iter().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f')) {
        return None;
    }
    std::str::from_utf8(bytes).ok()
}

// From here on, the steps of the original (`RoboHashBuilder::build`, `RoboHash::assemble_base64`), with a
// background, the parts in their order, and the hue.

fn assemble(text: &str, size: u32) -> Result<RgbaImage, image::ImageError> {
    let hash_array = split_hash(&sha512_hex(text), 11);
    let set = select_robot_parts(&hash_array);
    let background = select_background(&hash_array);
    let hue_rotation = select_hue_rotation(&hash_array);
    build_robo_hash_image(&set, &Some(background), size, size, &Some(hue_rotation))
}

/// SHA-512 of the text, in lowercase hexadecimal (hash.rs `sha512_digest`).
fn sha512_hex(text: &str) -> String {
    let digest = Sha512::digest(text.as_bytes());
    digest.iter().map(|b| format!("{b:02x}")).collect()
}

/// hash.rs `split_hash`: `chunks` slices of `hash.len() / chunks` hexadecimal characters read as integers, the
/// list then doubled. The input is always 128 hexadecimal characters, so the parse cannot fail.
fn split_hash(hash: &str, chunks: usize) -> Vec<i64> {
    let mut vector: Vec<i64> = Vec::with_capacity(chunks);
    for i in 0..chunks {
        let block_size = hash.len() / chunks;
        let current_start = (1 + i) * block_size - block_size;
        let current_end = (1 + i) * block_size;
        let slot = &hash[current_start..current_end];
        vector.push(i64::from_str_radix(slot, 16).unwrap_or(0));
    }

    vector.append(&mut vector.clone());
    vector
}

fn select_robot_parts(hash_array: &[i64]) -> Vec<&'static str> {
    use robot_parts::{PARTS, PARTS_LENGTH};
    let mut selected_strings = Vec::new();

    for i in 0..PARTS.len() {
        let index = (hash_array[i] % PARTS_LENGTH[i] as i64) as usize;
        selected_strings.push(PARTS[i][index])
    }

    selected_strings
}

fn select_background(hash_array: &[i64]) -> &'static str {
    use backgrounds::BACKGROUNDS;
    let index = 6;
    let i = (hash_array[index] % BACKGROUNDS.len() as i64) as usize;
    BACKGROUNDS[i]
}

fn select_hue_rotation(hash_array: &[i64]) -> i32 {
    let index = 7;
    (hash_array[index] % 360) as i32
}

// image.rs

fn build_robo_hash_image(
    robo_parts: &[&str],
    background: &Option<&str>,
    width: u32,
    height: u32,
    hue_rotation: &Option<i32>,
) -> Result<RgbaImage, image::ImageError> {
    let mut base_image = image::ImageBuffer::new(width, height);
    if let Some(background) = background {
        append_to_image(&mut base_image, background, width, height, &0)?;
    }

    let hue = match hue_rotation {
        Some(hue) => hue,
        None => &0,
    };

    robo_parts
        .iter()
        .try_for_each(|image_path| -> Result<(), image::ImageError> {
            append_to_image(&mut base_image, image_path, width, height, hue)?;
            Ok(())
        })?;
    Ok(base_image)
}

fn append_to_image(
    base_image: &mut ImageBuffer<Rgba<u8>, Vec<u8>>,
    image_base64: &str,
    width: u32,
    height: u32,
    hue_rotation: &i32,
) -> Result<(), image::ImageError> {
    let image = from_base64(image_base64)?;
    let mut image = imageops::resize(&image, width, height, imageops::FilterType::Lanczos3);
    imageops::colorops::huerotate_in_place(&mut image, *hue_rotation);
    imageops::overlay(base_image, &image, 0, 0);
    Ok(())
}

fn from_base64(base64_string: &str) -> Result<DynamicImage, image::ImageError> {
    let decoded_bytes = general_purpose::STANDARD.decode(base64_string).map_err(|_| {
        image::ImageError::Decoding(image::error::DecodingError::from_format_hint(
            image::error::ImageFormatHint::Exact(image::ImageFormat::WebP),
        ))
    })?;
    image::load(Cursor::new(decoded_bytes), image::ImageFormat::WebP)
}
