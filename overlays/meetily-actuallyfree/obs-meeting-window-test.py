"""Tests for obs-meeting-window.py: the meeting title rules, the window
choice, the OBS requests and the window search on a real X server.

usage: xvfb-run -a python3 -I obs-meeting-window-test.py PATH-OF-meetily-obs-window PROTOCOL-JSON

PROTOCOL-JSON is obs-websocket's docs/generated/protocol.json from the
obs-studio source OBS is built from. The meetily-obs-window build
(overlays/meetily-actuallyfree.nix) runs it against the installed script.
"""

import importlib.machinery
import importlib.util
import io
import json
import sys
import unittest
from contextlib import redirect_stderr, redirect_stdout

from Xlib import X, Xatom, display
from Xlib.error import ConnectionClosedError, DisplayError

with open(sys.argv.pop(2)) as f:
    PROTOCOL = {r["requestType"]: {field["valueName"] for field in r["requestFields"]}
                for r in json.load(f)["requests"]}
_loader = importlib.machinery.SourceFileLoader("obs_meeting_window", sys.argv.pop(1))
w = importlib.util.module_from_spec(importlib.util.spec_from_loader("obs_meeting_window", _loader))
_loader.exec_module(w)

Window = w.Window
CHROME = ("google-chrome", "Google-chrome")
ZOOM = ("zoom", "zoom")
SCENE, WIN, SCREEN = "Meetily meeting", "Meetily meeting window", "Meetily screen"


class MeetTitle(unittest.TestCase):
    # Meetily's own Google Meet cases (meeting_detection.rs) and a few more.
    def test_meet_titles(self):
        for title in [
            "Google Meet - Project Sync",
            "meet.google.com/abc-defg-hij - Chromium",
            "Meet - abc-defg-hij — Mozilla Firefox",
            "Meet - abc-defg-hij - Google Chrome",
            "Meet – fsn-hkkv-hay - Google Chrome",
            "Meet — abc-defg-hij — Mozilla Firefox",
            "MEET - ABC-DEFG-HIJ",
            "Meet - abc-defg-hij",
        ]:
            with self.subTest(title=title):
                self.assertTrue(w.is_meet_title(title))

    def test_not_meet_titles(self):
        for title in [
            "Meetily documentation - Chrome",
            "Meet the team - abc-defg - Chromium",
            "Weekly notes abc-defg-hij - Firefox",
            "Meet",
            "Meet - abc-defg-hijk - Chrome",
            "Meet - abc-defg-hi1 - Chrome",
            "Meet - abé-defg-hij - Chrome",
            "Zoom Meeting",
        ]:
            with self.subTest(title=title):
                self.assertFalse(w.is_meet_title(title))


class ZoomWindow(unittest.TestCase):
    def test_zoom_meeting_window(self):
        self.assertTrue(w.is_zoom_meeting(Window(1, "Zoom Meeting", ZOOM)))
        self.assertTrue(w.is_zoom_meeting(Window(1, "zoom meeting 40-Minutes", ("zoom.real", "Zoom"))))

    def test_zoom_home_window_is_not_a_meeting(self):
        self.assertFalse(w.is_zoom_meeting(Window(1, "Zoom Workplace", ZOOM)))

    def test_zoom_title_in_a_browser_is_not_the_zoom_app(self):
        self.assertFalse(w.is_zoom_meeting(Window(1, "Zoom Meeting - Google Chrome", CHROME)))

    def test_no_class(self):
        self.assertFalse(w.is_zoom_meeting(Window(1, "Zoom Meeting", None)))


