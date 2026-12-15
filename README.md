# flet-android-notifications

> [!CAUTION]
> **Maintenance mode starts in March 2027.** For new projects, use Flet’s official
> [flet-notifications](https://pypi.org/project/flet-notifications/).

Android actions, scheduling, progress, styles and timers via `flutter_local_notifications`.

<p align="center">
  <img src="https://raw.githubusercontent.com/alex-stoica/flet-android-notifications/master/docs/screenshots/style-showcase.png" width="45%" alt="Demo notifications: actions, progress, BigText, large icon, BigPicture" />
  &nbsp;
  <img src="https://raw.githubusercontent.com/alex-stoica/flet-android-notifications/master/docs/screenshots/colorized-foreground-service.png" width="45%" alt="Foreground service with red colorized background on Samsung OneUI, plus secret/sub-text/vibration variants" />
</p>

*Samsung One UI. Appearance varies by device.*

## Install

```bash
pip install flet-android-notifications
```

In `pyproject.toml`

```toml
[project]
dependencies = ["flet>=1.1.2,<2", "flet-android-notifications"]

[tool.flet.android.permission]
"android.permission.POST_NOTIFICATIONS" = true
```

## Quick start

```python
import flet as ft
from flet_android_notifications import FletAndroidNotifications

def main(page: ft.Page):
    notifications = FletAndroidNotifications()

    async def send(e):
        if not await notifications.request_permissions():
            return
        await notifications.show_notification(
            notification_id=1, title="Hello", body="It works!",
        )

    page.add(ft.Button(content="Send", on_click=send))

ft.run(main)
```

Keep one service outside `page.overlay` and `page.controls`.

Build an APK. Desktop previews cannot send notifications.

### Build and install

Python 3.11+, Flet >=1.1.2,<2, Android API 24+, compile SDK 36+, Java 17.

```bash
# Generate and package.
flet build apk -v

# Patch Android setup.
flet-android-notifications-patch --project-root build/flutter

# Rebuild.
cd build/flutter
flutter build apk --release
adb install -r build/app/outputs/flutter-apk/app-release.apk
```

Fix all errors except missing desugaring before patching. Repatch after regeneration.
`adb install -r` preserves data and permissions. On Windows, set `PYTHONIOENCODING=utf-8`.

[More examples](https://github.com/alex-stoica/flet-android-notifications/tree/master/examples).

For the demo, `uv sync` uses this checkout. Update the ignored lockfile with
`uv lock --upgrade-package flet`. With compatible Flutter on `PATH`,
`uv run --with flet-cli python build.py` builds, patches and installs.

## Actions and taps

```python
import json

def on_tap(e):
    data = json.loads(e.data)  # {"payload": "...", "action_id": "..."}

notifications = FletAndroidNotifications(on_notification_tap=on_tap)
```

`action_id=""` identifies body taps. Inline replies supply `data["input"]`.

Register callbacks at creation. Await writes before returning to acknowledge delivery.
Deduplicate by `event_id`. While the app is running, retries start after 5, 10 and 20 seconds.
The delay doubles up to five minutes between attempts. Retries stop on acknowledgment.
For headless actions, swipes and dynamic content, install `flet-android-notifications[background]` and define `jobs.handle(item)`.

### Action buttons and inline replies

```python
from flet_android_notifications import NotificationAction, NotificationActionInput

await notifications.set_background_handler("jobs:handle", action_ids=["archive"], dismissals=True)
await notifications.show_notification(
    notification_id=10,
    title="Message",
    body="Reply from the notification shade.",
    actions=[
        NotificationAction(
            "reply",
            "Reply",
            semantic_action="reply",
            allow_generated_replies=True,
            inputs=[NotificationActionInput(label="Type a reply")],
        ),
        NotificationAction("archive", "Archive", semantic_action="archive", shows_user_interface=False),
    ],
    dismiss_mode="background",
)
```

Dicts accept the same fields plus `title_color`, `icon`, `icon_type`, `contextual` and `invisible`. Contextual actions require icons. Check device rendering. Workers read `item.payload`. Handle live swipes with `dismiss_mode="foreground"` and `on_notification_dismissed`.

---

## Scheduling

```python
from datetime import datetime, timedelta

await notifications.schedule_notification(
    notification_id=2,
    title="Reminder",
    body="Take a break",
    scheduled_time=datetime.now() + timedelta(minutes=30),
)
```

Scheduling defaults to inexact. Under `tool.flet.android.permission`, declare
`RECEIVE_BOOT_COMPLETED` for reboot recovery and `SCHEDULE_EXACT_ALARM` for exact timing.
Check `can_schedule_exact_notifications()` before calling `request_exact_alarm_permission()`.

To preserve local time across DST, pass an IANA `time_zone` or a `ZoneInfo` datetime.

```python
await notifications.schedule_notification(
    notification_id=3,
    title="Daily reminder",
    body="Take a break",
    scheduled_time=datetime(2026, 10, 24, 9, 0),
    time_zone="Europe/Bucharest",
    match_date_time_components="time",
)
```

Naive datetimes use the supplied `time_zone`. Aware datetimes preserve the instant.
Calendar repeats follow the named zone (UTC by default), even when the device changes zones.
One-offs preserve their instant. Intervals measure elapsed time.
Recreate legacy repeats after upgrading because earlier versions omitted the zone.

## Foreground service

A native foreground service shows a notification. Python work may still stop when Android kills the app.

```python
await notifications.start_foreground_service(
    notification_id=1,  # must not be 0
    title="Hosting",
    body="Currently hosting",
    foreground_service_types=["special_use"],
    ongoing=True,
)

# when done:
await notifications.stop_foreground_service()
```

**Service options**

| Parameter | Type | Default | Description |
|---|---|---|---|
| `start_type` | `str` | `"start_sticky"` | `start_sticky`, `start_not_sticky`, `start_sticky_compatibility`, `start_redeliver_intent` |
| `foreground_service_types` | `list[str]\|None` | `None` | e.g. `["special_use"]`, `["location"]`, `["media_playback"]` |
| `when` | `datetime\|None` | `None` | Timestamp or timer base. Defaults to now. Naive values use local time. |
| `show_when` | `bool` | `True` | Show timestamp or timer |
| `uses_chronometer` | `bool` | `False` | Replace timestamp with elapsed time |
| `chronometer_count_down` | `bool` | `False` | Count down to a future `when` with `uses_chronometer=True` |

Since 0.11.0, native timers preserve timestamp defaults without forks or custom layouts.
Other options match `show_notification`.

- Android requires a nonzero `notification_id`.
- Only `stop_foreground_service()` removes this notification. Both cancel methods leave it active.
- Declare `FOREGROUND_SERVICE` and the type permission (e.g. `FOREGROUND_SERVICE_SPECIAL_USE`).

Since 0.12.0, configure services explicitly.

```sh
flet-android-notifications-patch --foreground-service-type specialUse --foreground-service-subtype "User-started notification demo with explicit stop"
```

Specify the service type and explain `specialUse`. Omitted options preserve existing services.

### Dismissal on Android 14+

On [Android 14+](https://developer.android.com/about/versions/14/behavior-changes-all#non-dismissable-notifications),
unlocked users can dismiss ongoing notifications, including foreground services,
except media and calls. `ongoing=True` blocks lock-screen dismissal and “Clear all”.

## Styles

```python
from datetime import datetime
from flet_android_notifications import (
    BigTextStyle, BigPictureStyle, InboxStyle,
    MessagingStyle, NotificationMessage, NotificationPerson,
)

# expandable long text
style=BigTextStyle("Full text here...", content_title="Expanded title")

# full-width image when expanded
style=BigPictureStyle(drawable_resource="splash")

# list of lines
style=InboxStyle(["Line 1", "Line 2", "Line 3"], summary_text="3 items")

# The first person is the user. person=None marks their messages.
style=MessagingStyle(
    NotificationPerson("Me"),
    conversation_title="Team chat",
    messages=[
        NotificationMessage("hi", datetime.now(), person=NotificationPerson("Alex")),
        NotificationMessage("hello back", datetime.now()),
    ],
)
```

## API overview

### Core methods

| Method | Description |
|---|---|
| `show_notification(id, title, body, ...)` | show immediately |
| `schedule_notification(id, title, body, scheduled_time, ...)` | schedule via AlarmManager |
| `periodically_show(id, title, body, repeat_interval, ...)` | repeat every minute, hour, day or week |
| `periodically_show_with_duration(id, title, body, duration_seconds, ...)` | repeat at custom intervals |
| `start_foreground_service(id, title, body, ...)` | start service with persistent notification |
| `stop_foreground_service()` | stop service and remove notification |
| `cancel(notification_id)` | cancel one notification |
| `cancel_all()` | cancel all notifications |

### Query methods

| Method | Returns |
|---|---|
| `get_active_notifications()` | `list[dict]` — currently displayed (id, title, body, channel_id, payload) |
| `get_pending_notifications()` | `list[dict]` — scheduled/periodic (id, title, body, payload) |
| `get_notification_app_launch_details()` | `dict` with `did_notification_launch_app` and the launching tap's `notification_response` |

### Permissions and status

| Method | Returns |
|---|---|
| `request_permissions()` | `bool` — request POST_NOTIFICATIONS (Android 13+) |
| `request_exact_alarm_permission()` | `bool` — request exact-alarm access (Android 12+) |
| `request_full_screen_intent_permission()` | `bool` — request USE_FULL_SCREEN_INTENT (Android 14+) |
| `are_notifications_enabled()` | `bool` — app notifications enabled |
| `can_schedule_exact_notifications()` | `bool` — exact alarms allowed |
| `has_notification_policy_access()` | `bool` — DND access for `channel_bypass_dnd` |
| `request_notification_policy_access()` | opens DND settings. Recheck `has_notification_policy_access()` |

Use these checks to diagnose missing alerts. `open_app_notification_settings()` lets
users re-enable notifications or adjust channels.

### Channels

Sound, vibration and importance require a new channel ID or user changes via
`open_app_notification_settings()`. Recreating an ID restores its previous settings
([Android reference](https://developer.android.com/reference/android/app/NotificationManager#deleteNotificationChannel(java.lang.String))).

| Method | Description |
|---|---|
| `create_notification_channel(channel_id, channel_name, ...)` | create/configure a channel up front (sound, importance, vibration, bypass_dnd, group_id, …) |
| `delete_notification_channel(channel_id)` | delete a channel |
| `get_notification_channels()` | `list[dict]` — id, name, description, importance, play_sound, enable_vibration, bypass_dnd, show_badge |
| `create_notification_channel_group(group_id, name, ...)` | create a channel group |
| `delete_notification_channel_group(group_id)` | delete a channel group and its channels |

## Notification parameters

All notification methods share appearance, channel, behavior, style, and grouping options.
See the [parameter reference](https://github.com/alex-stoica/flet-android-notifications/blob/master/docs/notification-parameters.md)
for types, defaults, scheduling modes, and method-specific exceptions.

## Custom resources

- **Small icons**: vector drawable XML in `res/drawable/` (24dp, white on transparent)
- **Sounds**: audio files in `res/raw/`, reference by name without extension: `sound="alert_tone"`

Prevent resource stripping with `res/raw/keep.xml`.

```xml
<?xml version="1.0" encoding="utf-8"?>
<resources xmlns:tools="http://schemas.android.com/tools"
    tools:keep="@raw/*,@drawable/ic_*" />
```

Changing the default sound requires a new `channel_id`.

## Device rendering

Android controls positioning. Colors and actions vary by device. On a Galaxy S25
(Android 16), `colorized=True` filled the foreground notification background.

## Limitations

- **Android only.** iOS requires `DarwinNotificationDetails` in Dart.
- **Desktop** loads the service without displaying notifications.

## How it works

```
Python app → FletAndroidNotifications (ft.Service)
  → _invoke_method() over Flet protocol
    → NotificationsService (FletService, Dart)
      → flutter_local_notifications plugin → Android NotificationManager
```

`flet build apk` adds `flutter/` as a path dependency. Android routes worker and app
schedules through the main process so a later write cannot restore a stale list of alarms.
`on_notification_posted` uses events instead of polling.

## Building this repo's demo

With Flet CLI and Flutter, run `python build.py`. `--skip-install` builds without a device.
`--skip-flet` refreshes Python, Dart and Android sources. Rebuild fully after dependency,
asset or packaging changes.

Omit the demo’s local `tool.flet.dev_packages` and `tool.flet.app.exclude` settings in PyPI apps.

## License

MIT
