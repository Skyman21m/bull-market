# The robots' avatars, issue #22: design note

**Status: done with the code** of the pull request that closes [#22](https://github.com/Skyman21m/bull-market/issues/22), written on 2026-12-10.
Decided on 2026-12-10, after the study of #22 (summarised in its comments): the same avatars as the official RoboSats app, through option A of that study, a small Rust crate of our own built from source by a Dart build hook, as `bdk_dart`; no credit on screen, as the official app; the credit in `NOTICE.md`.

## 1. What the official app draws

- **Input:** the robot's hash id, 64 lowercase hexadecimal characters: `maker_hash_id` / `taker_hash_id` from the coordinator for a peer, `sha256(sha256(token))` for one's own robot (`frontend/src/models/Slot.model.ts:21`). Bull Market already has both: `RobotHashId` (`packages/robosats`) for a peer, `RobotIdentity.hashId` for its own robots; no second computation was added.
- **Engine:** the `robohash` crate of [RoboSats/robo-identities](https://github.com/RoboSats/robo-identities) (MIT), at commit `6ef2059`: the official Android app ships it prebuilt (`librobohash.so`, `image` 0.24.9), the web app as `robo-identities-wasm` 0.1.0. SHA-512 of the hash id, 11 slices of it, five parts (body, face, mouth, eyes, accessory) out of 56, a background out of 21, a hue; each embedded WebP is resized with Lanczos3, hue-rotated, and laid over the image.
- **Sizes:** 80 pixels (`small`: chat, trade summary, chart bubble) and 256 (`large`: book, order page, Garage), shown in a disc.

## 2. The package

`packages/robohash`: a pure-Dart package with a code asset.

- `native/` is the crate `robohash_ffi`: `robot_parts.rs` and `backgrounds.rs` byte for byte from the original (SHA-256 pinned by `test/provenance_test.dart`), and `lib.rs` with the original's steps and `image` calls, minus JNI, `imageproc`, `walkdir` and `ring` (SHA-512 by `sha2`). `image = "=0.24.9"` with WebP and PNG only; `Cargo.lock` committed, started from the original's own `Cargo.lock` so that every shared crate has the version of the official `.so`.
- Two C functions: `robohash_render(hash_id, len, size, format, &out, &out_len) -> code` (format RGBA or PNG; codes for an invalid hash id, size, format or pointer, a failed drawing, a panic) and `robohash_free(out, out_len)`. Every panic is caught (`catch_unwind`, `panic = "unwind"`); the buffer is copied into Dart memory and released before the call returns; the input is checked on both sides.
- `hook/build.dart` is `bdk_dart`'s: `RustBuilder(assetName: 'src/native.dart', extraCargoBuildArgs: ['--locked'])`; the 16 KiB page alignment of Android is in `native/build.rs`, as in bdk-dart. The channel of `native/rust-toolchain.toml` is `bdk_dart`'s (`BDK_RUST_VERSION`, 1.85.1), which the reproducible container already installs with the Android targets and the CI already fetches for `bdk_dart`: no new toolchain anywhere, no setting of the repository. `make verify-rustc-pins` tracks `librobohash_ffi.so`.
- Dart API: `Robohash.png(hashId, size)`, `Robohash.rgba(hashId, size)`, `Robohash.isValidHashId`, `RobohashSize.small` / `.large`, `RobohashException`. RGBA pixels the crate returns at another length than `size × size × 4` are a `RobohashFailure.renderFailed`, never handed on.

## 3. In the P2P feature

- `RobotAvatarPort` (domain) draws the RGBA pixels; `IsolateRobotAvatars` (data) runs `Robohash.rgba` in an `Isolate.run`, only the public hash id going in. It is the only file of the workspace that imports `package:robohash` (`robot_avatar_architecture_test.dart`), so that no drawing runs on the UI isolate.
- `RobotAvatarImages` (UI) keeps the last 128 images by hash id and resolution, runs two drawings at a time in the order asked, and drops a drawing that no avatar waits for any more before it starts. `RobotAvatarScope` lends it to the pages: the router gives it to each page of the tab (each is a route of its own), as it gives `GarageKeyBackupScope`. A bottom sheet or a dialog is a route of its own too, built away from its page: the one sheet that shows avatars, the map's list of a group (`MapGroupSheet`), is wrapped in the page's scope where `MapChartView` opens it; no other sheet or dialog of the feature shows a robot's avatar.
- `RobotAvatarImages` never hands the engine pixels of the wrong length (`side × side × 4` bytes, checked before `ImageDescriptor.raw`), and whatever the port or the decoding throws, an `Error` included (a native library missing for an ABI), ends the drawing with the provisional robot: the first failure writes one `warning` line in the log, with the failure's type only, never the hash id (a declared exception of rule 11 of `AGENTS.md`).
- `RobotAvatar` shows the provisional robot (the former avatar, unchanged) until the image is drawn, and keeps it when it cannot be: a seed that is not a hash id, a failed drawing, pixels of the wrong length, no scope.
- Screens, with the official app's resolution and mirroring:

| Screen | Official | Bull Market | Resolution | Mirrored |
|---|---|---|---|---|
| Book row (also the map's list of a group, in its sheet, and the create form's similar orders) | `BookTable/index.tsx:249` | `MakerAvatar` in `OfferRow` | 256 | yes (`flipHorizontally`) |
| Depth chart bubble | `OrderTooltip/index.tsx:38` | `MakerAvatar` in `depth_chart_view.dart` | 80 | yes (class `flippedSmallAvatar`) |
| Order page, maker | `OrderDetails/index.tsx:359` | `OrderMakerRow` | 256 | no (the class and `flipHorizontally` cancel out) |
| Chat, author | `MessageCard/index.tsx:177` | `_Author` of `chat_panel.dart` | 80 | yes (class `flippedSmallAvatar`) |
| Trade summary, maker / taker | `TradeSummary.tsx:121,147` | `successful_panel.dart` | 80 | maker yes, taker no (class `smallAvatar`) |
| Garage profile | `GarageKeyProfile.tsx:145` | `garage_profile.dart` | 256 | no |

Not built, as in the study: the Garage's drop-down list of robots, the onboarding screen, the menu and profile dialog, the notifications. The robohash of a coordinator outside the federation is #412.

## 4. Proof

- `tool/vectors` (Rust, run once by hand) draws with the **original** crate, unmodified, as a git dependency at `6ef2059`, the way the official Android app calls it: edge cases, every part, background and some hues, then 1000 hash ids from a counter, at both sizes. It writes `test/fixtures/vectors.txt` (hash id, size, SHA-256 of the RGBA pixels, SHA-256 of the PNG) and four whole PNG images; `--check` tells whether the committed files are what it writes.
- `test/vectors_test.dart`, run by the CI, pins the SHA-256 of `vectors.txt` and checks that our crate gives the same pixels and the same PNG bytes for every line, and the same four images.
- `tool/vectors --check`, run again on 2026-12-11: the committed files are what the original crate writes.
- In the P2P feature, `robot_avatar_test.dart` tests the cache, the queue and the placeholder with a recording port, pixels of the wrong length and a port that throws; each screen's test checks its resolution and mirroring, and which robot it draws, by its hash id: the book row and the order page through the routes, the map's sheet (its rows lent the scope and drawn), each chat message's author, « Maker » and « Taker » of the trade summary, and the Garage's robot (the nickname read back from the avatar's hash id is the one shown); `robot_avatar_routes_test.dart` checks that the router lends the feature's images to the tab and to every page it opens (order, protected order, trade, found order, create form). The trade summary's test (`chat_step_panel_test.dart`) draws its two robots for real, through the isolate and the crate.
- Proven: our crate equals the original crate, on the Linux host of the tests, for those inputs. Not proven: equality bit for bit on an Android phone (same code and same `image`, but `sinf` comes from the phone's libc, as for the official app), nor with the official web app (`image` 0.24.6 compiled to wasm, its own `libm`); the study (§ 3.1) expects at most ±1 on rare channel values there.

## 5. Costs

Measured on 2026-12-11 in the reproducible container (16 cores, Rust 1.85.1, release profile, NDK 29), by building the crate alone for each ABI of the APK:

| Target | Build | `.so` stripped |
|---|---|---|
| `aarch64-linux-android` | 15 s | 853 KB |
| `armv7-linux-androideabi` | 14 s | 682 KB |
| `x86_64-linux-android` | 14 s | 944 KB |
| `x86_64-unknown-linux-gnu` (host, tests) | 15 s | 920 KB |

- APK: about 2.5 MB more for the APK with the three ABIs (native libraries are stored uncompressed), about 0.85 MB for an arm64 device. Not measured on a built APK.
- Build: about 45 s more for a release APK on a cold cache, about 15 s more for each CI job that builds the host library, nothing when the hook's cache is warm. The vectors test adds about 2 minutes to the `packages` test shard.
- At run time: one drawing in an isolate per robot and size, two at a time, 128 images kept (at most 32 MiB of pixels, if all were at 256 pixels).
