"""Fake desktop services for meetily-actuallyfree-smoke.

Notifications: logs every Notify call as one JSON line to LOG, then, for a
notification that offers the MODE action, presses it after ~1 s
(ActionInvoked) and closes it (NotificationClosed). MODE is "start"
(presses start_recording) or "skip" (presses skip).

Tray: a StatusNotifierWatcher, so the app's tray icon registers over D-Bus
and its menu can be clicked from the harness (`click`).

Touches READY once both bus names are owned.

usage: fake-notifyd.py MODE LOG READY
       fake-notifyd.py click LABEL LOG   (clicks the tray menu item whose
                                          label contains LABEL; exit 1 if none)
"""

import asyncio
import json
import sys

from dbus_fast import Message, MessageType, Variant
from dbus_fast.aio import MessageBus
from dbus_fast.service import PropertyAccess, ServiceInterface, dbus_property, method, signal

ACTION_FOR_MODE = {"start": "start_recording", "skip": "skip"}


class Notifications(ServiceInterface):
    def __init__(self, mode: str, log_path: str):
        super().__init__("org.freedesktop.Notifications")
        self.action = ACTION_FOR_MODE[mode]
        self.log_path = log_path
        self.next_id = 1

    def _log(self, record: dict) -> None:
        with open(self.log_path, "a", encoding="utf-8") as f:
            f.write(json.dumps(record) + "\n")

    @method()
    def GetCapabilities(self) -> "as":  # noqa: F821 (D-Bus signature)
        return ["actions", "body"]

    @method()
    def GetServerInformation(self) -> "ssss":  # noqa: F821
        return ["meetily-smoke", "smoke", "1", "1.2"]

    @method()
    def CloseNotification(self, nid: "u"):  # noqa: F821
        self.NotificationClosed(nid, 3)

    @method()
    def Notify(
        self,
        app_name: "s",  # noqa: F821
        replaces_id: "u",  # noqa: F821
        app_icon: "s",  # noqa: F821
        summary: "s",  # noqa: F821
        body: "s",  # noqa: F821
        actions: "as",  # noqa: F821
        hints: "a{sv}",  # noqa: F821
        expire_timeout: "i",  # noqa: F821
    ) -> "u":  # noqa: F821
        nid = self.next_id
        self.next_id += 1
        # actions is a flat [id, label, id, label, ...] list.
        pairs = dict(zip(actions[0::2], actions[1::2]))
        self._log(
            {
                "event": "notify",
                "id": nid,
                "app_name": app_name,
                "summary": summary,
                "body": body,
                "actions": pairs,
            }
        )
        if self.action in pairs:
            asyncio.get_running_loop().call_later(1.0, self._press, nid)
        return nid

    def _press(self, nid: int) -> None:
        self._log({"event": "press", "id": nid, "action": self.action})
        self.ActionInvoked(nid, self.action)
        self.NotificationClosed(nid, 2)

    @signal()
    def ActionInvoked(self, nid, action_key) -> "us":  # noqa: F821
        return [nid, action_key]

    @signal()
    def NotificationClosed(self, nid, reason) -> "uu":  # noqa: F821
        return [nid, reason]


class Watcher(ServiceInterface):
    """org.kde.StatusNotifierWatcher: remembers each item as BUSNAME/PATH."""

    def __init__(self):
        super().__init__("org.kde.StatusNotifierWatcher")
        self.items: list[str] = []
        self.sender = ""

    def note_sender(self, msg: Message) -> None:
        # Methods don't see their caller; an item registers by object path.
        if msg.member == "RegisterStatusNotifierItem":
            self.sender = msg.sender

    @method()
    def RegisterStatusNotifierItem(self, service: "s"):  # noqa: F821
        item = self.sender + service if service.startswith("/") else service + "/StatusNotifierItem"
        self.items.append(item)
        self.StatusNotifierItemRegistered(item)

    @method()
    def RegisterStatusNotifierHost(self, service: "s"):  # noqa: F821
        pass

    @dbus_property(access=PropertyAccess.READ)
    def RegisteredStatusNotifierItems(self) -> "as":  # noqa: F821
        return self.items

    @dbus_property(access=PropertyAccess.READ)
    def IsStatusNotifierHostRegistered(self) -> "b":  # noqa: F821
        return True

    @dbus_property(access=PropertyAccess.READ)
    def ProtocolVersion(self) -> "i":  # noqa: F821
        return 0

    @signal()
    def StatusNotifierItemRegistered(self, item) -> "s":  # noqa: F821
        return item

    @signal()
    def StatusNotifierHostRegistered(self):
        pass


async def call(bus, dest, path, iface, member, sig="", body=()):
    reply = await bus.call(
        Message(destination=dest, path=path, interface=iface, member=member,
                signature=sig, body=list(body))
    )
    if reply.message_type == MessageType.ERROR:
        raise RuntimeError(f"{member}: {reply.error_name} {reply.body}")
    return reply.body


def find_item(layout, label: str):
    """Depth-first id of the dbusmenu item whose label contains LABEL."""
    item_id, props, children = layout
    text = props.get("label")
    if text is not None and label in text.value:
        return item_id
    for child in children:
        found = find_item(child.value, label)
        if found is not None:
            return found
    return None


async def click(label: str, log_path: str) -> int:
    bus = await MessageBus().connect()
    get = "org.freedesktop.DBus.Properties"
    [items] = await call(bus, "org.kde.StatusNotifierWatcher", "/StatusNotifierWatcher", get,
                         "Get", "ss", ["org.kde.StatusNotifierWatcher", "RegisteredStatusNotifierItems"])
    for item in items.value:
        name, _, path = item.partition("/")
        [menu] = await call(bus, name, "/" + path, get, "Get", "ss", ["org.kde.StatusNotifierItem", "Menu"])
        _, layout = await call(bus, name, menu.value, "com.canonical.dbusmenu", "GetLayout",
                               "iias", [0, -1, ["label"]])
        item_id = find_item(layout, label)
        if item_id is None:
            continue
        await call(bus, name, menu.value, "com.canonical.dbusmenu", "Event", "isvu",
                   [item_id, "clicked", Variant("s", ""), 0])
        with open(log_path, "a", encoding="utf-8") as f:
            f.write(json.dumps({"event": "tray_click", "label": label, "id": item_id}) + "\n")
        return 0
    return 1


async def main() -> None:
    if sys.argv[1] == "click":
        sys.exit(await click(sys.argv[2], sys.argv[3]))
    mode, log_path, ready_path = sys.argv[1:4]
    bus = await MessageBus().connect()
    bus.export("/org/freedesktop/Notifications", Notifications(mode, log_path))
    await bus.request_name("org.freedesktop.Notifications")
    watcher = Watcher()
    bus.add_message_handler(watcher.note_sender)
    bus.export("/StatusNotifierWatcher", watcher)
    await bus.request_name("org.kde.StatusNotifierWatcher")
    open(ready_path, "w").close()
    try:
        await bus.wait_for_disconnect()
    except EOFError:  # the session bus went away at the end of the run
        pass


if __name__ == "__main__":
    asyncio.run(main())
