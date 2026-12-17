import asyncio
import json
import os
import inspect
from importlib import import_module
from contextlib import asynccontextmanager

from .flet_android_notifications import FletAndroidNotifications, NotificationError


class _WorkerNotifications(FletAndroidNotifications):
    async def _read_reply(self):
        chunks = bytearray()
        while True:
            try:
                chunks.extend(await self._reader.readuntil(b"\n"))
                return chunks
            except asyncio.LimitOverrunError as exc:
                chunks.extend(await self._reader.readexactly(exc.consumed))
            except asyncio.IncompleteReadError as exc:
                raise ConnectionError("Notification scheduler disconnected") from exc

    async def _invoke_method(self, method_name, arguments=None, **kwargs):
        if method_name not in {"cancel", "cancel_all", "cancel_all_pending", "schedule_notification", "show_notification",
                               "get_active_notifications", "get_pending_notifications"}:
            raise ValueError(f"Unsupported background notification method: {method_name}")
        request = {"method": method_name, "args": arguments or {}}
        async with self._exchange:
            if self._broken:
                raise ConnectionError("Notification scheduler disconnected")
            try:
                self._writer.write(json.dumps(request).encode() + b"\n")
                await self._writer.drain()
                line = await asyncio.wait_for(self._read_reply(), timeout=30)
                if not line:
                    raise ConnectionError("Notification scheduler disconnected")
                return json.loads(line)
            except BaseException:
                self._broken = True
                self._writer.close()
                raise


@asynccontextmanager
async def background_scheduler(event=None):
    """Manage notifications from workers."""
    path = os.getenv("FLET_NOTIFICATION_SOCKET") or (event or {}).get("scheduler_socket")
    if not path:
        raise ConnectionError("Notification scheduler unavailable")
    client = _WorkerNotifications()
    client._exchange = asyncio.Lock()
    client._broken = False
    client._reader, client._writer = await asyncio.open_unix_connection(path)
    try:
        yield client
    finally:
        if not client._broken:
            client._writer.close()
        await client._writer.wait_closed()


async def render_notification(item):
    from flet_android_background import RetryWork, WorkItem

    module, function = item.payload["renderer"].split(":")
    render = getattr(import_module(module), function)
    content = render(WorkItem(item.id, item.attempt, item.payload["data"]))
    if inspect.isawaitable(content):
        content = await content
    if content is not None:
        try:
            async with background_scheduler() as client:
                nid = item.payload["notification_id"]
                if item.attempt > 1:
                    active = await client.get_active_notifications()
                    if any(row.id == nid and row.tag == content.get("tag")
                           and row.get("title") == content.get("title")
                           and row.get("body") == content.get("body") for row in active):
                        return
                result = await client.show_notification(nid, **content)
                if result != "ok":
                    raise RetryWork("Missing notification confirmation")
        except NotificationError as exc:
            detail = str(exc).lower()
            if any(code in detail for code in ("notification_bridge eof", "bridge_timeout", "bridge_disconnected", "eofexception",
                                               "deadobjectexception", "notification timeout", "broken pipe")):
                raise RetryWork("Notification bridge unavailable") from exc
            raise
        except (OSError, json.JSONDecodeError) as exc:
            raise RetryWork("Notification scheduler disconnected") from exc
