from base64 import b64encode
from datetime import datetime, timezone
from zoneinfo import ZoneInfo
import asyncio
import inspect
import json
import logging
from flet.controls.context import _context_page, context
from flet.controls.control_event import EventHandler
from flet.utils.object_model import get_param_count
import flet as ft
from typing import Optional, Union
from urllib.parse import urlsplit

from .models import (
    ActiveNotification,
    NotificationChannel,
    NotificationDismissedEvent,
    NotificationLaunchDetails,
    NotificationPostedEvent,
    NotificationResponse,
    NotificationTapEvent,
    PendingNotification,
)


class NotificationError(Exception):
    """Raised when a notification operation fails on the native side."""

    pass


class BigTextStyle:
    """Expandable big text notification style.

    When the notification is expanded, shows the full big_text content
    instead of the truncated body.
    """

    def __init__(
        self,
        big_text: str,
        *,
        content_title: Optional[str] = None,
        summary_text: Optional[str] = None,
    ):
        self.big_text = big_text
        self.content_title = content_title
        self.summary_text = summary_text

    def to_dict(self) -> dict:
        return {
            "type": "big_text",
            "big_text": self.big_text,
            "content_title": self.content_title,
            "summary_text": self.summary_text,
        }


def _encode_image(data: bytes) -> str:
    if not isinstance(data, bytes) or not data:
        raise ValueError("Expected non-empty image bytes")
    return b64encode(data).decode("ascii")


class BigPictureStyle:
    """Supply one picture and optionally one large icon, each from file, drawable or bytes."""

    def __init__(
        self,
        *,
        file_path: Optional[str] = None,
        drawable_resource: Optional[str] = None,
        content_title: Optional[str] = None,
        summary_text: Optional[str] = None,
        image_bytes: Optional[bytes] = None,
        large_icon_bytes: Optional[bytes] = None,
        large_icon_file_path: Optional[str] = None,
        large_icon_drawable_resource: Optional[str] = None,
        hide_expanded_large_icon: bool = False,
    ):
        sources = (file_path, drawable_resource, image_bytes)
        icons = (large_icon_file_path, large_icon_drawable_resource, large_icon_bytes)
        if sum(v is not None for v in sources) != 1:
            raise ValueError("provide exactly one of file_path, drawable_resource or image_bytes")
        if sum(v is not None for v in icons) > 1:
            raise ValueError("provide at most one large icon")
        for value in (file_path, drawable_resource, large_icon_file_path, large_icon_drawable_resource):
            if value is not None and (not isinstance(value, str) or not value.strip()):
                raise ValueError("Expected a non-empty image path or resource name")
        self._image = _encode_image(image_bytes) if image_bytes is not None else None
        self._icon = _encode_image(large_icon_bytes) if large_icon_bytes is not None else None
        self.file_path = file_path
        self.drawable_resource = drawable_resource
        self.content_title = content_title
        self.summary_text = summary_text
        self.large_icon_file_path = large_icon_file_path
        self.large_icon_drawable_resource = large_icon_drawable_resource
        self.hide_expanded_large_icon = hide_expanded_large_icon

    def to_dict(self) -> dict:
        bitmap_type = "file_path" if self.file_path else "drawable_resource"
        if self._image:
            bitmap_type = "bytes"
        bitmap_value = self._image or self.file_path or self.drawable_resource
        d = {
            "type": "big_picture",
            "bitmap_type": bitmap_type,
            "bitmap_value": bitmap_value,
            "content_title": self.content_title,
            "summary_text": self.summary_text,
            "hide_expanded_large_icon": self.hide_expanded_large_icon,
        }
        if self._icon:
            d["large_icon_type"] = "bytes"
            d["large_icon_value"] = self._icon
        elif self.large_icon_file_path:
            d["large_icon_type"] = "file_path"
            d["large_icon_value"] = self.large_icon_file_path
        elif self.large_icon_drawable_resource:
            d["large_icon_type"] = "drawable_resource"
            d["large_icon_value"] = self.large_icon_drawable_resource
        return d


class InboxStyle:
    """Notification style that shows a list of text lines when expanded."""

    def __init__(
        self,
        lines: list[str],
        *,
        content_title: Optional[str] = None,
        summary_text: Optional[str] = None,
    ):
        self.lines = lines
        self.content_title = content_title
        self.summary_text = summary_text

    def to_dict(self) -> dict:
        return {
            "type": "inbox",
            "lines": self.lines,
            "content_title": self.content_title,
            "summary_text": self.summary_text,
        }


class NotificationPerson:
    """A person shown in MessagingStyle notifications."""

    _VALID_ICON_TYPES = ("drawable_resource", "file_path", "content_uri")

    def __init__(
        self,
        name: Optional[str] = None,
        *,
        key: Optional[str] = None,
        bot: bool = False,
        important: bool = False,
        uri: Optional[str] = None,
        icon: Optional[str] = None,
        icon_type: str = "drawable_resource",
    ):
        if icon is not None and icon_type not in self._VALID_ICON_TYPES:
            raise ValueError(
                f"person icon_type must be one of {sorted(self._VALID_ICON_TYPES)}, got: {icon_type!r}"
            )
        self.name = name
        self.key = key
        self.bot = bot
        self.important = important
        self.uri = uri
        self.icon = icon
        self.icon_type = icon_type

    def to_dict(self) -> dict:
        return {
            "name": self.name,
            "key": self.key,
            "bot": self.bot,
            "important": self.important,
            "uri": self.uri,
            "icon": self.icon,
            "icon_type": self.icon_type,
        }


class NotificationMessage:
    """MessagingStyle message. Omitting person attributes it to the style's user; another person represents an incoming message."""

    def __init__(
        self,
        text: str,
        timestamp: datetime,
        *,
        person: Optional[NotificationPerson] = None,
    ):
        if not text:
            raise ValueError("message text must be a non-empty string")
        self.text = text
        self.timestamp = timestamp
        self.person = person

    def to_dict(self) -> dict:
        return {
            "text": self.text,
            "timestamp_ms": int(self.timestamp.timestamp() * 1000),
            "person": self.person.to_dict() if self.person else None,
        }


