import 'dart:async';
import 'dart:convert';

import 'package:flet/flet.dart';
import 'package:flet_android_notifications/src/notifications_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:timezone/timezone.dart' as tz;

class TestControl extends Fake implements Control {
  Future<dynamic> Function(String, dynamic)? listener;
  final events = <String>[];
  @override
  bool hasEventHandler(String name) => name != 'notification_posted';
  void Function(String)? beforeEvent;

  @override
  void addInvokeMethodListener(
    Future<dynamic> Function(String, dynamic) value,
  ) {
    listener = value;
  }

  @override
  void removeInvokeMethodListener(
    Future<dynamic> Function(String, dynamic) value,
  ) {
    if (listener == value) listener = null;
  }

  @override
  void triggerEvent(String eventName, [dynamic data]) {
    expect(eventName, 'notification_tap');
    beforeEvent?.call(data as String);
    events.add(data as String);
  }
}

class PostedControl extends TestControl {
  @override
  bool hasEventHandler(String name) => name == 'notification_posted';

  @override
  void triggerEvent(String eventName, [dynamic data]) {
    expect(eventName, 'notification_posted');
    events.add(data as String);
  }
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('dexterous.com/flutter/local_notifications');
  const queueKey = 'flet_android_notifications_background_responses';
  late TestControl control;
  late NotificationsService service;
  late List<MethodCall> calls;
  late Future<dynamic> Function(MethodCall) native;

  Future<dynamic> invoke(String name, [dynamic args]) =>
      control.listener!(name, args);

  Map<String, dynamic> scheduleArgs(DateTime instant, {
    String? timeZone,
    String? components,
  }) => {
    'id': 8,
    'title': 'Reminder',
    'body': 'Body',
    'scheduled_epoch_ms': instant.millisecondsSinceEpoch,
    if (timeZone != null) 'time_zone': timeZone,
    'match_date_time_components': components,
    'payload': '',
    'importance': 'default',
    'channel_id': 'reminders',
    'channel_name': 'Reminders',
    'channel_description': '',
    'play_sound': false,
    'enable_vibration': false,
    'actions': <dynamic>[],
    'schedule_mode': 'inexact_allow_while_idle',
  };

  Map<dynamic, dynamic> scheduledPayload() =>
      calls.lastWhere((c) => c.method == 'zonedSchedule').arguments as Map;

