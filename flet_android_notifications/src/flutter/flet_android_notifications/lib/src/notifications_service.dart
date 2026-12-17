import 'dart:async';
import 'dart:isolate';
import 'package:flutter/widgets.dart' show AppLifecycleListener;
import 'scheduler_stub.dart' if (dart.library.io) 'scheduler_socket.dart';
import 'dart:convert';
import 'dart:math' show Random, max;
import 'dart:typed_data' show Int64List;
import 'dart:ui' show Color, DartPluginRegistrant, IsolateNameServer, PluginUtilities;
import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flet/flet.dart' show FletService;
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:timezone/timezone.dart' as tz;
import 'package:timezone/data/latest_all.dart' as tz_data;

const String _backgroundResponsesKey =
    'flet_android_notifications_background_responses';
const String _backgroundResponsePrefix = '${_backgroundResponsesKey}_';

Map<String, dynamic> _notificationResponseToMap(NotificationResponse response) => {
      "notification_id": response.id,
      "payload": response.payload ?? "",
      "action_id": response.actionId ?? "",
      "input": response.input ?? "",
      "response_type": response.notificationResponseType.name,
    };

const _failedPrefix = 'flet_android_notifications_failed_';
const _portName = 'flet_android_notifications_events';

const _bridge = MethodChannel('flet_android_notifications/bridge');

@pragma('vm:entry-point')
Future<void> workerNotifications(String path) async {
  await _bridge.invokeMethod<void>('worker');
  await startSchedulerSocket(path, _BackgroundScheduler()._onMethod);
}

Future<bool> _registerWorker() async {
  const worker = MethodChannel('flet_android_background');
  final handle = PluginUtilities.getCallbackHandle(workerNotifications)!;
  return await worker.invokeMethod<bool>('notification_bridge', {'handle': handle.toRawHandle()}) == true;
}

Future<String> _persist(Map<String, dynamic> event) async {
  final prefs = await SharedPreferences.getInstance();
  final random = Random.secure();
  final nonce = base64UrlEncode(List.generate(16, (_) => random.nextInt(256)));
  final id = '${DateTime.now().microsecondsSinceEpoch}_$nonce';
  final encoded = jsonEncode({...event, 'event_id': id});
  if (!await prefs.setString('$_backgroundResponsePrefix$id', encoded)) {
    throw StateError('Could not persist notification response');
  }
  return encoded;
}

String _notificationResponseToJson(NotificationResponse response) =>
    jsonEncode(_notificationResponseToMap(response));

@pragma('vm:entry-point')
Future<void> notificationTapBackground(NotificationResponse response) async {
  DartPluginRegistrant.ensureInitialized();
  if (response.notificationResponseType != NotificationResponseType.selectedNotification) {
    try {
      const worker = MethodChannel('flet_android_background');
      final event = _notificationResponseToMap(response);
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      if ((prefs.getStringList('notification_scheduler_actions') ?? []).contains(response.actionId)) {
        final path = prefs.getString('notification_scheduler_socket');
        if (path != null) {
          try {
            await startSchedulerSocket(path, _BackgroundScheduler()._onMethod);
            event['scheduler_socket'] = path;
          } catch (error) {
            debugPrint('Notification scheduler unavailable: $error');
          }
        }
      }
      if (await worker.invokeMethod<bool>('dispatch_notification', event) == true) return;
    } on MissingPluginException {
      // Standalone notification apps replay on next launch.
    } on PlatformException catch (error) {
      debugPrint('Notification work enqueue failed: $error');
    }
  }
  await _persist(_notificationResponseToMap(response));
  IsolateNameServer.lookupPortByName(_portName)?.send(true);
}

class NotificationsService extends FletService with _NotificationMethods {
  NotificationsService({required super.control});

  static final _services = <NotificationsService>[];
  static Future<void> _replayPending = Future<void>.value();
  static String? _lastLaunchResponse;
  bool get _active => _services.isNotEmpty && identical(_services.last, this);

  static NotificationsService? _recipient(String event) {
    for (final service in _services.reversed) {
      if (service.control.hasEventHandler(event)) return service;
    }
    return null;
  }

  Completer<bool>? _initCompleter;
  bool _launchResponseReplayed = false;
  static ReceivePort? _port;
  Timer? _launchRetry;
  int _launchFailures = 0;
  static const _worker = MethodChannel('flet_android_background');
  static const _outcomes = MethodChannel('flet_android_background/outcomes');
  bool _workerAvailable = false;
  static final _retries = <String, Timer>{};
  static final _observed = <(int, String?), String>{};
  AppLifecycleListener? _lifecycle;
  static Timer? _refresh;
  static bool _watching = false;
  static Future<void> _observations = Future<void>.value();

  static void _queueObservation() {
    if (!_watching || _refresh != null) return;
    _refresh = Timer(const Duration(milliseconds: 150), () {
      _refresh = null;
      _recipient('notification_posted')?._observe();
    });
  }

  static Future<void> _syncObserver() async {
    final enabled = _recipient('notification_posted') != null;
    if (enabled == _watching) return;
    _watching = enabled;
    if (!enabled) {
      _refresh?.cancel();
      _refresh = null;
    }
    try {
      await _bridge.invokeMethod<void>('observe', enabled);
    } on MissingPluginException {
      debugPrint('Notification schedule events unavailable');
    } on PlatformException catch (error) {
      debugPrint('Notification observation failed: $error');
    }
  }

  void _wake() {
    if (_initCompleter?.isCompleted != true) {
      _ensureInitialized().then((ready) {
        if (ready && _active) _wake();
      });
      return;
    }
    _replayPending = _replayPending.then((_) async {
      if (_active) await _replayResponses();
    }).catchError((Object error) {
      debugPrint('Notification replay failed: $error');
    });
  }

  Future<void> _observe([List? snapshot]) {
    final captured = DateTime.now().millisecondsSinceEpoch;
    return _observations = _observations.then((_) async {
      if (_recipient('notification_posted') != this) return;
      final rows = snapshot ??
          (await _plugin.getActiveNotifications()).map((n) => {
            'id': n.id, 'tag': n.tag, 'title': n.title, 'body': n.body, 'payload': n.payload,
          }).toList();
      if (_recipient('notification_posted') != this) return;
      final ids = rows.map((n) => (n['id'], n['tag'])).toSet();
      _observed.removeWhere((id, _) => !ids.contains(id));
      for (final n in rows) {
        final id = n['id'];
        if (id is! int) continue;
        final fingerprint = jsonEncode([n['title'] ?? '', n['body'] ?? '', n['payload']]);
        final key = (id, n['tag'] as String?);
        if (_observed[key] == fingerprint) continue;
        final encoded = await _persist({
          'response_type': 'notificationPosted', 'notification_id': id,
          if (key.$2 != null) 'tag': key.$2,
          'title': n['title'], 'body': n['body'], 'payload': n['payload'],
          'observed_at_ms': captured,
        });
        _observed[key] = fingerprint;
        _recipient('notification_posted')?._emitEncoded(encoded);
      }
    }).catchError((Object error) {
      debugPrint('Notification observation failed: $error');
    });
  }

  @override
  void init() {
    super.init();
    _services.add(this);
    _bridge.setMethodCallHandler((call) async {
      if (call.method == 'changed') {
        if (call.arguments is List) {
          unawaited(_recipient('notification_posted')?._observe(call.arguments as List));
        }
        _queueObservation();
      }
    });
    _outcomes.setMethodCallHandler((call) async {
      if (call.method == 'replay' && _services.isNotEmpty) _services.last._wake();
    });
    if (_port == null) {
      _port = ReceivePort()..listen((_) {
        if (_services.isNotEmpty) _services.last._wake();
      });
      IsolateNameServer.removePortNameMapping(_portName);
      IsolateNameServer.registerPortWithName(_port!.sendPort, _portName);
    }
    _lifecycle = AppLifecycleListener(onResume: () {
      if (!_active) return;
      _wake();
      _syncObserver();
      _queueObservation();
    });
    control.addInvokeMethodListener(_onMethod);
    _ensureInitialized();
  }

