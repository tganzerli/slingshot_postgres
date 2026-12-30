/// Postgres-backed [UnitOfWork] implementation.
///
/// Pins a single [PooledConnection] for the lifetime of a transaction,
/// issues `COMMIT` / `ROLLBACK` as SQL, and exposes a
/// [PostgresQueryExecutor] over the same connection while the
/// transaction is active. The `BEGIN` is deferred and
/// fused into the first statement of the body to save one round-trip;
/// see [PostgresUnitOfWork.begin].
library;

import 'package:slingshot/slingshot.dart';
import '../decoder/postgres_result_row.dart';
import '../pool/postgres_connection_pool.dart';
import 'batch.dart';
import 'postgres_query_executor.dart';
import 'query_deadline.dart';
import 'savepoint.dart';

/// Postgres-backed [UnitOfWork] over a [PostgresConnectionPool].
///
/// Acquires a single [PooledConnection] on [begin], pins it for the
/// transaction's lifetime, defers `BEGIN` into the first body statement,
/// issues `COMMIT` / `ROLLBACK` as plain SQL, and releases the
/// connection back to the pool on terminal transitions. Most callers
/// should use [withTransaction] instead — it wraps the full lifecycle.
///
/// Example:
/// ```dart
/// final uow = PostgresUnitOfWork(pool);
/// await uow.begin();
/// try {
///   await UserRepository(uow.executor).insert(user);
///   await uow.commit();
/// } finally {
///   await uow.close(); // rolls back if the commit was not reached
/// }
/// ```
class PostgresUnitOfWork
    implements
        UnitOfWork<PostgresQueryExecutorContract>,
        PostgresCommitWith,
        PostgresCommitWithLeading,
        PostgresSavepoints {
  final PostgresConnectionPool _pool;

  PooledConnection? _leased;
  PostgresQueryExecutor? _executor;
  bool _active = false;

  /// Open savepoints, outermost first, and the counter that names them.
  final _savepoints = <String>[];
  int _savepointSeq = 0;

  final Duration? _timeout;

  /// Builds a unit of work over the given pool. The binding is resolved
  /// internally from the pool — consumers no longer need to pass it
  /// explicitly.
  ///
  /// [timeout] is a client-side deadline for each statement, `COMMIT` and
  /// `ROLLBACK` included (for `executeBatch`, `executeMultiRead` and
  /// `commitWith`, for the whole round-trip). Must be positive; `null`, the
  /// default, waits as long as the server takes.
  ///
  /// A statement that runs out of it is cancelled and throws
  /// `QueryTimeoutException`; the connection stays usable and the transaction
  /// is aborted, as after any failed statement, so end it (or wrap the
  /// statement in `savepoint`): a `COMMIT` sent afterwards commits nothing.
  /// One exception: a timeout before the transaction opened (in the session
  /// reset or a `BEGIN` sent on its own) leaves the `BEGIN` pending, and later
  /// statements run in the new transaction. Roll back after a timeout.
  /// When the statement could not be fully sent, or the server does not answer
  /// the cancel within 5 s, the connection is replaced instead and the error is
  /// `ConnectionLostException`. A `COMMIT` that timed out may or may not have
  /// been applied. With a native library older than ABI MINOR 6 the client
  /// cannot tell the state of the transaction: after a timeout, only roll it
  /// back.
  PostgresUnitOfWork(this._pool, {Duration? timeout})
      : _timeout = checkQueryTimeout(timeout);

  @override
  bool get isActive => _active;

  @override
  PostgresQueryExecutorContract get executor {
    final e = _executor;
    if (e == null || !_active) {
      throw TransactionStateError(
          'No active transaction; call begin() before executor.');
    }
    return e;
  }

  @override
  Future<void> begin() async {
    if (_active) {
      throw TransactionStateError(
          'Transaction already active; nested begin() is not supported.');
    }
    final leased = await _pool.acquire();
    // The BEGIN is deferred and fused into the first
    // statement of the body (`BEGIN;<sql>` in one round-trip via the
    // Simple Protocol). On the Extended path it rides the same libpq
    // pipeline as the statement (ABI MINOR 5), or goes standalone with an
    // older library. A body
    // that never executes anything still opens+closes the transaction:
    // commit()/rollback()/close() call execute('COMMIT'|'ROLLBACK'),
    // which the executor fuses with the pending BEGIN. This removes one
    // round-trip per transaction versus the previous eager BEGIN.
    _leased = leased;
    _executor = PostgresQueryExecutor(_pool.binding, leased.raw,
        lease: leased,
        timeout: _timeout,
        deferredBegin: true,
        statementCache: _pool.statementCacheEnabled);
    _active = true;
  }

  @override
  Future<void> commit() async {
    if (!_active) {
      throw TransactionStateError(
          'No active transaction; commit() without begin().');
    }
    if (_executor!.connectionLost) {
      // Nothing to commit over a dead socket, and pretending otherwise
      // would be the one thing this driver must never do: report a
      // commit it cannot have performed.
      final reconnected = _executor!.lostReconnected;
      await _releaseConnection();
      throw ConnectionLostException(sql: 'COMMIT', reconnected: reconnected);
    }
    if (_executor!.rollbackOnly) {
      await close();
      throw TransactionStateError(
          'The transaction was rolled back: a savepoint scope could not be '
          'undone.');
    }
    try {
      (await _executor!.execute('COMMIT')).release();
    } finally {
      await _releaseConnection();
    }
  }

  /// Sends [last] and `COMMIT` in one round-trip and ends the unit of
  /// work. See [PostgresCommitWith.commitWith] for the failure contract.
  @override
  Future<PostgresResultSet> commitWith(PgBatchQuery last,
          {bool binaryResult = false}) =>
      _commitWith(const [], last, binaryResult, 'commitWith');

  /// Sends [leading], [last] and `COMMIT` in one round-trip and ends the
  /// unit of work. See [PostgresCommitWithLeading.commitWithLeading].
  @override
  Future<PostgresResultSet> commitWithLeading(
          List<PgBatchQuery> leading, PgBatchQuery last,
          {bool binaryResult = false}) =>
      _commitWith(leading, last, binaryResult, 'commitWithLeading');

  Future<PostgresResultSet> _commitWith(List<PgBatchQuery> leading,
      PgBatchQuery last, bool binaryResult, String name) async {
    if (!_active) {
      throw TransactionStateError(
          'No active transaction; $name() without begin().');
    }
    if (_executor!.connectionLost) {
      // Same rule as commit(): never report a commit that cannot have
      // happened.
      final reconnected = _executor!.lostReconnected;
      await _releaseConnection();
      throw ConnectionLostException(sql: 'COMMIT', reconnected: reconnected);
    }
    final PostgresResultSet rs;
    try {
      rs = await _executor!.executeThenCommit(last,
          leading: leading, binaryResult: binaryResult);
    } on PostgresCommitFailedException {
      // The server already ended the transaction; nothing to roll back.
      await _releaseConnection();
      rethrow;
    } catch (_) {
      // The statement failed (the COMMIT was skipped) or the batch did not
      // complete: best-effort ROLLBACK, then the connection goes back.
      await close();
      rethrow;
    }
    await _releaseConnection();
    return rs;
  }

  @override
  Future<T> savepoint<T>(Future<T> Function() body) async {
    if (!_active) {
      throw TransactionStateError(
          'No active transaction; savepoint() without begin().');
    }
    final exec = _executor!;
    final name = 'slingshot_sp_${++_savepointSeq}';
    // As the first statement, the deferred BEGIN rides this round-trip.
    (await exec.execute('SAVEPOINT $name')).release();
    _savepoints.add(name);
    final T result;
    try {
      result = await body();
    } catch (_) {
      await _rollbackToSavepoint(exec, name);
      rethrow;
    }
    if (!identical(_executor, exec)) {
      throw TransactionStateError('The transaction ended inside savepoint().');
    }
    if (_savepoints.isEmpty || _savepoints.last != name) {
      await _rollbackToSavepoint(exec, name);
      throw StateError('savepoint() scopes finished out of order');
    }
    try {
      (await exec.execute('RELEASE SAVEPOINT $name')).release();
    } catch (_) {
      await _rollbackToSavepoint(exec, name);
      rethrow;
    }
    _savepoints.removeLast();
    return result;
  }

  /// Undoes the savepoint [name]. Never throws: the caller already has the
  /// error to report. Does nothing when the transaction of [exec] is over.
  /// When the scope cannot be undone alone ([name] is not the innermost one,
  /// or the `ROLLBACK TO` fails), the transaction becomes rollback-only. The
  /// connection stays leased: a statement of another scope may be in flight.
  Future<void> _rollbackToSavepoint(
      PostgresQueryExecutor exec, String name) async {
    if (!identical(_executor, exec) ||
        exec.connectionLost ||
        exec.rollbackOnly) {
      return;
    }
    if (_savepoints.isEmpty || _savepoints.last != name) {
      exec.markRollbackOnly();
      return;
    }
    _savepoints.removeLast();
    try {
      (await exec
              .execute('ROLLBACK TO SAVEPOINT $name; RELEASE SAVEPOINT $name'))
          .release();
    } catch (_) {
      exec.markRollbackOnly();
    }
  }

  @override
  Future<void> rollback() async {
    if (!_active) {
      throw TransactionStateError(
          'No active transaction; rollback() without begin().');
    }
    if (_executor!.connectionLost) {
      // ABI MINOR 3: skip the wire ROLLBACK. Until 2026-09-11 this line
      // sent `ROLLBACK` over a socket already known to be dead, which
      // could only fail. The server performs the rollback itself when
      // it notices the dropped connection — what the caller needs to
      // know is that nothing was committed, and that is already true.
      final reconnected = _executor!.lostReconnected;
      await _releaseConnection();
      throw ConnectionLostException(sql: 'ROLLBACK', reconnected: reconnected);
    }
    try {
      (await _sendRollback()).release();
    } finally {
      await _releaseConnection();
    }
  }

  @override
  Future<void> close() async {
    if (!_active) return;
    // `close()` is the best-effort path and must not throw. A lost
    // connection just means there is no ROLLBACK worth attempting;
    // previously this swallowed the resulting exception instead, which
    // worked but paid a round-trip to a dead socket to learn what the
    // executor already knew.
    if (!_executor!.connectionLost) {
      try {
        (await _sendRollback()).release();
      } catch (_) {
        // best-effort
      }
    }
    await _releaseConnection();
  }

  Future<PostgresResultSet> _sendRollback() => _executor!.rollbackOnly
      ? _executor!.rollbackMarked()
      : _executor!.execute('ROLLBACK');

  Future<void> _releaseConnection() async {
    final leased = _leased;
    _leased = null;
    _executor = null;
    _active = false;
    _savepoints.clear();
    if (leased != null) {
      await leased.release();
    }
  }
}