class MessagingStyle:
    """Chat-style notification with per-message senders and avatars.

    `person` is the user themselves (required by Android, needs at least a
    name). Rendering of icons/avatars is OEM-dependent.
    """

    def __init__(
        self,
        person: NotificationPerson,
        *,
        conversation_title: Optional[str] = None,
        group_conversation: bool = False,
        messages: Optional[list[NotificationMessage]] = None,
    ):
        self.person = person
        self.conversation_title = conversation_title
        self.group_conversation = group_conversation
        self.messages = messages or []

    def to_dict(self) -> dict:
        return {
            "type": "messaging",
            "person": self.person.to_dict(),
            "conversation_title": self.conversation_title,
            "group_conversation": self.group_conversation,
            "messages": [message.to_dict() for message in self.messages],
        }


NotificationStyle = Union[BigTextStyle, BigPictureStyle, InboxStyle, MessagingStyle]


class NotificationActionInput:
    """Inline input collected from a notification action."""

    def __init__(
        self,
        *,
        label: Optional[str] = None,
        choices: Optional[list[str]] = None,
        allow_free_form_input: bool = True,
        allowed_mime_types: Optional[list[str]] = None,
    ):
        self.label = label
        self.choices = choices or []
        self.allow_free_form_input = allow_free_form_input
        self.allowed_mime_types = allowed_mime_types or []

    def to_dict(self) -> dict:
        return {
            "label": self.label,
            "choices": self.choices,
            "allow_free_form_input": self.allow_free_form_input,
            "allowed_mime_types": self.allowed_mime_types,
        }


class NotificationAction:
    """Android notification action button.

    Existing dict actions are still supported. This class exists to make richer
    Android action features discoverable and validated from Python.
    """

    def __init__(
        self,
        id: str,
        title: str,
        *,
        cancel_notification: bool = True,
        shows_user_interface: bool = True,
        title_color: Optional[str] = None,
        icon: Optional[str] = None,
        icon_type: str = "drawable_resource",
        contextual: bool = False,
        allow_generated_replies: bool = False,
        inputs: Optional[list[Union[NotificationActionInput, dict]]] = None,
        semantic_action: str = "none",
        invisible: bool = False,
    ):
        self.id = id
        self.title = title
        self.cancel_notification = cancel_notification
        self.shows_user_interface = shows_user_interface
        self.title_color = title_color
        self.icon = icon
        self.icon_type = icon_type
        self.contextual = contextual
        self.allow_generated_replies = allow_generated_replies
        self.inputs = inputs or []
        self.semantic_action = semantic_action
        self.invisible = invisible

    def to_dict(self) -> dict:
        return {
            "id": self.id,
            "title": self.title,
            "cancel_notification": self.cancel_notification,
            "shows_user_interface": self.shows_user_interface,
            "title_color": self.title_color,
            "icon": self.icon,
            "icon_type": self.icon_type,
            "contextual": self.contextual,
            "allow_generated_replies": self.allow_generated_replies,
            "inputs": [
                input_.to_dict() if hasattr(input_, "to_dict") else dict(input_)
                for input_ in self.inputs
            ],
            "semantic_action": self.semantic_action,
            "invisible": self.invisible,
        }


NotificationActionLike = Union[NotificationAction, dict]


_VALID_VISIBILITIES = {"public", "private", "secret"}

_VALID_IMPORTANCES = {"none", "min", "low", "default", "high", "max"}

_VALID_GROUP_ALERT_BEHAVIORS = {"all", "summary", "children"}

_VALID_SCHEDULE_MODES = {
    "alarm_clock", "exact", "exact_allow_while_idle", "inexact", "inexact_allow_while_idle",
}

_PERIODIC_MODES = _VALID_SCHEDULE_MODES - {"exact", "alarm_clock"}

_VALID_REPEAT_INTERVALS = {"every_minute", "hourly", "daily", "weekly"}

_VALID_MATCH_COMPONENTS = {"time", "day_of_week_and_time", "day_of_month_and_time", "date_and_time"}

_VALID_LARGE_ICON_TYPES = {"drawable_resource", "file_path"}

_VALID_ACTION_ICON_TYPES = {"drawable_resource", "file_path"}

_VALID_SEMANTIC_ACTIONS = {
    "none", "reply", "mark_as_read", "mark_as_unread", "delete", "archive",
    "mute", "unmute", "thumbs_up", "thumbs_down", "call",
}

_VALID_START_TYPES = {
    "start_not_sticky", "start_redeliver_intent",
}

_VALID_CATEGORIES = {
    "alarm", "call", "email", "error", "event", "message", "navigation",
    "progress", "promo", "recommendation", "reminder", "service", "social",
    "status", "stopwatch", "transport", "workout",
}

_VALID_FOREGROUND_SERVICE_TYPES = {
    "data_sync", "media_playback", "phone_call", "location", "connected_device",
    "media_projection", "camera", "microphone", "health", "remote_messaging",
    "system_exempted", "short_service", "special_use",
}


def _validate_id(notification_id):
    if type(notification_id) is not int or not -(2**31) <= notification_id < 2**31:
        raise ValueError("Invalid notification ID")


def _validate_request(notification_id, progress, max_progress, indeterminate, timeout_after):
    _validate_id(notification_id)
    if any(type(n) is not int or not 0 <= n < 2**31 for n in (progress, max_progress)):
        raise ValueError("Progress must fit a nonnegative 32-bit integer")
    if not indeterminate and progress > max_progress:
        raise ValueError("progress exceeds max_progress")
    if timeout_after is not None and (type(timeout_after) is not int or not 0 < timeout_after < 2**63):
        raise ValueError("timeout_after must be positive milliseconds")


def _validate_enum(value: str, valid: set, name: str) -> None:
    if value not in valid:
        raise ValueError(f"{name} must be one of {sorted(valid)}, got: {value!r}")


def _validate_visibility(visibility: str) -> None:
    """Validate visibility is one of public, private, secret."""
    _validate_enum(visibility, _VALID_VISIBILITIES, "visibility")


