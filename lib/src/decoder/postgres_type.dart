/// Mapping from Postgres OID to a Dart-friendly type tag.
///
/// Decoders ([postgres_decoder.dart]) dispatch on these values. Custom/unknown
/// OIDs map to [PostgresType.unknown]; the decoder returns the raw
/// `Uint8List` so consumers can handle exotic types themselves.
library;

import 'postgres_oids.dart';

/// Dart-friendly tag for the most common PostgreSQL data types.
///
/// Use [PostgresResultSet.typeOf] to inspect a column's type at runtime. Maps
/// from raw OIDs (see [PostgresOid]) via [postgresTypeFromOid]; types
/// outside this enum (custom enums, extensions, composites, ranges) decode to
/// [PostgresType.unknown] and the raw bytes can be read via
/// `row[col]` as a `Uint8List`.
///
/// Example:
/// ```dart
/// if (rs.typeOf('amount') == PostgresType.numeric) {
///   final value = row.getDouble('amount');
/// }
/// ```
enum PostgresType {
  boolean,
  smallInt,
  integer,
  bigInt,
  real,
  double_,
  numeric,
  text,
  json,
  jsonb,
  bytea,
  date,
  timestamp,
  timestamptz,
  uuid,

  /// `time`, without time zone.
  time,
  interval,

  /// An array of a built-in type that decodes to a list.
  array,
  unknown,
}

/// Maps a Postgres type OID to a [PostgresType].
PostgresType postgresTypeFromOid(int oid) => switch (oid) {
      PostgresOid.boolean => PostgresType.boolean,
      PostgresOid.int2 => PostgresType.smallInt,
      PostgresOid.int4 => PostgresType.integer,
      PostgresOid.int8 => PostgresType.bigInt,
      PostgresOid.float4 => PostgresType.real,
      PostgresOid.float8 => PostgresType.double_,
      PostgresOid.numeric => PostgresType.numeric,
      PostgresOid.text ||
      PostgresOid.varchar ||
      PostgresOid.bpchar ||
      PostgresOid.name ||
      PostgresOid.char ||
      PostgresOid.tsvector ||
      PostgresOid.tsquery ||
      PostgresOid.regconfig ||
      PostgresOid.bit ||
      PostgresOid.varbit =>
        PostgresType.text,
      PostgresOid.json => PostgresType.json,
      PostgresOid.jsonb => PostgresType.jsonb,
      PostgresOid.bytea => PostgresType.bytea,
      PostgresOid.date => PostgresType.date,
      PostgresOid.timestamp => PostgresType.timestamp,
      PostgresOid.timestamptz => PostgresType.timestamptz,
      PostgresOid.uuid => PostgresType.uuid,
      PostgresOid.time => PostgresType.time,
      PostgresOid.interval => PostgresType.interval,
      _ => arrayElementOid(oid) == null
          ? PostgresType.unknown
          : PostgresType.array,
    };

/// The element OID of an array type the decoder turns into a list, or
/// `null` for any other [oid].
int? arrayElementOid(int oid) => switch (oid) {
      PostgresOid.boolArray => PostgresOid.boolean,
      PostgresOid.byteaArray => PostgresOid.bytea,
      PostgresOid.charArray => PostgresOid.char,
      PostgresOid.nameArray => PostgresOid.name,
      PostgresOid.int2Array => PostgresOid.int2,
      PostgresOid.int4Array => PostgresOid.int4,
      PostgresOid.int8Array => PostgresOid.int8,
      PostgresOid.textArray => PostgresOid.text,
      PostgresOid.bpcharArray => PostgresOid.bpchar,
      PostgresOid.varcharArray => PostgresOid.varchar,
      PostgresOid.float4Array => PostgresOid.float4,
      PostgresOid.float8Array => PostgresOid.float8,
      PostgresOid.numericArray => PostgresOid.numeric,
      PostgresOid.dateArray => PostgresOid.date,
      PostgresOid.timeArray => PostgresOid.time,
      PostgresOid.timestampArray => PostgresOid.timestamp,
      PostgresOid.timestamptzArray => PostgresOid.timestamptz,
      PostgresOid.intervalArray => PostgresOid.interval,
      PostgresOid.uuidArray => PostgresOid.uuid,
      PostgresOid.jsonArray => PostgresOid.json,
      PostgresOid.jsonbArray => PostgresOid.jsonb,
      _ => null,
    };
