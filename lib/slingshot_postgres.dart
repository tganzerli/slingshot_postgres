/// slingshot_postgres — PostgreSQL driver of the slingshot family for Dart Backend.
///
/// Stage: PoC. Public API is **minimal and evolving** — pin to commit
/// hashes rather than version ranges until a 1.0 milestone is published.
///
/// A native thread-per-connection pool over `libpq`, behind the [Repository]
/// and [UnitOfWork] contracts of `package:slingshot`.
///
/// PostgreSQL surface (stable unless marked):
///   - Connection pool: [PostgresConnectionPool], [PooledConnection],
///     [PoolConfig], [PoolExhaustedException], [PoolAcquireStats].
///   - Result decoding: [PostgresResultSet], [PostgresResultRow], [PostgresType],
///     [PostgresOid],
///     [PostgresNumeric], [PostgresInterval].
///   - Parameter binding (ABI MINOR 1): [Param], [SqlStmt].
///   - Domain interfaces + errors: [Repository], [UnitOfWork],
///     [QueryFailedException], [QueryTimeoutException],
///     [ConnectionLostException], [TransactionStateError],
///     [PostgresQueryFailedException] (SQLSTATE and constraint name),
///     [NativePoolStartupException]. The query shape is per-driver, so the
///     Postgres executor contract ([PostgresQueryExecutorContract]) ships
///     with the Postgres vertical, not with the domain.
///   - Concrete impls: [PostgresUnitOfWork], [PostgresRepository].
///   - Transactional helpers: [withTransaction], [withTransactionOn].
///   - **`@experimental`** (contract may change before 1.0):
///     [withPipelinedTransaction], [withTransactionInstrumented],
///     `TxDiagnostics`, `PoolDiagnosticsSink`.
///
/// What's NOT exported (internal — use `package:slingshot_postgres/src/...`
/// only if you accept ABI/internal churn):
///   - Low-level FFI binding (`PostgresBinding`) — subject to ABI change.
///   - Native library loader (`loadNativeDb`).
library;

export 'src/config/postgres_conninfo.dart' show PostgresConnInfo, SslMode;
export 'src/pool/postgres_connection_pool.dart'
    show
        PoolAcquireStats,
        PoolConfig,
        PoolExhaustedException,
        PooledConnection,
        PostgresConnectionPool;

export 'src/decoder/postgres_result_row.dart'
    show PostgresResultRow, PostgresResultSet;
export 'src/decoder/postgres_numeric.dart' show PostgresNumeric;
export 'src/decoder/postgres_interval.dart' show PostgresInterval;
export 'src/decoder/postgres_sparse_vector.dart' show PgSparseVector;
export 'src/decoder/postgres_type.dart' show PostgresType;
export 'src/decoder/postgres_oids.dart' show PostgresOid;

export 'package:slingshot/slingshot.dart'
    show
        ConnectionLostException,
        QueryFailedException,
        QueryTimeoutException,
        Repository,
        TransactionStateError,
        UnitOfWork;
export 'src/postgres/postgres_query_executor.dart'
    show PostgresQueryExecutorContract;
export 'src/postgres/postgres_query_failed_exception.dart'
    show PostgresQueryFailedException;
export 'src/native/postgres_native_pool.dart' show NativePoolStartupException;
export 'src/postgres/batch.dart'
    show
        PgBatchQuery,
        PgBatchQueryFailedException,
        PostgresBatchExecutor,
        PostgresCommitWith,
        PostgresCommitWithLeading,
        PostgresCommitFailedException;
export 'src/postgres/postgres_unit_of_work.dart' show PostgresUnitOfWork;
export 'src/postgres/savepoint.dart' show PostgresSavepoints;
export 'src/postgres/postgres_repository.dart' show PostgresRepository;
export 'src/postgres/param.dart' show Param, SqlStmt;
export 'src/postgres/with_transaction.dart'
    show withPipelinedTransaction, withTransaction, withTransactionOn;
export 'src/postgres/with_postgres_connection.dart' show withPostgresConnection;
export 'src/postgres/with_transaction_instrumented.dart'
    show withTransactionInstrumented;
export 'src/pool/postgres_pool_diagnostics.dart'
    show TxDiagnostics, PoolDiagnosticsSink;
