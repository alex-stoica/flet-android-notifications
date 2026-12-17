import asyncio
import json
import sys
from datetime import datetime, timezone
from pathlib import Path
from unittest.mock import AsyncMock, Mock, patch

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "flet_android_notifications/src"))
from flet_android_notifications import BigPictureStyle, FletAndroidNotifications, NotificationError, background_scheduler


def test_tag_pending_and_image_transport():
    async def run():
        client = FletAndroidNotifications()
        picture = BigPictureStyle(image_bytes=b"\xff", large_icon_bytes=b"icon")
        await client.show_notification(7, "Title", "Body", style=picture, tag="mail", large_icon=b"icon")
        await client.cancel(7, tag="mail")
        await client.cancel_all_pending()
        for tag in (" ", 1):
            with pytest.raises(ValueError):
                await client.cancel(7, tag=tag)
        for kwargs in ({"image_bytes": b""}, {"image_bytes": b"x", "file_path": "p"},
                       {"large_icon_bytes": b"x", "large_icon_file_path": "p", "file_path": "a"}):
            with pytest.raises(ValueError):
                BigPictureStyle(**kwargs)

    with patch.object(FletAndroidNotifications, "_invoke_method", new_callable=AsyncMock, return_value="ok") as invoke:
        asyncio.run(run())
    show, cancel, pending = (call.kwargs for call in invoke.await_args_list)
    args = json.loads(json.dumps(show["arguments"]))
    assert args["tag"] == "mail"
    assert args["style"]["bitmap_value"] == "/w=="
    assert args["style"]["large_icon_value"] == args["large_icon"] == "aWNvbg=="
    assert args["large_icon_type"] == args["style"]["bitmap_type"] == "bytes"
    assert cancel == {"method_name": "cancel", "arguments": {"id": 7, "tag": "mail"}}
    assert pending == {"method_name": "cancel_all_pending"}


METHODS = [
    ("show_notification", {}),
    ("schedule_notification", {"scheduled_time": datetime(2030, 1, 1, tzinfo=timezone.utc)}),
    ("periodically_show", {"repeat_interval": "daily"}),
    ("periodically_show_with_duration", {"duration_seconds": 60}),
    ("start_foreground_service", {}),
]


@pytest.mark.parametrize("method,extra", METHODS + [("create_notification_channel", {})])
def test_uri_sound_routes_and_conflicts(method, extra):
    uri = "content://0@media/internal/audio/media/51?canonical=1"
    args = ("id", "name") if method == "create_notification_channel" else (7, "Title", "Body")
    call = getattr(FletAndroidNotifications(), method)
    with patch.object(FletAndroidNotifications, "_invoke_method", new_callable=AsyncMock, return_value="ok") as invoke:
        asyncio.run(call(*args, **extra, sound_uri=uri))
        assert invoke.call_args.kwargs["arguments"]["sound_uri"] == uri
        for invalid in ("", "content://", "https://x/y", "file:///tmp/x", "content://media/ ", True):
            with pytest.raises(ValueError):
                asyncio.run(call(*args, **extra, sound_uri=invalid))
        with pytest.raises(ValueError):
            asyncio.run(call(*args, **extra, sound="beep", sound_uri=uri))
        invoke.assert_awaited_once()


@pytest.mark.parametrize("method,extra", METHODS)
def test_common_appearance_mapping(method, extra):
    options = dict(large_icon="avatar", large_icon_type="drawable_resource",
                   color="#464850", colorized=True, visibility="private", category="service")
    with patch.object(FletAndroidNotifications, "_invoke_method", new_callable=AsyncMock, return_value="ok") as invoke:
        asyncio.run(getattr(FletAndroidNotifications(), method)(7, "Title", "Body", **extra, **options))
    arguments = invoke.call_args.kwargs["arguments"]
    assert {key: arguments[key] for key in options} == options


@pytest.mark.parametrize("method,extra", METHODS)
@pytest.mark.parametrize("invalid", [
    {"large_icon": "avatar", "large_icon_type": "invalid"},
    {"color": "red"}, {"visibility": "invalid"}, {"category": "invalid"},
])
def test_invalid_appearance_never_reaches_dart(method, extra, invalid):
    with patch.object(FletAndroidNotifications, "_invoke_method", new_callable=AsyncMock) as invoke:
        with pytest.raises(ValueError):
            asyncio.run(getattr(FletAndroidNotifications(), method)(7, "Title", "Body", **extra, **invalid))
        invoke.assert_not_called()


@pytest.mark.parametrize("method,extra", METHODS)
def test_native_errors_propagate(method, extra):
    with patch.object(FletAndroidNotifications, "_invoke_method", new_callable=AsyncMock, return_value="error:unavailable"):
        with pytest.raises(NotificationError, match="unavailable"):
            asyncio.run(getattr(FletAndroidNotifications(), method)(7, "Title", "Body", **extra))


