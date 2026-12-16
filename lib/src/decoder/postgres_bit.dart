/// Wire codec of the built-in `bit` and `varbit` types, as a `String` of
/// `0` and `1`.
///
/// Binary (`bit_send` / `varbit_send`): `int32` bit count, then the bits
/// packed most significant first, the last byte padded with zeros. Text:
/// `0101`.
library;

import 'dart:typed_data';

/// Throws [ArgumentError] when [bits] holds a character other than `0` or
/// `1`.
Uint8List encodeBitStringBinary(String bits, String name) {
  final n = bits.length;
  final out = Uint8List(4 + (n + 7) ~/ 8);
  ByteData.sublistView(out).setInt32(0, n);
  for (var i = 0; i < n; i++) {
    final c = bits.codeUnitAt(i);
    if (c == 0x31) {
      out[4 + (i >> 3)] |= 0x80 >> (i & 7);
    } else if (c != 0x30) {
      throw ArgumentError.value(bits, name, 'must hold only 0 and 1');
    }
  }
  return out;
}

String bitStringFromBinary(Uint8List bytes) {
  final n = bytes.length < 4 ? -1 : ByteData.sublistView(bytes).getInt32(0);
  if (n < 0 || bytes.length != 4 + (n + 7) ~/ 8) {
    throw ArgumentError('not a binary bit value (${bytes.length} bytes)');
  }
  final codes = Uint8List(n);
  for (var i = 0; i < n; i++) {
    codes[i] = (bytes[4 + (i >> 3)] & (0x80 >> (i & 7))) != 0 ? 0x31 : 0x30;
  }
  return String.fromCharCodes(codes);
}
