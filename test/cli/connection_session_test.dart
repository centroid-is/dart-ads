@Tags(['integration'])

/// Direct coverage of the CLI's shared connection bootstrap, [AdsSession].
///
/// The verbs reach `connectFromGlobals` through their own argument parsing;
/// this drives it with parsed global flags instead, which is the only way to
/// exercise the session's IDEMPOTENT close. That property matters in
/// production: `subscribe` closes once from its SIGINT handler and once from
/// its normal-exit path, and the second close must be a no-op rather than a
/// second teardown of the router.
library;

import 'package:dart_ads/src/cli/connection.dart';
import 'package:dart_ads/src/cli/runner.dart';
import 'package:test/test.dart';

import '../support/mock_server.dart';

void main() {
  late MockServer server;

  setUpAll(() async {
    server = await startMockServer();
  });
  tearDownAll(() async {
    await server.stop();
  });

  test('a session closes once and ignores every later close', () async {
    final globals = AdsCliRunner().argParser.parse(<String>[
      '--host', '127.0.0.1', //
      '--port', '${server.port}',
      '--target', '192.168.0.1.1.1',
      '--mode', 'direct',
    ]);

    final session = await connectFromGlobals(globals);
    addTearDown(session.close);
    // The client is live and the router owns its teardown.
    expect(await session.client.readState(), isNotNull);

    await session.close();
    // The second close must be a no-op, not a second router teardown.
    await session.close();
  });
}
