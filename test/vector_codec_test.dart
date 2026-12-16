/// Wire codec of pgvector `vector`. No database needed.
library;

import 'dart:typed_data';

import 'package:slingshot_postgres/src/decoder/postgres_sparse_vector.dart';
import 'package:slingshot_postgres/src/decoder/postgres_vector.dart';
import 'package:slingshot_postgres/src/postgres/param.dart';
import 'package:test/test.dart';

void main() {
  test('Param.vector is untyped binary: dim, zero, float4 big-endian', () {
    const p = Param.vector([1, -2.5]);
    expect(p.oid, 0);
    expect(p.format, 1);
    expect(p.encode(), [0, 2, 0, 0, 0x3F, 0x80, 0, 0, 0xC0, 0x20, 0, 0]);
  });

  test('binary round trip, up to the largest dimension', () {
    final values = List<double>.generate(16000, (i) => i / 4);
    expect(decodeVectorBinary(encodeVectorBinary(values)), values);
  });

  test('encode rejects bad dimensions and non-finite components', () {
    for (final bad in <List<double>>[
      [],
      List.filled(16001, 0),
      [double.nan],
      [double.infinity],
      [double.negativeInfinity],
      [1e39], // finite double, infinite float4
    ]) {
      expect(() => Param.vector(bad).encode(), throwsArgumentError,
          reason: '${bad.length} components');
    }
  });

  test('binary decode rejects what is not a vector', () {
    for (final bad in <List<int>>[
      [],
      [0, 1, 0],
      [0, 0, 0, 0],
      [0, 1, 0, 0, 1, 2, 3], // truncated
      [0, 1, 0, 0, 1, 2, 3, 4, 5], // trailing byte
      [0, 1, 0, 1, 1, 2, 3, 4], // reserved field set
      [0xFF, 0xFF, 0, 0],
    ]) {
      expect(() => decodeVectorBinary(Uint8List.fromList(bad)),
          throwsArgumentError,
          reason: '$bad');
    }
  });

  test('text decode', () {
    Float32List decode(String s) =>
        decodeVectorText(Uint8List.fromList(s.codeUnits));
    expect(decode('[1,-2.5,3e+03]'), [1, -2.5, 3000]);
    for (final bad in ['', '[]', '1,2', '[1,2', '[1,,2]', '[a]', '{1,2}']) {
      expect(() => decode(bad), throwsArgumentError, reason: bad);
    }
  });

  group('halfvec', () {
    test('Param.halfvec is untyped binary: dim, zero, half big-endian', () {
      const p = Param.halfvec([1, -2.5]);
      expect(p.oid, 0);
      expect(p.format, 1);
      expect(p.encode(), [0, 2, 0, 0, 0x3C, 0x00, 0xC1, 0x00]);
    });

    test('half bits: exact values, subnormals, rounding to nearest even', () {
      final cases = <double, int>{
        0: 0x0000,
        1: 0x3C00,
        -2: 0xC000,
        65504: 0x7BFF, // largest finite half
        0.000060975551605224609375: 0x03FF, // largest subnormal
        5.9604644775390625e-8: 0x0001, // smallest subnormal, 2^-24
        2.98023223876953125e-8: 0x0000, // 2^-25: tie, rounds to even (0)
        1.0009765625: 0x3C01, // 1 + 2^-10
        1.00048828125: 0x3C00, // 1 + 2^-11: tie, rounds to even
        1.00146484375: 0x3C02, // 1 + 3 * 2^-11: tie, rounds to even
      };
      cases.forEach((v, bits) {
        expect(floatToHalfBits(v, 'v'), bits, reason: '$v');
        if (v != 2.98023223876953125e-8 &&
            v != 1.00048828125 &&
            v != 1.00146484375) {
          expect(halfBitsToDouble(bits), v, reason: '$v back');
        }
      });
      expect(floatToHalfBits(-0.0, 'v'), 0x8000);
    });

    test('binary round trip of every finite half', () {
      final values = <double>[
        for (var b = 0; b < 0x10000; b++)
          if ((b & 0x7C00) != 0x7C00) halfBitsToDouble(b)
      ];
      for (var at = 0; at < values.length; at += 16000) {
        final chunk = values.sublist(
            at, at + 16000 > values.length ? values.length : at + 16000);
        expect(decodeHalfVectorBinary(encodeHalfVectorBinary(chunk)), chunk);
      }
    });

    test('encode rejects bad dimensions and values not finite as half', () {
      for (final bad in <List<double>>[
        [],
        List.filled(16001, 0),
        [double.nan],
        [double.infinity],
        [65520], // rounds past 65504
        [-1e5],
      ]) {
        expect(() => Param.halfvec(bad).encode(), throwsArgumentError,
            reason: '${bad.length} components');
      }
    });

    test('decode rejects what is not a halfvec', () {
      for (final bad in <List<int>>[
        [],
        [0, 1, 0, 0],
        [0, 1, 0, 0, 0x3C],
        [0, 1, 0, 1, 0x3C, 0],
      ]) {
        expect(() => decodeHalfVectorBinary(Uint8List.fromList(bad)),
            throwsArgumentError,
            reason: '$bad');
      }
      expect(decodeHalfVectorText(Uint8List.fromList('[1,-2.5]'.codeUnits)),
          [1, -2.5]);
    });
  });

  group('sparsevec', () {
    final v = PgSparseVector(
        5, Int32List.fromList([0, 2]), Float32List.fromList([1.5, -2]));

    test('Param.sparsevec is untyped binary with 0-based indices', () {
      final p = Param.sparsevec(v);
      expect(p.oid, 0);
      expect(p.format, 1);
      expect(p.encode(), [
        0, 0, 0, 5, 0, 0, 0, 2, 0, 0, 0, 0, // dim, nnz, zero
        0, 0, 0, 0, 0, 0, 0, 2, // indices
        0x3F, 0xC0, 0, 0, 0xC0, 0, 0, 0, // values
      ]);
    });

    test('binary and text decode, text indices are 1-based', () {
      expect(decodeSparseVectorBinary(encodeSparseVectorBinary(v)), v);
      expect(
          decodeSparseVectorText(
              Uint8List.fromList('{1:1.5,3:-2}/5'.codeUnits)),
          v);
      final empty =
          decodeSparseVectorText(Uint8List.fromList('{}/3'.codeUnits));
      expect(empty.dimensions, 3);
      expect(empty.indices, isEmpty);
      expect(v.toList(), [1.5, 0, -2, 0, 0]);
    });

    test('keeps its own copy of the lists', () {
      final idx = Int32List.fromList([0, 2]);
      final vals = Float32List.fromList([1.5, -2]);
      final copy = PgSparseVector(5, idx, vals);
      idx[1] = 0;
      vals[0] = 0;
      expect(copy, v);
    });

    test('fromMap sorts, drops zeros and narrows to float4', () {
      expect(PgSparseVector.fromMap(5, {2: -2, 0: 1.5, 4: 0}), v);
    });

    test('constructor rejects what pgvector rejects', () {
      Int32List i(List<int> l) => Int32List.fromList(l);
      Float32List f(List<double> l) => Float32List.fromList(l);
      for (final make in <PgSparseVector Function()>[
        () => PgSparseVector(0, i([]), f([])),
        () => PgSparseVector(1000000001, i([]), f([])),
        () => PgSparseVector(5, i([0]), f([])),
        () => PgSparseVector(5, i([5]), f([1])),
        () => PgSparseVector(5, i([-1]), f([1])),
        () => PgSparseVector(5, i([2, 2]), f([1, 1])),
        () => PgSparseVector(5, i([3, 1]), f([1, 1])),
        () => PgSparseVector(5, i([1]), f([0])),
        () => PgSparseVector(5, i([1]), f([double.nan])),
        () => PgSparseVector(
            20000, i(List.generate(16001, (n) => n)), f(List.filled(16001, 1))),
      ]) {
        expect(make, throwsArgumentError);
      }
    });

    test('decode rejects what is not a sparsevec', () {
      for (final bad in <List<int>>[
        [],
        [0, 0, 0, 5, 0, 0, 0, 1, 0, 0, 0, 0], // nnz 1, no payload
        [0, 0, 0, 5, 0, 0, 0, 0, 0, 0, 0, 1], // reserved word not zero
      ]) {
        expect(() => decodeSparseVectorBinary(Uint8List.fromList(bad)),
            throwsArgumentError,
            reason: '$bad');
      }
      for (final bad in ['', '[1]', '{1:2}', '{1:2}/x', '{a:2}/3', '{1}/3']) {
        expect(() => decodeSparseVectorText(Uint8List.fromList(bad.codeUnits)),
            throwsArgumentError,
            reason: bad);
      }
    });
  });
}