class Choose(unittest.TestCase):
    def test_meet_before_zoom(self):
        zoom = Window(1, "Zoom Meeting", ZOOM)
        meet = Window(2, "Meet - abc-defg-hij - Google Chrome", CHROME)
        self.assertEqual(w.choose([zoom, meet]), meet)

    def test_first_meet_wins(self):
        a = Window(1, "Google Meet", CHROME)
        b = Window(2, "Meet - abc-defg-hij", CHROME)
        self.assertEqual(w.choose([a, b]), a)

    def test_zoom_when_no_meet(self):
        zoom = Window(3, "Zoom Meeting", ZOOM)
        self.assertEqual(w.choose([Window(1, "Inbox - Mail", CHROME), zoom]), zoom)

    def test_zoom_home_only_is_no_match(self):
        self.assertIsNone(w.choose([Window(1, "Zoom Workplace", ZOOM)]))

    def test_meet_rule_is_for_browsers_only(self):
        # Meetily applies it to browser windows only (BROWSER_KEYWORDS).
        self.assertIsNone(w.choose([Window(1, "google meet notes.md", ("kitty", "kitty"))]))
        self.assertIsNone(w.choose([Window(1, "Meet - abc-defg-hij", None)]))
        firefox = Window(2, "Meet - abc-defg-hij — Mozilla Firefox", ("Navigator", "firefox"))
        self.assertEqual(w.choose([Window(1, "google meet notes.md", ("kitty", "kitty")), firefox]), firefox)

    def test_browser_classes_as_meetily_tokens_them(self):
        for wm_class in [("google-chrome", "Google-chrome"), ("Navigator", "firefox"), ("chromium-browser", "Chromium"),
                         ("microsoft-edge", "Microsoft-edge"), ("brave-browser", "Brave-browser"),
                         ("vivaldi-stable", "Vivaldi-stable"), ("Navigator", "librewolf"), ("Navigator", "floorp"),
                         ("opera", "Opera")]:
            with self.subTest(wm_class=wm_class):
                self.assertTrue(w.is_browser(wm_class))
        for wm_class in [("kitty", "kitty"), ("zoom", "zoom"), ("gnome-terminal-server", "Gnome-terminal"), None]:
            with self.subTest(wm_class=wm_class):
                self.assertFalse(w.is_browser(wm_class))

    def test_nothing(self):
        self.assertIsNone(w.choose([]))
        self.assertIsNone(w.choose([Window(1, "Inbox - Mail", CHROME)]))


class CaptureWindow(unittest.TestCase):
    def test_decimal_id_and_no_title_or_class(self):
        # A closed window must not rematch another one by its title.
        title = 'Meet - abc-defg-hij "Q4" back\\slash\r\nx — Firefox'
        self.assertEqual(w.capture_window(Window(0x2400004, title, CHROME)), "37748740\r\n\r\n")


class FakeObs:
    """Stands in for obsws_python.ReqClient: records send() calls.

    scenes, inputs: what exists; items: inputs that have an item in the
    helper's scene; fail: a request type that fails; streaming, vcam: OBS
    streams or runs its virtual camera (vcam None: OBS has no virtual camera,
    as without v4l2loopback)."""

    def __init__(self, scenes=(), inputs=(), items=(), fail=None, streaming=False, vcam=False):
        self.scenes, self.inputs, self.items = list(scenes), list(inputs), list(items)
        self.fail, self.calls = fail, []
        self.streaming, self.vcam = streaming, vcam
        self.next_id = 10

    def send(self, request, data=None, raw=False):
        assert raw, "requests are sent raw"
        self.calls.append((request, data))
        if request == self.fail:
            raise w.OBSSDKRequestError(request, 600, "failed for the test")
        if request == "GetVirtualCamStatus" and self.vcam is None:
            # What OBS 32.2.2 answers (RequestHandler_Outputs.cpp), seen live on Xvfb.
            raise w.OBSSDKRequestError(request, 604, "VirtualCam is not available.")
        if request == "GetSceneItemId":
            if data["sourceName"] not in self.items:
                raise w.OBSSDKRequestError(request, 600, "No scene items were found")
            return {"sceneItemId": 1 + self.items.index(data["sourceName"])}
        if request in ("CreateInput", "CreateSceneItem"):
            self.next_id += 1
            return {"sceneItemId": self.next_id}
        return {
            "GetSceneList": {"scenes": [{"sceneName": s} for s in self.scenes]},
            "GetInputList": {"inputs": [{"inputName": i} for i in self.inputs]},
            "GetVideoSettings": {"baseWidth": 1920, "baseHeight": 1080},
            "GetStreamStatus": {"outputActive": self.streaming, "outputReconnecting": False},
            "GetVirtualCamStatus": {"outputActive": self.vcam},
        }.get(request)

    def disconnect(self):
        self.calls.append(("disconnect", None))

    def names(self):
        return [c[0] for c in self.calls]

    def enabled(self):
        return {d["sceneItemId"]: d["sceneItemEnabled"] for r, d in self.calls if r == "SetSceneItemEnabled"}

    def fitted(self):
        return [d["sceneItemId"] for r, d in self.calls if r == "SetSceneItemTransform"]


