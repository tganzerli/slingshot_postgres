/// Several Extended statements in one round-trip (ABI MINOR 8).
library;

import 'package:slingshot/slingshot.dart' show QueryFailedException;

import '../decoder/postgres_result_row.dart';
import 'param.dart';
import 'postgres_query_failed_exception.dart';

/// One statement of [PostgresBatchExecutor.executeBatch]: the SQL with
/// positional placeholders (`$1`, `$2`, …) and its parameters.
final class PgBatchQuery {
  const PgBatchQuery(this.sql, [this.params = const []]);

  final String sql;
  final List<Param> params;
}

/// Capability: run several independent Extended statements in one network
/// round-trip and get every result set back.
///
/// Implemented by `PostgresQueryExecutor`. It is a separate interface, not a
/// member of `PostgresQueryExecutorContract`, so wrapping executors keep
/// compiling; a wrapper that wants the round-trip saving implements it and
/// forwards. Helpers that take any executor (for example
/// `orbiter_postgres`'s `queryBatch`) check for it and otherwise run the
/// statements one after the other.
abstract interface class PostgresBatchExecutor {
  /// Sends [queries] together (after the transaction's pending BEGIN or
  /// session reset, if any) and returns one result set per query, in order.
  /// The caller releases every returned set.
  ///
  /// The statements must not depend on each other's results. The first one
  /// that fails aborts the rest: a [PgBatchQueryFailedException] (a
  /// `QueryFailedException`) names it by its `index` and SQL, with the
  /// server's message (and its SQLSTATE when the native library sends the
  /// batch; the sequential fallback for older libraries reports what
  /// `execute` reports), and the sets already read are released.
  /// A transaction around the batch stays open (aborted on error) and is the
  /// caller's to end; nothing is rolled back for it.
  ///
  /// With `PoolConfig.statementCacheSize` > 0, each statement goes through
  /// the connection's statement cache. An empty list returns an empty list.
  Future<List<PostgresResultSet>> executeBatch(List<PgBatchQuery> queries,
      {bool binaryResult = false});
}

/// Capability: end a unit of work with its last statement and the `COMMIT`
/// in one network round-trip, getting the statement's rows back.
///
/// Implemented by `PostgresUnitOfWork`. A separate interface, not a member
/// of `UnitOfWork`, so fakes and wrappers of `UnitOfWork` keep compiling
/// (the same pattern as [PostgresBatchExecutor]); code that takes any unit
/// of work checks for it and otherwise runs `execute` and then `commit`.
abstract interface class PostgresCommitWith {
  /// Sends [last] and `COMMIT` together and returns the result set of
  /// [last], which the caller releases. The unit of work is closed on every
  /// exit and its connection goes back to the pool:
  ///
  /// - [last] fails: the transaction is rolled back and its
  ///   `QueryFailedException` propagates. The `COMMIT` never ran: both go
  ///   under a single Sync, so the server skips it.
  /// - `COMMIT` fails (a deferred constraint, a serialization failure):
  ///   [PostgresCommitFailedException]. Nothing was committed.
  /// - the batch does not complete after it was sent (a timeout, a lost
  ///   connection, a missing result): the same exceptions, and the same
  ///   uncertainty about the outcome, as `commit`; the `COMMIT` may or may
  ///   not have run. Unlike `commit`, a best-effort `ROLLBACK` is attempted
  ///   on a connection that is still up (harmless if the `COMMIT` ran: the
  ///   server answers that no transaction is in progress).
  ///
  /// One round-trip needs the native library at ABI MINOR 8 or later; with
  /// an older one the two statements run in series, with the same results.
  Future<PostgresResultSet> commitWith(PgBatchQuery last,
      {bool binaryResult = false});
}

/// Capability: end a unit of work with statements, then its last statement,
/// then the `COMMIT`, all in one network round-trip.
///
/// Implemented by `PostgresUnitOfWork`. The same pattern as
/// [PostgresCommitWith], which is this with no [leading] statements: a
/// separate interface, so fakes and wrappers of `UnitOfWork` keep compiling,
/// and code that takes any unit of work checks for it.
abstract interface class PostgresCommitWithLeading {
  /// Sends [leading], [last] and `COMMIT` together (after the transaction's
  /// pending BEGIN, if any) and returns the result set of [last], which the
  /// caller releases. The result sets of [leading] are released here.
  ///
  /// The failure contract is the one of [PostgresCommitWith.commitWith],
  /// with one addition: when a statement fails, the error is a
  /// [PgBatchQueryFailedException] whose `index` names it — `0` to
  /// `leading.length - 1` for a leading statement, `leading.length` for
  /// [last] — so the caller can tell a failed setup statement from a failed
  /// [last]. The statements after a failed one, and the `COMMIT`, never ran.
  /// A batch the library could not send, or one that came back short, is
  /// still a plain `QueryFailedException` with no index: no single
  /// statement is to blame.
  Future<PostgresResultSet> commitWithLeading(
      List<PgBatchQuery> leading, PgBatchQuery last,
      {bool binaryResult = false});
}

/// A statement of a batch failed: [index] is its position in the list the
/// caller sent. Thrown by [PostgresBatchExecutor.executeBatch] and
/// [PostgresCommitWithLeading.commitWithLeading] when the server rejects a
/// statement; a [PostgresQueryFailedException] like any other, with the position
/// added, so code that catches [QueryFailedException] is unaffected. A batch
/// that could not be sent, or came back short, stays a plain
/// [QueryFailedException].
final class PgBatchQueryFailedException extends PostgresQueryFailedException {
  /// The failure of the statement at [index] of the batch.
  PgBatchQueryFailedException(this.index, super.sql, super.serverMessage,
      {super.sqlState, super.constraintName, super.code});

  /// Position of the failed statement in the batch, from 0.
  final int index;
}

/// The `COMMIT` sent by [PostgresCommitWith.commitWith] failed. The server
/// ended the transaction without committing it, and the unit of work is
/// closed.
final class PostgresCommitFailedException implements Exception {
  /// Wraps the server's error for the `COMMIT`.
  const PostgresCommitFailedException(this.cause, this.causeStackTrace);

  /// The error of the `COMMIT`, with the server message and SQLSTATE.
  final QueryFailedException cause;

  /// Stack trace of [cause].
  final StackTrace causeStackTrace;

  @override
  String toString() => 'PostgresCommitFailedException(${cause.serverMessage})';
}
