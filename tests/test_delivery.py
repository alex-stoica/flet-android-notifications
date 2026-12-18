import asyncio
import json
from unittest.mock import AsyncMock, Mock, patch

from types import SimpleNamespace
import sys
import pytest
from flet_android_notifications import (
    ActiveNotification, FletAndroidNotifications, NotificationChannel,
    NotificationDismissedEvent, NotificationError, NotificationLaunchDetails,
    NotificationPostedEvent, NotificationResponse, NotificationTapEvent,
    PendingNotification, background_scheduler,
)


def app(monkeypatch, handler):
    client = FletAndroidNotifications(on_notification_tap=handler)
    page = SimpleNamespace(session=SimpleNamespace(after_event=AsyncMock(), index={}))
    monkeypatch.setattr(FletAndroidNotifications, "page", page)
    client.ack_notification = AsyncMock()
    return client


def test_typed_events_keep_raw_data_and_ack(monkeypatch):
    received = []
    client = app(monkeypatch, received.append)
    client.on_notification_dismissed = client.on_notification_posted = received.append
    for name, cls, fields in [
        ("tap", NotificationTapEvent, {"action_id": "read", "input": "text"}),
        ("dismissed", NotificationDismissedEvent, {"response_type": "notificationDismissed"}),
        ("posted", NotificationPostedEvent, {"tag": "news", "title": "Title", "observed_at_ms": 99}),
    ]:
        raw = json.dumps(dict(fields, notification_id=5, event_id=name, payload="opaque",
                              control="invalid", future_key=1))
        asyncio.run(client._trigger_event("notification_" + name, raw))
        event = received[-1]
        assert isinstance(event, cls) and event.data == raw and event.control is client
        assert event.notification_id == 5 and event.payload == "opaque"
        assert all(getattr(event, k) == v for k, v in fields.items())
        client.ack_notification.assert_awaited_with(name)
    asyncio.run(client._trigger_event("notification_tap", '{"notification_id":0}'))
    assert isinstance(received[-1], NotificationTapEvent) and received[-1].notification_id == 0
    assert client.ack_notification.await_count == 3


def test_typed_queries_roundtrip_and_reject_bad_inventory():
    client = FletAndroidNotifications()
    for method, cls, row in [
        (client.get_active_notifications, ActiveNotification, {"id": 8, "tag": "mail"}),
        (client.get_pending_notifications, PendingNotification, {"id": 8, "payload": "{}"}),
        (client.get_notification_channels, NotificationChannel, {"id": "test", "name": "Test"}),
    ]:
        client._invoke_method = AsyncMock(return_value=json.dumps([row]))
        item, = asyncio.run(method())
        assert isinstance(item, cls) and item.id == item["id"] and item == row
        item["id"] = row["id"] * 2
        assert item.id == item["id"]
        client._invoke_method.return_value = '[{"id":true}]'
        with pytest.raises(NotificationError):
            asyncio.run(method())
    raw = {"did_notification_launch_app": True, "notification_response": {"action_id": "read"}}
    client._invoke_method = AsyncMock(return_value=json.dumps(raw))
    result = asyncio.run(client.get_notification_app_launch_details())
    assert isinstance(result, NotificationLaunchDetails) and result.did_notification_launch_app
    assert isinstance(result.notification_response, NotificationResponse)
    assert result.notification_response.action_id == "read"
    assert json.loads(json.dumps(result)) == raw


def test_completed_handler_survives_update_failure_and_serial_redelivery(monkeypatch):
    handler = AsyncMock()
    client = app(monkeypatch, handler)
    client.page.session.after_event.side_effect = RuntimeError("update")
    event = '{"event_id":"completed"}'
    asyncio.run(client._trigger_event("notification_tap", event))
    client.ack_notification.assert_not_awaited()
    for _ in range(2):
        asyncio.run(client._trigger_event("notification_tap", event))
    handler.assert_awaited_once()
    assert client.ack_notification.await_count == 2


def test_ack_only_after_handler_success(monkeypatch):
    event = json.dumps({"event_id": "id"})
    handler = AsyncMock(side_effect=ValueError())
    client = app(monkeypatch, handler)
    client.before_event = lambda e: False
    asyncio.run(client._trigger_event("notification_tap", event))
    handler.assert_not_awaited()
    client.ack_notification.assert_not_awaited()
    client.before_event = lambda e: True
    with patch("logging.Logger.exception") as logged:
        asyncio.run(client._trigger_event("notification_tap", event))
    logged.assert_called_once()
    client.ack_notification.assert_not_awaited()
    handler.side_effect = None
    asyncio.run(client._trigger_event("notification_tap", event))
    assert handler.await_count == 2
    client.ack_notification.assert_awaited_once_with("id")


def test_async_callable_finishes_before_ack(monkeypatch):
    order = []

    class Handler:
        async def __call__(self, event):
            await asyncio.sleep(0)
            order.append(event.name)

    client = app(monkeypatch, Handler())
    client.ack_notification.side_effect = order.append
    asyncio.run(client._trigger_event("notification_tap", '{"event_id":"ack"}'))
    assert order == ["notification_tap", "ack"]


