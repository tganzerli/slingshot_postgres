/// The pgvector `sparsevec` value type.
library;

import 'dart:typed_data';

/// A pgvector `sparsevec`: a vector of [dimensions] elements of which only
/// the nonzero ones are stored, [values] at [indices].
///
/// Indices are 0-based, as in a Dart list; the type's text form
/// (`{1:1.5,3:2}/5`) is 1-based, and the codec converts. Send it with
/// `Param.sparsevec`, read it with `row.getSparseVector`.
final class PgSparseVector {
  /// Largest dimension pgvector accepts.
  static const int maxDimensions = 1000000000;

  /// Most nonzero elements pgvector accepts.
  static const int maxNonZero = 16000;

  /// Total number of elements.
  final int dimensions;

  /// Positions of the nonzero elements, 0-based and strictly ascending.
  final Int32List indices;

  /// The nonzero elements, one per entry of [indices].
  final Float32List values;

  /// [indices] and [values] are copied, so changing the lists afterwards
  /// does not change this value.
  ///
  /// Throws [ArgumentError] when [dimensions] is outside 1 to
  /// [maxDimensions], when [indices] and [values] differ in length or hold
  /// more than [maxNonZero] entries, when an index is outside
  /// `[0, dimensions)` or not strictly ascending, or when a value is zero
  /// or not finite.
  PgSparseVector(this.dimensions, Int32List indices, Float32List values)
      : indices = Int32List.fromList(indices),
        values = Float32List.fromList(values) {
    if (dimensions < 1 || dimensions > maxDimensions) {
      throw ArgumentError.value(
          dimensions, 'dimensions', 'must be between 1 and $maxDimensions');
    }
    if (indices.length != values.length) {
      throw ArgumentError('indices and values differ in length '
          '(${indices.length} and ${values.length})');
    }
    if (indices.length > maxNonZero) {
      throw ArgumentError.value(
          indices.length, 'indices.length', 'must be at most $maxNonZero');
    }
    for (var i = 0; i < indices.length; i++) {
      final index = indices[i];
      if (index < 0 || index >= dimensions) {
        throw ArgumentError.value(
            index, 'indices[$i]', 'must be in [0, $dimensions)');
      }
      if (i > 0 && index <= indices[i - 1]) {
        throw ArgumentError.value(
            index, 'indices[$i]', 'must be greater than ${indices[i - 1]}');
      }
      final v = values[i];
      if (v == 0 || !v.isFinite) {
        throw ArgumentError.value(
            v, 'values[$i]', 'must be nonzero and finite');
      }
    }
  }

  /// From a map of 0-based index to value. Zero values are dropped; values
  /// are narrowed to float4. Throws as the main constructor does.
  factory PgSparseVector.fromMap(int dimensions, Map<int, double> entries) {
    final keys = entries.keys.where((k) => entries[k] != 0).toList()..sort();
    final indices = Int32List(keys.length);
    final values = Float32List(keys.length);
    for (var i = 0; i < keys.length; i++) {
      indices[i] = keys[i];
      values[i] = entries[keys[i]]!;
    }
    return PgSparseVector(dimensions, indices, values);
  }

  /// The dense form: [dimensions] elements, zero where nothing is stored.
  /// Allocates 4 bytes per dimension, up to 4 GB at [maxDimensions].
  Float32List toList() {
    final out = Float32List(dimensions);
    for (var i = 0; i < indices.length; i++) {
      out[indices[i]] = values[i];
    }
    return out;
  }

  @override
  bool operator ==(Object other) {
    if (other is! PgSparseVector ||
        other.dimensions != dimensions ||
        other.indices.length != indices.length) {
      return false;
    }
    for (var i = 0; i < indices.length; i++) {
      if (other.indices[i] != indices[i] || other.values[i] != values[i]) {
        return false;
      }
    }
    return true;
  }

  @override
  int get hashCode =>
      Object.hash(dimensions, Object.hashAll(indices), Object.hashAll(values));

  @override
  String toString() {
    final parts = [
      for (var i = 0; i < indices.length; i++) '${indices[i]}: ${values[i]}'
    ];
    return 'PgSparseVector($dimensions, {${parts.join(', ')}})';
  }
}
