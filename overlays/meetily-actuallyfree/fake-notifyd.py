"""Fake org.freedesktop.Notifications server for meetily-actuallyfree-smoke.

Logs every Notify call as one JSON line to LOG, then, for a notification
that offers the MODE action, presses it after ~1 s (ActionInvoked) and
closes it (NotificationClosed). MODE is "start" (presses start_recording)
or "skip" (presses skip). Touches READY once the bus name is owned.

usage: fake-notifyd.py MODE LOG READY
"""

import asyncio
import json
import sys

from dbus_fast.aio import MessageBus
from dbus_fast.service import ServiceInterface, method, signal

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


async def main() -> None:
    mode, log_path, ready_path = sys.argv[1:4]
    bus = await MessageBus().connect()
    bus.export("/org/freedesktop/Notifications", Notifications(mode, log_path))
    await bus.request_name("org.freedesktop.Notifications")
    open(ready_path, "w").close()
    try:
        await bus.wait_for_disconnect()
    except EOFError:  # the session bus went away at the end of the run
        pass


if __name__ == "__main__":
    asyncio.run(main())
