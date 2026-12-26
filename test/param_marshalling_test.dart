/// Unit tests for [Param] encoders + marshalling (ABI MINOR 1).
///
/// Does NOT require a running Postgres — exercises only the Dart-side
/// `encode()` of each [Param] subclass plus the FFI marshalling layer
/// (`marshalParams` + `freeMarshalledParams`). Round-trip vs a real
/// Postgres is covered by `binary_decoder_test.dart`.
library;

import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:typed_data';

import 'package:slingshot_postgres/src/decoder/postgres_oids.dart';
import 'package:slingshot_postgres/src/postgres/param.dart';
import 'package:test/test.dart';

// ─────────── helpers ───────────

Uint8List _encode(Param p) {
  final b = p.encode();
  expect(b, isNotNull, reason: '${p.runtimeType}.encode() returned null');
  return b!;
}

String _hex(Uint8List b) =>
    b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

void main() {
  group('Param.bool', () {
    test('true → 0x01, oid=16, format=1', () {
      final p = Param.bool(true);
      expect(p.oid, PostgresOid.boolean);
      expect(p.format, 1);
      expect(_encode(p), Uint8List.fromList([0x01]));
    });

    test('false → 0x00', () {
      expect(_encode(Param.bool(false)), Uint8List.fromList([0x00]));
    });
  });

  group('Param.int2', () {
    test('42 → 00 2a big-endian', () {
      final p = Param.int2(42);
      expect(p.oid, PostgresOid.int2);
      expect(p.format, 1);
      expect(_hex(_encode(p)), '002a');
    });

    test('-1 → ff ff (two-complement)', () {
      expect(_hex(_encode(Param.int2(-1))), 'ffff');
    });

    test('range overflow throws', () {
      expect(() => Param.int2(0x8000).encode(), throwsArgumentError);
      expect(() => Param.int2(-0x8001).encode(), throwsArgumentError);
    });

    test('boundary values OK', () {
      expect(_hex(_encode(Param.int2(0x7FFF))), '7fff');
      expect(_hex(_encode(Param.int2(-0x8000))), '8000');
    });
  });

  group('Param.int4', () {
    test('42 → 00 00 00 2a', () {
      final p = Param.int4(42);
      expect(p.oid, PostgresOid.int4);
      expect(p.format, 1);
      expect(_hex(_encode(p)), '0000002a');
    });

    test('range overflow throws', () {
      expect(() => Param.int4(0x80000000).encode(), throwsArgumentError);
      expect(() => Param.int4(-0x80000001).encode(), throwsArgumentError);
    });
  });

  group('Param.int8', () {
    test('1 → 00..00 01 (8 bytes)', () {
      final p = Param.int8(1);
      expect(p.oid, PostgresOid.int8);
      expect(p.format, 1);
      expect(_hex(_encode(p)), '0000000000000001');
    });

    test('large value 2^33', () {
      expect(_hex(_encode(Param.int8(1 << 33))), '0000000200000000');
    });
  });

  group('Param.float4', () {
    test('1.0 → 3f 80 00 00 (IEEE 754)', () {
      final p = Param.float4(1.0);
      expect(p.oid, PostgresOid.float4);
      expect(p.format, 1);
      expect(_hex(_encode(p)), '3f800000');
    });

    test('a finite value that does not fit is refused', () {
      for (final v in [1e39, -1e39, 3.4028236e38, double.maxFinite]) {
        expect(() => _encode(Param.float4(v)), throwsArgumentError,
            reason: '$v');
      }
    });

    test('the largest float4, infinity and NaN still pass', () {
      expect(_hex(_encode(Param.float4(3.4028234663852886e38))), '7f7fffff');
      // Rounds down to the largest float4.
      expect(_hex(_encode(Param.float4(3.4028235e38))), '7f7fffff');
      expect(_hex(_encode(Param.float4(double.infinity))), '7f800000');
      expect(_hex(_encode(Param.float4(double.negativeInfinity))), 'ff800000');
      // The sign of `double.nan` depends on the CPU: set on x86-64, clear on
      // arm64.
      expect(_hex(_encode(Param.float4(double.nan))), matches('^[7f]fc'));
    });
  });

  group('Param.float8', () {
    test('1.0 → 3f f0 00 00 00 00 00 00 (IEEE 754)', () {
      final p = Param.float8(1.0);
      expect(p.oid, PostgresOid.float8);
      expect(p.format, 1);
      expect(_hex(_encode(p)), '3ff0000000000000');
    });
  });

  group('Param.numeric', () {
    test('text format, oid=1700, UTF-8 bytes', () {
      final p = Param.numeric('123.45');
      expect(p.oid, PostgresOid.numeric);
      expect(p.format, 0);
      expect(_encode(p), Uint8List.fromList('123.45'.codeUnits));
    });
  });

  // One byte per character used to be kept: U+0131 arrived as '1'.
  group('Param.numeric outside ASCII', () {
    for (final v in ['\u0131', '1\u0100', '\uff11', '1\u00a0', '1é']) {
      test('${v.runes.map((r) => r.toRadixString(16)).join(' ')}: refused', () {
        expect(() => Param.numeric(v).encode(), throwsArgumentError);
      });
    }

    test('what PostgreSQL accepts keeps its bytes', () {
      for (final v in ['0', '-1.5e10', ' 12 ', 'NaN', '-Infinity', '1_000']) {
        expect(_encode(Param.numeric(v)), ascii.encode(v), reason: v);
      }
    });
  });

  group('Param.text / varchar / bpchar / json (text family)', () {
    test('text encodes UTF-8 multi-byte', () {
      // 'café' → 63 61 66 c3 a9
      final p = Param.text('café');
      expect(p.oid, PostgresOid.text);
      expect(p.format, 0);
      expect(_hex(_encode(p)), '636166c3a9');
    });

    test('varchar oid=1043, text format', () {
      expect(Param.varchar('x').oid, PostgresOid.varchar);
      expect(Param.varchar('x').format, 0);
    });

    test('bpchar oid=1042, text format', () {
      expect(Param.bpchar('x').oid, PostgresOid.bpchar);
      expect(Param.bpchar('x').format, 0);
    });

    test('json oid=114, text format', () {
      expect(Param.json('{"k":1}').oid, PostgresOid.json);
      expect(Param.json('{"k":1}').format, 0);
      expect(_encode(Param.json('{"k":1}')),
          Uint8List.fromList('{"k":1}'.codeUnits));
    });
  });

  // libpq reads a text-format value up to its first NUL: the server would get
  // a shorter value than the caller bound.
  group('a NUL in a text value', () {
    final factories = <String, Param Function(String)>{
      'text': Param.text,
      'varchar': Param.varchar,
      'bpchar': Param.bpchar,
      'json': Param.json,
      'jsonb': Param.jsonb,
      'textArray': (v) => Param.textArray(['ok', v]),
      'numeric': Param.numeric,
    };
    const values = <String, String>{
      'alone': '\u0000',
      'first': '\u000012',
      'in the middle': '12\u000034',
      'last': '12\u0000',
      'after a non-ASCII character': 'é中😀\u0000z',
    };
    for (final MapEntry(key: type, value: param) in factories.entries) {
      for (final MapEntry(key: where, :value) in values.entries) {
        test('$type, $where: refused', () {
          expect(() => param(value).encode(), throwsArgumentError);
          expect(() => marshalParams([Param.int4(1), param(value)]),
              throwsArgumentError);
        });
      }
    }

    test('the message does not repeat the value', () {
      for (final param in factories.values) {
        expect(
            () => param('secret\u0000z').encode(),
            throwsA(isA<ArgumentError>()
                .having((e) => '$e', 'text', isNot(contains('secret')))));
      }
    });

    test('other text keeps its UTF-8 bytes', () {
      for (final v in ['', 'a', '\u0001\u007f', 'café', '中文', 'x😀y']) {
        expect(_encode(Param.text(v)), utf8.encode(v), reason: v);
      }
    });
  });

  group('Param.jsonb', () {
    test('binary, version 0x01 prefix + UTF-8 JSON', () {
      final p = Param.jsonb('{"k":1}');
      expect(p.oid, PostgresOid.jsonb);
      expect(p.format, 1);
      final bytes = _encode(p);
      expect(bytes[0], 0x01, reason: 'jsonb version byte must be 0x01');
      expect(Uint8List.fromList(bytes.sublist(1)),
          Uint8List.fromList('{"k":1}'.codeUnits));
    });
  });

  group('Param.bytea', () {
    test('raw bytes pass-through', () {
      final raw = Uint8List.fromList([0xDE, 0xAD, 0xBE, 0xEF]);
      final p = Param.bytea(raw);
      expect(p.oid, PostgresOid.bytea);
      expect(p.format, 1);
      expect(_encode(p), raw);
    });
  });

  group('Param.timestamp / timestamptz', () {
    test('timestamp: sends the fields of the value, not its UTC instant', () {
      // A fake whose instant is three hours ahead of its fields, as a local
      // DateTime in UTC-3: the test fails on a UTC machine too.
      final value = _ShiftedDateTime(
          DateTime.utc(2000, 1, 1, 0, 0, 1, 2, 3), const Duration(hours: 3));
      final v = ByteData.sublistView(_encode(Param.timestamp(value)))
          .getInt64(0, Endian.big);
      expect(v, 1002003);
    });

    test('timestamp: local and UTC values with the same fields match', () {
      expect(_encode(Param.timestamp(DateTime(2026, 1, 1, 12, 30, 5, 6, 7))),
          _encode(Param.timestamp(DateTime.utc(2026, 1, 1, 12, 30, 5, 6, 7))));
    });

    test('timestamp: postgres epoch (2000-01-01 UTC) → all zeros', () {
      final pgEpoch = DateTime.utc(2000, 1, 1, 0, 0, 0, 0, 0);
      final p = Param.timestamp(pgEpoch);
      expect(p.oid, PostgresOid.timestamp);
      expect(p.format, 1);
      expect(_hex(_encode(p)), '0000000000000000');
    });

    test('timestamptz: 1 second past pg epoch → 1_000_000 µs BE', () {
      final ts = DateTime.utc(2000, 1, 1, 0, 0, 1);
      final bytes = _encode(Param.timestamptz(ts));
      final v = ByteData.sublistView(bytes).getInt64(0, Endian.big);
      expect(v, 1000000);
    });

    test('timestamptz: pre-epoch (1999-12-31 23:59:59 UTC) → -1_000_000 µs',
        () {
      final ts = DateTime.utc(1999, 12, 31, 23, 59, 59);
      final bytes = _encode(Param.timestamptz(ts));
      final v = ByteData.sublistView(bytes).getInt64(0, Endian.big);
      expect(v, -1000000);
    });

    test('timestamptz converts local to UTC before encoding', () {
      // Pick a fixed UTC instant; whatever local offset Dart reports,
      // toUtc() must normalise it back.
      final utcInstant = DateTime.utc(2026, 5, 23, 12, 0, 0);
      final localCopy = utcInstant.toLocal();
      final bytesA = _encode(Param.timestamptz(utcInstant));
      final bytesB = _encode(Param.timestamptz(localCopy));
      expect(bytesA, bytesB,
          reason: 'same instant must encode identically regardless of zone');
    });
  });

  group('Param.nullValue', () {
    test('encode() returns null; oid + format preserved', () {
      final p = Param.nullValue(PostgresOid.text);
      expect(p.oid, PostgresOid.text);
      expect(p.encode(), isNull);
    });
  });

  group('marshalParams', () {
    test('empty list → all-nullptr sentinel', () {
      final m = marshalParams(const []);
      expect(m.count, 0);
      expect(m.types, ffi.nullptr);
      expect(m.values, ffi.nullptr);
      expect(m.lengths, ffi.nullptr);
      expect(m.formats, ffi.nullptr);
      freeMarshalledParams(m); // must be safe
    });

    test('single int4=42 + NUL terminator for text param', () {
      final params = <Param>[
        Param.int4(42),
        Param.text('hi'),
      ];
      final m = marshalParams(params);
      try {
        expect(m.count, 2);
        expect(m.types[0], PostgresOid.int4);
        expect(m.types[1], PostgresOid.text);
        expect(m.formats[0], 1);
        expect(m.formats[1], 0);

        // int4=42 — 4 bytes, BE 0x0000002A
        expect(m.lengths[0], 4);
        final intBuf = m.values[0].asTypedList(4);
        expect(_hex(Uint8List.fromList(intBuf)), '0000002a');

        // text='hi' — length reflects payload (2), buffer has NUL at [2]
        expect(m.lengths[1], 2);
        // Read 3 bytes to see the NUL terminator.
        final textBuf = m.values[1].asTypedList(3);
        expect(textBuf[0], 0x68); // 'h'
        expect(textBuf[1], 0x69); // 'i'
        expect(textBuf[2], 0x00); // NUL terminator
      } finally {
        freeMarshalledParams(m);
      }
    });

    test('NULL value → nullptr in values[], length=0, oid preserved', () {
      final params = <Param>[
        Param.nullValue(PostgresOid.text),
        Param.int4(7),
      ];
      final m = marshalParams(params);
      try {
        expect(m.count, 2);
        expect(m.types[0], PostgresOid.text);
        expect(m.values[0], ffi.nullptr);
        expect(m.lengths[0], 0);
        expect(m.types[1], PostgresOid.int4);
        expect(m.lengths[1], 4);
      } finally {
        freeMarshalledParams(m);
      }
    });

    test('all 14 canonical types marshal without throwing', () {
      final params = <Param>[
        Param.bool(true),
        Param.int2(1),
        Param.int4(2),
        Param.int8(3),
        Param.float4(1.5),
        Param.float8(2.5),
        Param.numeric('3.14'),
        Param.text('t'),
        Param.varchar('v'),
        Param.bpchar('c'),
        Param.json('{}'),
        Param.jsonb('{}'),
        Param.bytea(Uint8List.fromList([0xFF])),
        Param.timestamp(DateTime.utc(2026, 1, 1)),
        Param.timestamptz(DateTime.utc(2026, 1, 1)),
        Param.nullValue(PostgresOid.text),
      ];
      final m = marshalParams(params);
      try {
        expect(m.count, 16);
        for (var i = 0; i < params.length; i++) {
          expect(m.types[i], params[i].oid, reason: 'type[$i]');
          expect(m.formats[i], params[i].format, reason: 'format[$i]');
        }
      } finally {
        freeMarshalledParams(m);
      }
    });
  });

  group('array params', () {
    test('int4Array([1, null, 3]) → array_send layout, oid 1007, binary', () {
      final p = Param.int4Array([1, null, 3]);
      expect(p.oid, PostgresOid.int4Array);
      expect(p.format, 1);
      expect(
          _hex(_encode(p)),
          '00000001' // ndim
          '00000001' // has null
          '00000017' // element oid 23
          '00000003' // length
          '00000001' // lower bound
          '00000004'
          '00000001' // 1
          'ffffffff' // NULL
          '00000004'
          '00000003'); // 3
    });

    test('empty list → zero dimensions, no null flag', () {
      expect(_hex(_encode(Param.int8Array(const []))),
          '00000000' '00000000' '00000014');
    });

    test('text elements carry their length: no escaping', () {
      final bytes = _encode(Param.textArray(['a,"b"}', 'ç']));
      expect(
          _hex(bytes),
          '00000001'
          '00000000'
          '00000019'
          '00000002'
          '00000001'
          '00000006'
          '612c2262227d' // a,"b"}
          '00000002'
          'c3a7'); // ç
    });

    test('uuidArray encodes 16 bytes per element', () {
      final bytes = _encode(
          Param.uuidArray(['00112233-4455-6677-8899-aabbccddeeff', null]));
      expect(
          _hex(bytes),
          '00000001'
          '00000001'
          '00000b86'
          '00000002'
          '00000001'
          '00000010'
          '00112233445566778899aabbccddeeff'
          'ffffffff');
    });

    test('element validation is the scalar one', () {
      expect(
          () => Param.uuidArray(['not-a-uuid']).encode(), throwsArgumentError);
      expect(() => Param.int2Array([70000]).encode(), throwsArgumentError);
      expect(() => Param.int4Array([1 << 40]).encode(), throwsArgumentError);
      expect(() => Param.textArray(['a\u0000b']).encode(), throwsArgumentError);
    });

    test('each factory carries its array oid and element oid', () {
      final cases = <Param, (int, int)>{
        Param.boolArray([true]): (PostgresOid.boolArray, PostgresOid.boolean),
        Param.int2Array([1]): (PostgresOid.int2Array, PostgresOid.int2),
        Param.int4Array([1]): (PostgresOid.int4Array, PostgresOid.int4),
        Param.int8Array([1]): (PostgresOid.int8Array, PostgresOid.int8),
        Param.float8Array([1.5]): (PostgresOid.float8Array, PostgresOid.float8),
        Param.textArray(['x']): (PostgresOid.textArray, PostgresOid.text),
        Param.uuidArray(['00112233445566778899aabbccddeeff']): (
          PostgresOid.uuidArray,
          PostgresOid.uuid
        ),
      };
      for (final MapEntry(key: p, value: (arrayOid, elementOid))
          in cases.entries) {
        expect(p.oid, arrayOid);
        expect(p.format, 1);
        final b = ByteData.sublistView(_encode(p));
        expect(b.getInt32(8), elementOid, reason: '${p.runtimeType}');
      }
    });

    test('untypedArrayOfNulls is a text literal with oid 0', () {
      final p = Param.untypedArrayOfNulls(2);
      expect(p.oid, 0);
      expect(p.format, 0);
      expect(String.fromCharCodes(_encode(p)), '{NULL,NULL}');
      expect(String.fromCharCodes(_encode(Param.untypedArrayOfNulls(0))), '{}');
      expect(() => Param.untypedArrayOfNulls(-1).encode(), throwsArgumentError);
    });

    test('marshals as one binary value', () {
      final m = marshalParams([
        Param.int4Array([7])
      ]);
      try {
        expect(m.types[0], PostgresOid.int4Array);
        expect(m.formats[0], 1);
        expect(m.lengths[0], 28);
      } finally {
        freeMarshalledParams(m);
      }
    });
  });
}

/// A [DateTime] whose [microsecondsSinceEpoch] is [offset] away from the one
/// its fields would give in UTC.
class _ShiftedDateTime implements DateTime {
  _ShiftedDateTime(this._fields, this.offset);

  final DateTime _fields;
  final Duration offset;

  @override
  int get year => _fields.year;
  @override
  int get month => _fields.month;
  @override
  int get day => _fields.day;
  @override
  int get hour => _fields.hour;
  @override
  int get minute => _fields.minute;
  @override
  int get second => _fields.second;
  @override
  int get millisecond => _fields.millisecond;
  @override
  int get microsecond => _fields.microsecond;
  @override
  int get microsecondsSinceEpoch =>
      _fields.microsecondsSinceEpoch + offset.inMicroseconds;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