MEET = Window(37748740, "Meet - abc-defg-hij — Firefox", ("firefox", "firefox"))


def fit(item):
    return ("SetSceneItemTransform", {"sceneName": SCENE, "sceneItemId": item, "sceneItemTransform": {
        "positionX": 0, "positionY": 0,
        "boundsType": "OBS_BOUNDS_SCALE_INNER", "boundsWidth": 1920, "boundsHeight": 1080}})


class PointObs(unittest.TestCase):
    def test_fresh_obs_with_a_window(self):
        obs = FakeObs(scenes=["Scene"])
        self.assertTrue(w.point_obs(obs, MEET))
        self.assertEqual(obs.calls, [
            ("GetStreamStatus", None),
            ("GetVirtualCamStatus", None),
            ("GetSceneList", None),
            ("CreateScene", {"sceneName": SCENE}),
            ("GetInputList", None),
            ("CreateInput", {"sceneName": SCENE, "inputName": WIN, "inputKind": "xcomposite_input",
                             "inputSettings": {"capture_window": "37748740\r\n\r\n"}, "sceneItemEnabled": False}),
            ("CreateInput", {"sceneName": SCENE, "inputName": SCREEN, "inputKind": "xshm_input_v2",
                             "inputSettings": {"screen": 0}, "sceneItemEnabled": False}),
            ("SetSceneItemEnabled", {"sceneName": SCENE, "sceneItemId": 11, "sceneItemEnabled": True}),
            ("SetSceneItemEnabled", {"sceneName": SCENE, "sceneItemId": 12, "sceneItemEnabled": False}),
            ("GetVideoSettings", None),
            fit(11),
            ("SetCurrentProgramScene", {"sceneName": SCENE}),
        ])

    def test_fresh_obs_without_a_window_shows_the_screen(self):
        obs = FakeObs(scenes=["Scene"])
        w.point_obs(obs, None)
        self.assertEqual(obs.enabled(), {11: False, 12: True})
        self.assertEqual(obs.fitted(), [12])
        self.assertEqual(obs.names()[-1], "SetCurrentProgramScene")

    def test_next_meeting_updates_the_window_and_creates_nothing(self):
        obs = FakeObs(scenes=["Scene", SCENE], inputs=["Mic", WIN, SCREEN], items=[WIN, SCREEN])
        w.point_obs(obs, MEET)
        self.assertNotIn("CreateScene", obs.names())
        self.assertNotIn("CreateInput", obs.names())
        self.assertNotIn("CreateSceneItem", obs.names())
        self.assertIn(("SetInputSettings", {"inputName": WIN, "overlay": True,
                                            "inputSettings": {"capture_window": "37748740\r\n\r\n"}}), obs.calls)
        self.assertEqual(obs.enabled(), {1: True, 2: False})
        self.assertEqual(obs.fitted(), [1])

    def test_no_window_leaves_the_old_window_setting_and_switches_to_the_screen(self):
        obs = FakeObs(scenes=[SCENE], inputs=[WIN, SCREEN], items=[WIN, SCREEN])
        w.point_obs(obs, None)
        self.assertNotIn("SetInputSettings", obs.names())
        self.assertEqual(obs.enabled(), {1: False, 2: True})
        self.assertEqual(obs.fitted(), [2])
        self.assertEqual(obs.names()[-1], "SetCurrentProgramScene")

    def test_a_deleted_item_is_put_back(self):
        obs = FakeObs(scenes=[SCENE], inputs=[WIN, SCREEN], items=[SCREEN])
        w.point_obs(obs, MEET)
        self.assertIn(("CreateSceneItem", {"sceneName": SCENE, "sourceName": WIN, "sceneItemEnabled": False}),
                      obs.calls)
        self.assertEqual(obs.enabled(), {11: True, 1: False})
        self.assertEqual(obs.fitted(), [11])

    def test_while_streaming_the_live_scene_is_left_alone(self):
        obs = FakeObs(scenes=["Scene"], streaming=True)
        self.assertFalse(w.point_obs(obs, MEET))
        self.assertLessEqual(set(obs.names()), {"GetStreamStatus", "GetVirtualCamStatus"})  # only looked

    def test_with_the_virtual_camera_on_the_live_scene_is_left_alone(self):
        obs = FakeObs(scenes=["Scene"], vcam=True)
        self.assertFalse(w.point_obs(obs, None))
        self.assertLessEqual(set(obs.names()), {"GetStreamStatus", "GetVirtualCamStatus"})  # only looked

    def test_an_obs_without_a_virtual_camera_is_framed(self):
        obs = FakeObs(scenes=["Scene"], vcam=None)
        self.assertTrue(w.point_obs(obs, MEET))
        self.assertEqual(obs.names()[-1], "SetCurrentProgramScene")

    def test_requests_and_fields_exist_in_obs_websocket(self):
        # Against protocol.json of the obs-studio source OBS is built from.
        calls = []
        for obs in [FakeObs(), FakeObs([SCENE], [WIN, SCREEN], [WIN, SCREEN]), FakeObs([SCENE], [WIN, SCREEN]),
                    FakeObs(streaming=True), FakeObs(vcam=True)]:
            for window in (MEET, None):
                w.point_obs(obs, window)
            calls += obs.calls
        self.assertGreaterEqual({r for r, _ in calls}, {"CreateInput", "CreateSceneItem", "SetInputSettings"})
        for request, data in calls:
            with self.subTest(request=request):
                self.assertIn(request, PROTOCOL)
                self.assertLessEqual(set(data or {}), PROTOCOL[request])


