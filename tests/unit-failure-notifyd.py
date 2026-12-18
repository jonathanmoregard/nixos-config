"""Stand-in notification daemon for vm-unit-failure.

Owns org.freedesktop.Notifications on the session bus and appends each
notification's summary to the file named by argv[1], so the lane counts
toasts that landed, not toasts attempted.
"""
import asyncio
import sys

from dbus_fast.aio import MessageBus
from dbus_fast.service import ServiceInterface, method


class Notifications(ServiceInterface):
    def __init__(self, log: str) -> None:
        super().__init__("org.freedesktop.Notifications")
        self.log = log
        self.last_id = 0

    @method()
    def GetCapabilities(self) -> "as":
        return ["body"]

    @method()
    def GetServerInformation(self) -> "ssss":
        return ["uf-notifyd", "vm-unit-failure", "1", "1.2"]

    @method()
    def Notify(
        self,
        app_name: "s",
        replaces_id: "u",
        app_icon: "s",
        summary: "s",
        body: "s",
        actions: "as",
        hints: "a{sv}",
        expire_timeout: "i",
    ) -> "u":
        with open(self.log, "a", encoding="utf-8") as fh:
            fh.write(summary + "\n")
        self.last_id += 1
        return self.last_id

    @method()
    def CloseNotification(self, notification_id: "u") -> None:
        pass


async def main() -> None:
    bus = await MessageBus().connect()
    bus.export("/org/freedesktop/Notifications", Notifications(sys.argv[1]))
    await bus.request_name("org.freedesktop.Notifications")
    await bus.wait_for_disconnect()


asyncio.run(main())