def _validate_color_hex(color: str) -> None:
    """Validate a hex color string like '#FF5722' or '#80FF5722'."""
    if not color.startswith("#"):
        raise ValueError(f"color must start with '#', got: {color!r}")
    hex_part = color[1:]
    if len(hex_part) not in (6, 8):
        raise ValueError(f"color must be 6 or 8 hex digits after '#', got: {color!r}")
    try:
        int(hex_part, 16)
    except ValueError:
        raise ValueError(f"color contains invalid hex characters: {color!r}")


def _sound_args(sound: str | None, uri: str | None) -> dict:
    if uri is None:
        return {"sound": sound}
    if sound is not None:
        raise ValueError("Choose sound or sound_uri")
    if not isinstance(uri, str) or any(c.isspace() or ord(c) < 32 for c in uri):
        raise ValueError("Invalid sound_uri")
    parts = urlsplit(uri)
    if (not uri.startswith(("content://", "android.resource://")) or not parts.hostname
            or not parts.path.strip("/") or parts.password is not None
            or (parts.username is not None and not parts.username.isdecimal())):
        raise ValueError("Expected content:// or android.resource:// sound_uri with a path")
    return {"sound_uri": uri}


def _tag_args(tag):
    if tag is None:
        return {}
    if not isinstance(tag, str) or not tag.strip():
        raise ValueError("tag must be a non-empty string")
    return {"tag": tag}


def _validate_appearance(*, large_icon, large_icon_type, color, visibility, category):
    if large_icon is not None:
        _validate_enum(large_icon_type, _VALID_LARGE_ICON_TYPES, "large_icon_type")
        if isinstance(large_icon, bytes):
            if large_icon_type != "drawable_resource":
                raise ValueError("omit large_icon_type for image bytes")
            large_icon, large_icon_type = _encode_image(large_icon), "bytes"
    if color is not None:
        _validate_color_hex(color)
    if visibility is not None:
        _validate_visibility(visibility)
    if category is not None:
        _validate_enum(category, _VALID_CATEGORIES, "category")
    return large_icon, large_icon_type


def _normalize_action_input(input_: Union[NotificationActionInput, dict]) -> dict:
    if isinstance(input_, NotificationActionInput):
        data = input_.to_dict()
    elif isinstance(input_, dict):
        data = dict(input_)
    else:
        raise TypeError(f"action input must be NotificationActionInput or dict, got {type(input_).__name__}")

    data.setdefault("choices", [])
    data.setdefault("allow_free_form_input", True)
    data.setdefault("label", None)
    data.setdefault("allowed_mime_types", [])
    if not isinstance(data["choices"], list) or not all(isinstance(v, str) for v in data["choices"]):
        raise ValueError("action input choices must be a list of strings")
    if not isinstance(data["allowed_mime_types"], list) or not all(
        isinstance(v, str) for v in data["allowed_mime_types"]
    ):
        raise ValueError("action input allowed_mime_types must be a list of strings")
    return data


def _normalize_action(action: NotificationActionLike) -> dict:
    if isinstance(action, NotificationAction):
        data = action.to_dict()
    elif isinstance(action, dict):
        data = dict(action)
    else:
        raise TypeError(f"action must be NotificationAction or dict, got {type(action).__name__}")

    if not isinstance(data.get("id"), str) or not data["id"].strip():
        raise ValueError("action id must be a non-empty string")
    if not isinstance(data.get("title"), str) or not data["title"].strip():
        raise ValueError("action title must be a non-empty string")

    data.setdefault("cancel_notification", True)
    data.setdefault("shows_user_interface", True)
    data.setdefault("title_color", None)
    data.setdefault("icon", None)
    data.setdefault("icon_type", "drawable_resource")
    data.setdefault("contextual", False)
    data.setdefault("allow_generated_replies", False)
    data.setdefault("inputs", [])
    data.setdefault("semantic_action", "none")
    data.setdefault("invisible", False)

    if data["title_color"] is not None:
        _validate_color_hex(data["title_color"])
    if data["icon"] is not None:
        _validate_enum(data["icon_type"], _VALID_ACTION_ICON_TYPES, "action icon_type")
    if data["contextual"] and data["icon"] is None:
        raise ValueError("contextual notification actions require an icon")
    _validate_enum(data["semantic_action"], _VALID_SEMANTIC_ACTIONS, "semantic_action")
    data["inputs"] = [_normalize_action_input(input_) for input_ in data["inputs"]]
    return data


def _normalize_actions(actions: Optional[list[NotificationActionLike]]) -> list[dict]:
    normalized = [_normalize_action(action) for action in actions or []]
    if len({action["id"] for action in normalized}) != len(normalized):
        raise ValueError("Duplicate action ID")
    return normalized


def _dismiss_options(mode):
    if mode is None:
        return {}
    _validate_enum(mode, {"foreground", "background"}, "dismiss_mode")
    return {"dismiss_mode": mode}


_EVENT_TYPES = {
    "notification_tap": NotificationTapEvent,
    "notification_dismissed": NotificationDismissedEvent,
    "notification_posted": NotificationPostedEvent,
}
_EVENT_FIELDS = {
    name: cls.__dataclass_fields__.keys() - {"name", "control", "data"}
    for name, cls in _EVENT_TYPES.items()
}