  @override
  void dispose() {
    _services.remove(this);
    _lifecycle?.dispose();
    _lifecycle = null;
    _syncObserver();
    _launchRetry?.cancel();
    if (_services.isEmpty) {
      _resetRetries();
      _bridge.setMethodCallHandler(null);
      _outcomes.setMethodCallHandler(null);
      IsolateNameServer.removePortNameMapping(_portName);
      _port?.close();
      _port = null;
    } else {
      if (!_launchResponseReplayed) _services.last._wake();
      _queueObservation();
    }
    control.removeInvokeMethodListener(_onMethod);
    super.dispose();
  }

  Future<bool> _ensureInitialized() async {
    if (_initCompleter != null) {
      return _initCompleter!.future;
    }
    final completer = Completer<bool>();
    _initCompleter = completer;
    var initialized = false;

    try {
      tz_data.initializeTimeZones();

      const androidSettings =
          AndroidInitializationSettings('@mipmap/ic_launcher');
      const initSettings = InitializationSettings(android: androidSettings);

      final result = await _plugin.initialize(
        settings: initSettings,
        onDidReceiveNotificationResponse: (response) {
          if (_services.isNotEmpty) {
            final target = _services.last;
            _replayPending = _replayPending.then((_) => target._emitNotificationResponse(response))
                .catchError((Object error) => debugPrint('Notification persistence failed: $error'));
          } else {
            _replayPending = _replayPending
                .then((_) => notificationTapBackground(response))
                .catchError((Object error) {
              debugPrint('Notification response persistence failed: $error');
            });
          }
        },
        onDidReceiveBackgroundNotificationResponse: notificationTapBackground,
      );
      initialized = result ?? false;
      if (initialized) {
        try {
          _workerAvailable = await _registerWorker();
        } on MissingPluginException {
        } on PlatformException catch (error) {
          debugPrint('No worker bridge: $error');
        }
        if (_services.contains(this)) {
          await _syncObserver();
          _queueObservation();
        }
        _replayPending = _replayPending.then((_) async {
          if (_active) await _replayResponses();
        }).catchError((Object error) {
          debugPrint('Notification response replay failed: $error');
        });
        await _replayPending;
      }
    } catch (e) {
      debugPrint('Notification initialization failed: $e');
    } finally {
      if (!initialized) _initCompleter = null;
      completer.complete(initialized);
    }

    return completer.future;
  }

  Future<void> _emitNotificationResponse(NotificationResponse response) async {
    final encoded = await _persist(_notificationResponseToMap(response));
    if (_active) {
      _emitEncoded(encoded);
    } else if (_services.isNotEmpty) {
      _services.last._wake();
    }
  }

  static void _resetRetries() {
    for (final timer in _retries.values) {
      timer.cancel();
    }
    _retries.clear();
  }

  static Duration _backoff(int attempt) =>
      Duration(seconds: attempt >= 7 ? 300 : 5 << (attempt - 1));

  void _deliver(String id, String event, String encoded, [int attempt = 1]) {
    _retry(id, event, encoded, attempt);
    control.triggerEvent(event, encoded);
  }

  static void _retry(String id, String event, String encoded, int attempt) {
    late final Timer timer;
    timer = Timer(_backoff(attempt), () async {
      try {
        if (!id.startsWith('work-')) {
          final prefs = await SharedPreferences.getInstance();
          await prefs.reload();
          if (_retries[id] != timer) return;
          final key = '$_backgroundResponsePrefix$id';
          if (!prefs.containsKey(key)) {
            _retries.remove(id);
            return;
          }
          if (attempt >= 24) {
            final failed = '$_failedPrefix$id';
            if (!await prefs.setString(failed, encoded)) throw StateError('Queue write failed');
            if (_retries[id] != timer) {
              if (!prefs.containsKey(key)) await prefs.remove(failed);
              return;
            }
            if (!await prefs.remove(key)) throw StateError('Queue move failed');
            _retries.remove(id);
            final keys = prefs.getKeys().where((k) => k.startsWith(_failedPrefix)).toList()..sort();
            for (final old in keys.take(max(0, keys.length - 256))) {
              await prefs.remove(old);
            }
            debugPrint('Notification response parked after 24 attempts');
            return;
          }
        }
        if (_retries[id] != timer) return;
        final target = _recipient(event);
        if (target == null) {
          _retries.remove(id);
          return;
        }
        target._deliver(id, event, encoded, attempt + 1);
      } catch (error) {
        if (_retries[id] == timer) _retry(id, event, encoded, attempt + 1);
        debugPrint('Notification retry failed: $error');
      }
    });
    _retries[id] = timer;
  }

  static Map<String, dynamic> _decode(String encoded) {
    try {
      final value = jsonDecode(encoded);
      if (value is Map<String, dynamic>) return value;
    } on FormatException {
      // Preserve legacy text as payload.
    }
    return {'payload': encoded};
  }

  static String _event(Map<String, dynamic> data) => switch (data['response_type']) {
    'notificationDismissed' => 'notification_dismissed',
    'notificationPosted' => 'notification_posted',
    _ => 'notification_tap',
  };

  void _emitEncoded(String encoded) {
    final data = _decode(encoded);
    final id = data['event_id'] as String;
    final event = _event(data);
    if (_retries.containsKey(id)) return;
    _recipient(event)?._deliver(id, event, encoded);
  }

  @override
  Future<dynamic> _onMethod(String name, dynamic args) async {
    if (name == 'ack_notification') {
      final id = args['event_id'] as String;
      final prefs = await SharedPreferences.getInstance();
      final saved = id.startsWith('work-')
          ? await _worker.invokeMethod<bool>('ack_notification', {'event_id': id})
          : await prefs.remove('$_backgroundResponsePrefix$id');
      if (saved != true) return 'error:ACK failed';
      _retries.remove(id)?.cancel();
      if (prefs.containsKey('$_failedPrefix$id')) await prefs.remove('$_failedPrefix$id');
      return 'ok';
    }
    if (name == 'replay_notifications') {
      if (!await _ensureInitialized()) return 'error:Initialization failed';
      final replay = _replayPending.then((_) async {
        if (_services.isEmpty) return;
        if (args is Map && args['include_failed'] == true) {
          final prefs = await SharedPreferences.getInstance();
          await prefs.reload();
          for (final key in prefs.getKeys().where((k) => k.startsWith(_failedPrefix))) {
            final id = key.substring(_failedPrefix.length);
            final encoded = prefs.getString(key);
            if (encoded != null && await prefs.setString('$_backgroundResponsePrefix$id', encoded)) {
              await prefs.remove(key);
            }
          }
        }
        _resetRetries();
        await _services.last._replayResponses();
      });
      _replayPending = replay.catchError((Object error) {
        debugPrint('Notification replay failed: $error');
      });
      try {
        await replay;
        return 'ok';
      } catch (error) {
        return 'error:$error';
      }
    }
    if (name == 'worker_bridge') {
      if (!await _ensureInitialized() || !await _registerWorker()) return 'error:Worker unavailable';
      return 'ok';
    }
    if (name == 'cancel' || name == 'cancel_all') {
      await _recipient('notification_posted')?._observe();
    }
    final result = await super._onMethod(name, args);
    if (result == 'ok') {
      final observer = _recipient('notification_posted');
      if (name == 'cancel') _observed.remove((args['id'], args['tag']));
      if (name == 'cancel_all') _observed.clear();
      if (name == 'show_notification' || name == 'start_foreground_service') {
        await observer?._observe();
      }
    }
    return result;
  }