def test_worker_show_and_query(monkeypatch):
    monkeypatch.setenv("FLET_NOTIFICATION_SOCKET", "worker")
    reader = AsyncMock()
    reader.readuntil.side_effect = [b'"ok"', b'"[]"']
    writer = Mock(drain=AsyncMock(), wait_closed=AsyncMock(), is_closing=Mock(return_value=False))

    async def run():
        async with background_scheduler() as client:
            await client.show_notification(10, "title", "body")
            assert await client.get_active_notifications() == []

    with patch.object(asyncio, "open_unix_connection", AsyncMock(return_value=(reader, writer)), create=True):
        asyncio.run(run())
    assert [json.loads(c.args[0])["method"] for c in writer.write.call_args_list] == [
        "show_notification", "get_active_notifications"]


def test_retry_does_not_overlap_a_slow_handler(monkeypatch):
    async def run():
        entered, release = asyncio.Event(), asyncio.Event()

        async def hold():
            entered.set()
            await release.wait()

        event = json.dumps({"event_id": "id"})
        client = app(monkeypatch, hold)
        first = asyncio.create_task(client._trigger_event("notification_tap", event))
        await asyncio.wait_for(entered.wait(), 1)
        await asyncio.wait_for(client._trigger_event("notification_tap", event), 1)
        client.ack_notification.assert_not_awaited()
        release.set()
        await first
        client.ack_notification.assert_awaited_once_with("id")

    asyncio.run(run())


def test_dynamic_disconnect_requests_worker_retry(monkeypatch):
    from flet_android_notifications.background_scheduler import render_notification

    class Retry(Exception):
        pass

    monkeypatch.setitem(sys.modules, "flet_android_background",
                        SimpleNamespace(WorkItem=lambda *args: args, RetryWork=Retry))
    render = Mock(return_value={"title": "Title", "body": "Body"})
    monkeypatch.setitem(sys.modules, "renderer", SimpleNamespace(show=render))
    item = SimpleNamespace(id="job", attempt=1, payload={
        "renderer": "renderer:show", "data": {}, "notification_id": 7,
    })
    monkeypatch.setenv("FLET_NOTIFICATION_SOCKET", "socket")
    with patch.object(asyncio, "open_unix_connection", AsyncMock(side_effect=ConnectionError()), create=True):
        with pytest.raises(Retry):
            asyncio.run(render_notification(item))
    from contextlib import asynccontextmanager

    native = AsyncMock()

    @asynccontextmanager
    async def connected():
        yield native

    monkeypatch.setattr(sys.modules[render_notification.__module__], "background_scheduler", connected)
    native.show_notification.side_effect = NotificationError("bridge_timeout")
    with pytest.raises(Retry):
        asyncio.run(render_notification(item))
    item.attempt = 2
    native.get_active_notifications.return_value = [ActiveNotification(id=7, title="Title", body="Body")]
    native.show_notification.side_effect = None
    native.show_notification.return_value = "ok"
    for extra in ({"actions": [{"id": "new", "title": "Open"}], "payload": "new"}, {}):
        native.show_notification.reset_mock()
        render.return_value = {"title": "Title", "body": "Body", **extra}
        asyncio.run(render_notification(item))
        native.show_notification.assert_awaited_once_with(7, **render.return_value, only_alert_once=True)
    render.side_effect = ValueError()
    with pytest.raises(ValueError):
        asyncio.run(render_notification(item))


def test_concurrent_requests_keep_response_order(monkeypatch):
    monkeypatch.setenv("FLET_NOTIFICATION_SOCKET", "worker")

    async def run():
        reader = asyncio.StreamReader()
        writer = Mock(drain=AsyncMock(), wait_closed=AsyncMock(), is_closing=Mock(return_value=False))
        with patch.object(asyncio, "open_unix_connection", AsyncMock(return_value=(reader, writer)), create=True):
            async with background_scheduler() as client:
                one = asyncio.create_task(client._invoke_method("get_active_notifications"))
                two = asyncio.create_task(client._invoke_method("get_pending_notifications"))
                await asyncio.sleep(0)
                assert writer.write.call_count == 1
                reader.feed_data(b'"first"\n"second"\n')
                assert await asyncio.gather(one, two) == ["first", "second"]
                assert writer.write.call_count == 2

    asyncio.run(run())


def test_large_worker_response_keeps_next_reply(monkeypatch):
    monkeypatch.setenv("FLET_NOTIFICATION_SOCKET", "worker")

    async def run():
        reader = asyncio.StreamReader()
        rows = [{"id": i, "body": "x"*1100} for i in range(200)]
        reader.feed_data(json.dumps(json.dumps(rows)).encode() + b'\n"ok"\n')
        writer = Mock(drain=AsyncMock(), wait_closed=AsyncMock())
        with patch.object(asyncio, "open_unix_connection", AsyncMock(return_value=(reader, writer)), create=True):
            async with background_scheduler() as client:
                assert await client.get_pending_notifications() == rows
                assert await client.cancel(7) == "ok"

    asyncio.run(run())
