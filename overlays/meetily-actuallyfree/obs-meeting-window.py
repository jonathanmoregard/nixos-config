# meetily-obs-window: points OBS at the meeting before meetily-obs-hook
# (obs-hook.sh) starts the recording.
#
# It owns one OBS scene, "Meetily meeting", with two inputs:
#   "Meetily meeting window"  xcomposite_input, the meeting's window;
#   "Meetily screen"          xshm_input_v2, the whole first screen.
# On every run it finds the meeting window (X11), enables the window item
# with that window or, with no window found (or a failed window search), the
# screen item; disables the other, fits the enabled one to the canvas and
# switches OBS's program scene to "Meetily meeting". The scene stays
# selected afterwards. An OBS that is streaming or runs its virtual camera
# is left alone: switching its scene would change what goes out live.
#
# The meeting window, first match wins:
#   1. Google Meet: a browser window (WM_CLASS token-matched against
#      Meetily's BROWSER_KEYWORDS) titled as Meetily's own detection
#      recognises a Meet tab (meeting_detection.rs, browser_meeting_service):
#      the title has "google meet" or "meet.google.com", or is the in-call
#      "Meet - abc-defg-hij" with -, – or —. A browser shows the active
#      tab's title only, and OBS captures the whole browser window.
#   2. Zoom: WM_CLASS has "zoom" and the title has "zoom meeting".
#      UNVERIFIED: the Zoom client's meeting window title was not checked
#      against a running Zoom.
# A minimised window freezes the capture on its last frame: Muffin
# (Cinnamon) unmaps minimised windows.
#
# OBS's address and password come from OBS_WEBSOCKET_URL, the one the hook
# exports for obs-cmd (obsws://HOST:PORT/PASSWORD, the password raw, empty
# without auth); never from argv.
#
# Prints one line. Exits 1 with one line on stderr when OBS fails a request
# or cannot be reached; the hook then records whatever OBS shows.
#
# Tested by obs-meeting-window-test.py (run by the package build).

import logging
import os
import re
import sys
from typing import NamedTuple, Optional

from obsws_python import ReqClient
from obsws_python.error import OBSSDKError, OBSSDKRequestError
from websocket import WebSocketException
from Xlib import X, display
from Xlib.error import XError

SCENE = "Meetily meeting"
WINDOW_INPUT = "Meetily meeting window"
SCREEN_INPUT = "Meetily screen"
IN_CALL_PREFIXES = ("meet - ", "meet – ", "meet — ")
# Meetily's BROWSER_KEYWORDS (meeting_detection.rs).
BROWSER_KEYWORDS = ("firefox", "librewolf", "floorp", "chromium", "chrome", "brave", "msedge", "edge", "vivaldi",
                    "opera")


class Window(NamedTuple):
    id: int
    title: str
    wm_class: Optional[tuple]  # (instance, class), or None


def is_meet_title(title):
    title = title.lower()
    return "google meet" in title or "meet.google.com" in title or is_in_call_meet_title(title)


def is_in_call_meet_title(lowercase_title):
    """Meet titles its tab "Meet - abc-defg-hij" in a call (the meeting code)."""
    rest = next((lowercase_title[len(p):] for p in IN_CALL_PREFIXES if lowercase_title.startswith(p)), None)
    if rest is None:
        return False
    words = rest.split()
    code = words[0].split("-") if words else []
    return [len(part) for part in code] == [3, 4, 3] and all(
        "a" <= c <= "z" for part in code for c in part
    )


def is_browser(wm_class):
    """As Meetily's process_matches_keyword: a token (split at anything not
    an ASCII letter or digit) of either WM_CLASS string starts with a browser
    keyword."""
    tokens = (t for c in wm_class or () for t in re.split(r"[^a-z0-9]", c.lower()) if t)
    return any(t.startswith(kw) for t in tokens for kw in BROWSER_KEYWORDS)


def is_zoom_meeting(window):
    return (window.wm_class is not None
            and any("zoom" in c.lower() for c in window.wm_class)
            and "zoom meeting" in window.title.lower())


def choose(windows):
    for rule in (lambda win: is_browser(win.wm_class) and is_meet_title(win.title), is_zoom_meeting):
        found = next((win for win in windows if rule(win)), None)
        if found:
            return found
    return None


def capture_window(window):
    """OBS's capture_window: id, title, class, joined by CR LF. OBS finds the
    window by id first, then by title and class; both are left empty so a
    closed meeting window never rematches another window."""
    return f"{window.id}\r\n\r\n"


def _text(win, atom):
    prop = win.get_full_property(atom, X.AnyPropertyType)
    if prop is None or prop.format != 8 or not prop.value:
        return None
    value = prop.value
    return value.decode("utf-8", "replace") if isinstance(value, bytes) else str(value)


def meeting_window(d):
    """The meeting window among the top-level windows the window manager
    lists, or None. Windows that close while being read are skipped."""
    root = d.screen().root
    clients = root.get_full_property(d.intern_atom("_NET_CLIENT_LIST"), X.AnyPropertyType)
    net_wm_name = d.intern_atom("_NET_WM_NAME")
    wm_name = d.intern_atom("WM_NAME")
    windows = []
    for wid in clients.value if clients else []:
        win = d.create_resource_object("window", wid)
        try:
            title = _text(win, net_wm_name) or _text(win, wm_name) or ""
            windows.append(Window(int(wid), title, win.get_wm_class()))
        except XError:
            continue
    return choose(windows)