  Future<void> _replayResponses() async {
    Object? launchError;
    if (!_launchResponseReplayed) {
      _launchRetry?.cancel();
      try {
        final details = await _plugin.getNotificationAppLaunchDetails();
        if (!_active) return;
        final response = details?.notificationResponse;
        if (details?.didNotificationLaunchApp == true && response != null) {
          final encoded = _notificationResponseToJson(response);
          if (_lastLaunchResponse != encoded) {
            await _emitNotificationResponse(response);
            _lastLaunchResponse = encoded;
          }
        }
        _launchResponseReplayed = true;
      } catch (error) {
        launchError = error;
        if (_active) {
          _launchRetry = Timer(_backoff(++_launchFailures), () {
            if (_active) _wake();
          });
        }
      }
    }
    if (_active) await _replayBackgroundNotificationResponses();
    if (launchError != null) throw launchError;
  }

  Future<void> _replayBackgroundNotificationResponses() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    if (!_active) return;
    Object? workerError;
    if (_workerAvailable) {
      try {
        final failed = await _worker.invokeListMethod<String>('pending_notifications');
        for (final encoded in failed ?? const <String>[]) {
          if (!_active) return;
          _emitEncoded(encoded);
        }
      } catch (error) {
        workerError = error;
      }
    }
    final legacy = prefs.getStringList(_backgroundResponsesKey) ?? <String>[];
    if (legacy.isNotEmpty) {
      // Save stable IDs before copying. Interrupted transfers resume at the same keys.
      final batch = DateTime.now().microsecondsSinceEpoch;
      for (var i = 0; i < legacy.length; i++) {
        final data = _decode(legacy[i]);
        data['event_id'] ??= 'legacy_${batch}_${i.toString().padLeft(8, '0')}';
        legacy[i] = jsonEncode(data);
      }
      if (!await prefs.setStringList(_backgroundResponsesKey, legacy)) {
        throw StateError('Cannot identify legacy responses');
      }
      for (final encoded in legacy) {
        final id = _decode(encoded)['event_id'];
        if (!await prefs.setString('$_backgroundResponsePrefix$id', encoded)) {
          throw StateError('Cannot migrate legacy response');
        }
      }
      if (!await prefs.remove(_backgroundResponsesKey)) throw StateError('Cannot finish migration');
    }
    final keys = prefs.getKeys().where((key) => key.startsWith(_backgroundResponsePrefix)).toList()..sort();
    final unrouted = <String>[];
    for (final key in keys) {
      if (!_active) return;
      var encoded = prefs.getString(key);
      if (encoded == null) continue;
      final data = _decode(encoded);
      final id = key.substring(_backgroundResponsePrefix.length);
      if (data['event_id'] != id) {
        encoded = jsonEncode({...data, 'event_id': id});
        if (!await prefs.setString(key, encoded)) throw StateError('Cannot identify response');
      }
      if (_recipient(_event(data)) == null && !_retries.containsKey(id)) {
        unrouted.add(key);
      } else if (_active) {
        _emitEncoded(encoded);
      }
    }
    if (unrouted.length > 256 && _active) {
      debugPrint('Trimming notification backlog without a handler');
      for (final key in unrouted.take(unrouted.length - 256)) {
        if (!_active) return;
        await prefs.remove(key);
      }
    }
    if (workerError != null) throw workerError;
  }

}

class _BackgroundScheduler with _NotificationMethods {
  bool _initialized = false;

  @override
  Future<bool> _ensureInitialized() async {
    if (!_initialized) {
      tz_data.initializeTimeZones();
      _initialized = true;
    }
    return true;
  }
}

