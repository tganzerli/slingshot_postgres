/// Ergonomic API for reading `PGresult` rows decoded as Dart values.
///
/// Built on top of [PostgresBinding]'s zero-copy ABI (MINOR 3) and type
/// introspection (MINOR 4). Decodes values in text-mode (the default
/// returned by `PQsendQuery`).
///
/// **Lifetime:** rows read cells from the underlying `PGresult*`, so they
/// are readable only until [PostgresResultSet.release] frees it; after
/// that, reading a cell throws a [StateError]. Decoded values are owned
/// Dart objects and outlive the release.
library;

import 'dart:convert' show utf8;
import 'dart:ffi' as ffi;
import 'dart:typed_data';

import '../bindings/postgres_binding.dart';
import 'postgres_array.dart';
import 'postgres_decode_plan.dart';
import 'postgres_interval.dart';
import 'postgres_numeric.dart';
import 'postgres_sparse_vector.dart';
import 'postgres_type.dart';
import 'postgres_vector.dart';

/// Internal handle passed to the Finalizer to free a `PGresult`.
class _PgResultHandle {
  final PostgresBinding binding;
  final ffi.Pointer<ffi.Void> result;
  const _PgResultHandle(this.binding, this.result);
}

/// Snapshot of a `PGresult` exposing decoded rows and column metadata.
///
/// Holds the row/column counts, column names, and Postgres OIDs of a
/// query result. Rows are decoded lazily via [row] / [rows]. Free the
/// underlying memory eagerly with [release] (idempotent); a finalizer
/// is attached as a safety net for forgotten releases.
///
/// Example:
/// ```dart
/// final rs = await exec.execute('SELECT id, name FROM users');
/// try {
///   for (final row in rs.rows) {
///     print('${row.getInt('id')} ${row.getString('name')}');
///   }
/// } finally {
///   rs.release();
/// }
/// ```
class PostgresResultSet {
  // Null only for `PostgresResultSet.empty()` — safe because row access is
  // guarded by rowCount and never reaches `_binding`/`_result` on an
  // empty result.
  final PostgresBinding? _binding;
  final ffi.Pointer<ffi.Void>? _result;

  /// Number of rows in the result.
  final int rowCount;

  /// Number of columns in the result.
  final int colCount;

  /// How many rows the statement affected or returned, as the server counts
  /// them. `UPDATE` and `DELETE` report it with or without `RETURNING`
  /// ([rowCount] is 0 without it); for `SELECT` it is the number of rows.
  ///
  /// `null` when there is no count: `BEGIN`, `COMMIT`, `SET`, `SHOW`, DDL that
  /// does not fill a table from a query,
  /// [PostgresResultSet.empty], or a native library older than ABI 2.12.
  /// Stays readable after [release], like [rowCount].
  ///
  /// A string with several statements gives the count of the first one.
  final int? affectedRows;

  /// Cached decode layout for this result shape: column names,
  /// name→index map, and per-column decoders. Shared by reference across
  /// every [PostgresResultSet] of the same shape (see
  /// `postgres_decode_plan.dart`).
  final DecodePlan _plan;

  /// Wire format used for values: `false` = text (libpq default), `true`
  /// = binary (`PQsendQueryParams(..., resultFormat=1)`, ABI MINOR 1).
  /// Determines which decoder [PostgresResultRow] picks per column.
  final bool binary;

  /// Column names, indexed by column position. Unmodifiable.
  List<String> get columnNames => _plan.columnNames;

  /// Postgres type OIDs, indexed by column position. Unmodifiable.
  List<int> get columnOids => _plan.columnTypes;

  /// Per-isolate cache of decode plans, keyed by result shape.
  static final PostgresPlanCache _planCache = PostgresPlanCache();

  bool _released = false;

  // Safety-net finalizer for callers who forget `release()`. The GC
  // fires the callback some time after the [PostgresResultSet] becomes
  // unreachable. Hot paths call `release()` explicitly to keep RSS
  // bounded without depending on GC timing (retro N=12 P-PQclear).
  static final Finalizer<_PgResultHandle> _finalizer =
      Finalizer<_PgResultHandle>((h) => h.binding.clearResult(h.result));