@ft.control("flet_android_notifications")
class FletAndroidNotifications(ft.Service):
    on_notification_tap: Optional[EventHandler[NotificationTapEvent]] = None
    on_notification_dismissed: Optional[EventHandler[NotificationDismissedEvent]] = None
    on_notification_posted: Optional[EventHandler[NotificationPostedEvent]] = None

    async def _trigger_event(self, event_name, event_data, e=None):
        event_type = _EVENT_TYPES.get(event_name)
        if event_type is None:
            return await super()._trigger_event(event_name, event_data, e)
        try:
            values = json.loads(event_data) if isinstance(event_data, (str, bytes)) else event_data
        except ValueError:
            values = None
        if not isinstance(values, dict):
            values = {}
        event = e if e is not None else event_type(
            control=self, name=event_name, data=event_data,
            **{k: v for k, v in values.items() if k in _EVENT_FIELDS[event_name]},
        )
        delivery = values.get("event_id")
        if not isinstance(delivery, str) or not delivery:
            return await super()._trigger_event(event_name, event_data, event)
        running = self.__dict__.setdefault("_delivering", set())
        handled = self.__dict__.setdefault("_handled", {})
        if delivery in running:
            return
        running.add(delivery)
        try:
            if delivery in handled:
                await self.ack_notification(delivery)
                return
            allowed = self.before_event(event)
            if allowed is not None and not allowed:
                return
            handler = getattr(self, f"on_{event_name}", None)
            if not callable(handler):
                return
            await self._deliver(handler, event, handled, delivery)
            await self.ack_notification(delivery)
        except Exception:
            logging.getLogger(__name__).exception("Unacknowledged notification %s", delivery)
        finally:
            running.discard(delivery)

    async def _deliver(self, handler, event, handled, delivery):
        page = self.page
        token = _context_page.set(page)
        try:
            context.reset_auto_update()
            session = page.session
            result = handler() if get_param_count(handler) == 0 else handler(event)
            if inspect.isawaitable(result):
                result = await result
            if inspect.isasyncgen(result):
                async for _ in result:
                    await session.after_event(session.index.get(self._i))
                    await asyncio.sleep(0)
            elif inspect.isgenerator(result):
                for _ in result:
                    await session.after_event(session.index.get(self._i))
                    await asyncio.sleep(0)
            handled[delivery] = None
            if len(handled) > 1024:
                handled.pop(next(iter(handled)))
            await session.after_event(session.index.get(self._i))
        finally:
            _context_page.reset(token)

    async def ack_notification(self, event_id: str):
        return self._check_error(await self._invoke_method(
            method_name="ack_notification", arguments={"event_id": event_id}))

    async def replay_notifications(self, *, include_failed=False):
        options = {"arguments": {"include_failed": True}} if include_failed else {}
        return self._check_error(await self._invoke_method(method_name="replay_notifications", **options))

    async def schedule_dynamic(self, notification_id, renderer, payload=None, *, delay_seconds=0,
                               unique_name=None, calendar=None, **options):
        from flet_android_background import ForegroundService
        from flet_android_background.jobs import handler_name
        from .background_scheduler import render_notification

        _validate_id(notification_id)
        if payload is not None and not isinstance(payload, dict):
            raise TypeError("payload must be a dictionary")
        data = dict(notification_id=notification_id, renderer=handler_name(renderer), data=payload or {})
        self._check_error(await self._invoke_method(method_name="worker_bridge"))
        service = ForegroundService()
        if calendar is not None:
            if delay_seconds or not unique_name:
                raise ValueError("Calendar jobs require unique_name and no delay")
            return await service.schedule_calendar(unique_name, render_notification, data, **calendar, **options)
        return await service.enqueue_work(render_notification, data, delay_seconds=delay_seconds,
                                          unique_name=unique_name, **options)

    async def set_background_handler(self, handler, *, action_ids=(), dismissals=False):
        """Run registered notification actions in a packaged Android Python worker."""
        from flet_android_background import ForegroundService

        if isinstance(action_ids, str):
            raise ValueError("action_ids must be an iterable of IDs")
        action_ids = tuple(action_ids)
        if any(not isinstance(i, str) or not i for i in action_ids):
            raise ValueError("action_ids must contain nonempty action IDs")
        if not isinstance(dismissals, bool):
            raise TypeError("dismissals must be a bool")
        await ForegroundService().configure_notification_work(handler, action_ids, dismissals)

    async def enable_background_scheduling(self, action_ids):
        """Allow these action workers to rebuild Android alarms."""
        import os
        from pathlib import Path

        path = str(Path(os.environ["FLET_APP_STORAGE_DATA"]) / ".notification-scheduler")
        result = await self._invoke_method(method_name="enable_background_scheduling",
                                           arguments={"path": path, "actions": list(action_ids)})
        return self._check_error(result)

    def _check_error(self, result):
        """Check if Dart returned an error and raise if so."""
        if isinstance(result, str) and result.startswith("error:"):
            raise NotificationError(result[6:])
        return result

    async def show_notification(
        self,
        notification_id: int,
        title: str,
        body: str,
        *,
        tag: Optional[str] = None,
        payload: str = "",
        actions: Optional[list[NotificationActionLike]] = None,
        channel_id: str = "flet_notifications",
        channel_name: str = "Flet Notifications",
        channel_description: str = "Notifications from Flet app",
        importance: str = "high",
        play_sound: bool = True,
        enable_vibration: bool = True,
        style: Optional[NotificationStyle] = None,
        show_progress: bool = False,
        max_progress: int = 0,
        progress: int = 0,
        indeterminate: bool = False,
        group_key: Optional[str] = None,
        set_as_group_summary: bool = False,
        group_alert_behavior: str = "all",
        icon: Optional[str] = None,
        large_icon: Optional[Union[str, bytes]] = None,
        large_icon_type: str = "drawable_resource",
        color: Optional[str] = None,
        colorized: bool = False,
        sound: Optional[str] = None,
        sound_uri: Optional[str] = None,
        ongoing: bool = False,
        auto_cancel: bool = True,
        silent: bool = False,
        only_alert_once: bool = False,
        visibility: Optional[str] = None,
        sub_text: Optional[str] = None,
        dismiss_mode: Optional[str] = None,
        channel_bypass_dnd: bool = False,
        vibration_pattern: Optional[list[int]] = None,
        timeout_after: Optional[int] = None,
        category: Optional[str] = None,
        full_screen_intent: bool = False,
    ):
        """Show a notification with optional styling and actions. Tap events contain payload, action_id and inline input. Native failures raise NotificationError."""
        _validate_enum(importance, _VALID_IMPORTANCES, "importance")
        _validate_request(notification_id, progress, max_progress, indeterminate, timeout_after)
        _validate_enum(group_alert_behavior, _VALID_GROUP_ALERT_BEHAVIORS, "group_alert_behavior")
        large_icon, large_icon_type = _validate_appearance(
            large_icon=large_icon, large_icon_type=large_icon_type,
            color=color, visibility=visibility, category=category,
        )
        result = await self._invoke_method(
            method_name="show_notification",
            arguments={
                **_tag_args(tag),
                "id": notification_id,
                "title": title,
                "body": body,
                "payload": payload,
                "actions": _normalize_actions(actions),
                "channel_id": channel_id,
                "channel_name": channel_name,
                "channel_description": channel_description,
                "importance": importance,
                "play_sound": play_sound,
                "enable_vibration": enable_vibration,
                "style": style.to_dict() if style else None,
                "show_progress": show_progress,
                "max_progress": max_progress,
                "progress": progress,
                "indeterminate": indeterminate,
                "group_key": group_key,
                "set_as_group_summary": set_as_group_summary,
                "group_alert_behavior": group_alert_behavior,
                "icon": icon,
                "large_icon": large_icon,
                "large_icon_type": large_icon_type,
                "color": color,
                "colorized": colorized,
                **_sound_args(sound, sound_uri),
                "ongoing": ongoing,
                "auto_cancel": auto_cancel,
                "silent": silent,
                "only_alert_once": only_alert_once,
                "visibility": visibility,
                "sub_text": sub_text,
                **_dismiss_options(dismiss_mode),
                "channel_bypass_dnd": channel_bypass_dnd,
                "vibration_pattern": vibration_pattern,
                "timeout_after": timeout_after,
                "category": category,
                "full_screen_intent": full_screen_intent,
            },
        )
        return self._check_error(result)

    async def schedule_notification(
        self,
        notification_id: int,
        title: str,
        body: str,
        scheduled_time: datetime,
        *,
        payload: str = "",
        actions: Optional[list[NotificationActionLike]] = None,
        channel_id: str = "flet_notifications",
        channel_name: str = "Flet Notifications",
        channel_description: str = "Notifications from Flet app",
        importance: str = "high",
        play_sound: bool = True,
        enable_vibration: bool = True,
        schedule_mode: str = "inexact_allow_while_idle",
        match_date_time_components: Optional[str] = None,
        time_zone: Optional[str] = None,
        style: Optional[NotificationStyle] = None,
        show_progress: bool = False,
        max_progress: int = 0,
        progress: int = 0,
        indeterminate: bool = False,
        group_key: Optional[str] = None,
        set_as_group_summary: bool = False,
        group_alert_behavior: str = "all",
        icon: Optional[str] = None,
        large_icon: Optional[Union[str, bytes]] = None,
        large_icon_type: str = "drawable_resource",
        color: Optional[str] = None,
        colorized: bool = False,
        sound: Optional[str] = None,
        sound_uri: Optional[str] = None,
        ongoing: bool = False,
        auto_cancel: bool = True,
        silent: bool = False,
        only_alert_once: bool = False,
        visibility: Optional[str] = None,
        sub_text: Optional[str] = None,
        dismiss_mode: Optional[str] = None,
        channel_bypass_dnd: bool = False,
        vibration_pattern: Optional[list[int]] = None,
        timeout_after: Optional[int] = None,
        category: Optional[str] = None,
        full_screen_intent: bool = False,
    ):
        """Schedule using Android alarms. Aware datetimes preserve their instant; named zones preserve recurring local times across DST. Exact modes require permission."""
        _validate_enum(importance, _VALID_IMPORTANCES, "importance")
        _validate_request(notification_id, progress, max_progress, indeterminate, timeout_after)
        _validate_enum(group_alert_behavior, _VALID_GROUP_ALERT_BEHAVIORS, "group_alert_behavior")
        _validate_enum(schedule_mode, _VALID_SCHEDULE_MODES, "schedule_mode")
        if match_date_time_components is not None:
            _validate_enum(match_date_time_components, _VALID_MATCH_COMPONENTS, "match_date_time_components")
        large_icon, large_icon_type = _validate_appearance(
            large_icon=large_icon, large_icon_type=large_icon_type,
            color=color, visibility=visibility, category=category,
        )
        if time_zone is not None:
            location = ZoneInfo(time_zone)
            if scheduled_time.utcoffset() is None:
                scheduled_time = scheduled_time.replace(tzinfo=location)
        else:
            time_zone = getattr(scheduled_time.tzinfo, "key", None) or "UTC"
            if match_date_time_components is not None and scheduled_time.utcoffset() is None:
                raise ValueError("Recurring alarms require time_zone or an aware datetime")
        epoch_ms = int(scheduled_time.timestamp() * 1000)
        result = await self._invoke_method(
            method_name="schedule_notification",
            arguments={
                "id": notification_id,
                "title": title,
                "body": body,
                "scheduled_epoch_ms": epoch_ms,
                "time_zone": time_zone,
                "payload": payload,
                "actions": _normalize_actions(actions),
                "channel_id": channel_id,
                "channel_name": channel_name,
                "channel_description": channel_description,
                "importance": importance,
                "play_sound": play_sound,
                "enable_vibration": enable_vibration,
                "schedule_mode": schedule_mode,
                "match_date_time_components": match_date_time_components,
                "style": style.to_dict() if style else None,
                "show_progress": show_progress,
                "max_progress": max_progress,
                "progress": progress,
                "indeterminate": indeterminate,
                "group_key": group_key,
                "set_as_group_summary": set_as_group_summary,
                "group_alert_behavior": group_alert_behavior,
                "icon": icon,
                "large_icon": large_icon,
                "large_icon_type": large_icon_type,
                "color": color,
                "colorized": colorized,
                **_sound_args(sound, sound_uri),
                "ongoing": ongoing,
                "auto_cancel": auto_cancel,
                "silent": silent,
                "only_alert_once": only_alert_once,
                "visibility": visibility,
                "sub_text": sub_text,
                **_dismiss_options(dismiss_mode),
                "channel_bypass_dnd": channel_bypass_dnd,
                "vibration_pattern": vibration_pattern,
                "timeout_after": timeout_after,
                "category": category,
                "full_screen_intent": full_screen_intent,
            },
        )
        return self._check_error(result)

    async def periodically_show(
        self,
        notification_id: int,
        title: str,
        body: str,
        repeat_interval: str,
        *,
        schedule_mode: str = "inexact_allow_while_idle",
        payload: str = "",
        actions: Optional[list[NotificationActionLike]] = None,
        channel_id: str = "flet_notifications",
        channel_name: str = "Flet Notifications",
        channel_description: str = "Notifications from Flet app",
        importance: str = "high",
        play_sound: bool = True,
        enable_vibration: bool = True,
        style: Optional[NotificationStyle] = None,
        show_progress: bool = False,
        max_progress: int = 0,
        progress: int = 0,
        indeterminate: bool = False,
        group_key: Optional[str] = None,
        set_as_group_summary: bool = False,
        group_alert_behavior: str = "all",
        icon: Optional[str] = None,
        large_icon: Optional[Union[str, bytes]] = None,
        large_icon_type: str = "drawable_resource",
        color: Optional[str] = None,
        colorized: bool = False,
        sound: Optional[str] = None,
        sound_uri: Optional[str] = None,
        ongoing: bool = False,
        auto_cancel: bool = True,
        silent: bool = False,
        only_alert_once: bool = False,
        visibility: Optional[str] = None,
        sub_text: Optional[str] = None,
        dismiss_mode: Optional[str] = None,
        channel_bypass_dnd: bool = False,
        vibration_pattern: Optional[list[int]] = None,
        timeout_after: Optional[int] = None,
        category: Optional[str] = None,
    ):
        """Repeat every_minute, hourly, daily or weekly. Other options match show_notification; native failures raise NotificationError."""
        _validate_enum(importance, _VALID_IMPORTANCES, "importance")
        _validate_request(notification_id, progress, max_progress, indeterminate, timeout_after)
        _validate_enum(group_alert_behavior, _VALID_GROUP_ALERT_BEHAVIORS, "group_alert_behavior")
        _validate_enum(repeat_interval, _VALID_REPEAT_INTERVALS, "repeat_interval")
        _validate_enum(schedule_mode, _PERIODIC_MODES, "schedule_mode")
        large_icon, large_icon_type = _validate_appearance(
            large_icon=large_icon, large_icon_type=large_icon_type,
            color=color, visibility=visibility, category=category,
        )
        result = await self._invoke_method(
            method_name="periodically_show",
            arguments={
                "id": notification_id,
                "title": title,
                "body": body,
                "repeat_interval": repeat_interval,
                "schedule_mode": schedule_mode,
                "payload": payload,
                "actions": _normalize_actions(actions),
                "channel_id": channel_id,
                "channel_name": channel_name,
                "channel_description": channel_description,
                "importance": importance,
                "play_sound": play_sound,
                "enable_vibration": enable_vibration,
                "style": style.to_dict() if style else None,
                "show_progress": show_progress,
                "max_progress": max_progress,
                "progress": progress,
                "indeterminate": indeterminate,
                "group_key": group_key,
                "set_as_group_summary": set_as_group_summary,
                "group_alert_behavior": group_alert_behavior,
                "icon": icon,
                "large_icon": large_icon,
                "large_icon_type": large_icon_type,
                "color": color,
                "colorized": colorized,
                **_sound_args(sound, sound_uri),
                "ongoing": ongoing,
                "auto_cancel": auto_cancel,
                "silent": silent,
                "only_alert_once": only_alert_once,
                "visibility": visibility,
                "sub_text": sub_text,
                **_dismiss_options(dismiss_mode),
                "channel_bypass_dnd": channel_bypass_dnd,
                "vibration_pattern": vibration_pattern,
                "timeout_after": timeout_after,
                "category": category,
            },
        )
        return self._check_error(result)

    async def periodically_show_with_duration(
        self,
        notification_id: int,
        title: str,
        body: str,
        duration_seconds: Union[int, float],
        *,
        schedule_mode: str = "inexact_allow_while_idle",
        payload: str = "",
        actions: Optional[list[NotificationActionLike]] = None,
        channel_id: str = "flet_notifications",
        channel_name: str = "Flet Notifications",
        channel_description: str = "Notifications from Flet app",
        importance: str = "high",
        play_sound: bool = True,
        enable_vibration: bool = True,
        style: Optional[NotificationStyle] = None,
        show_progress: bool = False,
        max_progress: int = 0,
        progress: int = 0,
        indeterminate: bool = False,
        group_key: Optional[str] = None,
        set_as_group_summary: bool = False,
        group_alert_behavior: str = "all",
        icon: Optional[str] = None,
        large_icon: Optional[Union[str, bytes]] = None,
        large_icon_type: str = "drawable_resource",
        color: Optional[str] = None,
        colorized: bool = False,
        sound: Optional[str] = None,
        sound_uri: Optional[str] = None,
        ongoing: bool = False,
        auto_cancel: bool = True,
        silent: bool = False,
        only_alert_once: bool = False,
        visibility: Optional[str] = None,
        sub_text: Optional[str] = None,
        dismiss_mode: Optional[str] = None,
        channel_bypass_dnd: bool = False,
        vibration_pattern: Optional[list[int]] = None,
        timeout_after: Optional[int] = None,
        category: Optional[str] = None,
    ):
        """Repeat at duration_seconds intervals. Other options match show_notification; native failures raise NotificationError."""
        _validate_enum(importance, _VALID_IMPORTANCES, "importance")
        _validate_request(notification_id, progress, max_progress, indeterminate, timeout_after)
        _validate_enum(group_alert_behavior, _VALID_GROUP_ALERT_BEHAVIORS, "group_alert_behavior")
        large_icon, large_icon_type = _validate_appearance(
            large_icon=large_icon, large_icon_type=large_icon_type,
            color=color, visibility=visibility, category=category,
        )
        _validate_enum(schedule_mode, _PERIODIC_MODES, "schedule_mode")
        if type(duration_seconds) not in (int, float) or not 60 <= duration_seconds <= (2**31 - 1) / 1000:
            raise ValueError("duration_seconds must be at least 60 and fit signed 32-bit milliseconds")
        result = await self._invoke_method(
            method_name="periodically_show_with_duration",
            arguments={
                "id": notification_id,
                "title": title,
                "body": body,
                "duration_ms": int(duration_seconds * 1000),
                "schedule_mode": schedule_mode,
                "payload": payload,
                "actions": _normalize_actions(actions),
                "channel_id": channel_id,
                "channel_name": channel_name,
                "channel_description": channel_description,
                "importance": importance,
                "play_sound": play_sound,
                "enable_vibration": enable_vibration,
                "style": style.to_dict() if style else None,
                "show_progress": show_progress,
                "max_progress": max_progress,
                "progress": progress,
                "indeterminate": indeterminate,
                "group_key": group_key,
                "set_as_group_summary": set_as_group_summary,
                "group_alert_behavior": group_alert_behavior,
                "icon": icon,
                "large_icon": large_icon,
                "large_icon_type": large_icon_type,
                "color": color,
                "colorized": colorized,
                **_sound_args(sound, sound_uri),
                "ongoing": ongoing,
                "auto_cancel": auto_cancel,
                "silent": silent,
                "only_alert_once": only_alert_once,
                "visibility": visibility,
                "sub_text": sub_text,
                **_dismiss_options(dismiss_mode),
                "channel_bypass_dnd": channel_bypass_dnd,
                "vibration_pattern": vibration_pattern,
                "timeout_after": timeout_after,
                "category": category,
            },
        )
        return self._check_error(result)

    async def start_foreground_service(
        self,
        notification_id: int,
        title: str,
        body: str,
        *,
        payload: str = "",
        start_type: str = "start_not_sticky",
        foreground_service_types: Optional[list[str]] = None,
        when: Optional[datetime] = None,
        show_when: bool = True,
        uses_chronometer: bool = False,
        chronometer_count_down: bool = False,
        actions: Optional[list[NotificationActionLike]] = None,
        channel_id: str = "flet_notifications",
        channel_name: str = "Flet Notifications",
        channel_description: str = "Notifications from Flet app",
        importance: str = "high",
        play_sound: bool = True,
        enable_vibration: bool = True,
        style: Optional[NotificationStyle] = None,
        show_progress: bool = False,
        max_progress: int = 0,
        progress: int = 0,
        indeterminate: bool = False,
        group_key: Optional[str] = None,
        set_as_group_summary: bool = False,
        group_alert_behavior: str = "all",
        icon: Optional[str] = None,
        large_icon: Optional[Union[str, bytes]] = None,
        large_icon_type: str = "drawable_resource",
        color: Optional[str] = None,
        colorized: bool = False,
        sound: Optional[str] = None,
        sound_uri: Optional[str] = None,
        ongoing: bool = False,
        auto_cancel: bool = True,
        silent: bool = False,
        only_alert_once: bool = False,
        visibility: Optional[str] = None,
        sub_text: Optional[str] = None,
        dismiss_mode: Optional[str] = None,
        channel_bypass_dnd: bool = False,
        vibration_pattern: Optional[list[int]] = None,
        timeout_after: Optional[int] = None,
        category: Optional[str] = None,
    ):
        """Start a foreground notification service with a nonzero ID and declared types. Stop with stop_foreground_service(). Android restrictions apply; Python execution is not guaranteed."""
        if notification_id == 0:
            raise ValueError("notification_id must not be 0 for foreground services (Android constraint)")
        _validate_enum(importance, _VALID_IMPORTANCES, "importance")
        _validate_request(notification_id, progress, max_progress, indeterminate, timeout_after)
        _validate_enum(group_alert_behavior, _VALID_GROUP_ALERT_BEHAVIORS, "group_alert_behavior")
        _validate_enum(start_type, _VALID_START_TYPES, "start_type")
        if foreground_service_types is not None:
            for fst in foreground_service_types:
                _validate_enum(fst, _VALID_FOREGROUND_SERVICE_TYPES, "foreground_service_type")
        large_icon, large_icon_type = _validate_appearance(
            large_icon=large_icon, large_icon_type=large_icon_type,
            color=color, visibility=visibility, category=category,
        )
        result = await self._invoke_method(
            method_name="start_foreground_service",
            arguments={
                "id": notification_id,
                "title": title,
                "body": body,
                "payload": payload,
                "start_type": start_type,
                "foreground_service_types": foreground_service_types,
                "when": int(when.timestamp() * 1000) if when is not None else None,
                "show_when": show_when,
                "uses_chronometer": uses_chronometer,
                "chronometer_count_down": chronometer_count_down,
                "actions": _normalize_actions(actions),
                "channel_id": channel_id,
                "channel_name": channel_name,
                "channel_description": channel_description,
                "importance": importance,
                "play_sound": play_sound,
                "enable_vibration": enable_vibration,
                "style": style.to_dict() if style else None,
                "show_progress": show_progress,
                "max_progress": max_progress,
                "progress": progress,
                "indeterminate": indeterminate,
                "group_key": group_key,
                "set_as_group_summary": set_as_group_summary,
                "group_alert_behavior": group_alert_behavior,
                "icon": icon,
                "large_icon": large_icon,
                "large_icon_type": large_icon_type,
                "color": color,
                "colorized": colorized,
                **_sound_args(sound, sound_uri),
                "ongoing": ongoing,
                "auto_cancel": auto_cancel,
                "silent": silent,
                "only_alert_once": only_alert_once,
                "visibility": visibility,
                "sub_text": sub_text,
                **_dismiss_options(dismiss_mode),
                "channel_bypass_dnd": channel_bypass_dnd,
                "vibration_pattern": vibration_pattern,
                "timeout_after": timeout_after,
                "category": category,
            },
        )
        return self._check_error(result)

    async def stop_foreground_service(self):
        """Stop the Android foreground service and remove its notification.

        Raises:
            NotificationError: If the native side reports an error.
        """
        result = await self._invoke_method(
            method_name="stop_foreground_service",
        )
        return self._check_error(result)

    async def _query(self, method: str, record):
        raw = self._check_error(await self._invoke_method(method_name=method))
        try:
            value = json.loads(raw)
            if record is NotificationLaunchDetails:
                if not isinstance(value, dict) or type(value.get("did_notification_launch_app")) is not bool:
                    raise ValueError("Invalid launch details")
                response = value.get("notification_response")
                if response is not None:
                    if not isinstance(response, dict):
                        raise ValueError("Invalid notification response")
                    value["notification_response"] = NotificationResponse(response)
                return record(value)
            if not isinstance(value, list):
                raise ValueError("Expected notification list")
            id_type = str if record is NotificationChannel else int
            if any(not isinstance(row, dict) or type(row.get("id")) is not id_type for row in value):
                raise ValueError("Invalid notification or channel ID")
            return [record(row) for row in value]
        except (ValueError, TypeError) as exc:
            raise NotificationError(f"{method}: {exc}") from exc

    async def get_active_notifications(self) -> list[ActiveNotification]:
        """id/title/body/channel_id/tag. Android omits payload. Raises NotificationError."""
        return await self._query("get_active_notifications", ActiveNotification)

    async def get_pending_notifications(self) -> list[PendingNotification]:
        """Scheduled requests with id, title, body and payload. Raises NotificationError."""
        return await self._query("get_pending_notifications", PendingNotification)

    async def get_notification_app_launch_details(self) -> NotificationLaunchDetails:
        """Launch flag and response (ID/payload/action/input/type). Raises NotificationError."""
        return await self._query("get_notification_app_launch_details", NotificationLaunchDetails)

    async def cancel(self, notification_id: int, *, tag: Optional[str] = None):
        """Cancel ID or visible (tag, ID). Failure raises NotificationError."""
        _validate_id(notification_id)
        result = await self._invoke_method(
            method_name="cancel", arguments={"id": notification_id, **_tag_args(tag)},
        )
        return self._check_error(result)

    async def cancel_all_pending(self):
        return self._check_error(await self._invoke_method(method_name="cancel_all_pending"))

    async def cancel_all(self):
        """Cancel active and scheduled notifications. Failures raise NotificationError."""
        result = await self._invoke_method(
            method_name="cancel_all",
        )
        return self._check_error(result)

    async def request_permissions(self):
        """Request notification permissions (required on Android 13+).

        Returns:
            bool: True if granted, False if denied.

        Raises:
            NotificationError: If the native side reports an error.
        """
        result = await self._invoke_method(
            method_name="request_permissions",
        )
        return self._check_error(result) == "true"

    async def request_exact_alarm_permission(self):
        """Request exact-alarm access; return whether granted. Exact scheduling modes require it; inexact modes do not. Native failures raise NotificationError."""
        result = await self._invoke_method(
            method_name="request_exact_alarm_permission",
        )
        return self._check_error(result) == "true"

    async def are_notifications_enabled(self) -> bool:
        """Return whether this app can post notifications. False indicates disabled notifications, not necessarily an OEM restriction."""
        result = await self._invoke_method(method_name="are_notifications_enabled")
        return self._check_error(result) == "true"

    async def open_app_notification_settings(self) -> bool:
        """Open this app's notification settings to enable notifications or adjust channels. Return whether Android opened settings; native failures raise NotificationError."""
        result = await self._invoke_method(
            method_name="open_app_notification_settings"
        )
        return self._check_error(result) == "true"

    async def can_schedule_exact_notifications(self) -> bool:
        """Return whether exact alarms are allowed. Otherwise request_exact_alarm_permission() or use an inexact scheduling mode."""
        result = await self._invoke_method(method_name="can_schedule_exact_notifications")
        return self._check_error(result) == "true"

    async def request_full_screen_intent_permission(self) -> bool:
        """Request full-screen intent access on Android 14+. The manifest must declare USE_FULL_SCREEN_INTENT. Return whether access is granted."""
        result = await self._invoke_method(method_name="request_full_screen_intent_permission")
        return self._check_error(result) == "true"

    async def has_notification_policy_access(self) -> bool:
        """Return whether notification-policy access is granted. Channel DND bypass requires this access."""
        result = await self._invoke_method(method_name="has_notification_policy_access")
        return self._check_error(result) == "true"

    async def request_notification_policy_access(self) -> bool:
        """Open DND access settings. The returned plugin result does not confirm access or successful navigation; verify using has_notification_policy_access()."""
        result = await self._invoke_method(method_name="request_notification_policy_access")
        return self._check_error(result) == "true"

    async def create_notification_channel(
        self,
        channel_id: str,
        channel_name: str,
        *,
        channel_description: Optional[str] = None,
        group_id: Optional[str] = None,
        importance: str = "default",
        play_sound: bool = True,
        sound: Optional[str] = None,
        sound_uri: Optional[str] = None,
        enable_vibration: bool = True,
        vibration_pattern: Optional[list[int]] = None,
        show_badge: bool = True,
        channel_bypass_dnd: bool = False,
    ):
        """Create a channel. Sound, vibration and importance persist per channel ID; use a new ID for changed behavior. Native failures raise NotificationError."""
        _validate_enum(importance, _VALID_IMPORTANCES, "importance")
        result = await self._invoke_method(
            method_name="create_notification_channel",
            arguments={
                "channel_id": channel_id,
                "channel_name": channel_name,
                "channel_description": channel_description,
                "group_id": group_id,
                "importance": importance,
                "play_sound": play_sound,
                **_sound_args(sound, sound_uri),
                "enable_vibration": enable_vibration,
                "vibration_pattern": vibration_pattern,
                "show_badge": show_badge,
                "channel_bypass_dnd": channel_bypass_dnd,
            },
        )
        return self._check_error(result)

    async def delete_notification_channel(self, channel_id: str):
        """Delete a channel by ID. Native failures raise NotificationError."""
        result = await self._invoke_method(
            method_name="delete_notification_channel",
            arguments={"channel_id": channel_id},
        )
        return self._check_error(result)

    async def get_notification_channels(self) -> list[NotificationChannel]:
        """Channel IDs, names, descriptions, importance, sound, vibration, DND and badges. Raises NotificationError."""
        return await self._query("get_notification_channels", NotificationChannel)

    async def create_notification_channel_group(
        self,
        group_id: str,
        name: str,
        *,
        description: Optional[str] = None,
    ):
        """Create a notification channel group (a labelled set of channels).

        Raises:
            NotificationError: If the native side reports an error.
        """
        result = await self._invoke_method(
            method_name="create_notification_channel_group",
            arguments={"group_id": group_id, "name": name, "description": description},
        )
        return self._check_error(result)

    async def delete_notification_channel_group(self, group_id: str):
        """Delete a notification channel group and all its channels.

        Raises:
            NotificationError: If the native side reports an error.
        """
        result = await self._invoke_method(
            method_name="delete_notification_channel_group",
            arguments={"group_id": group_id},
        )
        return self._check_error(result)
