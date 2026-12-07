/// Savepoints (nested transaction scopes) of a Postgres unit of work.
library;

/// A unit of work that can undo part of its transaction.
///
/// A capability apart from `UnitOfWork`, so fakes and wrappers of that
/// contract keep compiling.
abstract interface class PostgresSavepoints {
  /// Runs [body] under a savepoint of the open transaction and returns its
  /// value. Statements are sent through the unit of work's `executor`, as
  /// usual. When [body] returns, the savepoint is released; when it throws,
  /// what it did is rolled back, the error is rethrown and the transaction
  /// stays usable. Costs two round-trips. Calls may be nested.
  ///
  /// - No open transaction: `TransactionStateError`.
  /// - [body] returns after a statement failed and it caught the error: what
  ///   it did is rolled back and the `QueryFailedException` of the release is
  ///   thrown.
  /// - [body] ends the transaction (`commit`, `rollback`, `commitWith`):
  ///   nothing more is sent, and if it returns normally,
  ///   `TransactionStateError`.
  /// - The connection is lost: the `ConnectionLostException` propagates.
  /// - The scope cannot be undone alone (the rollback to the savepoint fails,
  ///   or a scope finishes while a later one is still open): the transaction
  ///   becomes rollback-only. Later statements and `commit` throw
  ///   `TransactionStateError`; end it with `rollback` or `close`.
  ///
  /// One scope at a time: concurrent `savepoint` calls on the same unit of
  /// work are not supported. The one that finishes out of order throws
  /// [StateError] (or its own error, if [body] threw).
  Future<T> savepoint<T>(Future<T> Function() body);
}
