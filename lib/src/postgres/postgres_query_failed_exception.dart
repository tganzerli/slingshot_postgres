import 'package:slingshot/slingshot.dart' show QueryFailedException;

/// A statement the PostgreSQL server rejected: a [QueryFailedException] with
/// the fields to decide on, so code need not read the message text, which
/// follows the server's `lc_messages`.
///
/// [code] stays `null`: a SQLSTATE is not a number. A failure that did not
/// come from the server, such as a statement libpq refused to send, is a
/// plain [QueryFailedException].
class PostgresQueryFailedException extends QueryFailedException {
  /// The failure of [sql], with what the server reported.
  PostgresQueryFailedException(super.sql, super.serverMessage,
      {this.sqlState, this.constraintName, super.code});

  /// The five-character SQLSTATE, e.g. `23505` for a unique violation or
  /// `23503` for a foreign key violation. `null` when the server sent none,
  /// or with a native library older than ABI MINOR 7.
  final String? sqlState;

  /// The constraint (or unique index) the statement violated. `null` when
  /// the error names none, or with a native library older than ABI MINOR 11.
  final String? constraintName;
}