def find_meeting_window():
    d = display.Display()
    try:
        return meeting_window(d)
    finally:
        d.close()


def _item(obs, inputs, name, kind, settings, update):
    """The scene item of input NAME in the helper's scene, created as needed;
    UPDATE sets SETTINGS on an existing input too."""
    if name not in inputs:
        return obs.send("CreateInput", {"sceneName": SCENE, "inputName": name, "inputKind": kind,
                                        "inputSettings": settings, "sceneItemEnabled": False},
                        raw=True)["sceneItemId"]
    if update:
        obs.send("SetInputSettings", {"inputName": name, "inputSettings": settings, "overlay": True}, raw=True)
    try:
        return obs.send("GetSceneItemId", {"sceneName": SCENE, "sourceName": name}, raw=True)["sceneItemId"]
    except OBSSDKRequestError:  # the user deleted the item from the scene
        return obs.send("CreateSceneItem", {"sceneName": SCENE, "sourceName": name, "sceneItemEnabled": False},
                        raw=True)["sceneItemId"]


def virtual_camera_on(obs):
    try:
        return obs.send("GetVirtualCamStatus", raw=True)["outputActive"]
    except OBSSDKRequestError as e:
        if e.code == 604:  # InvalidResourceState: this OBS has no virtual camera (no v4l2loopback)
            return False
        raise


def point_obs(obs, window):
    """Shows WINDOW (or, when None, the screen) in the helper's scene, fitted
    to the canvas, and makes that scene OBS's program scene. False, with
    nothing touched, while OBS streams or runs its virtual camera."""
    if obs.send("GetStreamStatus", raw=True)["outputActive"] or virtual_camera_on(obs):
        return False
    if SCENE not in [s["sceneName"] for s in obs.send("GetSceneList", raw=True)["scenes"]]:
        obs.send("CreateScene", {"sceneName": SCENE}, raw=True)
    inputs = [i["inputName"] for i in obs.send("GetInputList", raw=True)["inputs"]]
    window_settings = {"capture_window": capture_window(window)} if window else {}
    window_item = _item(obs, inputs, WINDOW_INPUT, "xcomposite_input", window_settings, update=window is not None)
    screen_item = _item(obs, inputs, SCREEN_INPUT, "xshm_input_v2", {"screen": 0}, update=False)
    obs.send("SetSceneItemEnabled", {"sceneName": SCENE, "sceneItemId": window_item,
                                     "sceneItemEnabled": window is not None}, raw=True)
    obs.send("SetSceneItemEnabled", {"sceneName": SCENE, "sceneItemId": screen_item,
                                     "sceneItemEnabled": window is None}, raw=True)
    video = obs.send("GetVideoSettings", raw=True)
    obs.send("SetSceneItemTransform", {
        "sceneName": SCENE,
        "sceneItemId": window_item if window else screen_item,
        "sceneItemTransform": {
            "positionX": 0, "positionY": 0,
            "boundsType": "OBS_BOUNDS_SCALE_INNER",
            "boundsWidth": video["baseWidth"], "boundsHeight": video["baseHeight"],
        },
    }, raw=True)
    obs.send("SetCurrentProgramScene", {"sceneName": SCENE}, raw=True)
    return True


def obs_address(env):
    """(host, port, password) from obsws://HOST:PORT/PASSWORD, split as
    obs-cmd does: the password is the raw path, not percent-decoded."""
    rest = env["OBS_WEBSOCKET_URL"].removeprefix("obsws://")
    hostport, _, password = rest.partition("/")
    host, _, port = hostport.rpartition(":")
    return host, int(port), password


def connect(host, port, password):
    return ReqClient(host=host, port=port, password=password, timeout=10)


def run(env, find, connect):
    try:
        window = find()
        found = (f"OBS records the meeting window {window.id} ({window.wm_class[0] if window.wm_class else '?'})."
                 if window else "No meeting window found; OBS records the whole screen.")
    except Exception as e:  # any failed window search: no window, the screen
        window, found = None, f"Cannot read X's windows ({type(e).__name__}: {e}); OBS records the whole screen."
    try:
        obs = connect(*obs_address(env))
        try:
            framed = point_obs(obs, window)
        finally:
            obs.disconnect()
    except (OBSSDKError, OSError, WebSocketException) as e:
        print(f"OBS did not take the meeting scene: {e}".replace("\n", " "), file=sys.stderr)
        return 1
    print(found if framed else "OBS is streaming or runs its virtual camera; its scene is left alone and"
          " OBS records what it shows.")
    return 0


if __name__ == "__main__":
    # obsws_python logs the password at INFO and tracebacks on failed requests.
    logging.getLogger("obsws_python").setLevel(logging.CRITICAL + 1)
    sys.exit(run(os.environ, find_meeting_window, connect))