ENV = {"OBS_WEBSOCKET_URL": "obsws://localhost:4457/pw%41$&'()*+,;=:@-x"}


class Run(unittest.TestCase):
    def run_main(self, find, obs, env=ENV):
        connected = []

        def connect(host, port, password):
            connected.append((host, port, password))
            return obs

        out, err = io.StringIO(), io.StringIO()
        with redirect_stdout(out), redirect_stderr(err):
            rc = w.run(env, find, connect)
        return rc, out.getvalue(), err.getvalue(), connected

    def test_window_found(self):
        obs = FakeObs()
        rc, out, err, connected = self.run_main(lambda: MEET, obs)
        self.assertEqual((rc, err), (0, ""))
        self.assertEqual(out.count("\n"), 1)
        self.assertIn("meeting window", out)
        self.assertEqual(obs.names()[-2:], ["SetCurrentProgramScene", "disconnect"])

    def test_password_is_the_raw_url_path(self):
        _, _, _, connected = self.run_main(lambda: MEET, FakeObs())
        self.assertEqual(connected, [("localhost", 4457, "pw%41$&'()*+,;=:@-x")])

    def test_empty_password_is_no_auth(self):
        _, _, _, connected = self.run_main(lambda: MEET, FakeObs(), {"OBS_WEBSOCKET_URL": "obsws://localhost:4455/"})
        self.assertEqual(connected, [("localhost", 4455, "")])

    def test_no_window_still_sets_up_obs_with_the_screen(self):
        obs = FakeObs()
        rc, out, err, _ = self.run_main(lambda: None, obs)
        self.assertEqual((rc, err), (0, ""))
        self.assertEqual(out.count("\n"), 1)
        self.assertIn("whole screen", out)
        self.assertEqual(obs.fitted(), [12])

    def test_x_unreachable_uses_the_screen(self):
        def no_x():
            raise DisplayError(":9")

        obs = FakeObs()
        rc, out, err, _ = self.run_main(no_x, obs)
        self.assertEqual((rc, err), (0, ""))
        self.assertIn("whole screen", out)
        self.assertEqual(obs.fitted(), [12])

    def test_any_failure_of_the_window_search_uses_the_screen(self):
        def x_lost():
            raise ConnectionClosedError(":0")

        def x_error():
            raise RuntimeError("BadWindow on the root")

        for find in (x_lost, x_error):
            with self.subTest(find=find.__name__):
                obs = FakeObs()
                rc, out, err, _ = self.run_main(find, obs)
                self.assertEqual((rc, err), (0, ""))
                self.assertIn("whole screen", out)
                self.assertEqual(obs.fitted(), [12])

    def test_streaming_obs_records_what_it_shows(self):
        obs = FakeObs(streaming=True)
        rc, out, err, _ = self.run_main(lambda: MEET, obs)
        self.assertEqual((rc, err), (0, ""))
        self.assertEqual(out.count("\n"), 1)
        self.assertIn("records what it shows", out)
        self.assertNotIn("SetCurrentProgramScene", obs.names())

    def test_obs_error_exits_nonzero_with_one_line(self):
        rc, out, err, _ = self.run_main(lambda: MEET, FakeObs(fail="CreateInput"))
        self.assertEqual(rc, 1)
        self.assertEqual(out, "")
        self.assertEqual(err.count("\n"), 1)
        self.assertIn("CreateInput", err)

    def test_obs_unreachable_exits_nonzero(self):
        def refuse(host, port, password):
            raise ConnectionRefusedError(111, "Connection refused")

        err = io.StringIO()
        with redirect_stdout(io.StringIO()), redirect_stderr(err):
            rc = w.run(ENV, lambda: MEET, refuse)
        self.assertEqual(rc, 1)
        self.assertIn("Connection refused", err.getvalue())


