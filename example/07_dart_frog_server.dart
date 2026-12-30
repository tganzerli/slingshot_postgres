// ignore_for_file: file_names — numbered prefix is intentional for didactic ordering.

/// 07 — Dart Frog: the pool is created once and injected with `provider`.
///
/// In a Dart Frog project, [middleware] goes in `routes/_middleware.dart`,
/// [onRequest] in `routes/items/index.dart`, and the pool is started from
/// the `run` function of a custom entrypoint (`main.dart`). Here they share a
/// file, so it runs without the CLI:
///
///   DATABASE_URL=postgresql://postgres:123@localhost:5432/teste \
///       dart run example/07_dart_frog_server.dart
///   curl -d '{"name":"pen"}' localhost:8080/items
///   curl localhost:8080/items
library;

import 'dart:io';

import 'package:dart_frog/dart_frog.dart';
import 'package:slingshot_postgres/slingshot_postgres.dart';

final _pool = PostgresConnectionPool(PoolConfig(
  connInfo: Platform.environment['DATABASE_URL'] ??
      'host=localhost port=5432 dbname=teste user=postgres password=123',
));

Handler middleware(Handler handler) =>
    handler.use(provider<PostgresConnectionPool>((_) => _pool));

Future<Response> onRequest(RequestContext context) async {
  final pool = context.read<PostgresConnectionPool>();
  try {
    switch (context.request.method) {
      case HttpMethod.get:
        return Response.json(body: await withPostgresConnection(pool, _list));
      case HttpMethod.post:
        final body = await context.request.json();
        if (body case {'name': String name}) {
          final created =
              await withTransaction(pool, (tx) => _create(tx, name));
          return Response(statusCode: created ? 201 : 409);
        }
        return Response(statusCode: 400);
      default:
        return Response(statusCode: 405);
    }
  } on PoolExhaustedException {
    return Response(statusCode: 503);
  } on FormatException {
    return Response(statusCode: 400);
  }
}

Future<List<Map<String, Object?>>> _list(
    PostgresQueryExecutorContract db) async {
  final rs = await db.execute('SELECT id, name FROM frog_item ORDER BY id');
  final items = [for (final row in rs.rows) row.toMap()];
  rs.release();
  return items;
}

Future<bool> _create(PostgresQueryExecutorContract tx, String name) async {
  final rs = await tx.execute(
    r'INSERT INTO frog_item (name) VALUES ($1) '
    r'ON CONFLICT (name) DO NOTHING RETURNING id',
    params: [Param.text(name)],
  );
  final created = rs.rowCount == 1;
  rs.release();
  return created;
}

Future<void> main() async {
  await _pool.start();
  await withPostgresConnection(_pool, (db) async {
    await db.execute('CREATE TABLE IF NOT EXISTS frog_item ('
        'id serial PRIMARY KEY, name text UNIQUE)');
  });
  final handler = const Pipeline().addMiddleware(middleware).addHandler(
      (context) => context.request.uri.path == '/items'
          ? onRequest(context)
          : Response(statusCode: 404));
  final server = await serve(handler, InternetAddress.anyIPv4, 8080);
  await ProcessSignal.sigint.watch().first;
  await server.close();
  await _pool.close();
}
