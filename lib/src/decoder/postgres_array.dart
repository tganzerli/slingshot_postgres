/// Wire formats of Postgres arrays (`array_out` / `array_send`).
///
/// Both readers return the nesting as lists and leave the elements to the
/// caller: `element` receives the bytes of one non-null element.
library;

import 'dart:typed_data';

/// Largest number of dimensions the server accepts (`MAXDIM`).
const int _maxDimensions = 6;

const int _open = 0x7B; // {
const int _close = 0x7D; // }
const int _comma = 0x2C;
const int _quote = 0x22;
const int _backslash = 0x5C;

/// Wraps one level of an array: `innermost` is `true` when [items] are the
/// elements themselves rather than lists.
typedef ArrayLevel = List<Object?> Function(List<Object?> items,
    {required bool innermost});

/// Text form: `{1,NULL,"a,b"}`, nested for more dimensions, with an
/// optional `[0:1]=` prefix when a lower bound is not 1.
List<Object?> readTextArray(
    Uint8List bytes, Object? Function(Uint8List) element, ArrayLevel level) {
  var at = 0;

  Never fail() => throw const FormatException('not a text array value');
  int peek() => at < bytes.length ? bytes[at] : fail();

  Object? quoted() {
    final out = BytesBuilder(copy: false);
    at++; // opening quote
    var from = at;
    while (peek() != _quote) {
      if (bytes[at] == _backslash) {
        out.add(Uint8List.sublistView(bytes, from, at));
        from = ++at; // the escaped byte opens the next run
        peek();
      }
      at++;
    }
    out.add(Uint8List.sublistView(bytes, from, at));
    at++; // closing quote
    return element(out.takeBytes());
  }

  Object? unquoted() {
    final from = at;
    while (peek() != _comma && bytes[at] != _close) {
      at++;
    }
    if (at == from) fail();
    final raw = Uint8List.sublistView(bytes, from, at);
    // `array_out` quotes a string that reads "NULL", so bare means SQL NULL.
    final isNull = raw.length == 4 && String.fromCharCodes(raw) == 'NULL';
    return isNull ? null : element(raw);
  }

  List<Object?> array(int depth) {
    if (depth > _maxDimensions || peek() != _open) fail();
    at++;
    final items = <Object?>[];
    var innermost = true;
    if (peek() == _close) {
      at++;
      return level(items, innermost: true);
    }
    while (true) {
      final c = peek();
      if (c == _open) {
        innermost = false;
        items.add(array(depth + 1));
      } else {
        items.add(c == _quote ? quoted() : unquoted());
      }
      final next = peek();
      at++;
      if (next == _close) return level(items, innermost: innermost);
      if (next != _comma) fail();
    }
  }

  if (bytes.isNotEmpty && bytes[0] == 0x5B /* [ */) {
    at = bytes.indexOf(0x3D /* = */) + 1;
    if (at == 0) fail();
  }
  final result = array(1);
  if (at != bytes.length) fail();
  return result;
}

/// The element type OID in the header of a binary array.
int binaryArrayElementOid(Uint8List bytes) {
  if (bytes.length < 12) {
    throw const FormatException('not a binary array value');
  }
  return ByteData.sublistView(bytes).getUint32(8);
}

/// Binary form: `int32` dimensions, `int32` has-null flag, element OID,
/// then `int32` length and lower bound per dimension, then each element as
/// `int32` byte length (-1 for NULL) and its bytes.
List<Object?> readBinaryArray(
    Uint8List bytes, Object? Function(Uint8List) element, ArrayLevel level) {
  Never fail() => throw const FormatException('not a binary array value');
  if (bytes.length < 12) fail();
  final data = ByteData.sublistView(bytes);
  final ndim = data.getInt32(0);
  if (ndim < 0 || ndim > _maxDimensions || bytes.length < 12 + 8 * ndim) {
    fail();
  }
  final lengths = [for (var d = 0; d < ndim; d++) data.getInt32(12 + 8 * d)];
  var total = ndim == 0 ? 0 : 1;
  for (final length in lengths) {
    // Every element costs 4 bytes, which bounds what is worth allocating.
    if (length < 1 || length > bytes.length) fail();
    total *= length;
    if (total > bytes.length) fail();
  }
  var at = 12 + 8 * ndim;

  Object? next() {
    if (at + 4 > bytes.length) fail();
    final length = data.getInt32(at);
    at += 4;
    if (length == -1) return null;
    if (length < 0 || at + length > bytes.length) fail();
    final value = Uint8List.sublistView(bytes, at, at + length);
    at += length;
    return element(value);
  }

  List<Object?> read(int dim) {
    final innermost = dim == ndim - 1;
    return level(
        List<Object?>.generate(
            lengths[dim], (_) => innermost ? next() : read(dim + 1)),
        innermost: innermost);
  }

  final result = ndim == 0 ? level(<Object?>[], innermost: true) : read(0);
  if (at != bytes.length) fail();
  return result;
}
