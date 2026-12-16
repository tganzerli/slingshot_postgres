/// Wire codecs of the pgvector types `vector`, `halfvec` and `sparsevec`.
///
/// `vector` binary (`vector_send` / `vector_recv`): `int16` dimension,
/// `int16` zero, then one big-endian `float4` per dimension. Text:
/// `[1,2.5,-3]`.
library;

import 'dart:math' as math;
import 'dart:typed_data';

import 'postgres_sparse_vector.dart';

/// Largest dimension pgvector accepts.
const int _maxDimensions = 16000;

Uint8List encodeVectorBinary(List<double> values) {
  final dim = values.length;
  if (dim < 1 || dim > _maxDimensions) {
    throw ArgumentError.value(
        dim, 'values.length', 'must be between 1 and $_maxDimensions');
  }
  final out = ByteData(4 + 4 * dim)..setInt16(0, dim);
  for (var i = 0; i < dim; i++) {
    final at = 4 + 4 * i;
    out.setFloat32(at, values[i]);
    // Read back: a finite double can overflow float4 to infinity.
    if (!out.getFloat32(at).isFinite) {
      throw ArgumentError.value(
          values[i], 'values[$i]', 'is not finite as float4');
    }
  }
  return out.buffer.asUint8List();
}

Float32List decodeVectorBinary(Uint8List bytes) {
  final data = ByteData.sublistView(bytes);
  final dim = bytes.length < 4 ? 0 : data.getInt16(0);
  if (dim < 1 || data.getInt16(2) != 0 || bytes.length != 4 + 4 * dim) {
    throw ArgumentError('not a binary vector value (${bytes.length} bytes)');
  }
  final out = Float32List(dim);
  for (var i = 0; i < dim; i++) {
    out[i] = data.getFloat32(4 + 4 * i);
  }
  return out;
}

Float32List decodeVectorText(Uint8List bytes) {
  final text = String.fromCharCodes(bytes);
  if (text.length < 3 || !text.startsWith('[') || !text.endsWith(']')) {
    throw ArgumentError('not a text vector value');
  }
  final parts = text.substring(1, text.length - 1).split(',');
  final out = Float32List(parts.length);
  for (var i = 0; i < parts.length; i++) {
    final v = double.tryParse(parts[i]);
    if (v == null) throw ArgumentError('not a text vector value');
    out[i] = v;
  }
  return out;
}

// ── halfvec ──────────────────────────────────────────────────────────────
//
// Binary (`halfvec_send` / `halfvec_recv`): `int16` dimension, `int16` zero,
// then one big-endian half-precision float per dimension. Text: `[1,2.5]`.

Uint8List encodeHalfVectorBinary(List<double> values) {
  final dim = values.length;
  if (dim < 1 || dim > _maxDimensions) {
    throw ArgumentError.value(
        dim, 'values.length', 'must be between 1 and $_maxDimensions');
  }
  final out = ByteData(4 + 2 * dim)..setInt16(0, dim);
  for (var i = 0; i < dim; i++) {
    out.setUint16(4 + 2 * i, floatToHalfBits(values[i], 'values[$i]'));
  }
  return out.buffer.asUint8List();
}

Float32List decodeHalfVectorBinary(Uint8List bytes) {
  final data = ByteData.sublistView(bytes);
  final dim = bytes.length < 4 ? 0 : data.getInt16(0);
  if (dim < 1 || data.getInt16(2) != 0 || bytes.length != 4 + 2 * dim) {
    throw ArgumentError('not a binary halfvec value (${bytes.length} bytes)');
  }
  final out = Float32List(dim);
  for (var i = 0; i < dim; i++) {
    out[i] = halfBitsToDouble(data.getUint16(4 + 2 * i));
  }
  return out;
}

/// The text form is the same as `vector`'s; every half is exact in float4.
Float32List decodeHalfVectorText(Uint8List bytes) => decodeVectorText(bytes);

