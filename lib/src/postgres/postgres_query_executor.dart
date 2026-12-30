/// The Postgres executor contract and its libpq-backed implementation.
///
/// Sends one SQL statement, waits for the Native Port notification,
/// decodes the first [PGresult] into a [PostgresResultSet], and drains any
/// additional results libpq queued (avoids "another command in
/// progress" on connection reuse — same fix as `worker.dart`).
library;

import 'dart:async';
import 'dart:ffi' as ffi;
import 'dart:isolate';

import 'package:slingshot/slingshot.dart';
import 'package:ffi/ffi.dart';
import 'package:meta/meta.dart';

import '../bindings/postgres_binding.dart';
import '../decoder/postgres_result_row.dart';
import '../internal/refuse_nul.dart';
import '../native/postgres_native_pool.dart' show WorkerPortCode;
import '../pool/postgres_connection_pool.dart' show PooledConnection;
import 'batch.dart';
import 'param.dart';
import 'postgres_query_failed_exception.dart';
import 'query_phase_diagnostics.dart';
import 'session_reset.dart';

/// Executes SQL against an underlying Postgres connection and returns the
/// decoded [PostgresResultSet]. Implementations are expected to be bound to a
/// single connection for the duration of a transaction.
///
/// Lives here, not in `domain/`, because the signature is Postgres-shaped:
/// [Param] and [binaryResult] describe the Extended Query Protocol, which
/// no other driver in this repository speaks. The contract shared across
/// drivers is the transaction lifecycle (`UnitOfWork`), not the query.
abstract interface class PostgresQueryExecutorContract {
  /// Executes [sql]. Returns the decoded result set (empty for statements
  /// like `BEGIN` / `COMMIT` that produce no rows).
  ///
  /// When [params] is empty (default) the simple query protocol is used —
  /// same low-overhead path as before ABI MINOR 1. When [params] is
  /// non-empty, the Extended Query Protocol (libpq `PQsendQueryParams`)
  /// is used: values travel separately from the SQL text, so SQL
  /// injection through bound parameters is structurally impossible.
  /// Use `$1`, `$2`, … placeholders in [sql].
  ///
  /// [binaryResult] requests rows in binary wire format (4-byte BE ints,
  /// IEEE 754 BE floats, etc.) — typically ~20% fewer bytes on wire and
  /// no text→typed conversion. Only honored when the Extended Protocol
  /// is used (`params.isEmpty == false`, or pass an explicit empty list
  /// alongside `binaryResult: true` to force the extended path).
  ///
  /// Throws [QueryFailedException] if libpq refuses to send the query or
  /// the connection enters an error state during dispatch, and
  /// [ArgumentError], before sending anything, if [sql] has a NUL character.
  Future<PostgresResultSet> execute(
    String sql, {
    List<Param> params,
    bool binaryResult,
  });
}

/// libpq's `PG_DIAG_CONSTRAINT_NAME` field code.
const int _pgDiagConstraintName = 0x6e; // 'n'

