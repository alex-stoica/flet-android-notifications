import asyncio
import json
from unittest.mock import AsyncMock, Mock, patch

import flet as ft
from flet_android_notifications import FletAndroidNotifications, background_scheduler


def test_ack_only_after_handler_success():
    client = FletAndroidNotifications(on_notification_tap=lambda e: None)
    client.ack_notification = AsyncMock()
    with patch.object(ft.Service, "_trigger_event", new_callable=AsyncMock) as trigger:
        event = json.dumps({"event_id": "id"})
        trigger.side_effect = ValueError()
        with patch("logging.Logger.exception") as logged:
            asyncio.run(client._trigger_event("notification_tap", event))
        logged.assert_called_once()
        client.ack_notification.assert_not_awaited()
        trigger.side_effect = None
        asyncio.run(client._trigger_event("notification_tap", event))
        client.ack_notification.assert_awaited_once_with("id")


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


def test_retry_does_not_overlap_a_slow_handler():
    async def run():
        client = FletAndroidNotifications(on_notification_tap=lambda e: None)
        client.ack_notification = AsyncMock()
        entered, release = asyncio.Event(), asyncio.Event()

        async def hold(*args):
            entered.set()
            await release.wait()

        event = json.dumps({"event_id": "id"})
        with patch.object(ft.Service, "_trigger_event", new_callable=AsyncMock) as trigger:
            trigger.side_effect = hold
            first = asyncio.create_task(client._trigger_event("notification_tap", event))
            await asyncio.wait_for(entered.wait(), 1)
            await asyncio.wait_for(client._trigger_event("notification_tap", event), 1)
            client.ack_notification.assert_not_awaited()
            release.set()
            await first
            trigger.assert_awaited_once()
            client.ack_notification.assert_awaited_once_with("id")

    asyncio.run(run())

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
