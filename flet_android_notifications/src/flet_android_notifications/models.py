from dataclasses import dataclass
from typing import TYPE_CHECKING, Any

from flet.controls.control_event import Event

if TYPE_CHECKING:
    from .flet_android_notifications import FletAndroidNotifications


@dataclass(kw_only=True)
class NotificationEvent(Event["FletAndroidNotifications"]):
    event_id: str | None = None
    notification_id: int | None = None
    payload: str | None = None
    response_type: str = ""


@dataclass(kw_only=True)
class NotificationTapEvent(NotificationEvent):
    action_id: str = ""
    input: str = ""


@dataclass(kw_only=True)
class NotificationDismissedEvent(NotificationEvent):
    action_id: str = ""
    input: str = ""


@dataclass(kw_only=True)
class NotificationPostedEvent(NotificationEvent):
    title: str | None = None
    body: str | None = None
    tag: str | None = None
    observed_at_ms: int | None = None


_Record = dict[str, Any]


class _Notification(_Record):
    __slots__ = ()

    @property
    def id(self) -> int:
        return self["id"]

    @property
    def title(self) -> str:
        return self.get("title", "")

    @property
    def body(self) -> str:
        return self.get("body", "")

    @property
    def payload(self) -> str:
        return self.get("payload", "")


class ActiveNotification(_Notification):
    __slots__ = ()

    @property
    def channel_id(self) -> str:
        return self.get("channel_id", "")

    @property
    def tag(self) -> str | None:
        return self.get("tag")


class PendingNotification(_Notification):
    __slots__ = ()


class NotificationResponse(_Record):
    __slots__ = ()

    @property
    def notification_id(self) -> int | None:
        return self.get("notification_id")

    @property
    def payload(self) -> str:
        return self.get("payload", "")

    @property
    def action_id(self) -> str:
        return self.get("action_id", "")

    @property
    def input(self) -> str:
        return self.get("input", "")

    @property
    def response_type(self) -> str:
        return self.get("response_type", "")


class NotificationLaunchDetails(_Record):
    __slots__ = ()

    @property
    def did_notification_launch_app(self) -> bool:
        return self["did_notification_launch_app"]

    @property
    def notification_response(self) -> NotificationResponse | None:
        return self.get("notification_response")


class NotificationChannel(_Record):
    __slots__ = ()

    @property
    def id(self) -> str:
        return self["id"]

    @property
    def name(self) -> str:
        return self["name"]

    @property
    def description(self) -> str:
        return self.get("description", "")

    @property
    def importance(self) -> int:
        return self["importance"]

    @property
    def play_sound(self) -> bool:
        return self["play_sound"]

    @property
    def enable_vibration(self) -> bool:
        return self["enable_vibration"]

    @property
    def bypass_dnd(self) -> bool:
        return self["bypass_dnd"]

    @property
    def show_badge(self) -> bool:
        return self["show_badge"]