/// IEEE 754 half-precision bits of [value], rounded to nearest even.
///
/// The value is narrowed to float4 first, as the server does when it parses
/// `halfvec` text (`strtof`, then float4 to half). Throws [ArgumentError]
/// when the result is not finite: NaN, infinity, or a magnitude that rounds
/// past 65504.
int floatToHalfBits(double value, String name) {
  final f = ByteData(4)..setFloat32(0, value);
  final x = f.getUint32(0);
  final sign = (x >> 16) & 0x8000;
  final exp = (x >> 23) & 0xff;
  var mant = x & 0x7fffff;
  if (exp == 0xff) {
    throw ArgumentError.value(value, name, 'is not finite as halfvec');
  }
  final e = exp - 127 + 15;
  if (e >= 0x1f) {
    throw ArgumentError.value(value, name, 'is not finite as halfvec');
  }
  if (e <= 0) {
    // Half subnormal (or zero): unit 2^-24.
    if (e < -11) return sign;
    mant |= 0x800000;
    final shift = 14 - e;
    var h = mant >> shift;
    final rem = mant & ((1 << shift) - 1);
    final halfway = 1 << (shift - 1);
    if (rem > halfway || (rem == halfway && (h & 1) == 1)) h++;
    return sign | h;
  }
  var h = (e << 10) | (mant >> 13);
  final rem = mant & 0x1fff;
  if (rem > 0x1000 || (rem == 0x1000 && (h & 1) == 1)) h++;
  if ((h & 0x7c00) == 0x7c00) {
    throw ArgumentError.value(value, name, 'is not finite as halfvec');
  }
  return sign | h;
}

/// The value of IEEE 754 half-precision [bits].
double halfBitsToDouble(int bits) {
  final negative = (bits & 0x8000) != 0;
  final exp = (bits >> 10) & 0x1f;
  final mant = bits & 0x3ff;
  final double v;
  if (exp == 0) {
    v = mant / 16777216; // mant * 2^-24
  } else if (exp == 0x1f) {
    v = mant == 0 ? double.infinity : double.nan;
  } else {
    v = (1024 + mant) * math.pow(2, exp - 25).toDouble();
  }
  return negative ? -v : v;
}

// ── sparsevec ────────────────────────────────────────────────────────────
//
// Binary (`sparsevec_send` / `sparsevec_recv`): `int32` dimensions, `int32`
// count of nonzero elements, `int32` zero, the 0-based ascending indices as
// `int32`, then the values as `float4`, all big-endian. Text: `{1:1.5,3:2}/5`,
// with 1-based indices.

Uint8List encodeSparseVectorBinary(PgSparseVector v) {
  final nnz = v.indices.length;
  final out = ByteData(12 + 8 * nnz)
    ..setInt32(0, v.dimensions)
    ..setInt32(4, nnz);
  for (var i = 0; i < nnz; i++) {
    out.setInt32(12 + 4 * i, v.indices[i]);
    out.setFloat32(12 + 4 * nnz + 4 * i, v.values[i]);
  }
  return out.buffer.asUint8List();
}

PgSparseVector decodeSparseVectorBinary(Uint8List bytes) {
  final data = ByteData.sublistView(bytes);
  if (bytes.length < 12 || data.getInt32(8) != 0) {
    throw ArgumentError('not a binary sparsevec value (${bytes.length} bytes)');
  }
  final dim = data.getInt32(0);
  final nnz = data.getInt32(4);
  if (nnz < 0 || bytes.length != 12 + 8 * nnz) {
    throw ArgumentError('not a binary sparsevec value (${bytes.length} bytes)');
  }
  final indices = Int32List(nnz);
  final values = Float32List(nnz);
  for (var i = 0; i < nnz; i++) {
    indices[i] = data.getInt32(12 + 4 * i);
    values[i] = data.getFloat32(12 + 4 * nnz + 4 * i);
  }
  return PgSparseVector(dim, indices, values);
}

PgSparseVector decodeSparseVectorText(Uint8List bytes) {
  final text = String.fromCharCodes(bytes);
  final slash = text.lastIndexOf('/');
  if (!text.startsWith('{') || slash < 1 || text[slash - 1] != '}') {
    throw ArgumentError('not a text sparsevec value');
  }
  final dim = int.tryParse(text.substring(slash + 1));
  final body = text.substring(1, slash - 1);
  if (dim == null) throw ArgumentError('not a text sparsevec value');
  final parts = body.isEmpty ? const <String>[] : body.split(',');
  final indices = Int32List(parts.length);
  final values = Float32List(parts.length);
  for (var i = 0; i < parts.length; i++) {
    final colon = parts[i].indexOf(':');
    final index = colon < 0 ? null : int.tryParse(parts[i].substring(0, colon));
    final value =
        colon < 0 ? null : double.tryParse(parts[i].substring(colon + 1));
    if (index == null || value == null) {
      throw ArgumentError('not a text sparsevec value');
    }
    indices[i] = index - 1;
    values[i] = value;
  }
  return PgSparseVector(dim, indices, values);
}