  PostgresResultSet._(
    this._binding,
    this._result,
    this.rowCount,
    this.colCount,
    this.affectedRows,
    this._plan,
    this.binary,
  ) {
    final b = _binding;
    final r = _result;
    if (b != null && r != null) {
      _finalizer.attach(this, _PgResultHandle(b, r), detach: this);
    }
  }

  /// An empty result set with no rows and no columns. Useful when a
  /// SQL statement legitimately produces no result (libpq returned a
  /// null `PGresult*`) and the caller still expects a `PostgresResultSet`
  /// shape — e.g. `BEGIN`/`COMMIT`-style commands, or test fakes.
  factory PostgresResultSet.empty() =>
      PostgresResultSet._(null, null, 0, 0, null, DecodePlan.empty, false);

  /// Reads metadata (count, names, OIDs) from a freshly returned
  /// `PGresult*`. Cheap — no row data is touched.
  ///
  /// Pass `binary: true` when the request used
  /// `PQsendQueryParams(..., resultFormat=1)` so cell decoding picks the
  /// binary path. Defaults to `false` (text wire format) for backward
  /// compatibility with the existing `pool_submit_query` path.
  ///
  /// `usePlanCache` (default `true`) reuses a cached [DecodePlan] for the
  /// result shape — skipping the per-query name/OID re-derivation and the
  /// per-cell OID `switch`. Set to `false` to force a fresh plan; used by
  /// the decode microbenchmark's A/B and available if a caller ever needs
  /// to bypass the shared cache.
  factory PostgresResultSet.fromResult(
      PostgresBinding binding, ffi.Pointer<ffi.Void> result,
      {bool binary = false, bool usePlanCache = true}) {
    final cols = binding.getColCount(result);
    final plan = usePlanCache
        ? _planCache.planFor(binding, result, cols, binary)
        : DecodePlan.buildPostgres(binding, result, cols, binary: binary);
    return PostgresResultSet._(
      binding,
      result,
      binding.getRowCount(result),
      cols,
      _readCount(binding, result),
      plan,
      binary,
    );
  }

  /// The digits of `PQcmdTuples`, read without allocating.
  static int? _readCount(
      PostgresBinding binding, ffi.Pointer<ffi.Void> result) {
    final read = binding.getCmdTuples;
    if (read == null) return null;
    var digit = read(result);
    if (digit == ffi.nullptr || digit.value == 0) return null;
    var count = 0;
    while (digit.value != 0) {
      count = count * 10 + digit.value - 0x30;
      digit = digit + 1;
    }
    return count;
  }

  /// Frees the underlying `PGresult` immediately and detaches the
  /// finalizer. Idempotent.
  /// After calling, reading a cell from any row of this set, or calling
  /// [row] or [rows], throws a [StateError]; a `rows` iterable taken before
  /// the release throws on the first cell read. Values already read stay
  /// valid, since every decoded value is an owned Dart object. Metadata
  /// ([columnNames], [rowCount], [affectedRows], [typeOf]) stays readable. If not called
  /// explicitly, the finalizer cleans up when the object is
  /// garbage-collected.
  void release() {
    if (_released) return;
    _released = true;
    final b = _binding;
    final r = _result;
    if (b != null && r != null) {
      b.clearResult(r);
      _finalizer.detach(this);
    }
  }

  /// Returns the [PostgresResultRow] at index [i].
  PostgresResultRow row(int i) {
    if (_released) _throwReleased();
    RangeError.checkValueInInterval(i, 0, rowCount - 1, 'i');
    return PostgresResultRow._(this, i);
  }

  /// Lazy iterable over rows in result order. Indexed generation avoids
  /// the `sync*` state-machine overhead on the read hot path.
  Iterable<PostgresResultRow> get rows {
    if (_released) _throwReleased();
    return Iterable.generate(rowCount, (i) => PostgresResultRow._(this, i));
  }

  // Out of line so the per-cell path keeps only the load and the branch.
  static Never _throwReleased() => throw StateError(
      'PostgresResultSet was released; its rows can no longer be read. '
      'Copy the values you need before calling release().');

  /// Returns the [PostgresType] tag for column [col] (by index or name).
  PostgresType typeOf(Object col) {
    final idx = _resolve(col);
    return postgresTypeFromOid(columnOids[idx]);
  }

