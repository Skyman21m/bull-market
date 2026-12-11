import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:meta/meta.dart';

// The C functions of `native/src/lib.rs`, in the code asset that `hook/build.dart` builds under this library's name.

@Native<
  Int32 Function(
    Pointer<Uint8>,
    Size,
    Uint32,
    Uint32,
    Pointer<Pointer<Uint8>>,
    Pointer<Size>,
  )
>(symbol: 'robohash_render')
external int _robohashRender(
  Pointer<Uint8> hashId,
  int hashIdLength,
  int size,
  int format,
  Pointer<Pointer<Uint8>> outPointer,
  Pointer<Size> outLength,
);

@Native<Void Function(Pointer<Uint8>, Size)>(symbol: 'robohash_free')
external void _robohashFree(Pointer<Uint8> pointer, int length);

/// What `robohash_render` returns: 0 is success, any other code a refusal or a failure.
@internal
enum NativeStatus {
  ok,
  invalidHashId,
  invalidSize,
  invalidFormat,
  invalidArgument,
  renderFailed,
  panicked,
  unknown;

  static NativeStatus of(int code) =>
      code >= 0 && code < unknown.index ? values[code] : unknown;
}

/// The output formats of `robohash_render`.
@internal
abstract final class NativeFormat {
  static const int rgba = 0;
  static const int png = 1;
}

/// Calls `robohash_render` with [hashId] as bytes, unchecked, and copies the result out before releasing it with `robohash_free`.
///
/// No pointer outlives the call: the arguments are released, and the buffer the crate returns is copied into Dart memory then given back to the crate.
@internal
({NativeStatus status, Uint8List? bytes}) renderNative(
  List<int> hashId,
  int size,
  int format,
) {
  final input = calloc<Uint8>(hashId.isEmpty ? 1 : hashId.length);
  final outPointer = calloc<Pointer<Uint8>>();
  final outLength = calloc<Size>();
  try {
    input.asTypedList(hashId.length).setAll(0, hashId);
    final status = NativeStatus.of(
      _robohashRender(
        input,
        hashId.length,
        size,
        format,
        outPointer,
        outLength,
      ),
    );
    final pointer = outPointer.value;
    if (pointer == nullptr) return (status: status, bytes: null);
    final length = outLength.value;
    try {
      final bytes = status == NativeStatus.ok
          ? Uint8List.fromList(pointer.asTypedList(length))
          : null;
      return (status: status, bytes: bytes);
    } finally {
      _robohashFree(pointer, length);
    }
  } finally {
    calloc
      ..free(input)
      ..free(outPointer)
      ..free(outLength);
  }
}