@pytest.mark.parametrize("method,extra", METHODS)
@pytest.mark.parametrize("mode", [None, "foreground", "background", "invalid"])
def test_dismissal_modes(method, extra, mode):
    with patch.object(FletAndroidNotifications, "_invoke_method", new_callable=AsyncMock) as invoke:
        action = getattr(FletAndroidNotifications(), method)(7, "Title", "Body", **extra, dismiss_mode=mode)
        if mode == "invalid":
            with pytest.raises(ValueError):
                asyncio.run(action)
            invoke.assert_not_awaited()
        else:
            asyncio.run(action)
            arguments = invoke.call_args.kwargs["arguments"]
            assert ("dismiss_mode" in arguments) == (mode is not None)
            assert arguments.get("dismiss_mode") == mode


def test_register_action_generator():
    from types import SimpleNamespace

    register = AsyncMock()
    plugin = SimpleNamespace(ForegroundService=lambda: SimpleNamespace(configure_notification_work=register))
    with patch.dict(sys.modules, {"flet_android_background": plugin}):
        asyncio.run(FletAndroidNotifications().set_background_handler(
            "jobs:handle", action_ids=iter(["done", "snooze"]), dismissals=True))
    register.assert_awaited_once_with("jobs:handle", ("done", "snooze"), True)


def test_worker_scheduler_forwards_calls_and_closes_on_disconnect():
    reader = AsyncMock()
    reader.readuntil.side_effect = [b'"ok"\n', b'"ok"\n', b'"error:denied"\n', b'']
    writer = Mock(drain=AsyncMock(), wait_closed=AsyncMock())
    connect = AsyncMock(return_value=(reader, writer))

    async def run():
        async with background_scheduler({"scheduler_socket": "private.sock"}) as client:
            assert await client.cancel(7) == "ok"
            assert await client.cancel_all_pending() == "ok"
            with pytest.raises(NotificationError, match="denied"):
                await client.cancel_all()
            with pytest.raises(ValueError):
                await client.request_permissions()
            await client.cancel(8)

    with patch.object(asyncio, "open_unix_connection", connect, create=True):
        with pytest.raises(ConnectionError, match="disconnected"):
            asyncio.run(run())
    connect.assert_awaited_once_with("private.sock")
    assert [json.loads(call.args[0]) for call in writer.write.call_args_list] == [
        {"method": "cancel", "args": {"id": 7}},
        {"method": "cancel_all_pending", "args": {}},
        {"method": "cancel_all", "args": {}},
        {"method": "cancel", "args": {"id": 8}},
    ]
    writer.close.assert_called_once()
    writer.wait_closed.assert_awaited_once()


@pytest.mark.parametrize("method,extra", METHODS)
def test_id_overflow(method, extra):
    with pytest.raises(ValueError):
        asyncio.run(getattr(FletAndroidNotifications(), method)(2**31, "A", "B", **extra))


@pytest.mark.parametrize("invalid", [
    {"progress": 3, "max_progress": 2}, {"max_progress": -1}, {"timeout_after": -1},
    {"actions": [{"id": "a", "title": "A"}, {"id": "a", "title": "B"}]},
])
def test_shared_validation(invalid):
    with pytest.raises(ValueError):
        asyncio.run(FletAndroidNotifications().show_notification(1, "A", "B", **invalid))


@pytest.mark.parametrize("notification_id", [-2**31 - 1, True])
def test_invalid_cancel_id(notification_id):
    with pytest.raises(ValueError):
        asyncio.run(FletAndroidNotifications().cancel(notification_id))


@pytest.mark.parametrize("duration", [-1, 59.9, True, float("nan"), float("inf"), 1e30, 25 * 86400])
def test_invalid_duration(duration):
    with pytest.raises(ValueError):
        asyncio.run(FletAndroidNotifications().periodically_show_with_duration(7, "A", "B", duration))


@pytest.mark.parametrize("method,extra", METHODS[2:4])
def test_periodic_modes_and_duration(method, extra):
    repeat = getattr(FletAndroidNotifications(), method)
    for mode in ("exact", "alarm_clock"):
        with pytest.raises(ValueError):
            asyncio.run(repeat(7, "Title", "Body", schedule_mode=mode, **extra))
    if "duration_seconds" in extra:
        with patch.object(FletAndroidNotifications, "_invoke_method", new_callable=AsyncMock, return_value="ok") as invoke:
            asyncio.run(repeat(7, "Title", "Body", 2147483.647, schedule_mode="exact_allow_while_idle"))
        assert invoke.call_args.kwargs["arguments"]["duration_ms"] == 2147483647


def test_foreground_restart_requires_intent():
    start = FletAndroidNotifications().start_foreground_service
    with patch.object(FletAndroidNotifications, "_invoke_method", new_callable=AsyncMock, return_value="ok") as invoke:
        for mode in ("start_sticky", "start_sticky_compatibility"):
            with pytest.raises(ValueError):
                asyncio.run(start(7, "Title", "Body", start_type=mode))
        invoke.assert_not_awaited()
        asyncio.run(start(7, "Title", "Body"))
        assert invoke.await_args.kwargs["arguments"]["start_type"] == "start_not_sticky"