class PostgresQueryExecutor
    implements PostgresQueryExecutorContract, PostgresBatchExecutor {
  final PostgresBinding _binding;
  final ffi.Pointer<ffi.Void> _conn;
  final Duration? _timeout;

  /// [_timeout] as the native submit takes it: 0 is no deadline, so a
  /// positive fraction of a millisecond rounds up.
  int get _timeoutMs {
    final t = _timeout;
    if (t == null || t <= Duration.zero) return 0;
    return (t.inMicroseconds / Duration.microsecondsPerMillisecond).ceil();
  }

  /// Single decision point for every worker port code (ABI MINOR 3).
  ///
  /// Returns normally **only** for [WorkerPortCode.ok]; every other
  /// value throws. That is the whole point.
  ///
  /// Before this existed, the five call sites all read
  /// `if (portCode == 2) { throw } ` and then fell straight through to
  /// `_drainResults`, with no `else` and no default — so **any** code
  /// other than 2 was treated as success. A `.dylib` newer than this
  /// package posting a code it had never heard of would have made Dart
  /// drain results off a dead connection, in silence. The ABI MINOR
  /// bump does not protect that direction: the shared policy accepts
  /// `linked MINOR >= expected MINOR` without a word
  /// (`slingshot/lib/src/native/abi_check_protocol.dart`).
  /// The guard has to be code, not version.
  ///
  /// The old sites also force-unwrapped `_timeout!` on the abort path,
  /// which produced a `TypeError` instead of a domain exception
  /// whenever no timeout was configured — the default.
  void _checkPortCode(int portCode, String sql, String abortedDetail) {
    if (portCode == WorkerPortCode.ok) return;

    if (portCode == WorkerPortCode.connLost) {
      // The worker tries to reconnect before it posts the code, and libpq
      // answers `unknown` for any connection that is not up. A library older
      // than ABI MINOR 6 cannot tell, and `reconnected` stays false.
      final status = _binding.poolConnTransactionStatus?.call(_conn);
      throw _lost = ConnectionLostException(
        sql: sql,
        reconnected: status != null && status != PgTransactionStatus.unknown,
      );
    }

    if (portCode == WorkerPortCode.aborted) {
      final t = _timeout;
      if (t != null) throw QueryTimeoutException(sql, t);
      throw QueryFailedException(sql, abortedDetail);
    }

    // Unknown code: fail loudly rather than drain a connection whose
    // state this package cannot reason about.
    throw QueryFailedException(
      sql,
      'native worker posted unknown port code $portCode; this Dart package '
      'understands 1 (ok), 2 (aborted) and 3 (connection lost). The linked '
      'native library is newer than the package — rebuild it from the '
      'package root (cmake -S native -B native/build && '
      'cmake --build native/build) or update the package',
    );
  }

  /// Set once a [ConnectionLostException] has been raised on this
  /// executor. Read by [PostgresUnitOfWork] so a poisoned transaction
  /// stops trying to speak to a socket that is gone.
  ///
  /// Also terminal for the executor itself: every later dispatch raises
  /// [ConnectionLostException] without reaching the worker. The worker
  /// reconnects the slot while classifying the failure and the slot stays
  /// leased, so without this a later statement would run on the fresh
  /// session in autocommit, outside the transaction it was written for,
  /// and be committed at once. The reconnected slot serves the next lease,
  /// through a new executor. The refusal rethrows the original exception,
  /// so its message names the statement that was actually lost, not the
  /// one refused.
  bool get connectionLost => _lost != null;
  ConnectionLostException? _lost;

  /// What the loss reported as [ConnectionLostException.reconnected], for the
  /// exceptions a unit of work raises after it.
  @internal
  bool get lostReconnected => _lost?.reconnected ?? false;

  /// Set when the transaction may only be rolled back (a savepoint scope
  /// could not be undone): every later dispatch is refused, so nothing more
  /// is written and nothing can be committed.
  bool get rollbackOnly => _rollbackOnly;
  bool _rollbackOnly = false;

  @internal
  void markRollbackOnly() => _rollbackOnly = true;

  /// The `ROLLBACK` of a transaction marked [rollbackOnly].
  @internal
  Future<PostgresResultSet> rollbackMarked() async {
    final lease = _lease;
    return lease == null
        ? _executeSimple('ROLLBACK')
        : lease.run('ROLLBACK', () => _executeSimple('ROLLBACK'));
  }

  void _refuseIfLost() {
    if (_rollbackOnly) {
      throw TransactionStateError('The transaction can only be rolled back.');
    }
    final lost = _lost;
    if (lost != null) throw lost;
  }

  /// Optional per-query phase sink. When null (the default and only
  /// production path), no `Stopwatch` is allocated and the hot path pays
  /// nothing but a field read + null-check. Wired only by the
  /// benchmark harness.
  final QueryPhaseSink? _phaseSink;

  /// When true, the next dispatch fuses a `BEGIN;`
  /// prefix into the transaction's first statement, saving the dedicated
  /// BEGIN round-trip. Armed by `PostgresUnitOfWork.begin()` through the
  /// [deferredBegin] constructor flag and consumed exactly once — on the
  /// first `execute`/`executeMultiRead`/`executePipeline` call. On the
  /// Extended path (params/binary) it rides the same pipeline as the
  /// statement (ABI MINOR 5, [_executeExtended] with a prefix); with a
  /// library older than MINOR 5 it degrades to a standalone BEGIN.
  bool _pendingBegin;

  /// Forces the pre-MINOR-5 standalone BEGIN on the Extended path even
  /// when the linked library offers the fused submit. Tests only: it
  /// exercises the fallback taken with an older library.
  @visibleForTesting
  static bool debugForceStandaloneBegin = false;

  /// Deferred pool session reset (2026-10-10): whether this executor
  /// still has to look up the connection in [DeferredSessionReset]. The
  /// lookup happens on the first dispatch, not at construction, so an
  /// executor that never sends anything leaves the reset pending for the
  /// next one. `false` from the start for the pool's own executors
  /// ([applyDeferredReset]): a reset fused into the release-time
  /// `ROLLBACK` would commit the borrower's open transaction.
  bool _resetUnchecked;

  /// Forces the standalone reset on the Extended path even when the
  /// linked library offers the N-prefix submit (ABI MINOR 6). Tests only:
  /// it exercises the fallback taken with an older library.
  @visibleForTesting
  static bool debugForceStandaloneReset = false;

  /// Forces the sequential fallback of [executeBatch] even when the linked
  /// library offers `pool_submit_batch` (ABI MINOR 8). Tests only: it
  /// exercises the path taken with an older library.
  @visibleForTesting
  static bool debugForceSequentialBatch = false;

  /// Number of native submits awaited by every executor of this isolate:
  /// one per network round-trip the driver starts. Tests only: they reset
  /// it and read the difference, to prove how many round-trips an
  /// operation costs (`commitWith` costs one).
  @visibleForTesting
  static int debugNativeSubmits = 0;

  static Future<int> _awaitNative(ReceivePort port) {
    debugNativeSubmits++;
    return port.first.then((code) => code as int);
  }

  /// Whether this executor's statements go through the connection's cache
  /// of prepared statements: the Extended path via
  /// `pool_submit_query_cached` (ABI MINOR 7) and [executeBatch] via the
  /// `cached` flag of `pool_submit_batch` (ABI MINOR 8). Set from
  /// `PoolConfig.statementCacheSize` by the executors that serve a
  /// borrower; the pool's own reset executors leave it off. Ignored on the
  /// Extended path when the linked library predates MINOR 7 (the pool
  /// refuses to start in that case, so only a hand-built executor can hit
  /// it).
  final bool _statementCache;

  /// The borrow this executor serves; `null` for the pool's own executors,
  /// which run during the release itself.
  final PooledConnection? _lease;

  Future<T> _use<T>(String sql, Future<T> Function() op) async {
    _refuseIfLost();
    final lease = _lease;
    return lease == null ? op() : lease.run(sql, op);
  }

  PostgresQueryExecutor(this._binding, this._conn,
      {PooledConnection? lease,
      Duration? timeout,
      QueryPhaseSink? phaseSink,
      bool deferredBegin = false,
      bool applyDeferredReset = true,
      bool statementCache = false})
      : _lease = lease,
        _timeout = timeout,
        _phaseSink = phaseSink,
        _pendingBegin = deferredBegin,
        _resetUnchecked = applyDeferredReset,
        _statementCache = statementCache;

  /// Takes the connection's pending session reset, once per executor.
  bool _takeReset() {
    if (!_resetUnchecked) return false;
    _resetUnchecked = false;
    final reset = DeferredSessionReset.take(_conn);
    if (reset == null) return false;
    _reset = reset;
    return true;
  }

  /// Puts back the reset and the deferred BEGIN of a request that never
  /// reached the server: marshalling threw, or the native submit refused it
  /// (it refuses before taking the slot). Without this the statements that
  /// follow would run in autocommit, or on the previous borrower's session.
  void _restorePrefix({required bool reset, required bool begin}) {
    if (begin) _pendingBegin = true;
    if (reset) {
      DeferredSessionReset.mark(_conn,
          preservePrepared:
              identical(_reset, DeferredSessionReset.preservingPrepared));
      _resetUnchecked = true;
    }
  }

  /// The reset taken by [_takeReset]: the full one, or the one that keeps
  /// prepared statements (`PoolConfig.preservePreparedStatements`).
  ResetStatements _reset = DeferredSessionReset.full;

  /// The prefix of [_reset]. Read only once [_takeReset] returned true.
  List<String> get _resetPrefix => _reset.prefix;

  /// Runs the reset in a round-trip of its own: the fallback for paths
  /// that cannot carry it as a prefix. A failure is swallowed, as the
  /// release-time reset does (`PostgresConnectionPool._resetSession`).
  Future<void> _standaloneReset() async {
    try {
      (await _executeSimple(_reset.standalone)).release();
    } on QueryTimeoutException {
      // Not done: the statement that follows must not run on the previous
      // borrower's session.
      await _rollbackOpen();
      _restorePrefix(reset: true, begin: false);
      rethrow;
    } on QueryFailedException {
      // Best effort, like the reset on release. The reset that keeps
      // prepared statements runs inside its own BEGIN, so a failure there
      // leaves an aborted transaction behind: end it, or the caller's
      // statement fails with 25P02.
      await _rollbackOpen();
    }
  }

  /// Rolls back whatever transaction the connection is in, best effort.
  Future<void> _rollbackOpen() async {
    final status = _binding.poolConnTransactionStatus?.call(_conn);
    if (status != PgTransactionStatus.inTransaction &&
        status != PgTransactionStatus.inError) {
      return;
    }
    try {
      (await _executeSimple('ROLLBACK')).release();
    } on QueryFailedException {
      // Nothing more to do; the slot is the pool's to recycle.
    } on QueryTimeoutException {
      // The release rolls back without a deadline.
    }
  }

  /// Leaves a dispatch that ran out of time, on a session that survived it,
  /// as a failed statement would: an open transaction aborted, and the
  /// prefixes that did not run still pending.
  ///
  /// A deadline can cancel the request during the reset or the `BEGIN`: left
  /// as taken, the next statement would run in autocommit, or on the previous
  /// borrower's session. And a cancel that reaches the server ahead of the
  /// request cancels nothing: the statement runs, inside a transaction that
  /// would still commit it.
  Future<void> _settleAborted(int portCode,
      {bool reset = false, bool begin = false}) async {
    if (portCode != WorkerPortCode.aborted) return;
    var status = _binding.poolConnTransactionStatus?.call(_conn);
    if (status == PgTransactionStatus.inTransaction) {
      await _abortTransaction();
      status = PgTransactionStatus.inError;
    }
    // What the caller of a BEGIN expects after a failed statement: it stays,
    // to be rolled back. Were it the reset's own, the release marks the
    // connection for the reset again. A dispatch without [begin] leaves a
    // BEGIN still to be sent alone: the failed block is not the caller's.
    if (begin && status == PgTransactionStatus.inError) {
      _pendingBegin = false;
      return;
    }
    if (reset) {
      // There is no telling whether the reset committed. Running it again is
      // harmless, and nothing of the borrower's is open before it: this was
      // its first dispatch.
      await _rollbackOpen();
      _restorePrefix(reset: true, begin: begin);
    } else if (begin && status == PgTransactionStatus.idle) {
      _pendingBegin = true;
    }
  }

  /// Puts the open transaction in the failed state, with a statement that the
  /// server rejects and that says why in its log. Cancelled or not, it fails.
  Future<void> _abortTransaction() async {
    try {
      (await _executeSimple(
              "SELECT 'slingshot: query timeout, transaction aborted'::int"))
          .release();
    } on QueryFailedException {
      // Expected.
    } on QueryTimeoutException {
      // Its own deadline: the session still ran it, or was given up.
    }
  }

  /// Recovers from a failed statement inside the fused reset prefix. The
  /// statements after it never ran (the user's included) and the explicit
  /// `BEGIN` of the prefix left the connection in a failed transaction:
  /// roll back, reset standalone, and let the caller re-dispatch.
  Future<void> _recoverFailedReset() async {
    try {
      (await _executeSimple('ROLLBACK')).release();
    } on QueryFailedException {
      // Nothing open after all; the standalone reset still runs.
    } on QueryTimeoutException {
      _restorePrefix(reset: true, begin: false);
      rethrow;
    }
    await _standaloneReset();
  }

  @override
  Future<PostgresResultSet> execute(
    String sql, {
    List<Param> params = const [],
    bool binaryResult = false,
  }) =>
      _use(sql, () => _execute(sql, params, binaryResult));

  /// Body of [execute], for calls made from within another operation.
  Future<PostgresResultSet> _execute(
      String sql, List<Param> params, bool binaryResult) async {
    _refuseIfLost();
    refuseNul(sql, 'SQL text');
    final reset = _takeReset();
    // Fast path: zero params + text result → Simple Query Protocol
    // (no marshalling, no PQexecParams overhead). Identical to the
    // pre-ABI-MINOR-1 behaviour for backward compatibility.
    // A multi-statement [sql] runs here as one implicit transaction when
    // no BEGIN is open; an error in any statement throws, and on success
    // the first statement's result is the one returned.
    if (params.isEmpty && !binaryResult) {
      if (reset || _pendingBegin) {
        final begin = _pendingBegin;
        _pendingBegin = false;
        return _executeFusedSimple(sql, reset: reset, begin: begin);
      }
      return _executeSimple(sql);
    }
    // The deferred session reset rides the Extended statement as N
    // pipeline prefixes (ABI MINOR 6); an older library sends it first.
    if (reset) {
      if (_binding.poolSubmitQueryParamsPrefixedN == null ||
          debugForceStandaloneReset) {
        await _standaloneReset();
      } else {
        final begin = _pendingBegin;
        _pendingBegin = false;
        return _executeExtended(sql, params, binaryResult,
            reset: true, begin: begin);
      }
    }
    // The Extended path can't carry a multi-statement `BEGIN;` prefix.
    // ABI MINOR 5 sends the deferred BEGIN in the same pipeline instead;
    // an older library falls back to a standalone (Simple) BEGIN first —
    // one round-trip more, same semantics.
    if (_pendingBegin) {
      _pendingBegin = false;
      if (_binding.poolSubmitQueryParamsPrefixed == null ||
          debugForceStandaloneBegin) {
        return _beginThenExtended(sql, params, binaryResult);
      }
      return _executeExtended(sql, params, binaryResult, begin: true);
    }
    return _executeExtended(sql, params, binaryResult);
  }

  /// Sends the deferred `BEGIN` on its own. It stays pending when it fails,
  /// unless it ran after all and the transaction it opened was aborted.
  Future<void> _sendBegin() async {
    try {
      (await _executeSimple('BEGIN')).release();
      _pendingBegin = false;
    } catch (_) {
      _pendingBegin = _binding.poolConnTransactionStatus?.call(_conn) !=
          PgTransactionStatus.inError;
      rethrow;
    }
  }

  Future<PostgresResultSet> _beginThenExtended(
      String sql, List<Param> params, bool binaryResult) async {
    await _sendBegin();
    return _executeExtended(sql, params, binaryResult);
  }

  /// Dispatches `BEGIN; <sql>` as a single Simple-Protocol
  /// multi-statement, reusing the ABI MINOR 2 `pool_submit_multi_read`
  /// primitive (no new ABI). The head PGresult is the BEGIN's —
  /// validated (`COMMAND_OK`) and discarded; the first statement's
  /// result then flows through the standard [_drainResults] path, which
  /// already surfaces a real server error message and drains the
  /// connection clean. Saves one round-trip per transaction.
  ///
  /// With a pending session reset ([reset]), the reset prefix
  /// ([ResetStatements.prefix]) goes first in the same string.
  Future<PostgresResultSet> _executeFusedSimple(String sql,
      {required bool reset, required bool begin}) async {
    final parts = [
      if (reset) ..._resetPrefix,
      if (begin) 'BEGIN',
      sql,
    ];
    final native = malloc<ffi.Pointer<Utf8>>(parts.length);
    final allocated = <ffi.Pointer<Utf8>>[];
    final port = ReceivePort();
    final timeoutMs = _timeoutMs;
    int portCode;
    var submitted = false;
    try {
      for (var i = 0; i < parts.length; i++) {
        final p = parts[i].toNativeUtf8();
        allocated.add(p);
        native[i] = p;
      }
      final status = _binding.poolSubmitMultiRead(
          _conn, native, parts.length, port.sendPort.nativePort, timeoutMs);
      if (status != 1) {
        throw QueryFailedException(
            sql, 'libpq refused to send query (fused prefix)');
      }
      submitted = true;
      portCode = await _awaitNative(port);
    } catch (_) {
      if (!submitted) _restorePrefix(reset: reset, begin: begin);
      rethrow;
    } finally {
      for (final p in allocated) {
        malloc.free(p);
      }
      malloc.free(native);
      port.close();
    }
    await _settleAborted(portCode, reset: reset, begin: begin);
    _checkPortCode(
        portCode, sql, 'fused prefix aborted (connection error or shutdown)');
    if (!_consumePrefixResults(reset: reset, begin: begin)) {
      _pendingBegin = begin;
      await _recoverFailedReset();
      return _execute(sql, const [], false);
    }
    // Next result is the first statement's — reuse the head-decode +
    // drain path (handles error-with-message + connection cleanup).
    return _drainResults(sql, binary: false);
  }

  /// Pulls and validates the results of a fused prefix: the session
  /// reset's ([reset]), then the deferred BEGIN's ([begin]). Returns
  /// `false` when a reset statement failed — the rest of the chain is
  /// drained and the caller recovers and re-dispatches; a failed BEGIN
  /// throws, as before.
  bool _consumePrefixResults({required bool reset, required bool begin}) {
    if (reset) {
      for (var i = 0; i < _resetPrefix.length; i++) {
        final r = _binding.pollResult(_conn);
        if (r == ffi.nullptr) {
          // The Simple protocol stops at the first error; a short chain
          // without one would be a protocol surprise — treat it alike.
          return false;
        }
        final st = _binding.getResultStatus(r);
        _binding.clearResult(r);
        if (PgExecStatus.isError(st)) {
          _drainRemaining();
          return false;
        }
      }
    }
    if (begin) _consumeFusedBeginResult();
    return true;
  }

  /// Pulls and validates the leading BEGIN [PGresult] of a fused
  /// dispatch. A BEGIN error (rare — `begin()` guards against nesting)
  /// is surfaced with the real server message after draining the chain.
  void _consumeFusedBeginResult() {
    final beginR = _binding.pollResult(_conn);
    if (beginR == ffi.nullptr) return;
    final st = _binding.getResultStatus(beginR);
    if (PgExecStatus.isError(st)) {
      final error = _serverError(beginR, 'BEGIN');
      _binding.clearResult(beginR);
      _drainRemaining();
      throw error;
    }
    _binding.clearResult(beginR);
  }

  Future<PostgresResultSet> _executeSimple(String sql) async {
    final sink = _phaseSink;
    final sw = sink == null ? null : (Stopwatch()..start());
    final port = ReceivePort();
    final sqlPtr = sql.toNativeUtf8();
    final timeoutMs = _timeoutMs;
    int portCode;
    var submitUs = 0, waitUs = 0;
    try {
      final status = _binding.poolSubmitQuery(
          _conn, sqlPtr, port.sendPort.nativePort, timeoutMs);
      if (status != 1) {
        throw QueryFailedException(sql, 'libpq refused to send query');
      }
      if (sw != null) {
        submitUs = sw.elapsedMicroseconds;
        sw.reset();
      }
      portCode = await _awaitNative(port);
      if (sw != null) {
        waitUs = sw.elapsedMicroseconds;
        sw.reset();
      }
    } finally {
      malloc.free(sqlPtr);
      port.close();
    }
    await _settleAborted(portCode);
    _checkPortCode(portCode, sql, 'query aborted (dispatch error or shutdown)');
    // `sw` keeps running through _drainResults → elapsed == decode phase.
    final rs = _drainResults(sql, binary: false);
    if (sink != null) {
      emitQueryPhases(
          sink,
          QueryPhases(
            submitUs: submitUs,
            waitUs: waitUs,
            decodeUs: sw!.elapsedMicroseconds,
            rowCount: rs.rowCount,
            colCount: rs.colCount,
          ));
    }
    return rs;
  }

  /// Extended Query Protocol path (ABI MINOR 1, 2026-05-23).
  /// Sends [sql] with bound [params] via `pool_submit_query_params`.
  /// The native side dup-copies every buffer before returning, so we
  /// release the marshalled FFI memory immediately after dispatch.
  ///
  /// ABI MINOR 5: with [begin] (the deferred `BEGIN`), dispatches via
  /// `pool_submit_query_params_prefixed` — prefix and statement in one
  /// round-trip. The prefix's result heads the chain and is validated by
  /// [_consumeFusedBeginResult]; a failed prefix throws there and the
  /// statement (skipped server-side) never ran.
  ///
  /// ABI MINOR 6: with [reset], the session reset prefix
  /// ([ResetStatements.prefix], then `BEGIN` if [begin]) goes as N
  /// prefixes via `pool_submit_query_params_prefixed_n`.
  ///
  /// ABI MINOR 7: with [_statementCache], every case above goes through
  /// `pool_submit_query_cached` instead, the prefixes (reset, `BEGIN`)
  /// riding the same pipeline as the cached statement. A failure then
  /// carries its SQLSTATE in the message. Since MINOR 8 the native side
  /// runs that call as a one-statement batch, the same machinery as
  /// [executeBatch]; with the cache capacity at 0 and nothing left to
  /// close it falls back to the uncached paths.
  Future<PostgresResultSet> _executeExtended(
      String sql, List<Param> params, bool binaryResult,
      {bool reset = false, bool begin = false}) async {
    final sink = _phaseSink;
    final sw = sink == null ? null : (Stopwatch()..start());
    final cached = _statementCache ? _binding.poolSubmitQueryCached : null;
    final port = ReceivePort();
    final sqlPtr = sql.toNativeUtf8();
    final prefixPtr =
        cached == null && begin && !reset ? 'BEGIN'.toNativeUtf8() : null;
    final prefixes = reset || (cached != null && begin)
        ? [if (reset) ..._resetPrefix, if (begin) 'BEGIN']
        : const <String>[];
    final prefixVec =
        prefixes.isNotEmpty ? malloc<ffi.Pointer<Utf8>>(prefixes.length) : null;
    final prefixAllocated = <ffi.Pointer<Utf8>>[];
    // `marshalled` is assigned inside the try so a throw from
    // `marshalParams` (e.g. range-check on Param.int2) still hits
    // the finally that releases sqlPtr + port without dereferencing
    // an uninitialised handle.
    MarshalledParams? marshalled;
    final timeoutMs = _timeoutMs;
    int portCode;
    var submitted = false;
    var submitUs = 0, waitUs = 0;
    try {
      marshalled = marshalParams(params);
      if (prefixVec != null) {
        for (var i = 0; i < prefixes.length; i++) {
          final p = prefixes[i].toNativeUtf8();
          prefixAllocated.add(p);
          prefixVec[i] = p;
        }
      }
      final status = cached != null
          ? cached(
              _conn,
              prefixVec ?? ffi.nullptr,
              prefixes.length,
              sqlPtr,
              marshalled.count,
              marshalled.types,
              marshalled.values,
              marshalled.lengths,
              marshalled.formats,
              binaryResult ? 1 : 0,
              port.sendPort.nativePort,
              timeoutMs,
            )
          : prefixVec != null
              ? _binding.poolSubmitQueryParamsPrefixedN!(
                  _conn,
                  prefixVec,
                  prefixes.length,
                  sqlPtr,
                  marshalled.count,
                  marshalled.types,
                  marshalled.values,
                  marshalled.lengths,
                  marshalled.formats,
                  binaryResult ? 1 : 0,
                  port.sendPort.nativePort,
                  timeoutMs,
                )
              : prefixPtr == null
                  ? _binding.poolSubmitQueryParams(
                      _conn,
                      sqlPtr,
                      marshalled.count,
                      marshalled.types,
                      marshalled.values,
                      marshalled.lengths,
                      marshalled.formats,
                      binaryResult ? 1 : 0,
                      port.sendPort.nativePort,
                      timeoutMs,
                    )
                  : _binding.poolSubmitQueryParamsPrefixed!(
                      _conn,
                      prefixPtr,
                      sqlPtr,
                      marshalled.count,
                      marshalled.types,
                      marshalled.values,
                      marshalled.lengths,
                      marshalled.formats,
                      binaryResult ? 1 : 0,
                      port.sendPort.nativePort,
                      timeoutMs,
                    );
      if (status != 1) {
        throw QueryFailedException(sql, 'libpq refused to send query (params)');
      }
      submitted = true;
      if (sw != null) {
        // Extended-path submit also covers `marshalParams`.
        submitUs = sw.elapsedMicroseconds;
        sw.reset();
      }
      portCode = await _awaitNative(port);
      if (sw != null) {
        waitUs = sw.elapsedMicroseconds;
        sw.reset();
      }
    } catch (_) {
      if (!submitted) _restorePrefix(reset: reset, begin: begin);
      rethrow;
    } finally {
      // The C side dup-copied, so these buffers were never needed past
      // dispatch. They are freed here, once dispatch returned and, on
      // success, the worker has replied.
      malloc.free(sqlPtr);
      if (prefixPtr != null) malloc.free(prefixPtr);
      for (final p in prefixAllocated) {
        malloc.free(p);
      }
      if (prefixVec != null) malloc.free(prefixVec);
      if (marshalled != null) freeMarshalledParams(marshalled);
      port.close();
    }
    await _settleAborted(portCode, reset: reset, begin: begin);
    _checkPortCode(portCode, sql,
        'parameterised query aborted (dispatch error or shutdown)');
    if ((reset || begin) &&
        !_consumePrefixResults(reset: reset, begin: begin)) {
      _pendingBegin = begin;
      await _recoverFailedReset();
      return _execute(sql, params, binaryResult);
    }
    final rs =
        _drainResults(sql, binary: binaryResult, withSqlstate: cached != null);
    if (sink != null) {
      emitQueryPhases(
          sink,
          QueryPhases(
            submitUs: submitUs,
            waitUs: waitUs,
            decodeUs: sw!.elapsedMicroseconds,
            rowCount: rs.rowCount,
            colCount: rs.colCount,
          ));
    }
    return rs;
  }

  /// Pulls the head [PGresult] off the conn, builds a [PostgresResultSet] from
  /// it, and drains any trailing results (multi-statement queries) to
  /// keep the conn idle for the next dispatch. Mirrors the worker
  /// loop's drain-or-leak pattern.
  ///
  /// Nothing here waits on the server: the worker drained every result
  /// before it notified, so [_drainTrailing] only dequeues (`native_pool.h`,
  /// `pool_submit_query`). Until 2026-11-04 the simple path notified on the
  /// first result and this drain blocked the isolate in `PQgetResult`,
  /// outside the timeout; the uncached parameterised path did the same until
  /// 2026-12-09, and a `COPY` on it reached the decoder as a result.
  ///
  /// ABI MINOR 2: the head result's status is inspected — a SQL error
  /// (e.g. `SELECT * FROM missing_table`) previously surfaced as an
  /// empty [PostgresResultSet]; it now throws [QueryFailedException] carrying
  /// the real server message. The connection is drained clean before
  /// throwing so the next dispatch starts fresh.
  ///
  /// The trailing results are inspected too (2026-10-12): an error past
  /// the first statement of a multi-statement string used to be cleared
  /// unseen — see [_drainTrailing].
  ///
  /// With [withSqlstate] (the cached path, ABI MINOR 7) the head error's
  /// message ends with ` [SQLSTATE xxxxx]` when the server sent one.
  PostgresResultSet _drainResults(String sql,
      {required bool binary, bool withSqlstate = false}) {
    final result = _binding.pollResult(_conn);
    if (result == ffi.nullptr) {
      return PostgresResultSet.empty();
    }
    final status = _binding.getResultStatus(result);
    if (PgExecStatus.isError(status)) {
      final error = _serverError(result, sql, withSqlstate: withSqlstate);
      _binding.clearResult(result);
      _drainRemaining();
      throw error;
    }
    final rs = PostgresResultSet.fromResult(_binding, result, binary: binary);
    final trailingError = _drainTrailing(sql);
    if (trailingError != null) {
      rs.release();
      throw trailingError;
    }
    return rs;
  }

  /// Drains the results after the head, as [_drainRemaining] does, and
  /// returns the first error among them, or `null`.
  /// A multi-statement string in the Simple protocol yields one result
  /// per statement run and stops at the first failing one, so an error
  /// past the first statement is the last result — previously cleared
  /// unseen, leaving the caller with a success (outside a transaction,
  /// the implicit one had been rolled back).
  ///
  /// On the simple path the worker keeps only the head and the first
  /// trailing error, so this loop sees at most one result past the head.
  PostgresQueryFailedException? _drainTrailing(String sql) {
    PostgresQueryFailedException? error;
    while (true) {
      final r = _binding.pollResult(_conn);
      if (r == ffi.nullptr) break;
      if (error == null && PgExecStatus.isError(_binding.getResultStatus(r))) {
        error = _serverError(r, sql);
      }
      _binding.clearResult(r);
    }
    return error;
  }

  /// The exception for the error [result] of [sql]. Everything is copied, so
  /// the caller may clear [result] right after.
  ///
  /// With [withSqlstate] the message ends with ` [SQLSTATE xxxxx]`, which the
  /// cached, batch and pipeline paths have always appended.
  PostgresQueryFailedException _serverError(
      ffi.Pointer<ffi.Void> result, String sql,
      {bool withSqlstate = false}) {
    String? read(ffi.Pointer<Utf8>? p) =>
        p == null || p == ffi.nullptr ? null : p.toDartString();
    final sqlState = read(_binding.getErrorSqlstate?.call(result));
    final constraintName =
        read(_binding.getErrorField?.call(result, _pgDiagConstraintName));
    var msg = _binding.getErrorMessage(result).toDartString();
    if (withSqlstate && sqlState != null) {
      msg = '${msg.trimRight()} [SQLSTATE $sqlState]';
    }
    return PostgresQueryFailedException(sql, msg.isEmpty ? 'query failed' : msg,
        sqlState: sqlState, constraintName: constraintName);
  }

  /// Clears every remaining `PGresult` on the conn so it is idle for
  /// the next dispatch. Safe to call when nothing is pending.
  void _drainRemaining() {
    while (true) {
      final extra = _binding.pollResult(_conn);
      if (extra == ffi.nullptr) break;
      _binding.clearResult(extra);
    }
  }

  /// Runs [queries], each with its own parameters, in ONE network
  /// round-trip (ABI MINOR 8, `pool_submit_batch`) and returns one result set
  /// per query, in order. See [PostgresBatchExecutor.executeBatch] for the
  /// contract.
  ///
  /// Unlike [executeMultiRead], values travel as Extended Protocol
  /// parameters (safe for external input, binary results available) and,
  /// with the statement cache on, every statement is a cached prepared
  /// statement. A pending BEGIN or session reset rides the same round-trip.
  /// With a native library older than MINOR 8 the statements run one after
  /// the other through [execute]: same results, no round-trip saving.
  @override
  Future<List<PostgresResultSet>> executeBatch(List<PgBatchQuery> queries,
      {bool binaryResult = false}) async {
    try {
      return await _use(queries.isEmpty ? 'batch' : queries.first.sql,
          () => _runBatch(queries, binaryResult));
    } on _BatchItemFailed catch (f) {
      f.rethrowIndexed();
    }
  }

  /// Runs [leading], [last] and a `COMMIT` as one batch (one round-trip with
  /// ABI MINOR 8, in series otherwise) and returns the result set of [last].
  /// The batch goes under a single Sync, so a failing statement makes the
  /// server skip the rest and the `COMMIT`, leaving the transaction aborted:
  /// its error propagates as a [PgBatchQueryFailedException] with its index
  /// (`leading.length` for [last]). A failing `COMMIT` is raised as
  /// [PostgresCommitFailedException]. Used by `PostgresUnitOfWork.commitWith`
  /// and `commitWithLeading`, which own the transaction state.
  @internal
  Future<PostgresResultSet> executeThenCommit(PgBatchQuery last,
      {List<PgBatchQuery> leading = const [],
      bool binaryResult = false}) async {
    final commitIndex = leading.length + 1;
    final List<PostgresResultSet> sets;
    try {
      sets = await _use(
          last.sql,
          () => _runBatch(
              [...leading, last, const PgBatchQuery('COMMIT')], binaryResult));
    } on _BatchItemFailed catch (f) {
      if (f.index == commitIndex) {
        throw PostgresCommitFailedException(f.error, f.stackTrace);
      }
      f.rethrowIndexed();
    }
    for (var i = 0; i < sets.length; i++) {
      if (i != leading.length) sets[i].release();
    }
    return sets[leading.length];
  }

  /// Body of [executeBatch]. A server error on item `i` is raised as
  /// [_BatchItemFailed] carrying `i`, so callers that need to know which
  /// statement failed do not have to compare SQL text.
  Future<List<PostgresResultSet>> _runBatch(
      List<PgBatchQuery> queries, bool binaryResult) async {
    _refuseIfLost();
    for (final q in queries) {
      refuseNul(q.sql, 'SQL text');
    }
    final submit = debugForceSequentialBatch ? null : _binding.poolSubmitBatch;
    if (submit == null) {
      final out = <PostgresResultSet>[];
      var i = 0;
      try {
        for (; i < queries.length; i++) {
          final q = queries[i];
          out.add(await _execute(q.sql, q.params, binaryResult));
        }
      } on QueryFailedException catch (error, stackTrace) {
        for (final rs in out) {
          rs.release();
        }
        throw _BatchItemFailed(i, error, stackTrace);
      } catch (_) {
        for (final rs in out) {
          rs.release();
        }
        rethrow;
      }
      return out;
    }
    final reset = _takeReset();
    if (queries.isEmpty) {
      if (reset) await _standaloneReset();
      // As in executeMultiRead: a deferred BEGIN still opens the
      // transaction the caller will end.
      if (_pendingBegin) {
        await _sendBegin();
      }
      return const [];
    }
    final begin = _pendingBegin;
    _pendingBegin = false;
    final prefixes = [if (reset) ..._resetPrefix, if (begin) 'BEGIN'];
    final n = queries.length;
    final marshalled = <MarshalledParams>[];
    final allocated = <ffi.Pointer<Utf8>>[];
    final prefixVec =
        prefixes.isEmpty ? null : malloc<ffi.Pointer<Utf8>>(prefixes.length);
    final sqlVec = malloc<ffi.Pointer<Utf8>>(n);
    final counts = malloc<ffi.Int32>(n);
    ffi.Pointer<ffi.Int32> types = ffi.nullptr;
    ffi.Pointer<ffi.Pointer<ffi.Uint8>> values = ffi.nullptr;
    ffi.Pointer<ffi.Int32> lengths = ffi.nullptr;
    ffi.Pointer<ffi.Int32> formats = ffi.nullptr;
    final port = ReceivePort();
    final timeoutMs = _timeoutMs;
    int portCode;
    var submitted = false;
    try {
      for (var i = 0; i < prefixes.length; i++) {
        final p = prefixes[i].toNativeUtf8();
        allocated.add(p);
        prefixVec![i] = p;
      }
      var total = 0;
      for (var i = 0; i < n; i++) {
        final m = marshalParams(queries[i].params);
        marshalled.add(m);
        counts[i] = m.count;
        total += m.count;
        final p = queries[i].sql.toNativeUtf8();
        allocated.add(p);
        sqlVec[i] = p;
      }
      if (total > 0) {
        types = malloc<ffi.Int32>(total);
        values = malloc<ffi.Pointer<ffi.Uint8>>(total);
        lengths = malloc<ffi.Int32>(total);
        formats = malloc<ffi.Int32>(total);
        var k = 0;
        for (final m in marshalled) {
          for (var j = 0; j < m.count; j++, k++) {
            types[k] = m.types[j];
            values[k] = m.values[j];
            lengths[k] = m.lengths[j];
            formats[k] = m.formats[j];
          }
        }
      }
      final status = submit(
        _conn,
        prefixVec ?? ffi.nullptr,
        prefixes.length,
        n,
        sqlVec,
        counts,
        types,
        values,
        lengths,
        formats,
        binaryResult ? 1 : 0,
        _statementCache ? 1 : 0,
        port.sendPort.nativePort,
        timeoutMs,
      );
      if (status != 1) {
        throw QueryFailedException(
            queries.first.sql, 'libpq refused to send query (batch)');
      }
      submitted = true;
      portCode = await _awaitNative(port);
    } catch (_) {
      if (!submitted) _restorePrefix(reset: reset, begin: begin);
      rethrow;
    } finally {
      // The C side dup-copied everything before the submit returned.
      for (final p in allocated) {
        malloc.free(p);
      }
      if (prefixVec != null) malloc.free(prefixVec);
      malloc.free(sqlVec);
      malloc.free(counts);
      if (types != ffi.nullptr) malloc.free(types);
      if (values != ffi.nullptr) malloc.free(values);
      if (lengths != ffi.nullptr) malloc.free(lengths);
      if (formats != ffi.nullptr) malloc.free(formats);
      for (final m in marshalled) {
        freeMarshalledParams(m);
      }
      port.close();
    }
    await _settleAborted(portCode, reset: reset, begin: begin);
    _checkPortCode(portCode, queries.first.sql,
        'batch aborted (dispatch error or shutdown)');
    if ((reset || begin) &&
        !_consumePrefixResults(reset: reset, begin: begin)) {
      _pendingBegin = begin;
      await _recoverFailedReset();
      return _runBatch(queries, binaryResult);
    }

    final out = <PostgresResultSet>[];
    for (var i = 0; i < n; i++) {
      final r = _binding.pollResult(_conn);
      if (r == ffi.nullptr) break;
      final status = _binding.getResultStatus(r);
      if (PgExecStatus.isError(status)) {
        final error = _serverError(r, queries[i].sql, withSqlstate: true);
        _binding.clearResult(r);
        _drainRemaining();
        for (final rs in out) {
          rs.release();
        }
        throw _BatchItemFailed(i, error, StackTrace.current);
      }
      out.add(PostgresResultSet.fromResult(_binding, r, binary: binaryResult));
    }
    _drainRemaining();
    if (out.length != n) {
      for (final rs in out) {
        rs.release();
      }
      throw QueryFailedException(
          queries.first.sql, 'batch returned ${out.length} of $n results');
    }
    return out;
  }

  /// Runs [reads] in a SINGLE network round-trip (ABI MINOR 2),
  /// returning the N result sets in statement order. Amortises the
  /// ~8 µs async-machine cost plus one network RTT over N reads — the
  /// Postgres materialisation of the same lever already shipped for
  /// MySQL/SQLite.
  ///
  /// The statements run in the Simple Query Protocol as one
  /// multi-statement string, so they share a single implicit
  /// transaction: an error in statement K rolls back the earlier
  /// statements of this call and the server skips K+1..N (the returned
  /// list would otherwise be short — instead this throws).
  ///
  /// On an error result, every [PostgresResultSet] already collected is
  /// released and a [QueryFailedException] is thrown naming the culprit
  /// statement and carrying the real server message. On timeout /
  /// connection abort, throws [QueryTimeoutException] (when a timeout is
  /// configured) or [QueryFailedException].
  ///
  /// The caller owns each returned [PostgresResultSet] and must `release()` it.
  ///
  /// SECURITY: [reads] must be program-synthesized, never external
  /// input — values travel as SQL text. For untrusted values use
  /// [execute] with `params` (Extended Query Protocol), one per call.
  Future<List<PostgresResultSet>> executeMultiRead(List<String> reads) => _use(
      reads.isEmpty ? 'multi-read' : reads.first,
      () => _executeMultiRead(reads));

  Future<List<PostgresResultSet>> _executeMultiRead(List<String> reads) async {
    _refuseIfLost();
    // The native side joins the reads with `;`: a literal cut at a NUL would
    // run on into the next read and turn its values into SQL.
    for (final sql in reads) {
      refuseNul(sql, 'SQL text');
    }
    final reset = _takeReset();
    if (reads.isEmpty) {
      if (reset) await _standaloneReset();
      // Degenerate: a deferred BEGIN with no reads still needs to open
      // the transaction so the caller's commit/rollback has a txn to
      // act on. Fall back to a standalone BEGIN.
      if (_pendingBegin) {
        await _sendBegin();
      }
      return const [];
    }
    // Fuse the deferred BEGIN as the chain's first statement.
    final fused = _pendingBegin;
    _pendingBegin = false;
    final n = reads.length;
    final resetPrefix = reset ? _resetPrefix : const <String>[];
    final resetLen = resetPrefix.length;
    final total = resetLen + (fused ? n + 1 : n);
    final native = malloc<ffi.Pointer<Utf8>>(total);
    final allocated = <ffi.Pointer<Utf8>>[];
    final port = ReceivePort();
    final timeoutMs = _timeoutMs;
    int portCode;
    var submitted = false;
    try {
      var slot = 0;
      for (var i = 0; i < resetLen; i++) {
        final p = resetPrefix[i].toNativeUtf8();
        allocated.add(p);
        native[slot++] = p;
      }
      if (fused) {
        final b = 'BEGIN'.toNativeUtf8();
        allocated.add(b);
        native[slot++] = b;
      }
      for (var i = 0; i < n; i++) {
        final p = reads[i].toNativeUtf8();
        allocated.add(p);
        native[slot++] = p;
      }
      final status = _binding.poolSubmitMultiRead(
          _conn, native, total, port.sendPort.nativePort, timeoutMs);
      if (status != 1) {
        throw QueryFailedException(reads.first,
            'multi-read dispatch failed (slot busy or libpq error)');
      }
      submitted = true;
      portCode = await _awaitNative(port);
    } catch (_) {
      if (!submitted) _restorePrefix(reset: reset, begin: fused);
      rethrow;
    } finally {
      for (final p in allocated) {
        malloc.free(p);
      }
      malloc.free(native);
      port.close();
    }
    await _settleAborted(portCode, reset: reset, begin: fused);
    _checkPortCode(portCode, reads.first,
        'multi-read aborted (connection error or shutdown)');

    // Consume the reset and fused BEGIN results before the statement
    // loop so error indexing below still maps 1:1 to `reads`.
    if (!_consumePrefixResults(reset: reset, begin: fused)) {
      _pendingBegin = fused;
      await _recoverFailedReset();
      return _executeMultiRead(reads);
    }

    final out = <PostgresResultSet>[];
    for (var i = 0; i < n; i++) {
      final r = _binding.pollResult(_conn);
      if (r == ffi.nullptr) break; // chain shorter than N (aborted txn)
      final status = _binding.getResultStatus(r);
      if (PgExecStatus.isError(status)) {
        final error = _serverError(r, reads[i]);
        _binding.clearResult(r);
        _drainRemaining();
        for (final rs in out) {
          rs.release();
        }
        throw error;
      }
      out.add(PostgresResultSet.fromResult(_binding, r, binary: false));
    }
    return out;
  }

  /// Executes [queries] in libpq pipeline mode — all N queries sent
  /// in a single network round-trip; the watcher drains all results
  /// + sync point.
  ///
  /// **v1 limitation:** result rows are **not accessible** to the
  /// caller (libpq's PGresult ownership semantics conflict with our
  /// counting strategy in the watcher). Returns `Future<void>`. Best
  /// suited for bulk write patterns (`INSERT`/`UPDATE`/`DELETE`) where
  /// command tags suffice.
  ///
  /// **Composable inside an external transaction (since 2026-07-29):**
  /// a healthy open transaction survives the pipeline, so the pattern
  /// `withTransaction(pool, (exec) => exec.executePipeline(writes))`
  /// persists the writes on the outer `COMMIT`. A failed statement throws
  /// [QueryFailedException] carrying that statement and the server's
  /// message; a transaction the caller held stays aborted until their
  /// `ROLLBACK`, and one the pipeline opened is rolled back. With a native
  /// library older than ABI MINOR 9 the error is not reported. For a self-contained batch that
  /// owns its own `BEGIN`/`COMMIT`, prefer [withPipelinedTransaction].
  /// If you open a `BEGIN` via a raw pipeline yourself, the matching
  /// `COMMIT`/`ROLLBACK` is your responsibility.
  ///
  /// SELECTs in pipeline are **dispatched** correctly but their rows
  /// are discarded. For interactive query→decide→query patterns, use
  /// sequential `execute()`.
  ///
  /// Added in ABI MAJOR 1 MINOR 1.
  Future<void> executePipeline(List<String> queries) => _use(
      queries.isEmpty ? 'pipeline' : queries.first,
      () => _executePipeline(queries));

  Future<void> _executePipeline(List<String> queries) async {
    _refuseIfLost();
    for (final sql in queries) {
      refuseNul(sql, 'SQL text');
    }
    // A deferred BEGIN is sent standalone here rather than fused as the
    // pipeline's first query. Fusing it is a valid optimization now that
    // the pipeline primitive only rolls back an aborted transaction it
    // opened itself and leaves a healthy open one alone (see
    // `native_pool_worker.c`), so a fused BEGIN whose COMMIT arrives on a
    // later submit would survive — but that saving is deferred to its own
    // perf change (needs a benchmark). The common transaction shape
    // (reads via `execute` before the write pipeline) already consumes
    // the pending BEGIN on that first Simple read, keeping the saving.
    // A pending session reset goes standalone for the same reason.
    if (_takeReset()) await _standaloneReset();
    if (_pendingBegin) {
      await _sendBegin();
    }
    if (queries.isEmpty) return;

    final n = queries.length;
    final native = malloc<ffi.Pointer<Utf8>>(n);
    final allocated = <ffi.Pointer<Utf8>>[];
    final port = ReceivePort();
    final timeoutMs = _timeoutMs;
    int portCode;
    try {
      for (var i = 0; i < n; i++) {
        final p = queries[i].toNativeUtf8();
        allocated.add(p);
        native[i] = p;
      }
      final status = _binding.poolSubmitPipeline(
          _conn, native, n, port.sendPort.nativePort, timeoutMs);
      if (status != 1) {
        throw QueryFailedException(queries.first, 'pipeline dispatch failed');
      }
      portCode = await _awaitNative(port);
    } finally {
      for (final p in allocated) {
        malloc.free(p);
      }
      malloc.free(native);
      port.close();
    }
    await _settleAborted(portCode);
    _checkPortCode(portCode, queries.first,
        'pipeline aborted (dispatch error or shutdown)');
    _throwPipelineError(queries);
  }

  /// Raises the failed statement the worker kept, if any.
  void _throwPipelineError(List<String> queries) {
    final take = _binding.poolTakePipelineError;
    if (take == null) return;
    final index = calloc<ffi.Int32>();
    try {
      final result = take(_conn, index);
      if (result == ffi.nullptr) return;
      final error =
          _serverError(result, queries[index.value], withSqlstate: true);
      _binding.clearResult(result);
      throw error;
    } finally {
      calloc.free(index);
    }
  }
}

/// A server error on item [index] of a batch. Internal to this library: the
/// public entry points raise it as a [PgBatchQueryFailedException].
final class _BatchItemFailed implements Exception {
  _BatchItemFailed(this.index, this.error, this.stackTrace);

  final int index;
  final QueryFailedException error;
  final StackTrace stackTrace;

  /// Throws [error] as a [PgBatchQueryFailedException] carrying [index],
  /// with the original stack trace.
  Never rethrowIndexed() {
    final e = error;
    final server = e is PostgresQueryFailedException ? e : null;
    Error.throwWithStackTrace(
        PgBatchQueryFailedException(index, e.sql, e.serverMessage,
            sqlState: server?.sqlState,
            constraintName: server?.constraintName,
            code: e.code),
        stackTrace);
  }
}
