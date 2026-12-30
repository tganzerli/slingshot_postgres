// ignore_for_file: file_names — numbered prefix is intentional for didactic ordering.

/// 06 — Shelf: one pool per server, reads in autocommit, writes in a transaction.
///
///   DATABASE_URL=postgresql://postgres:123@localhost:5432/teste \
///       dart run example/06_shelf_server.dart
///   curl -d '{"name":"pen","price":"1.50"}' localhost:8080/items
///   curl localhost:8080/items
library;

import 'dart:convert';
import 'dart:io';

import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart';
import 'package:slingshot_postgres/slingshot_postgres.dart';

Future<void> main() async {
  final pool = PostgresConnectionPool(PoolConfig(
    connInfo: Platform.environment['DATABASE_URL'] ??
        'host=localhost port=5432 dbname=teste user=postgres password=123',
  ));
  await pool.start();
  await withPostgresConnection(pool, (db) async {
    await db.execute('CREATE TABLE IF NOT EXISTS shelf_item ('
        'id serial PRIMARY KEY, name text UNIQUE, price numeric(10,2))');
  });

  Future<Response> handle(Request request) async {
    try {
      return switch ((request.method, request.url.pathSegments)) {
        ('GET', ['items']) => _reply(200, await _list(pool)),
        ('POST', ['items']) => await _create(pool, request),
        _ => Response.notFound('not found'),
      };
    } on PoolExhaustedException {
      return Response(503);
    } on FormatException {
      return Response.badRequest();
    }
  }

  final server = await serve(handle, InternetAddress.anyIPv4, 8080);
  await ProcessSignal.sigint.watch().first;
  await server.close();
  await pool.close();
}

Future<List<Map<String, Object?>>> _list(PostgresConnectionPool pool) =>
    withPostgresConnection(pool, (db) async {
      final rs = await db.execute('SELECT * FROM shelf_item ORDER BY id');
      final items = [
        // numeric is exact: send it as text, not as a double.
        for (final row in rs.rows) {...row.toMap(), 'price': '${row['price']}'}
      ];
      rs.release();
      return items;
    });

Future<Response> _create(PostgresConnectionPool pool, Request request) async {
  final body = jsonDecode(await request.readAsString());
  if (body case {'name': String name, 'price': String price}
      when num.tryParse(price) != null) {
    final id = await withTransaction(pool, (tx) async {
      final rs = await tx.execute(
        r'INSERT INTO shelf_item (name, price) VALUES ($1, $2) '
        r'ON CONFLICT (name) DO NOTHING RETURNING id',
        params: [Param.text(name), Param.numeric(price)],
      );
      final id = rs.rowCount == 0 ? null : rs.row(0).getInt('id');
      rs.release();
      return id;
    });
    return id == null ? Response(409) : _reply(201, {'id': id});
  }
  return Response.badRequest();
}

Response _reply(int status, Object body) => Response(status,
    body: jsonEncode(body), headers: {'content-type': 'application/json'});
