import 'dart:async';
import 'dart:convert';
import 'dart:io';

Future<void>? _started;

Future<void> startSchedulerSocket(String path, Future<dynamic> Function(String, dynamic) invoke) async {
  try {
    await (_started ??= _listen(path, invoke));
  } catch (_) {
    _started = null;
    rethrow;
  }
}

Future<void> _listen(String path, Future<dynamic> Function(String, dynamic) invoke) async {
  final address = InternetAddress(path, type: InternetAddressType.unix);
  if (await FileSystemEntity.type(path) != FileSystemEntityType.notFound) {
    try {
      final existing = await Socket.connect(address, 0);
      await existing.close();
      return;
    } on SocketException {
      await File(path).delete();
    }
  }
  final server = await ServerSocket.bind(address, 0);
  server.listen((client) async {
    try {
      await for (final line in client.cast<List<int>>().transform(utf8.decoder).transform(const LineSplitter())) {
        final request = jsonDecode(line) as Map;
        final method = request['method'];
        if (!const {'cancel', 'cancel_all', 'cancel_all_pending', 'schedule_notification', 'show_notification',
          'get_active_notifications', 'get_pending_notifications'}.contains(method)) break;
        final result = await invoke(method as String, request['args']);
        client.writeln(jsonEncode(result));
        await client.flush();
      }
    } catch (_) {
      // The worker can exit during a request.
    } finally {
      client.destroy();
    }
  });
}