  int _resolve(Object col) {
    if (col is int) {
      RangeError.checkValueInInterval(col, 0, colCount - 1, 'col');
      return col;
    }
    if (col is String) {
      final idx = _plan.nameToIndex[col];
      if (idx == null) {
        throw ArgumentError('Unknown column: "$col". Known: $columnNames');
      }
      return idx;
    }
    throw ArgumentError('col must be int or String, got ${col.runtimeType}');
  }
}

/// A single row of a [PostgresResultSet]. Decodes values lazily on access.
///
/// Access columns by integer index or by name via `row[col]`. Typed
/// helpers ([getInt], [getString], [getDateTime], etc.) cast the value
/// to a Dart type; SQL NULL surfaces as `null`, and so does a `json` /
/// `jsonb` cell holding the JSON value `null`. For exotic OIDs not
/// mapped in [PostgresType], `row[col]` returns the raw bytes as an owned
/// `Uint8List` copy.
///
/// A row reads from its parent set's native result: once
/// [PostgresResultSet.release] has run, reading a cell throws a
/// [StateError].
class PostgresResultRow {
  /// First OID handed to objects created in a database; extension types are
  /// at or above it.
  static const int _firstNormalOid = 16384;

  final PostgresResultSet _set;
  final int _index;

  PostgresResultRow._(this._set, this._index);

  /// Row index within the parent [PostgresResultSet].
  int get index => _index;

  /// Decoded value for column [key] (by `int` index or `String` name).
  /// Returns `null` when the underlying cell is SQL NULL, or is a `json` /
  /// `jsonb` cell holding the JSON value `null`. Throws a
  /// [StateError] once the parent set has been released.
  Object? operator [](Object key) {
    if (_set._released) PostgresResultSet._throwReleased();
    final col = _set._resolve(key);
    final binding = _set._binding!;
    final result = _set._result!;
    final ptr = binding.getRawValue(result, _index, col);
    if (ptr == ffi.nullptr) return null;
    final length = binding.getRawLength(result, _index, col);
    return _set._plan.decoders[col](ptr, length);
  }

  // ── Typed helpers ──

  bool? getBool(Object key) => this[key] as bool?;
  int? getInt(Object key) => this[key] as int?;

  /// Cell as a `double`, converting when the column is `numeric`.
  ///
  /// Since 2026-09-10 a `numeric` column decodes to [PostgresNumeric],
  /// which is exact. This getter keeps working for the consumers written
  /// against the old `double` behaviour, at the cost the conversion
  /// always had — [PostgresNumeric.toDouble] is lossy beyond ~15
  /// significant decimal digits. Reach for [getNumeric] when that
  /// matters, in particular for money.
  double? getDouble(Object key) {
    final v = this[key];
    if (v is PostgresNumeric) return v.toDouble();
    return v as double?;
  }

  /// Cell as an exact [PostgresNumeric]. `null` on SQL NULL.
  ///
  /// Throws if the column is not `numeric` — use [getDouble] for
  /// `float4`/`float8`, which are floating point on the server too and
  /// have no exact decimal to preserve.
  PostgresNumeric? getNumeric(Object key) => this[key] as PostgresNumeric?;

  String? getString(Object key) => this[key] as String?;
  DateTime? getDateTime(Object key) => this[key] as DateTime?;

  /// Decoded value of a `json` / `jsonb` column.
  ///
  /// `null` is both SQL NULL and the JSON value `null`. To tell them apart,
  /// ask the server: `col IS NULL` is true only for SQL NULL.
  Object? getJson(Object key) => this[key];

  /// Cell of a `time` column, as the time since midnight.
  Duration? getDuration(Object key) => this[key] as Duration?;

  PostgresInterval? getInterval(Object key) => this[key] as PostgresInterval?;

  /// Cell of a one-dimensional array of a built-in type, such as the result
  /// of `array_agg`: `getList<int>('ids')`. Elements are nullable, as SQL
  /// arrays are. A `json[]` element keeps its decoded JSON type.
  ///
  /// For an array of an `enum`, use [getEnumList]. Throws [ArgumentError]
  /// when the column is not an array that decodes to a list.
  List<T?>? getList<T extends Object>(Object key) {
    final value = this[key];
    final oid = _set.columnOids[_set._resolve(key)];
    if (arrayElementOid(oid) == null) {
      // `bytea` and undecoded types are a `Uint8List`, itself a list of int.
      throw ArgumentError.value(
          key, 'key', 'column of type OID $oid is not a decoded array');
    }
    return (value as List<Object?>?)?.cast<T?>();
  }

