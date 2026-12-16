import asyncio
import json
import sys
from datetime import datetime, timezone
from pathlib import Path
from unittest.mock import AsyncMock, Mock, patch

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "flet_android_notifications/src"))
from flet_android_notifications import FletAndroidNotifications, NotificationError, background_scheduler


METHODS = [
    ("show_notification", {}),
    ("schedule_notification", {"scheduled_time": datetime(2030, 1, 1, tzinfo=timezone.utc)}),
    ("periodically_show", {"repeat_interval": "daily"}),
    ("periodically_show_with_duration", {"duration_seconds": 60}),
    ("start_foreground_service", {}),
]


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
    reader.readuntil.side_effect = [b'"ok"\n', b'"error:denied"\n', b'']
    writer = Mock(drain=AsyncMock(), wait_closed=AsyncMock())
    connect = AsyncMock(return_value=(reader, writer))

    async def run():
        async with background_scheduler({"scheduler_socket": "private.sock"}) as client:
            assert await client.cancel(7) == "ok"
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


@pytest.mark.parametrize("duration", [-1, 59.9, True, float("nan"), float("inf"), 1e30])
def test_invalid_duration(duration):
    with pytest.raises(ValueError):
        asyncio.run(FletAndroidNotifications().periodically_show_with_duration(7, "A", "B", duration))