  Future<void> tap(int id) async {
    await binding.defaultBinaryMessenger.handlePlatformMessage(
      channel.name,
      const StandardMethodCodec().encodeMethodCall(MethodCall(
        'didReceiveNotificationResponse',
        {'notificationId': id, 'notificationResponseType': 0, 'payload': 'tap'},
      )),
      (_) {},
    );
  }

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    AndroidFlutterLocalNotificationsPlugin.registerWith();
    SharedPreferences.setMockInitialValues({});
    calls = [];
    native = (call) async {
      if (call.method == 'getNotificationAppLaunchDetails') return null;
      return true;
    };
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) {
      calls.add(call);
      return native(call);
    });
    control = TestControl();
    service = NotificationsService(control: control);
  });

  tearDown(() {
    service.dispose();
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
    debugDefaultTargetPlatformOverride = null;
  });

  test('replay failure does not complete initialization twice', () async {
    native = (call) async {
      if (call.method == 'getNotificationAppLaunchDetails') {
        throw PlatformException(code: 'replay_failed');
      }
      return true;
    };
    service.init();
    expect(await invoke('are_notifications_enabled'), 'true');
    expect(await invoke('are_notifications_enabled'), 'true');
    expect(calls.where((c) => c.method == 'initialize'), hasLength(1));
  });

  test('failed initialization retries once for concurrent callers', () async {
    final firstAttempt = Completer<bool>();
    var attempts = 0;
    native = (call) async {
      if (call.method == 'initialize') {
        attempts++;
        return attempts == 1 ? firstAttempt.future : true;
      }
      return call.method == 'getNotificationAppLaunchDetails' ? null : true;
    };
    service.init();
    final waiting = invoke('are_notifications_enabled');
    firstAttempt.completeError(PlatformException(code: 'init_failed'));
    await waiting;
    await Future.wait([
      invoke('are_notifications_enabled'),
      invoke('are_notifications_enabled'),
    ]);
    expect(attempts, 2);
  });

  test('launch and queued background actions replay once in order', () async {
    final queued = jsonEncode({'action_id': 'stop', 'notification_id': 2});
    SharedPreferences.setMockInitialValues({
      queueKey: [queued],
    });
    native = (call) async {
      if (call.method == 'getNotificationAppLaunchDetails') {
        return {
          'notificationLaunchedApp': true,
          'notificationResponse': {
            'notificationId': 1,
            'notificationResponseType': 0,
            'payload': 'launch',
          },
        };
      }
      return true;
    };
    service.init();
    await invoke('are_notifications_enabled');
    await invoke('are_notifications_enabled');
    expect(control.events, hasLength(2));
    expect(jsonDecode(control.events.first)['payload'], 'launch');
    final migrated = jsonDecode(control.events.last);
    expect(migrated['action_id'], 'stop');
    expect(migrated['event_id'], isNotEmpty);
    await invoke('ack_notification', {'event_id': migrated['event_id']});
    expect(
      (await SharedPreferences.getInstance()).getStringList(queueKey),
      isNull,
    );
  });

  test('URI and resource sounds stay distinct on notifications and channels', () async {
    service.init();
    final args = {...scheduleArgs(DateTime.utc(2030)), 'play_sound': true};
    const uri = 'content://0@media/internal/audio/media/51?canonical=1';
    for (final (key, value, source) in [('sound', 'beep', 0), ('sound_uri', uri, 1)]) {
      for (final method in ['show_notification', 'schedule_notification', 'create_notification_channel']) {
        expect(await invoke(method, {...args, key: value}), 'ok');
        final data = calls.last.arguments as Map;
        final details = data['platformSpecifics'] ?? data;
        expect(details['sound'], value);
        expect(details['soundSource'], source);
      }
    }
    expect(await invoke('show_notification', {...args, 'sound': 'beep', 'sound_uri': uri}),
        contains('invalid sound_uri'));
  });

  test('tagged display, image bytes and separate cancellation paths', () async {
    const bridge = MethodChannel('flet_android_notifications/bridge');
    final routed = <MethodCall>[];
    binding.defaultBinaryMessenger.setMockMethodCallHandler(bridge, (call) async {
      routed.add(call);
      return null;
    });
    addTearDown(() => binding.defaultBinaryMessenger.setMockMethodCallHandler(bridge, null));
    service.init();
    final args = scheduleArgs(DateTime.utc(2030));
    expect(await invoke('show_notification', {
      ...args, 'tag': 'mail', 'large_icon_type': 'bytes', 'large_icon': 'Ag==',
      'style': {'type': 'big_picture', 'bitmap_type': 'bytes', 'bitmap_value': '/w==',
        'large_icon_type': 'bytes', 'large_icon_value': 'Aw=='},
    }), 'ok');
    final data = calls.lastWhere((c) => c.method == 'show').arguments['platformSpecifics'];
    expect(data['tag'], 'mail');
    expect(data['largeIcon'], [2]);
    expect(data['styleInformation']['bigPicture'], [255]);
    expect(data['styleInformation']['largeIcon'], [3]);
    expect(await invoke('cancel', {'id': 8, 'tag': 'mail'}), 'ok');
    expect(routed.last.method, 'cancelTagged');
    expect(routed.last.arguments, {'id': 8, 'tag': 'mail'});
    expect(await invoke('cancel_all_pending'), 'ok');
    expect(calls.last.method, 'cancelAllPendingNotifications');
    expect(calls.where((c) => c.method == 'cancelAll' || c.method == 'cancel'), isEmpty);
  });

  test('unsafe restart modes and overflowing intervals never reach Android', () async {
    service.init();
    final args = scheduleArgs(DateTime.utc(2030));
    for (final mode in ['start_sticky', 'start_sticky_compatibility']) {
      expect(await invoke('start_foreground_service', {...args, 'start_type': mode}),
          contains('invalid start_type'));
    }
    expect(await invoke('periodically_show_with_duration',
        {...args, 'duration_ms': 2160000000}), contains('invalid duration_ms'));
    expect(calls.where((c) => c.method == 'startForegroundService' ||
        c.method == 'periodicallyShowWithDuration'), isEmpty);
  });

  test('foreground start and stop reach the native plugin', () async {
    service.init();
    expect(
      await invoke('start_foreground_service', {
        'id': 7,
        'title': 'Hosting',
        'body': 'Running',
        'payload': '',
        'importance': 'low',
        'channel_id': 'hosting',
        'channel_name': 'Hosting',
        'channel_description': '',
        'play_sound': false,
        'enable_vibration': false,
        'actions': <dynamic>[],
        'uses_chronometer': true,
        'when': 1000,
        'start_type': 'start_not_sticky',
      }),
      'ok',
    );
    expect(await invoke('stop_foreground_service'), 'ok');
    expect(
      calls.where((c) => c.method == 'startForegroundService'),
      hasLength(1),
    );
    expect(
      calls.where((c) => c.method == 'stopForegroundService'),
      hasLength(1),
    );
  });

  for (final components in [
    'time', 'day_of_week_and_time', 'day_of_month_and_time', 'date_and_time',
  ].asMap().entries) {
    test('calendar recurrence ${components.value} preserves local time across DST', () async {
      service.init();
      for (final date in [
        ('2026-10-24T06:00:00Z', '2026-10-24T09:00:00'),
        ('2026-10-25T07:00:00Z', '2026-10-25T09:00:00'),
        ('2027-03-27T07:00:00Z', '2027-03-27T09:00:00'),
        ('2027-03-28T06:00:00Z', '2027-03-28T09:00:00'),
      ]) {
        expect(await invoke('schedule_notification', scheduleArgs(
          DateTime.parse(date.$1),
          timeZone: 'Europe/Bucharest', components: components.value,
        )), 'ok');
        expect(scheduledPayload()['timeZoneName'], 'Europe/Bucharest');
        expect(scheduledPayload()['scheduledDateTime'], date.$2);
        expect(scheduledPayload()['matchDateTimeComponents'], components.key);
      }
    });
  }

  test('per-notification zones and legacy payloads ignore global local zone', () async {
    service.init();
    await invoke('are_notifications_enabled');
    tz.setLocalLocation(tz.getLocation('Asia/Tokyo'));
    for (final zone in [
      ('Europe/Bucharest', '2026-10-24T00:30:00'),
      ('America/New_York', '2026-10-23T17:30:00'),
      ('US/Eastern', '2026-10-23T17:30:00'),
      ('UTC', '2026-10-23T21:30:00'),
      (null, '2026-10-23T21:30:00'),
    ]) {
      expect(await invoke('schedule_notification', scheduleArgs(
        DateTime.parse('2026-10-23T21:30:00Z'),
        timeZone: zone.$1, components: 'day_of_week_and_time',
      )), 'ok');
      expect(scheduledPayload()['timeZoneName'], zone.$1 ?? 'UTC');
      expect(scheduledPayload()['scheduledDateTime'], zone.$2);
    }
    expect(tz.local.name, 'Asia/Tokyo');
  });

  test('one-offs preserve both instants in the repeated autumn hour', () async {
    service.init();
    final lastOctoberDay = DateTime.utc(DateTime.now().year + 1, 11, 0);
    final transitionDay = lastOctoberDay.day - lastOctoberDay.weekday % 7;
    for (final hour in [0, 1]) {
      final instant = DateTime.utc(lastOctoberDay.year, 10, transitionDay, hour, 30);
      expect(await invoke('schedule_notification', scheduleArgs(
        instant, timeZone: 'Europe/Bucharest',
      )), 'ok');
      expect(scheduledPayload()['timeZoneName'], anyOf('UTC', 'Etc/UTC'));
      expect(scheduledPayload()['scheduledDateTime'], instant.toIso8601String().split('.').first);
      expect(scheduledPayload().containsKey('matchDateTimeComponents'), isFalse);
    }
  });

  test('unknown recurrence timezone fails before scheduling natively', () async {
    service.init();
    final result = await invoke('schedule_notification', scheduleArgs(
      DateTime.utc(2030), timeZone: 'Not/A_Zone', components: 'time',
    ));
    expect(result, startsWith('error:'));
    expect(calls.where((c) => c.method == 'zonedSchedule'), isEmpty);
  });

  for (final accepted in [true, false]) {
    test('background dismissal dispatch accepted=$accepted', () async {
      const worker = MethodChannel('flet_android_background');
      final dispatched = <MethodCall>[];
      binding.defaultBinaryMessenger.setMockMethodCallHandler(worker, (call) async {
        dispatched.add(call);
        return accepted;
      });
      addTearDown(() => binding.defaultBinaryMessenger.setMockMethodCallHandler(worker, null));
      await notificationTapBackground(const NotificationResponse(
        id: 17,
        payload: 'example',
        notificationResponseType: NotificationResponseType.notificationDismissed,
      ));
      expect(dispatched.single.method, 'dispatch_notification');
      expect(dispatched.single.arguments['response_type'], 'notificationDismissed');
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      final queued = prefs.getKeys().where((key) => key.startsWith('${queueKey}_'));
      expect(queued.length, accepted ? 0 : 1);
      if (!accepted) {
        expect(jsonDecode(prefs.getString(queued.single)!)['notification_id'], 17);
      }
    });
  }

  test('overlapping background callbacks persist separate entries', () async {
    await Future.wait(
      List.generate(
        25,
        (id) => notificationTapBackground(
          NotificationResponse(
            id: id,
            actionId: 'reply',
            notificationResponseType:
                NotificationResponseType.selectedNotificationAction,
          ),
        ),
      ),
    );
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    final keys = prefs.getKeys().where((key) => key.startsWith('${queueKey}_'));
    expect(keys, hasLength(25));
    expect(
      keys
          .map((key) => jsonDecode(prefs.getString(key)!)['notification_id'])
          .toSet(),
      Set.from(List.generate(25, (id) => id)),
    );
  });

  for (final legacy in [false, true]) {
    test(
      'failed handoff retains undelivered entries (legacy=$legacy)',
      () async {
        SharedPreferences.setMockInitialValues(
          legacy
              ? {
                  queueKey: ['first', 'second'],
                }
              : {'${queueKey}_001': 'first', '${queueKey}_002': 'second'},
        );
        control.beforeEvent = (data) {
          if (jsonDecode(data)['payload'] == 'second') throw StateError('handoff failed');
        };
        service.init();
        await invoke('are_notifications_enabled');
        final prefs = await SharedPreferences.getInstance();
        await prefs.reload();
        final first = jsonDecode(control.events.single);
        expect(first['payload'], 'first');
        expect(prefs.getKeys().where((k) => k.startsWith('${queueKey}_')), hasLength(2));
        await invoke('ack_notification', {'event_id': first['event_id']});
        service.dispose();
        control.beforeEvent = null;
        service = NotificationsService(control: control)..init();
        await invoke('are_notifications_enabled');
        expect(control.events.map((e) => jsonDecode(e)['payload']), ['first', 'second']);
      },
    );
  }

  test('launch lookup failure does not block queued actions', () async {
    SharedPreferences.setMockInitialValues({'${queueKey}_001': 'queued'});
    native = (call) async {
      if (call.method == 'getNotificationAppLaunchDetails') {
        throw PlatformException(code: 'launch_failed');
      }
      return true;
    };
    service.init();
    await invoke('are_notifications_enabled');
    expect(jsonDecode(control.events.single)['payload'], 'queued');
  });

  test('failed launch reads retry until persisted, without blocking the queue', () async {
    SharedPreferences.setMockInitialValues({'${queueKey}_late': 'queued'});
    var attempts = 0;
    native = (call) async {
      if (call.method != 'getNotificationAppLaunchDetails') return true;
      if (++attempts < 3) throw PlatformException(code: 'transient');
      return {
        'notificationLaunchedApp': true,
        'notificationResponse': {
          'notificationId': 905, 'notificationResponseType': 0, 'payload': 'retry-launch',
        },
      };
    };
    service.init();
    await invoke('are_notifications_enabled');
    expect(jsonDecode(control.events.single)['payload'], 'queued');
    await invoke('ack_notification', {'event_id': jsonDecode(control.events.single)['event_id']});
    expect(await invoke('replay_notifications'), startsWith('error:'));
    expect(await invoke('replay_notifications'), 'ok');
    expect(jsonDecode(control.events.last)['payload'], 'retry-launch');
    await invoke('ack_notification', {'event_id': jsonDecode(control.events.last)['event_id']});
    await invoke('replay_notifications');
    expect(attempts, 3);
    expect(control.events, hasLength(2));
  });

  test('launch retry also works without explicit replay', () async {
    var attempts = 0;
    final received = Completer<void>();
    control.beforeEvent = (_) => received.complete();
    native = (call) async {
      if (call.method != 'getNotificationAppLaunchDetails') return true;
      if (++attempts == 1) throw PlatformException(code: 'transient');
      return {
        'notificationLaunchedApp': true,
        'notificationResponse': {
          'notificationId': 906, 'notificationResponseType': 0, 'payload': 'auto-launch',
        },
      };
    };
    await runZoned(() async {
      service.init();
      await received.future.timeout(const Duration(seconds: 2));
      await invoke('ack_notification', {'event_id': jsonDecode(control.events.single)['event_id']});
      expect(attempts, 2);
    }, zoneSpecification: ZoneSpecification(createTimer: (self, parent, zone, delay, callback) {
      if (delay.inSeconds == 5) delay = const Duration(milliseconds: 40);
      return parent.createTimer(zone, delay, callback);
    }));
  });

  test('survivor inherits unacknowledged taps and stops at ACK', () async {
    final received = Completer<void>();
    control.beforeEvent = (_) => received.complete();
    final delays = <int>[];
    await runZoned(() async {
      service.init();
      await invoke('are_notifications_enabled');
      final replacement = TestControl();
      final second = NotificationsService(control: replacement)..init();
      await replacement.listener!('are_notifications_enabled', {});
      await tap(234);
      await Future<void>.delayed(Duration.zero);
      second.dispose();
      await received.future.timeout(const Duration(seconds: 2));
      expect(control.events.single, replacement.events.single);
      await invoke('ack_notification', {'event_id': jsonDecode(control.events.single)['event_id']});
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(delays, [5, 10]);
      expect(control.events, hasLength(1));
    }, zoneSpecification: ZoneSpecification(createTimer: (self, parent, zone, delay, callback) {
      if ([5, 10].contains(delay.inSeconds)) {
        delays.add(delay.inSeconds);
        delay = const Duration(milliseconds: 40);
      }
      return parent.createTimer(zone, delay, callback);
    }));
  });

  test('posted state survives remount and recognizes updates and reuse', () async {
    const bridge = MethodChannel('flet_android_notifications/bridge');
    final active = <Map<String, dynamic>>[{'id': 143, 'title': 'First'}];
    native = (call) async {
      if (call.method == 'getNotificationAppLaunchDetails') return null;
      if (call.method == 'getActiveNotifications') return active;
      return true;
    };
    Future<void> mount() async {
      service = NotificationsService(control: control)..init();
      await invoke('are_notifications_enabled');
      await Future<void>.delayed(const Duration(milliseconds: 260));
    }
    Future<void> change() async {
      await binding.defaultBinaryMessenger.handlePlatformMessage(
        bridge.name, const StandardMethodCodec().encodeMethodCall(const MethodCall('changed')), (_) {},
      );
      await Future<void>.delayed(const Duration(milliseconds: 260));
    }
    control = PostedControl();
    await mount();
    final first = control.events.single;
    service.dispose();
    await mount();
    expect(control.events, [first, first]);
    await invoke('ack_notification', {'event_id': jsonDecode(first)['event_id']});
    service.dispose();
    await mount();
    expect(control.events, hasLength(2));
    active.single['title'] = 'Changed';
    await change();
    expect(jsonDecode(control.events.last)['title'], 'Changed');
    active.clear();
    await change();
    active.add({'id': 143, 'title': 'Changed'});
    await change();
    expect(control.events, hasLength(4));
    expect(control.events.toSet(), hasLength(3));
    active.add({'id': 143, 'title': 'Changed', 'tag': 'mail'});
    await change();
    expect(control.events, hasLength(5));
    expect(jsonDecode(control.events.last)['tag'], 'mail');
  });

  test('an action arriving during replay remains queued', () async {
    SharedPreferences.setMockInitialValues({'${queueKey}_001': 'first'});
    Future<void>? arriving;
    control.beforeEvent = (_) {
      arriving = notificationTapBackground(
        NotificationResponse(
          id: 99,
          actionId: 'later',
          notificationResponseType:
              NotificationResponseType.selectedNotificationAction,
        ),
      );
    };
    service.init();
    await invoke('are_notifications_enabled');
    await arriving;
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    expect(jsonDecode(control.events.single)['payload'], 'first');
    final keys = prefs.getKeys().where((key) => key.startsWith('${queueKey}_'));
    expect(keys, hasLength(2));
    expect(keys.map((k) => jsonDecode(prefs.getString(k)!)['notification_id']), contains(99));
  });

  test('disposed controls receive no native callbacks', () async {
    service.init();
    await invoke('are_notifications_enabled');
    service.dispose();
    await tap(901);
    expect(control.events, isEmpty);
    service = NotificationsService(control: control)..init();
    await invoke('are_notifications_enabled');
    expect(control.events, hasLength(1));
    expect(jsonDecode(control.events.single)['notification_id'], 901);
  });

  test('disposal during initialization preserves queued actions', () async {
    SharedPreferences.setMockInitialValues({'${queueKey}_late': 'queued'});
    final ready = Completer<bool>();
    native = (call) async => call.method == 'initialize'
        ? ready.future
        : call.method == 'getNotificationAppLaunchDetails' ? null : true;
    service.init();
    final pending = invoke('are_notifications_enabled');
    service.dispose();
    ready.complete(true);
    await pending;
    expect(control.events, isEmpty);
    expect((await SharedPreferences.getInstance()).getString('${queueKey}_late'), 'queued');
    service = NotificationsService(control: control)..init();
    await invoke('are_notifications_enabled');
    expect(jsonDecode(control.events.single)['payload'], 'queued');
  });

  test('disposing a replacement restores the surviving callback target', () async {
    service.init();
    await invoke('are_notifications_enabled');
    final replacement = TestControl();
    final second = NotificationsService(control: replacement)..init();
    await replacement.listener!('are_notifications_enabled', {});
    await tap(902);
    await Future<void>.delayed(Duration.zero);
    expect(replacement.events, hasLength(1));
    expect(control.events, isEmpty);
    second.dispose();
    await tap(903);
    await Future<void>.delayed(Duration.zero);
    expect(control.events, hasLength(1));
    expect(replacement.events, hasLength(1));
  });

  test('remount skips acknowledged launch notification', () async {
    native = (call) async => call.method == 'getNotificationAppLaunchDetails'
        ? {'notificationLaunchedApp': true, 'notificationResponse': {
            'notificationId': 904, 'notificationResponseType': 0, 'payload': 'cold-launch'}}
        : true;
    service.init();
    await invoke('are_notifications_enabled');
    await invoke('ack_notification', {'event_id': jsonDecode(control.events.single)['event_id']});
    service.dispose();
    service = NotificationsService(control: control)..init();
    await invoke('are_notifications_enabled');
    expect(control.events, hasLength(1));
  });

  test('unacknowledged responses survive remount until ACK', () async {
    service.init();
    await invoke('are_notifications_enabled');
    await tap(1002);
    await Future<void>.delayed(Duration.zero);
    final event = jsonDecode(control.events.single);
    final key = '${queueKey}_${event['event_id']}';
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.containsKey(key), isTrue);
    service.dispose();
    service = NotificationsService(control: control)..init();
    await invoke('are_notifications_enabled');
    expect(control.events.last, control.events.first);
    expect(control.events.length, 2);
    await invoke('ack_notification', {'event_id': event['event_id']});
    await invoke('replay_notifications');
    expect(prefs.containsKey(key), isFalse);
    expect(control.events.length, 2);
  });

  test('short notification survives removal before the next refresh', () async {
    const bridge = MethodChannel('flet_android_notifications/bridge');
    control = PostedControl();
    native = (call) async {
      if (call.method == 'getActiveNotifications') return [];
      if (call.method == 'getNotificationAppLaunchDetails') return null;
      return true;
    };
    service = NotificationsService(control: control)..init();
    await invoke('are_notifications_enabled');
    final active = [{'id': 808, 'title': 'Brief'}];
    for (final rows in [active, active, []]) {
      await binding.defaultBinaryMessenger.handlePlatformMessage(
        bridge.name,
        const StandardMethodCodec().encodeMethodCall(MethodCall('changed', rows)),
        (_) {},
      );
    }
    await Future<void>.delayed(const Duration(milliseconds: 280));
    final event = jsonDecode(control.events.single);
    expect(event['notification_id'], 808);
    expect(event['observed_at_ms'], isA<int>());
  });

  test('observation coalesces native signals and sleeps when idle', () async {
    const bridge = MethodChannel('flet_android_notifications/bridge');
    final subscriptions = <bool>[];
    binding.defaultBinaryMessenger.setMockMethodCallHandler(bridge, (call) async {
      expect(call.method, 'observe');
      subscriptions.add(call.arguments as bool);
      return null;
    });
    addTearDown(() => binding.defaultBinaryMessenger.setMockMethodCallHandler(bridge, null));
    final active = <Map<String, dynamic>>[];
    var reads = 0;
    native = (call) async {
      if (call.method == 'getActiveNotifications') {
        reads++;
        return active;
      }
      if (call.method == 'getNotificationAppLaunchDetails') return null;
      return true;
    };
    Future<void> signal() async {
      await binding.defaultBinaryMessenger.handlePlatformMessage(
        bridge.name,
        const StandardMethodCodec().encodeMethodCall(const MethodCall('changed')),
        (_) {},
      );
    }
    control = PostedControl();
    service = NotificationsService(control: control)..init();
    await invoke('are_notifications_enabled');
    await Future<void>.delayed(const Duration(milliseconds: 250));
    expect(subscriptions, [true]);
    expect(reads, 1);
    active.add({'id': 42, 'title': 'A'});
    for (var i = 0; i < 30; i++) {
      await signal();
    }
    await Future<void>.delayed(const Duration(milliseconds: 250));
    expect(reads, 2);
    expect(jsonDecode(control.events.single)['notification_id'], 42);
    await signal();
    await Future<void>.delayed(const Duration(milliseconds: 3300));
    expect(reads, 3);
    expect(control.events, hasLength(1));
    await signal();
    service.dispose();
    await Future<void>.delayed(const Duration(milliseconds: 250));
    expect(subscriptions, [true, false]);
    expect(reads, 3);
  });

  test('failed responses wait for explicit replay after 24 attempts', () async {
    await runZoned(() async {
      service.init();
      await invoke('are_notifications_enabled');
      await tap(1011);
      final prefs = await SharedPreferences.getInstance();
      for (var i = 0; i < 200; i++) {
        if (prefs.getKeys().any((k) => k.startsWith('flet_android_notifications_failed_'))) break;
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(control.events.length, 24);
      await invoke('replay_notifications', {});
      expect(control.events.length, 24);
      await invoke('replay_notifications', {'include_failed': true});
      expect(control.events.length, 25);
      await invoke('ack_notification', {'event_id': jsonDecode(control.events.last)['event_id']});
    }, zoneSpecification: ZoneSpecification(createTimer: (self, parent, zone, delay, callback) {
      if (const [5, 10, 20, 40, 80, 160, 300].contains(delay.inSeconds)) {
        delay = const Duration(milliseconds: 10);
      }
      return parent.createTimer(zone, delay, callback);
    }));
  });

  test('retry survives 35 seconds, caps delay and stops at ACK', () async {
    final delays = <int>[];
    final retry = Completer<void>();
    control.beforeEvent = (_) {
      if (control.events.length == 8) retry.complete();
    };
    await runZoned(() async {
      service.init();
      await invoke('are_notifications_enabled');
      await tap(1010);
      await retry.future.timeout(const Duration(seconds: 2));
      expect(control.events.length, 9);
      expect(control.events.toSet(), hasLength(1));
      final id = jsonDecode(control.events.first)['event_id'];
      await invoke('ack_notification', {'event_id': id});
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(control.events.length, 9);
      expect(delays, [5, 10, 20, 40, 80, 160, 300, 300, 300]);
    }, zoneSpecification: ZoneSpecification(createTimer: (self, parent, zone, delay, callback) {
      if (const [5, 10, 20, 40, 80, 160, 300].contains(delay.inSeconds)) {
        delays.add(delay.inSeconds);
        delay = const Duration(milliseconds: 20);
      }
      return parent.createTimer(zone, delay, callback);
    }));
  });

  test('only orphan events are capped and pending taps survive', () async {
    SharedPreferences.setMockInitialValues({
      for (var i = 0; i < 260; i++)
        '${queueKey}_${i.toString().padLeft(3, '0')}': jsonEncode({
          'event_id': i.toString().padLeft(3, '0'), 'response_type': 'notificationPosted',
        }),
      '${queueKey}_tap': jsonEncode({'event_id': 'tap', 'payload': 'unacknowledged'}),
    });
    service.init();
    await invoke('are_notifications_enabled');
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getKeys().where((k) => k.startsWith('${queueKey}_')), hasLength(257));
    expect(prefs.containsKey('${queueKey}_000'), isFalse);
    expect(prefs.containsKey('${queueKey}_259'), isTrue);
    expect(prefs.containsKey('${queueKey}_tap'), isTrue);
    expect(jsonDecode(control.events.single)['payload'], 'unacknowledged');
  });

  test('failed headless events use native ACK', () async {
    const worker = MethodChannel('flet_android_background');
    final calls = <MethodCall>[];
    binding.defaultBinaryMessenger.setMockMethodCallHandler(worker, (call) async {
      calls.add(call);
      if (call.method == 'pending_notifications') {
        return [jsonEncode({'event_id': 'work-1010', 'action_id': 'done'})];
      }
      return true;
    });
    addTearDown(() => binding.defaultBinaryMessenger.setMockMethodCallHandler(worker, null));
    service.init();
    await invoke('are_notifications_enabled');
    expect(jsonDecode(control.events.single)['action_id'], 'done');
    await invoke('ack_notification', {'event_id': 'work-1010'});
    expect(calls.last.method, 'ack_notification');
    expect(calls.last.arguments['event_id'], 'work-1010');
  });

  test('dispose removes the method listener', () async {
    service.init();
    await invoke('are_notifications_enabled');
    service.dispose();
    expect(control.listener, isNull);
  });
  test('worker unavailable with a local tap pending', () async {
    const worker = MethodChannel('flet_android_background');
    binding.defaultBinaryMessenger.setMockMethodCallHandler(worker, (call) async {
      if (call.method == 'pending_notifications') throw PlatformException(code:'worker_failed');
      return true;
    });
    addTearDown(() => binding.defaultBinaryMessenger.setMockMethodCallHandler(worker, null));
    SharedPreferences.setMockInitialValues({'${queueKey}_tap': jsonEncode({'event_id':'tap','payload':'ok'})});
    service.init();
    await invoke('are_notifications_enabled');
    expect(control.events, hasLength(1));
    await invoke('ack_notification', {'event_id': 'tap'});
    final status = await invoke('replay_notifications');
    expect(status, startsWith('error:'));
    expect(control.events, hasLength(1));
  });
  test('tap arriving after offline worker', () async {
    SharedPreferences.setMockInitialValues({'${queueKey}_tap': jsonEncode({'event_id':'tap','payload':'ok'})});
    service.init();
    await invoke('are_notifications_enabled');
    expect(control.events, hasLength(1));
  });
  test('two simultaneous services, only earlier one handles taps', () async {
    service.init();
    await invoke('are_notifications_enabled');
    final other = NoTapControl();
    final replacement = NotificationsService(control: other)..init();
    try {
      await other.listener!('are_notifications_enabled', {});
      await tap(991);
      await Future<void>.delayed(Duration.zero);
    } finally { replacement.dispose(); }
    await Future<void>.delayed(Duration.zero);
    expect(control.events,hasLength(1));
  });
}
class NoTapControl extends TestControl {
  @override
  bool hasEventHandler(String name) => false;
}