  /// Label of an `enum` column; `null` on SQL NULL.
  ///
  /// An `enum` has an OID of its own in each database, so `row[col]` and
  /// [toMap] return the label's bytes and this accessor is how the caller
  /// says what the column holds. Do not use it on other types: the bytes are
  /// read as UTF-8 text. Throws [ArgumentError] for a built-in column type.
  String? getEnum(Object key) {
    final bytes = _extensionBytes(key, 'an enum');
    return bytes == null ? null : utf8.decode(bytes);
  }

  /// Labels of a one-dimensional array of an `enum`, such as
  /// `array_agg(status)`. Same contract as [getEnum]: use it on such a
  /// column only. Some other values are refused with [FormatException], but
  /// the type cannot be checked, and another one may come back as
  /// meaningless text.
  List<String?>? getEnumList(Object key) {
    final bytes = _extensionBytes(key, 'an enum array');
    if (bytes == null) return null;
    if (_set.binary && binaryArrayElementOid(bytes) < _firstNormalOid) {
      throw const FormatException('not a binary enum array value');
    }
    List<Object?> level(List<Object?> items, {required bool innermost}) {
      if (!innermost) {
        throw const FormatException('enum array has more than one dimension');
      }
      return List<String?>.from(items);
    }

    final list = _set.binary
        ? readBinaryArray(bytes, utf8.decode, level)
        : readTextArray(bytes, utf8.decode, level);
    return list as List<String?>;
  }

  /// Returns the cell value, or `null` on SQL NULL or a JSON `null`. `bytea`
  /// and types without a decoder are an owned `Uint8List` copy, valid after
  /// the result set is released. Other types return their decoded value.
  Object? getBytes(Object key) => this[key];

  /// Cell of a pgvector `vector` column; `null` on SQL NULL.
  ///
  /// `row[col]` and [toMap] keep returning the raw bytes: the extension's
  /// OID differs per database, so this accessor is how the caller says what
  /// the column holds. Do not use it on other extension types. Throws
  /// [ArgumentError] for a built-in column type or for bytes that are not a
  /// `vector`, and [StateError] once the parent set has been released.
  Float32List? getVector(Object key) {
    final bytes = _extensionBytes(key, 'vector');
    if (bytes == null) return null;
    return _set.binary ? decodeVectorBinary(bytes) : decodeVectorText(bytes);
  }

  /// Cell of a pgvector `halfvec` column, widened to float4; `null` on SQL
  /// NULL. Same contract as [getVector].
  Float32List? getHalfVector(Object key) {
    final bytes = _extensionBytes(key, 'halfvec');
    if (bytes == null) return null;
    return _set.binary
        ? decodeHalfVectorBinary(bytes)
        : decodeHalfVectorText(bytes);
  }

  /// Cell of a pgvector `sparsevec` column; `null` on SQL NULL. Same
  /// contract as [getVector].
  PgSparseVector? getSparseVector(Object key) {
    final bytes = _extensionBytes(key, 'sparsevec');
    if (bytes == null) return null;
    return _set.binary
        ? decodeSparseVectorBinary(bytes)
        : decodeSparseVectorText(bytes);
  }

  /// The raw bytes of an extension-typed cell, or `null` on SQL NULL.
  /// Throws [ArgumentError] when the column has a built-in type.
  Uint8List? _extensionBytes(Object key, String typeName) {
    final value = this[key];
    final oid = _set.columnOids[_set._resolve(key)];
    if (oid < _firstNormalOid) {
      throw ArgumentError.value(
          key, 'key', 'column has built-in type OID $oid, not $typeName');
    }
    return value as Uint8List?;
  }

  /// Materialises the row as a `Map<String, Object?>` (eager decode of
  /// all columns). Convenient for debugging or returning JSON-friendly
  /// payloads; less efficient than per-column access.
  Map<String, Object?> toMap() {
    return {
      for (var c = 0; c < _set.colCount; c++) _set.columnNames[c]: this[c]
    };
  }

  @override
  String toString() => _set._released
      ? 'PostgresResultRow($_index, released)'
      : toMap().toString();
}