class XServer(unittest.TestCase):
    """Against the X server in DISPLAY (xvfb-run). It has no window manager,
    so the test sets the root's _NET_CLIENT_LIST itself, as one would."""

    # One connection for the class: the X server resets when its last client
    # disconnects, refusing whoever connects meanwhile, and requests on one
    # connection are handled in order, so each test's cleanup lands before
    # the next test reads.
    @classmethod
    def setUpClass(cls):
        cls.d = display.Display()
        cls.root = cls.d.screen().root

    @classmethod
    def tearDownClass(cls):
        cls.d.close()

    def setUp(self):
        self.made = []

    def tearDown(self):
        for win in self.made:
            win.destroy()
        self.root.delete_property(self.d.intern_atom("_NET_CLIENT_LIST"))
        self.d.sync()

    def window(self, title=None, wm_name=None, wm_class=None):
        win = self.root.create_window(0, 0, 100, 100, 0, X.CopyFromParent)
        if title is not None:
            win.change_property(self.d.intern_atom("_NET_WM_NAME"), self.d.intern_atom("UTF8_STRING"), 8,
                                title.encode())
        if wm_name is not None:
            win.change_property(Xatom.WM_NAME, Xatom.STRING, 8, wm_name.encode("latin-1"))
        if wm_class is not None:
            win.set_wm_class(*wm_class)
        self.made.append(win)
        return win

    def client_list(self, ids, kind=Xatom.WINDOW):
        self.root.change_property(self.d.intern_atom("_NET_CLIENT_LIST"), kind, 32, ids)
        self.d.sync()

    def test_finds_the_meet_window_with_its_exact_title(self):
        title = 'Meet – abc-defg-hij "Q4" back\\slash\r\nend — Firefox'
        other = self.window("Inbox - Mail", wm_class=CHROME)
        meet = self.window(title, wm_class=("firefox", "firefox"))
        self.client_list([other.id, meet.id])
        self.assertEqual(w.meeting_window(self.d), Window(meet.id, title, ("firefox", "firefox")))

    def test_client_list_of_any_type(self):
        # xprop -set writes CARDINAL; window managers write WINDOW.
        meet = self.window("Google Meet", wm_class=CHROME)
        self.client_list([meet.id], Xatom.CARDINAL)
        self.assertEqual(w.meeting_window(self.d).id, meet.id)

    def test_wm_name_when_no_net_wm_name(self):
        zoom = self.window(wm_name="Zoom Meeting", wm_class=ZOOM)
        self.client_list([zoom.id])
        self.assertEqual(w.meeting_window(self.d), Window(zoom.id, "Zoom Meeting", ZOOM))

    def test_a_window_gone_from_the_list_is_skipped(self):
        meet = self.window("Google Meet", wm_class=CHROME)
        gone = self.window("Meet - abc-defg-hij", wm_class=CHROME)
        gone_id = gone.id
        gone.destroy()
        self.made.remove(gone)
        self.client_list([gone_id, meet.id])
        self.assertEqual(w.meeting_window(self.d).id, meet.id)

    def test_no_client_list_is_no_window(self):
        self.window("Google Meet", wm_class=CHROME)
        self.d.sync()
        self.assertIsNone(w.meeting_window(self.d))

    def test_no_meeting_window(self):
        a = self.window("Zoom Workplace", wm_class=ZOOM)
        b = self.window(wm_class=CHROME)
        self.client_list([a.id, b.id])
        self.assertIsNone(w.meeting_window(self.d))


if __name__ == "__main__":
    unittest.main(verbosity=2)