mixin _NotificationMethods {
  final _plugin = FlutterLocalNotificationsPlugin();

  Future<bool> _ensureInitialized();

  NotificationDismissedIsolate? _dismissIsolate(String? mode) => switch (mode) {
    null => null,
    'foreground' => NotificationDismissedIsolate.main,
    'background' => NotificationDismissedIsolate.background,
    _ => throw ArgumentError('Unknown dismissal mode'),
  };

  Importance _parseImportance(String value) {
    switch (value) {
      case "none":
        return Importance.none;
      case "min":
        return Importance.min;
      case "low":
        return Importance.low;
      case "default":
        return Importance.defaultImportance;
      case "high":
        return Importance.high;
      case "max":
        return Importance.max;
      default:
        throw ArgumentError('invalid importance: $value');
    }
  }

  Priority _priorityFromImportance(Importance importance) {
    switch (importance) {
      case Importance.none:
      case Importance.min:
        return Priority.min;
      case Importance.low:
        return Priority.low;
      case Importance.defaultImportance:
        return Priority.defaultPriority;
      case Importance.high:
        return Priority.high;
      case Importance.max:
        return Priority.max;
      default:
        return Priority.defaultPriority;
    }
  }

  AndroidScheduleMode _parseAndroidScheduleMode(String value) {
    switch (value) {
      case "alarm_clock":
        return AndroidScheduleMode.alarmClock;
      case "exact":
        return AndroidScheduleMode.exact;
      case "exact_allow_while_idle":
        return AndroidScheduleMode.exactAllowWhileIdle;
      case "inexact":
        return AndroidScheduleMode.inexact;
      case "inexact_allow_while_idle":
        return AndroidScheduleMode.inexactAllowWhileIdle;
      default:
        throw ArgumentError('invalid schedule_mode: $value');
    }
  }

  DateTimeComponents? _parseDateTimeComponents(String? value) {
    if (value == null) return null;
    switch (value) {
      case "time":
        return DateTimeComponents.time;
      case "day_of_week_and_time":
        return DateTimeComponents.dayOfWeekAndTime;
      case "day_of_month_and_time":
        return DateTimeComponents.dayOfMonthAndTime;
      case "date_and_time":
        return DateTimeComponents.dateAndTime;
      default:
        throw ArgumentError('invalid match_date_time_components: $value');
    }
  }

  GroupAlertBehavior _parseGroupAlertBehavior(String value) {
    switch (value) {
      case "all":
        return GroupAlertBehavior.all;
      case "summary":
        return GroupAlertBehavior.summary;
      case "children":
        return GroupAlertBehavior.children;
      default:
        throw ArgumentError('invalid group_alert_behavior: $value');
    }
  }

  Color? _parseColor(String? hex) {
    if (hex == null) return null;
    hex = hex.replaceFirst('#', '');
    if (hex.length == 6) hex = 'FF$hex';
    return Color(int.parse(hex, radix: 16));
  }

  AndroidBitmap<Object>? _parseActionIcon(String? value, String type) {
    if (value == null) return null;
    if (type == "bytes") return ByteArrayAndroidBitmap.fromBase64String(value);
    if (type == "file_path") {
      return FilePathAndroidBitmap(value);
    }
    return DrawableResourceAndroidBitmap(value);
  }

  AndroidNotificationSound? _parseSound(Map<String, dynamic> args) {
    final raw = args['sound'] as String?;
    final uri = args['sound_uri'] as String?;
    if (uri == null) {
      return raw == null ? null : RawResourceAndroidNotificationSound(raw);
    }
    final parsed = Uri.tryParse(uri);
    if (raw != null || parsed == null ||
        !const {'content', 'android.resource'}.contains(parsed.scheme) ||
        parsed.host.isEmpty || parsed.path.length < 2) {
      throw ArgumentError('invalid sound_uri or conflicting sound');
    }
    return UriAndroidNotificationSound(uri);
  }

  AndroidBitmap<Object>? _parseLargeIcon(String? value, String type) {
    if (value == null) return null;
    if (type == "bytes") return ByteArrayAndroidBitmap.fromBase64String(value);
    if (type == "file_path") {
      return FilePathAndroidBitmap(value);
    }
    return DrawableResourceAndroidBitmap(value);
  }

  NotificationVisibility? _parseVisibility(String? value) {
    if (value == null) return null;
    switch (value) {
      case "public":
        return NotificationVisibility.public;
      case "private":
        return NotificationVisibility.private;
      case "secret":
        return NotificationVisibility.secret;
      default:
        throw ArgumentError('invalid visibility: $value');
    }
  }

  AndroidNotificationCategory? _parseCategory(String? value) {
    if (value == null) return null;
    switch (value) {
      case "alarm":
        return AndroidNotificationCategory.alarm;
      case "call":
        return AndroidNotificationCategory.call;
      case "email":
        return AndroidNotificationCategory.email;
      case "error":
        return AndroidNotificationCategory.error;
      case "event":
        return AndroidNotificationCategory.event;
      case "message":
        return AndroidNotificationCategory.message;
      case "navigation":
        return AndroidNotificationCategory.navigation;
      case "progress":
        return AndroidNotificationCategory.progress;
      case "promo":
        return AndroidNotificationCategory.promo;
      case "recommendation":
        return AndroidNotificationCategory.recommendation;
      case "reminder":
        return AndroidNotificationCategory.reminder;
      case "service":
        return AndroidNotificationCategory.service;
      case "social":
        return AndroidNotificationCategory.social;
      case "status":
        return AndroidNotificationCategory.status;
      case "stopwatch":
        return AndroidNotificationCategory.stopwatch;
      case "transport":
        return AndroidNotificationCategory.transport;
      case "workout":
        return AndroidNotificationCategory.workout;
      default:
        throw ArgumentError('invalid category: $value');
    }
  }

  SemanticAction _parseSemanticAction(String value) {
    switch (value) {
      case "none":
        return SemanticAction.none;
      case "reply":
        return SemanticAction.reply;
      case "mark_as_read":
        return SemanticAction.markAsRead;
      case "mark_as_unread":
        return SemanticAction.markAsUnread;
      case "delete":
        return SemanticAction.delete;
      case "archive":
        return SemanticAction.archive;
      case "mute":
        return SemanticAction.mute;
      case "unmute":
        return SemanticAction.unmute;
      case "thumbs_up":
        return SemanticAction.thumbsUp;
      case "thumbs_down":
        return SemanticAction.thumbsDown;
      case "call":
        return SemanticAction.call;
      default:
        throw ArgumentError('invalid semantic_action: $value');
    }
  }

  Person _parsePerson(Map<String, dynamic> data) {
    AndroidIcon<Object>? icon;
    final iconValue = data["icon"] as String?;
    if (iconValue != null) {
      switch (data["icon_type"] as String? ?? "drawable_resource") {
        case "file_path":
          icon = BitmapFilePathAndroidIcon(iconValue);
          break;
        case "content_uri":
          icon = ContentUriAndroidIcon(iconValue);
          break;
        default:
          icon = DrawableResourceAndroidIcon(iconValue);
      }
    }
    return Person(
      name: data["name"] as String?,
      key: data["key"] as String?,
      bot: data["bot"] as bool? ?? false,
      important: data["important"] as bool? ?? false,
      uri: data["uri"] as String?,
      icon: icon,
    );
  }

  StyleInformation? _parseStyleInformation(Map<String, dynamic>? style) {
    if (style == null) return null;
    switch (style["type"]) {
      case "big_text":
        return BigTextStyleInformation(
          style["big_text"] as String,
          contentTitle: style["content_title"] as String?,
          summaryText: style["summary_text"] as String?,
        );
      case "big_picture":
        final bitmapType = style["bitmap_type"] as String;
        final bitmapValue = style["bitmap_value"] as String;
        final bitmap = _parseLargeIcon(bitmapValue, bitmapType)!;
        final largeIcon = _parseLargeIcon(
          style["large_icon_value"] as String?,
          style["large_icon_type"] as String? ?? "drawable_resource",
        );
        return BigPictureStyleInformation(
          bitmap,
          contentTitle: style["content_title"] as String?,
          summaryText: style["summary_text"] as String?,
          largeIcon: largeIcon,
          hideExpandedLargeIcon: style["hide_expanded_large_icon"] as bool? ?? false,
        );
      case "inbox":
        final lines = (style["lines"] as List<dynamic>).cast<String>();
        return InboxStyleInformation(
          lines,
          contentTitle: style["content_title"] as String?,
          summaryText: style["summary_text"] as String?,
        );
      case "messaging":
        final messages = ((style["messages"] as List<dynamic>?) ?? [])
            .map((message) {
              final m = Map<String, dynamic>.from(message as Map);
              return Message(
                m["text"] as String,
                DateTime.fromMillisecondsSinceEpoch(m["timestamp_ms"] as int),
                m["person"] != null
                    ? _parsePerson(Map<String, dynamic>.from(m["person"] as Map))
                    : null,
              );
            })
            .toList();
        return MessagingStyleInformation(
          _parsePerson(Map<String, dynamic>.from(style["person"] as Map)),
          conversationTitle: style["conversation_title"] as String?,
          groupConversation: style["group_conversation"] as bool? ?? false,
          messages: messages,
        );
      default:
        throw ArgumentError('invalid style type: ${style["type"]}');
    }
  }

  RepeatInterval _parseRepeatInterval(String value) {
    switch (value) {
      case "every_minute":
        return RepeatInterval.everyMinute;
      case "hourly":
        return RepeatInterval.hourly;
      case "daily":
        return RepeatInterval.daily;
      case "weekly":
        return RepeatInterval.weekly;
      default:
        throw ArgumentError('invalid repeat_interval: $value');
    }
  }

  AndroidServiceStartType _parseServiceStartType(String value) {
    switch (value) {
      case "start_not_sticky":
        return AndroidServiceStartType.startNotSticky;
      case "start_redeliver_intent":
        return AndroidServiceStartType.startRedeliverIntent;
      default:
        throw ArgumentError('invalid start_type: $value');
    }
  }

  Set<AndroidServiceForegroundType>? _parseForegroundServiceTypes(
      List<dynamic>? values) {
    if (values == null || values.isEmpty) return null;
    final map = <String, AndroidServiceForegroundType>{
      "data_sync": AndroidServiceForegroundType.foregroundServiceTypeDataSync,
      "media_playback": AndroidServiceForegroundType.foregroundServiceTypeMediaPlayback,
      "phone_call": AndroidServiceForegroundType.foregroundServiceTypePhoneCall,
      "location": AndroidServiceForegroundType.foregroundServiceTypeLocation,
      "connected_device": AndroidServiceForegroundType.foregroundServiceTypeConnectedDevice,
      "media_projection": AndroidServiceForegroundType.foregroundServiceTypeMediaProjection,
      "camera": AndroidServiceForegroundType.foregroundServiceTypeCamera,
      "microphone": AndroidServiceForegroundType.foregroundServiceTypeMicrophone,
      "health": AndroidServiceForegroundType.foregroundServiceTypeHealth,
      "remote_messaging": AndroidServiceForegroundType.foregroundServiceTypeRemoteMessaging,
      "system_exempted": AndroidServiceForegroundType.foregroundServiceTypeSystemExempted,
      "short_service": AndroidServiceForegroundType.foregroundServiceTypeShortService,
      "special_use": AndroidServiceForegroundType.foregroundServiceTypeSpecialUse,
    };
    final result = <AndroidServiceForegroundType>{};
    for (final v in values) {
      final type = map[v as String];
      if (type == null) {
        throw ArgumentError('invalid foreground_service_type: $v');
      }
      result.add(type);
    }
    return result;
  }

  NotificationDetails _buildNotificationDetails({
    String? tag,
    required String channelId,
    required String channelName,
    required String channelDescription,
    required Importance importance,
    required Priority priority,
    required bool playSound,
    required bool enableVibration,
    required List<AndroidNotificationAction> actions,
    StyleInformation? styleInformation,
    bool showProgress = false,
    int maxProgress = 0,
    int progress = 0,
    bool indeterminate = false,
    String? groupKey,
    bool setAsGroupSummary = false,
    GroupAlertBehavior groupAlertBehavior = GroupAlertBehavior.all,
    String? icon,
    AndroidBitmap<Object>? largeIcon,
    Color? color,
    bool colorized = false,
    AndroidNotificationSound? sound,
    bool ongoing = false,
    bool autoCancel = true,
    bool silent = false,
    bool onlyAlertOnce = false,
    NotificationVisibility? visibility,
    String? subText,
    NotificationDismissedIsolate? dismissIsolate,
    bool channelBypassDnd = false,
    Int64List? vibrationPattern,
    int? timeoutAfter,
    AndroidNotificationCategory? category,
    bool fullScreenIntent = false,
    int? when,
    bool showWhen = true,
    bool usesChronometer = false,
    bool chronometerCountDown = false,
  }) {
    final androidDetails = AndroidNotificationDetails(
      channelId,
      channelName,
      tag: tag,
      channelDescription: channelDescription,
      importance: importance,
      priority: priority,
      playSound: playSound,
      enableVibration: enableVibration,
      actions: actions,
      styleInformation: styleInformation,
      showProgress: showProgress,
      maxProgress: maxProgress,
      progress: progress,
      indeterminate: indeterminate,
      groupKey: groupKey,
      setAsGroupSummary: setAsGroupSummary,
      groupAlertBehavior: groupAlertBehavior,
      icon: icon,
      largeIcon: largeIcon,
      color: color,
      colorized: colorized,
      sound: sound,
      ongoing: ongoing,
      autoCancel: autoCancel,
      silent: silent,
      onlyAlertOnce: onlyAlertOnce,
      visibility: visibility,
      subText: subText,
      dismissIsolate: dismissIsolate,
      channelBypassDnd: channelBypassDnd,
      vibrationPattern: vibrationPattern,
      timeoutAfter: timeoutAfter,
      category: category,
      fullScreenIntent: fullScreenIntent,
      when: when,
      showWhen: showWhen,
      usesChronometer: usesChronometer,
      chronometerCountDown: chronometerCountDown,
    );
    return NotificationDetails(android: androidDetails);
  }

  List<AndroidNotificationAction> _parseActions(List<dynamic> raw) {
    return raw
        .map((action) {
          final data = Map<String, dynamic>.from(action as Map);
          final inputs = ((data["inputs"] as List<dynamic>?) ?? [])
              .map((input) {
                final inputData = Map<String, dynamic>.from(input as Map);
                return AndroidNotificationActionInput(
                  label: inputData["label"] as String?,
                  choices: ((inputData["choices"] as List<dynamic>?) ?? [])
                      .cast<String>(),
                  allowFreeFormInput:
                      inputData["allow_free_form_input"] as bool? ?? true,
                  allowedMimeTypes:
                      (((inputData["allowed_mime_types"] as List<dynamic>?) ?? [])
                              .cast<String>())
                          .toSet(),
                );
              })
              .toList();
          return AndroidNotificationAction(
            data["id"] as String,
            data["title"] as String,
            titleColor: _parseColor(data["title_color"] as String?),
            icon: _parseActionIcon(
                data["icon"] as String?,
                data["icon_type"] as String? ?? "drawable_resource"),
            contextual: data["contextual"] as bool? ?? false,
            showsUserInterface: data["shows_user_interface"] as bool? ?? true,
            allowGeneratedReplies:
                data["allow_generated_replies"] as bool? ?? false,
            inputs: inputs,
            cancelNotification: data["cancel_notification"] as bool? ?? true,
            semanticAction:
                _parseSemanticAction(data["semantic_action"] as String? ?? "none"),
            invisible: data["invisible"] as bool? ?? false,
          );
        })
        .toList();
  }

  Future<dynamic> _onMethod(String name, dynamic args) async {
    try {
      switch (name) {
        case "enable_background_scheduling":
          final prefs = await SharedPreferences.getInstance();
          if (!await prefs.setString('notification_scheduler_socket', args["path"] as String) ||
              !await prefs.setStringList('notification_scheduler_actions', List<String>.from(args["actions"]))) {
            throw StateError('Could not register the background scheduler');
          }
          return "ok";
        case "show_notification":
          final a = Map<String, dynamic>.from(args as Map);
          final importance = _parseImportance(a["importance"] as String);
          final rawStyle = a["style"];
          final styleInfo = _parseStyleInformation(
              rawStyle != null ? Map<String, dynamic>.from(rawStyle as Map) : null);
          await _showNotification(
            a["id"] as int,
            a["title"] as String,
            a["body"] as String,
            tag: a["tag"] as String?,
            payload: a["payload"] as String,
            channelId: a["channel_id"] as String,
            channelName: a["channel_name"] as String,
            channelDescription: a["channel_description"] as String,
            importance: importance,
            priority: _priorityFromImportance(importance),
            playSound: a["play_sound"] as bool,
            enableVibration: a["enable_vibration"] as bool,
            actions: _parseActions(a["actions"] as List<dynamic>),
            styleInformation: styleInfo,
            showProgress: a["show_progress"] as bool? ?? false,
            maxProgress: a["max_progress"] as int? ?? 0,
            progress: a["progress"] as int? ?? 0,
            indeterminate: a["indeterminate"] as bool? ?? false,
            groupKey: a["group_key"] as String?,
            setAsGroupSummary: a["set_as_group_summary"] as bool? ?? false,
            groupAlertBehavior: _parseGroupAlertBehavior(
                a["group_alert_behavior"] as String? ?? "all"),
            icon: a["icon"] as String?,
            largeIcon: _parseLargeIcon(
                a["large_icon"] as String?,
                a["large_icon_type"] as String? ?? "drawable_resource"),
            color: _parseColor(a["color"] as String?),
            colorized: a["colorized"] as bool? ?? false,
            sound: _parseSound(a),
            ongoing: a["ongoing"] as bool? ?? false,
            autoCancel: a["auto_cancel"] as bool? ?? true,
            silent: a["silent"] as bool? ?? false,
            onlyAlertOnce: a["only_alert_once"] as bool? ?? false,
            visibility: _parseVisibility(a["visibility"] as String?),
            subText: a["sub_text"] as String?,
            dismissIsolate: _dismissIsolate(a["dismiss_mode"] as String?),
            channelBypassDnd: a["channel_bypass_dnd"] as bool? ?? false,
            vibrationPattern: a["vibration_pattern"] != null
                ? Int64List.fromList(
                    (a["vibration_pattern"] as List<dynamic>).cast<int>())
                : null,
            timeoutAfter: a["timeout_after"] as int?,
            category: _parseCategory(a["category"] as String?),
            fullScreenIntent: a["full_screen_intent"] as bool? ?? false,
          );
          return "ok";
        case "schedule_notification":
          final a = Map<String, dynamic>.from(args as Map);
          final importance = _parseImportance(a["importance"] as String);
          final rawStyle = a["style"];
          final styleInfo = _parseStyleInformation(
              rawStyle != null ? Map<String, dynamic>.from(rawStyle as Map) : null);
          await _scheduleNotification(
            a["id"] as int,
            a["title"] as String,
            a["body"] as String,
            scheduledEpochMs: a["scheduled_epoch_ms"] as int,
            timeZone: a["time_zone"] as String? ?? "UTC",
            payload: a["payload"] as String,
            channelId: a["channel_id"] as String,
            channelName: a["channel_name"] as String,
            channelDescription: a["channel_description"] as String,
            importance: importance,
            priority: _priorityFromImportance(importance),
            playSound: a["play_sound"] as bool,
            enableVibration: a["enable_vibration"] as bool,
            actions: _parseActions(a["actions"] as List<dynamic>),
            scheduleMode: _parseAndroidScheduleMode(
                a["schedule_mode"] as String),
            matchDateTimeComponents: _parseDateTimeComponents(
                a["match_date_time_components"] as String?),
            styleInformation: styleInfo,
            showProgress: a["show_progress"] as bool? ?? false,
            maxProgress: a["max_progress"] as int? ?? 0,
            progress: a["progress"] as int? ?? 0,
            indeterminate: a["indeterminate"] as bool? ?? false,
            groupKey: a["group_key"] as String?,
            setAsGroupSummary: a["set_as_group_summary"] as bool? ?? false,
            groupAlertBehavior: _parseGroupAlertBehavior(
                a["group_alert_behavior"] as String? ?? "all"),
            icon: a["icon"] as String?,
            largeIcon: _parseLargeIcon(
                a["large_icon"] as String?,
                a["large_icon_type"] as String? ?? "drawable_resource"),
            color: _parseColor(a["color"] as String?),
            colorized: a["colorized"] as bool? ?? false,
            sound: _parseSound(a),
            ongoing: a["ongoing"] as bool? ?? false,
            autoCancel: a["auto_cancel"] as bool? ?? true,
            silent: a["silent"] as bool? ?? false,
            onlyAlertOnce: a["only_alert_once"] as bool? ?? false,
            visibility: _parseVisibility(a["visibility"] as String?),
            subText: a["sub_text"] as String?,
            dismissIsolate: _dismissIsolate(a["dismiss_mode"] as String?),
            channelBypassDnd: a["channel_bypass_dnd"] as bool? ?? false,
            vibrationPattern: a["vibration_pattern"] != null
                ? Int64List.fromList(
                    (a["vibration_pattern"] as List<dynamic>).cast<int>())
                : null,
            timeoutAfter: a["timeout_after"] as int?,
            category: _parseCategory(a["category"] as String?),
            fullScreenIntent: a["full_screen_intent"] as bool? ?? false,
          );
          return "ok";
        case "periodically_show":
          await _ensureInitialized();
          final a = Map<String, dynamic>.from(args as Map);
          final importance = _parseImportance(a["importance"] as String);
          final rawStyle = a["style"];
          final styleInfo = _parseStyleInformation(
              rawStyle != null ? Map<String, dynamic>.from(rawStyle as Map) : null);
          final details = _buildNotificationDetails(
            channelId: a["channel_id"] as String,
            channelName: a["channel_name"] as String,
            channelDescription: a["channel_description"] as String,
            importance: importance,
            priority: _priorityFromImportance(importance),
            playSound: a["play_sound"] as bool,
            enableVibration: a["enable_vibration"] as bool,
            actions: _parseActions(a["actions"] as List<dynamic>),
            styleInformation: styleInfo,
            showProgress: a["show_progress"] as bool? ?? false,
            maxProgress: a["max_progress"] as int? ?? 0,
            progress: a["progress"] as int? ?? 0,
            indeterminate: a["indeterminate"] as bool? ?? false,
            groupKey: a["group_key"] as String?,
            setAsGroupSummary: a["set_as_group_summary"] as bool? ?? false,
            groupAlertBehavior: _parseGroupAlertBehavior(
                a["group_alert_behavior"] as String? ?? "all"),
            icon: a["icon"] as String?,
            largeIcon: _parseLargeIcon(
                a["large_icon"] as String?,
                a["large_icon_type"] as String? ?? "drawable_resource"),
            color: _parseColor(a["color"] as String?),
            colorized: a["colorized"] as bool? ?? false,
            sound: _parseSound(a),
            ongoing: a["ongoing"] as bool? ?? false,
            autoCancel: a["auto_cancel"] as bool? ?? true,
            silent: a["silent"] as bool? ?? false,
            onlyAlertOnce: a["only_alert_once"] as bool? ?? false,
            visibility: _parseVisibility(a["visibility"] as String?),
            subText: a["sub_text"] as String?,
            dismissIsolate: _dismissIsolate(a["dismiss_mode"] as String?),
            channelBypassDnd: a["channel_bypass_dnd"] as bool? ?? false,
            vibrationPattern: a["vibration_pattern"] != null
                ? Int64List.fromList(
                    (a["vibration_pattern"] as List<dynamic>).cast<int>())
                : null,
            timeoutAfter: a["timeout_after"] as int?,
            category: _parseCategory(a["category"] as String?),
          );
          await _plugin.periodicallyShow(
            id: a["id"] as int,
            title: a["title"] as String,
            body: a["body"] as String,
            notificationDetails: details,
            repeatInterval: _parseRepeatInterval(a["repeat_interval"] as String),
            androidScheduleMode: _parseAndroidScheduleMode(
                a["schedule_mode"] as String? ?? "inexact_allow_while_idle"),
            payload: a["payload"] as String,
          );
          return "ok";
        case "periodically_show_with_duration":
          await _ensureInitialized();
          final a = Map<String, dynamic>.from(args as Map);
          final durationMs = a["duration_ms"];
          if (durationMs is! int || durationMs < 60000 || durationMs > 0x7fffffff) {
            throw ArgumentError('invalid duration_ms');
          }
          final importance = _parseImportance(a["importance"] as String);
          final rawStyle = a["style"];
          final styleInfo = _parseStyleInformation(
              rawStyle != null ? Map<String, dynamic>.from(rawStyle as Map) : null);
          final details = _buildNotificationDetails(
            channelId: a["channel_id"] as String,
            channelName: a["channel_name"] as String,
            channelDescription: a["channel_description"] as String,
            importance: importance,
            priority: _priorityFromImportance(importance),
            playSound: a["play_sound"] as bool,
            enableVibration: a["enable_vibration"] as bool,
            actions: _parseActions(a["actions"] as List<dynamic>),
            styleInformation: styleInfo,
            showProgress: a["show_progress"] as bool? ?? false,
            maxProgress: a["max_progress"] as int? ?? 0,
            progress: a["progress"] as int? ?? 0,
            indeterminate: a["indeterminate"] as bool? ?? false,
            groupKey: a["group_key"] as String?,
            setAsGroupSummary: a["set_as_group_summary"] as bool? ?? false,
            groupAlertBehavior: _parseGroupAlertBehavior(
                a["group_alert_behavior"] as String? ?? "all"),
            icon: a["icon"] as String?,
            largeIcon: _parseLargeIcon(
                a["large_icon"] as String?,
                a["large_icon_type"] as String? ?? "drawable_resource"),
            color: _parseColor(a["color"] as String?),
            colorized: a["colorized"] as bool? ?? false,
            sound: _parseSound(a),
            ongoing: a["ongoing"] as bool? ?? false,
            autoCancel: a["auto_cancel"] as bool? ?? true,
            silent: a["silent"] as bool? ?? false,
            onlyAlertOnce: a["only_alert_once"] as bool? ?? false,
            visibility: _parseVisibility(a["visibility"] as String?),
            subText: a["sub_text"] as String?,
            dismissIsolate: _dismissIsolate(a["dismiss_mode"] as String?),
            channelBypassDnd: a["channel_bypass_dnd"] as bool? ?? false,
            vibrationPattern: a["vibration_pattern"] != null
                ? Int64List.fromList(
                    (a["vibration_pattern"] as List<dynamic>).cast<int>())
                : null,
            timeoutAfter: a["timeout_after"] as int?,
            category: _parseCategory(a["category"] as String?),
          );
          await _plugin.periodicallyShowWithDuration(
            id: a["id"] as int,
            title: a["title"] as String,
            body: a["body"] as String,
            notificationDetails: details,
            repeatDurationInterval: Duration(milliseconds: durationMs),
            androidScheduleMode: _parseAndroidScheduleMode(
                a["schedule_mode"] as String? ?? "inexact_allow_while_idle"),
            payload: a["payload"] as String,
          );
          return "ok";
        case "start_foreground_service":
          await _ensureInitialized();
          final a = Map<String, dynamic>.from(args as Map);
          final importance = _parseImportance(a["importance"] as String);
          final rawStyle = a["style"];
          final styleInfo = _parseStyleInformation(
              rawStyle != null ? Map<String, dynamic>.from(rawStyle as Map) : null);
          final details = _buildNotificationDetails(
            when: a["when"] as int?,
            showWhen: a["show_when"] as bool? ?? true,
            usesChronometer: a["uses_chronometer"] as bool? ?? false,
            chronometerCountDown: a["chronometer_count_down"] as bool? ?? false,
            channelId: a["channel_id"] as String,
            channelName: a["channel_name"] as String,
            channelDescription: a["channel_description"] as String,
            importance: importance,
            priority: _priorityFromImportance(importance),
            playSound: a["play_sound"] as bool,
            enableVibration: a["enable_vibration"] as bool,
            actions: _parseActions(a["actions"] as List<dynamic>),
            styleInformation: styleInfo,
            showProgress: a["show_progress"] as bool? ?? false,
            maxProgress: a["max_progress"] as int? ?? 0,
            progress: a["progress"] as int? ?? 0,
            indeterminate: a["indeterminate"] as bool? ?? false,
            groupKey: a["group_key"] as String?,
            setAsGroupSummary: a["set_as_group_summary"] as bool? ?? false,
            groupAlertBehavior: _parseGroupAlertBehavior(
                a["group_alert_behavior"] as String? ?? "all"),
            icon: a["icon"] as String?,
            largeIcon: _parseLargeIcon(
                a["large_icon"] as String?,
                a["large_icon_type"] as String? ?? "drawable_resource"),
            color: _parseColor(a["color"] as String?),
            colorized: a["colorized"] as bool? ?? false,
            sound: _parseSound(a),
            ongoing: a["ongoing"] as bool? ?? false,
            autoCancel: a["auto_cancel"] as bool? ?? true,
            silent: a["silent"] as bool? ?? false,
            onlyAlertOnce: a["only_alert_once"] as bool? ?? false,
            visibility: _parseVisibility(a["visibility"] as String?),
            subText: a["sub_text"] as String?,
            dismissIsolate: _dismissIsolate(a["dismiss_mode"] as String?),
            channelBypassDnd: a["channel_bypass_dnd"] as bool? ?? false,
            vibrationPattern: a["vibration_pattern"] != null
                ? Int64List.fromList(
                    (a["vibration_pattern"] as List<dynamic>).cast<int>())
                : null,
            timeoutAfter: a["timeout_after"] as int?,
            category: _parseCategory(a["category"] as String?),
          );
          final android = _plugin.resolvePlatformSpecificImplementation<
              AndroidFlutterLocalNotificationsPlugin>();
          if (android == null) throw Exception('Android platform not available');
          await android.startForegroundService(
            id: a["id"] as int,
            title: a["title"] as String,
            body: a["body"] as String,
            notificationDetails: details.android,
            payload: a["payload"] as String,
            startType: _parseServiceStartType(a["start_type"] as String),
            foregroundServiceTypes: _parseForegroundServiceTypes(
                a["foreground_service_types"] as List<dynamic>?),
          );
          return "ok";
        case "stop_foreground_service":
          await _ensureInitialized();
          final android = _plugin.resolvePlatformSpecificImplementation<
              AndroidFlutterLocalNotificationsPlugin>();
          if (android == null) throw Exception('Android platform not available');
          await android.stopForegroundService();
          return "ok";
        case "get_active_notifications":
          await _ensureInitialized();
          final active = await _plugin.getActiveNotifications();
          final list = active.map((n) => {
            "id": n.id,
            "title": n.title ?? "",
            "body": n.body ?? "",
            if (n.tag != null) "tag": n.tag,
            "channel_id": n.channelId ?? "",
            "payload": n.payload ?? "",
          }).toList();
          return jsonEncode(list);
        case "get_notification_app_launch_details":
          await _ensureInitialized();
          final details = await _plugin.getNotificationAppLaunchDetails();
          final response = details?.notificationResponse;
          return jsonEncode({
            "did_notification_launch_app":
                details?.didNotificationLaunchApp ?? false,
            "notification_response":
                response != null ? _notificationResponseToMap(response) : null,
          });
        case "get_pending_notifications":
          await _ensureInitialized();
          final pending = await _plugin.pendingNotificationRequests();
          final list = pending.map((n) => {
            "id": n.id,
            "title": n.title ?? "",
            "body": n.body ?? "",
            "payload": n.payload ?? "",
          }).toList();
          return jsonEncode(list);
        case "cancel":
          await _ensureInitialized();
          final a = Map<String, dynamic>.from(args as Map);
          final tag = a["tag"] as String?;
          final id = a["id"] as int;
          if (tag == null) {
            await _plugin.cancel(id: id);
          } else {
            await _bridge.invokeMethod<void>('cancelTagged', {'id': id, 'tag': tag});
          }
          return "ok";
        case "cancel_all_pending":
          await _ensureInitialized();
          await _plugin.cancelAllPendingNotifications();
          return "ok";
        case "cancel_all":
          await _ensureInitialized();
          await _plugin.cancelAll();
          return "ok";
        case "request_permissions":
          final granted = await _requestPermissions();
          return granted.toString();
        case "request_exact_alarm_permission":
          final granted = await _requestExactAlarmPermission();
          return granted.toString();
        case "are_notifications_enabled":
          await _ensureInitialized();
          final enabled = await _resolveAndroid().areNotificationsEnabled();
          return (enabled ?? false).toString();
        case "open_app_notification_settings":
          await _ensureInitialized();
          final opened = await _plugin.openAppNotificationSettings();
          return (opened ?? false).toString();
        case "can_schedule_exact_notifications":
          await _ensureInitialized();
          final can = await _resolveAndroid().canScheduleExactNotifications();
          return (can ?? false).toString();
        case "request_full_screen_intent_permission":
          await _ensureInitialized();
          final granted =
              await _resolveAndroid().requestFullScreenIntentPermission();
          return (granted ?? false).toString();
        case "has_notification_policy_access":
          await _ensureInitialized();
          final has = await _resolveAndroid().hasNotificationPolicyAccess();
          return (has ?? false).toString();
        case "request_notification_policy_access":
          await _ensureInitialized();
          final access =
              await _resolveAndroid().requestNotificationPolicyAccess();
          return (access ?? false).toString();
        case "create_notification_channel":
          await _ensureInitialized();
          final a = Map<String, dynamic>.from(args as Map);
          await _resolveAndroid().createNotificationChannel(
            AndroidNotificationChannel(
              a["channel_id"] as String,
              a["channel_name"] as String,
              description: a["channel_description"] as String?,
              groupId: a["group_id"] as String?,
              importance: _parseImportance(a["importance"] as String? ?? "default"),
              playSound: a["play_sound"] as bool? ?? true,
              sound: _parseSound(a),
              enableVibration: a["enable_vibration"] as bool? ?? true,
              vibrationPattern: a["vibration_pattern"] != null
                  ? Int64List.fromList(
                      (a["vibration_pattern"] as List<dynamic>).cast<int>())
                  : null,
              showBadge: a["show_badge"] as bool? ?? true,
              bypassDnd: a["channel_bypass_dnd"] as bool? ?? false,
            ),
          );
          return "ok";
        case "delete_notification_channel":
          await _ensureInitialized();
          final a = Map<String, dynamic>.from(args as Map);
          await _resolveAndroid()
              .deleteNotificationChannel(channelId: a["channel_id"] as String);
          return "ok";
        case "get_notification_channels":
          await _ensureInitialized();
          final channels =
              await _resolveAndroid().getNotificationChannels() ?? [];
          final list = channels
              .map((c) => {
                    "id": c.id,
                    "name": c.name,
                    "description": c.description ?? "",
                    "importance": c.importance.value,
                    "play_sound": c.playSound,
                    "enable_vibration": c.enableVibration,
                    "bypass_dnd": c.bypassDnd,
                    "show_badge": c.showBadge,
                  })
              .toList();
          return jsonEncode(list);
        case "create_notification_channel_group":
          await _ensureInitialized();
          final a = Map<String, dynamic>.from(args as Map);
          await _resolveAndroid().createNotificationChannelGroup(
            AndroidNotificationChannelGroup(
              a["group_id"] as String,
              a["name"] as String,
              description: a["description"] as String?,
            ),
          );
          return "ok";
        case "delete_notification_channel_group":
          await _ensureInitialized();
          final a = Map<String, dynamic>.from(args as Map);
          await _resolveAndroid()
              .deleteNotificationChannelGroup(groupId: a["group_id"] as String);
          return "ok";
      }
      throw ArgumentError('unknown method: $name');
    } on PlatformException catch (error) {
      return "error:${error.code}: ${error.message}";
    } catch (e) {
      return "error:${e.runtimeType}: $e";
    }
  }

  Future<void> _showNotification(
    int id,
    String title,
    String body, {
    String? tag,
    required String payload,
    required String channelId,
    required String channelName,
    required String channelDescription,
    required Importance importance,
    required Priority priority,
    required bool playSound,
    required bool enableVibration,
    required List<AndroidNotificationAction> actions,
    StyleInformation? styleInformation,
    bool showProgress = false,
    int maxProgress = 0,
    int progress = 0,
    bool indeterminate = false,
    String? groupKey,
    bool setAsGroupSummary = false,
    GroupAlertBehavior groupAlertBehavior = GroupAlertBehavior.all,
    String? icon,
    AndroidBitmap<Object>? largeIcon,
    Color? color,
    bool colorized = false,
    AndroidNotificationSound? sound,
    bool ongoing = false,
    bool autoCancel = true,
    bool silent = false,
    bool onlyAlertOnce = false,
    NotificationVisibility? visibility,
    String? subText,
    NotificationDismissedIsolate? dismissIsolate,
    bool channelBypassDnd = false,
    Int64List? vibrationPattern,
    int? timeoutAfter,
    AndroidNotificationCategory? category,
    bool fullScreenIntent = false,
  }) async {
    final initialized = await _ensureInitialized();
    if (!initialized) {
      throw Exception('Notification plugin failed to initialize');
    }


    final details = _buildNotificationDetails(
      tag: tag,
      channelId: channelId,
      channelName: channelName,
      channelDescription: channelDescription,
      importance: importance,
      priority: priority,
      playSound: playSound,
      enableVibration: enableVibration,
      actions: actions,
      styleInformation: styleInformation,
      showProgress: showProgress,
      maxProgress: maxProgress,
      progress: progress,
      indeterminate: indeterminate,
      groupKey: groupKey,
      setAsGroupSummary: setAsGroupSummary,
      groupAlertBehavior: groupAlertBehavior,
      icon: icon,
      largeIcon: largeIcon,
      color: color,
      colorized: colorized,
      sound: sound,
      ongoing: ongoing,
      autoCancel: autoCancel,
      silent: silent,
      onlyAlertOnce: onlyAlertOnce,
      visibility: visibility,
      subText: subText,
      dismissIsolate: dismissIsolate,
      channelBypassDnd: channelBypassDnd,
      vibrationPattern: vibrationPattern,
      timeoutAfter: timeoutAfter,
      category: category,
      fullScreenIntent: fullScreenIntent,
    );

    await _plugin.show(id: id, title: title, body: body, notificationDetails: details, payload: payload);
  }

  Future<void> _scheduleNotification(
    int id,
    String title,
    String body, {
    required int scheduledEpochMs,
    required String timeZone,
    required String payload,
    required String channelId,
    required String channelName,
    required String channelDescription,
    required Importance importance,
    required Priority priority,
    required bool playSound,
    required bool enableVibration,
    required List<AndroidNotificationAction> actions,
    required AndroidScheduleMode scheduleMode,
    required DateTimeComponents? matchDateTimeComponents,
    StyleInformation? styleInformation,
    bool showProgress = false,
    int maxProgress = 0,
    int progress = 0,
    bool indeterminate = false,
    String? groupKey,
    bool setAsGroupSummary = false,
    GroupAlertBehavior groupAlertBehavior = GroupAlertBehavior.all,
    String? icon,
    AndroidBitmap<Object>? largeIcon,
    Color? color,
    bool colorized = false,
    AndroidNotificationSound? sound,
    bool ongoing = false,
    bool autoCancel = true,
    bool silent = false,
    bool onlyAlertOnce = false,
    NotificationVisibility? visibility,
    String? subText,
    NotificationDismissedIsolate? dismissIsolate,
    bool channelBypassDnd = false,
    Int64List? vibrationPattern,
    int? timeoutAfter,
    AndroidNotificationCategory? category,
    bool fullScreenIntent = false,
  }) async {
    final initialized = await _ensureInitialized();
    if (!initialized) {
      throw Exception('Notification plugin failed to initialize');
    }

    final scheduledDate = tz.TZDateTime.from(
      DateTime.fromMillisecondsSinceEpoch(scheduledEpochMs, isUtc: true),
      // One-offs retain their exact instant, including the repeated DST hour.
      matchDateTimeComponents == null ? tz.UTC : tz.getLocation(timeZone),
    );

    final details = _buildNotificationDetails(
      channelId: channelId,
      channelName: channelName,
      channelDescription: channelDescription,
      importance: importance,
      priority: priority,
      playSound: playSound,
      enableVibration: enableVibration,
      actions: actions,
      styleInformation: styleInformation,
      showProgress: showProgress,
      maxProgress: maxProgress,
      progress: progress,
      indeterminate: indeterminate,
      groupKey: groupKey,
      setAsGroupSummary: setAsGroupSummary,
      groupAlertBehavior: groupAlertBehavior,
      icon: icon,
      largeIcon: largeIcon,
      color: color,
      colorized: colorized,
      sound: sound,
      ongoing: ongoing,
      autoCancel: autoCancel,
      silent: silent,
      onlyAlertOnce: onlyAlertOnce,
      visibility: visibility,
      subText: subText,
      dismissIsolate: dismissIsolate,
      channelBypassDnd: channelBypassDnd,
      vibrationPattern: vibrationPattern,
      timeoutAfter: timeoutAfter,
      category: category,
      fullScreenIntent: fullScreenIntent,
    );

    await _plugin.zonedSchedule(
      id: id,
      title: title,
      body: body,
      scheduledDate: scheduledDate,
      notificationDetails: details,
      androidScheduleMode: scheduleMode,
      payload: payload,
      matchDateTimeComponents: matchDateTimeComponents,
    );
  }

  AndroidFlutterLocalNotificationsPlugin _resolveAndroid() {
    final android = _plugin.resolvePlatformSpecificImplementation<
        AndroidFlutterLocalNotificationsPlugin>();
    if (android == null) {
      throw Exception('Android platform not available');
    }
    return android;
  }

  Future<bool> _requestPermissions() async {
    await _ensureInitialized();

    final android = _plugin.resolvePlatformSpecificImplementation<
        AndroidFlutterLocalNotificationsPlugin>();
    if (android == null) return false;

    final granted = await android.requestNotificationsPermission();
    return granted ?? false;
  }

  Future<bool> _requestExactAlarmPermission() async {
    await _ensureInitialized();

    final android = _plugin.resolvePlatformSpecificImplementation<
        AndroidFlutterLocalNotificationsPlugin>();
    if (android == null) return false;

    final granted = await android.requestExactAlarmsPermission();
    return granted ?? false;
  }
}
