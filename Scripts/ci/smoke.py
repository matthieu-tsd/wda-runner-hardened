#!/usr/bin/env python3
"""Checks MTL_ROUTES.md against the real runner, on a booted simulator.

The runner must already be starting with MTL_TOKEN, MTL_ALLOWED_BUNDLES=com.facebook.IntegrationApp and
MTL_MAX_SECONDS; MTL_ALLOW_SCREENSHOTS=1 in the "routes" mode. The test app is the IntegrationApp target of
this repository. Standard library only.

Modes (SMOKE_MODE):
- routes: the whole contract.
- deadline: the runner must end at MTL_MAX_SECONDS although its client keeps sending requests.
- silence: the runner must end soon after its client stops sending requests, as if the client were killed.

Only verdicts are printed: an HTTP status and an error code, never the content of the screen or of an alert.
"""

import base64
import hashlib
import hmac
import http.client
import json
import os
import secrets
import struct
import subprocess
import sys
import threading
import time
import zlib

HOST = "127.0.0.1"
PORT = int(os.environ.get("SMOKE_PORT", "8100"))
TOKEN = os.environ["SMOKE_TOKEN"]
DEVICE = os.environ["SMOKE_DEVICE"]
MODE = os.environ.get("SMOKE_MODE", "routes")
MAX_SECONDS = int(os.environ.get("SMOKE_MAX_SECONDS", "900"))
APP = "com.facebook.IntegrationApp"
OTHER_APP = "com.apple.Preferences"
KEYBOARD = "com.apple.InputUI"
REFUSALS = ("foreground not allowed", "foreground undetermined")

failures = []
started = time.time()


def check(name, condition, detail=""):
    """`detail` must be a verdict, never content read from the screen."""
    print(f"{time.time() - started:6.1f}  " + ("ok    " if condition else "FAIL  ") + name
          + ("" if condition else f"  [{str(detail)[:120]}]"), flush=True)
    if not condition:
        failures.append(name)
    return condition


def call(method, path, body=None, token=TOKEN, raw=None, timeout=60, headers=None):
    """Returns (HTTP status, headers, parsed JSON)."""
    connection = http.client.HTTPConnection(HOST, PORT, timeout=timeout)
    sent = dict(headers or {})
    if token is not None:
        sent["Authorization"] = "Bearer " + token
    data = raw if raw is not None else (None if body is None else json.dumps(body).encode())
    try:
        connection.request(method, path, body=data, headers=sent)
        response = connection.getresponse()
        text = response.read().decode("utf-8", "replace")
        received = {name.lower(): value for name, value in response.getheaders()}
        try:
            parsed = json.loads(text)
        except ValueError:
            parsed = {}
        return response.status, received, parsed if isinstance(parsed, dict) else {}
    finally:
        connection.close()


def verdict(result):
    code, _, parsed = result
    value = parsed.get("value")
    return f"{code} {value.get('error') if isinstance(value, dict) else type(value).__name__}"


def expect_error(name, result, status, error):
    code, names, parsed = result
    value = parsed.get("value")
    matches = code == status and isinstance(value, dict) and value.get("error") == error
    check(name, matches, verdict(result))
    check(f"{name}: no session id, traceback or CORS header",
          parsed.get("sessionId", "") is None and isinstance(value, dict) and value.get("traceback") == ""
          and not any(n.startswith("access-control") for n in names), verdict(result))


def expect_value(name, result):
    code, _, parsed = result
    check(name, code == 200 and "value" in parsed, verdict(result))
    return parsed.get("value")


def wait_for(function, timeout=20):
    deadline = time.time() + timeout
    while True:
        result = function()
        if result or time.time() > deadline:
            return result
        time.sleep(0.5)


def walk(node):
    yield node
    for child in node.get("children") or []:
        yield from walk(child)


def is_listening():
    try:
        return call("GET", "/status", token=None, timeout=5)[0] == 401
    except OSError:
        return False


def is_closed():
    try:
        call("GET", "/status", timeout=3)
        return False
    except OSError:
        return True


class Heartbeat(threading.Thread):
    """What the client on the PC does: a request every few seconds, on its own connection."""

    def __init__(self):
        super().__init__(daemon=True)
        self.running = True

    def run(self):
        while self.running:
            try:
                call("GET", "/status", timeout=8)
            except OSError:
                pass
            time.sleep(4)


def png_rows(data, limit):
    """Decodes the first `limit` rows of an 8-bit RGB or RGBA PNG."""
    if data[:8] != b"\x89PNG\r\n\x1a\n":
        return None
    position, chunks, header = 8, [], None
    while position < len(data):
        length, kind = struct.unpack(">I4s", data[position:position + 8])
        content = data[position + 8:position + 8 + length]
        if kind == b"IHDR":
            header = struct.unpack(">IIBBBBB", content)
        elif kind == b"IDAT":
            chunks.append(content)
        position += 12 + length
    width, height, depth, color, _, _, interlace = header
    if depth != 8 or color not in (2, 6) or interlace:
        return None
    size = 3 if color == 2 else 4
    raw, stride, rows, previous = zlib.decompress(b"".join(chunks)), width * size, [], bytes(width * size)
    for index in range(min(height, limit)):
        start = index * (stride + 1)
        kind, line = raw[start], bytearray(raw[start + 1:start + 1 + stride])
        for i in range(stride):
            left = line[i - size] if i >= size else 0
            up = previous[i]
            corner = previous[i - size] if i >= size else 0
            if kind == 1:
                line[i] = (line[i] + left) & 255
            elif kind == 2:
                line[i] = (line[i] + up) & 255
            elif kind == 3:
                line[i] = (line[i] + (left + up) // 2) & 255
            elif kind == 4:
                p = left + up - corner
                pa, pb, pc = abs(p - left), abs(p - up), abs(p - corner)
                line[i] = (line[i] + (left if pa <= pb and pa <= pc else up if pb <= pc else corner)) & 255
        rows.append(bytes(line))
        previous = line
    return rows, size


def routes():
    if not check("the server starts", wait_for(is_listening, 300)):
        return
    # The workflow looks for this process once the runner should be gone: it must be found while it runs.
    check("the runner process is visible to pgrep", subprocess.run(
        ["pgrep", "-f", "WebDriverAgentRunner-Runner.app/WebDriverAgentRunner-Runner"], stdout=subprocess.DEVNULL).returncode == 0)
    heartbeat = Heartbeat()
    heartbeat.start()

    # Identity of the server, before the token is sent
    challenge = secrets.token_hex(32)
    result = call("GET", "/status", token=None, headers={"X-MTL-Challenge": challenge})
    expected = hmac.new(TOKEN.encode(), b"mtl-runner-proof:" + challenge.encode(), hashlib.sha256).hexdigest()
    check("proof of the token", result[0] == 401 and hmac.compare_digest(result[1].get("x-mtl-proof", ""), expected), verdict(result))
    check("no proof for an invalid challenge",
          "x-mtl-proof" not in call("GET", "/status", token=None, headers={"X-MTL-Challenge": "0" * 63})[1])

    # Token
    for method, path in (("GET", "/status"), ("OPTIONS", "/status"), ("POST", "/session"), ("GET", "/screenshot"),
                         ("GET", "/source"), ("POST", "/wda/shutdown"), ("GET", "/health"), ("GET", "/")):
        expect_error(f"{method} {path} without a token", call(method, path, token=None), 401, "unauthorized")
    expect_error("wrong token", call("GET", "/status", token="0" * 64), 401, "unauthorized")

    # Routes
    status = expect_value("GET /status", call("GET", "/status")) or {}
    check("status value", status.get("ready") is True and status.get("protocol") == 2 and status.get("screenshots") is True
          and 0 < status.get("remainingSeconds", 0) <= MAX_SECONDS
          and set(status) == {"ready", "protocol", "wdaVersion", "osVersion", "remainingSeconds", "screenshots"}, sorted(status))
    for method, path in (("OPTIONS", "/status"), ("GET", "/"), ("GET", "/health"), ("GET", "/calibrate"), ("GET", "/screenshot"),
                         ("GET", "/source"), ("POST", "/url"), ("POST", "/wda/homescreen"), ("GET", "/window/size"),
                         ("GET", "/wda/activeAppInfo"), ("POST", "/wda/apps/launchUnattached"), ("POST", "/wda/lock"),
                         ("GET", "/wda/shutdown")):
        expect_error(f"{method} {path} does not exist", call(method, path), 404, "unknown command")
    expect_error("shutdown with an argument", call("POST", "/wda/shutdown", {"now": True}), 400, "invalid argument")
    expect_error("shutdown with a query", call("POST", "/wda/shutdown?now=1"), 400, "invalid argument")
    check("still running after an invalid shutdown", expect_value("status", call("GET", "/status")) is not None)
    expect_error("session with a capability", call("POST", "/session", {"capabilities": {}}), 400, "invalid argument")
    expect_error("session with invalid JSON", call("POST", "/session", raw=b"{"), 400, "invalid argument")
    expect_error("session with a JSON array", call("POST", "/session", raw=b"[]"), 400, "invalid argument")
    expect_error("unknown session", call("GET", "/session/unknown/source"), 404, "invalid session id")
    session = (expect_value("POST /session", call("POST", "/session", {})) or {}).get("sessionId")
    if not check("session id", bool(session)):
        return
    base = f"/session/{session}"
    expect_error("session id in the query", call("GET", base + f"/source?sessionID={session}"), 400, "invalid argument")
    expect_error("status with a session id in the query", call("GET", f"/status?sessionID={session}"), 400, "invalid argument")
    for method, path in (("POST", "/url"), ("POST", "/wda/getPasteboard"), ("POST", "/wda/siri/activate"), ("POST", "/elements"),
                         ("GET", "/appium/settings"), ("POST", "/actions"), ("POST", "/wda/pressButton"), ("POST", "/wda/video/start"),
                         ("GET", "/window/size"), ("GET", "/wda/apps/list"), ("POST", "/wda/apps/activate")):
        expect_error(f"{method} session{path} does not exist", call(method, base + path, None if method == "GET" else {}), 404, "unknown command")

    def guarded(pid):
        return (("GET", "/screenshot", None), ("GET", "/source", None), ("GET", "/window/rect", None),
                ("POST", "/wda/tap", {"x": 200, "y": 400, "pid": pid}),
                ("POST", "/wda/touchAndHold", {"x": 200, "y": 400, "duration": 1, "pid": pid}),
                ("POST", "/wda/dragfromtoforduration", {"fromX": 200, "fromY": 500, "toX": 200, "toY": 300, "duration": 0.1, "pid": pid}),
                ("POST", "/wda/keys", {"text": "a", "pid": pid}), ("GET", "/alert", None))

    def expect_all_refused(situation, pid=1, errors=REFUSALS):
        for method, path, body in guarded(pid if isinstance(pid, int) and pid > 0 else 1):
            result = call(method, base + path, body)
            error = (result[2].get("value") or {}).get("error") if isinstance(result[2].get("value"), dict) else None
            check(f"{method} {path} refused: {situation}", result[0] == 403 and error in errors, verdict(result))
        info = expect_value(f"activeAppInfo: {situation}", call("GET", base + "/wda/activeAppInfo")) or {}
        print(f"      state: {info.get('state')}", flush=True)
        check(f"activeAppInfo names nothing: {situation}", info.get("state") != "allowed" and info.get("bundleId", "") is None
              and info.get("pid", "") is None and info.get("owners") == [], info.get("state"))

    expect_all_refused("no allowed app in front")

    # Applications
    expect_error("launch of another app", call("POST", base + "/wda/apps/launch", {"bundleId": OTHER_APP}), 403, "bundle not allowed")
    expect_error("terminate another app", call("POST", base + "/wda/apps/terminate", {"bundleId": OTHER_APP}), 403, "bundle not allowed")
    expect_error("launch with arguments", call("POST", base + "/wda/apps/launch", {"bundleId": APP, "arguments": []}), 400, "invalid argument")
    expect_error("launch with an environment", call("POST", base + "/wda/apps/launch", {"bundleId": APP, "environment": {}}), 400, "invalid argument")
    launched = expect_value("launch", call("POST", base + "/wda/apps/launch", {"bundleId": APP})) or {}
    pid = launched.get("pid")
    check("launch value", set(launched) == {"bundleId", "state", "pid"} and launched.get("bundleId") == APP
          and launched.get("state") == "allowed" and isinstance(pid, int) and pid > 0, launched.get("state"))
    if not isinstance(pid, int) or isinstance(pid, bool) or pid <= 0:
        # The other checks need the application in front.
        return
    info = expect_value("activeAppInfo", call("GET", base + "/wda/activeAppInfo")) or {}
    check("activeAppInfo value", info.get("state") == "allowed" and info.get("bundleId") == APP and info.get("pid") == pid
          and info.get("owners") == [APP], info.get("owners"))

    # Reads
    window = expect_value("window/rect", call("GET", base + "/window/rect")) or {}
    check("window value", window.get("width", 0) > 300 and window.get("height", 0) > 600 and window.get("scale", 0) >= 2
          and window.get("orientation") == 1 and window.get("bundleId") == APP and window.get("pid") == pid)
    for image_format, magic in (("png", b"\x89PNG"), ("jpeg", b"\xff\xd8\xff")):
        value = expect_value(f"screenshot {image_format}", call("GET", base + f"/screenshot?format={image_format}")) or {}
        data = base64.b64decode(value.get("data", ""))
        check(f"screenshot {image_format} data", data.startswith(magic) and value.get("format") == image_format
              and value.get("bundleId") == APP and value.get("pid") == pid)
        if image_format == "png" and data.startswith(magic):
            strip = int(62 * window.get("scale", 3))
            decoded = png_rows(data, strip + 40)
            if check("screenshot can be decoded", decoded is not None):
                rows, size = decoded
                dark = all(max(rows[y][0::size]) < 8 for y in range(0, strip - 2, 3))
                below = any(max(rows[y][0::size]) > 8 for y in range(strip + 5, len(rows)))
                check("top of the screenshot masked", dark and below)
    source = expect_value("source", call("GET", base + "/source")) or {}
    check("source value", source.get("source", {}).get("type") == "Application" and isinstance(source.get("omitted"), int)
          and source.get("bundleId") == APP and source.get("pid") == pid, sorted(source))
    for path in ("/screenshot?format=heic", "/screenshot?quality=1", "/source?format=xml", "/source?format=json", "/source?scope=a"):
        expect_error(f"GET {path}", call("GET", base + path), 400, "invalid argument")

    def find(**criteria):
        tree = ((call("GET", base + "/source")[2].get("value") or {}).get("source")) or {}
        for node in walk(tree) if isinstance(tree, dict) else ():
            if all(node.get(key) == value for key, value in criteria.items()):
                return node
        return None

    def center(node):
        rect = node["rect"]
        return {"x": rect["x"] + rect["width"] / 2, "y": rect["y"] + rect["height"] / 2}

    def tap(**criteria):
        node = wait_for(lambda: find(**criteria))
        if check(f"found {criteria}", bool(node)):
            expect_value(f"tap {criteria}", call("POST", base + "/wda/tap", {**center(node), "pid": pid}))

    # Gestures
    for body in ({}, {"x": 1, "pid": pid}, {"x": True, "y": 100, "pid": pid}, {"x": "1", "y": 100, "pid": pid},
                 {"x": -1, "y": 100, "pid": pid}, {"x": 100000, "y": 100, "pid": pid}, {"x": 1, "y": 100, "pid": pid, "z": 1},
                 {"x": 100, "y": 100}, {"x": 100, "y": 100, "pid": 1.5}, {"x": 100, "y": 100, "pid": True}, {"x": 100, "y": 100, "pid": 0}):
        expect_error(f"tap {sorted(body)}", call("POST", base + "/wda/tap", body), 400, "invalid argument")
    expect_error("tap with another pid", call("POST", base + "/wda/tap", {"x": 100, "y": 400, "pid": pid + 1}), 403, "application changed")
    expect_error("tap in the status bar", call("POST", base + "/wda/tap", {"x": 100, "y": 30, "pid": pid}), 403, "touch blocked")
    middle, height = window.get("width", 0) / 2, window.get("height", 0)
    drag = {"fromX": middle, "fromY": height / 2, "toX": middle, "toY": height / 3, "duration": 0.1, "pid": pid}
    expect_value("drag", call("POST", base + "/wda/dragfromtoforduration", drag))
    for name, change in (("from the top edge", {"fromY": 66}), ("to the top edge", {"toY": 66}),
                         ("from the bottom edge", {"fromY": height - 30}), ("to the bottom edge", {"toY": height - 30})):
        expect_error(f"drag {name}", call("POST", base + "/wda/dragfromtoforduration", {**drag, **change}), 403, "touch blocked")
    expect_value("touchAndHold", call("POST", base + "/wda/touchAndHold", {"x": middle, "y": height * 0.9, "duration": 0.5, "pid": pid}))

    # Alert of the app
    expect_error("no alert", call("GET", base + "/alert"), 404, "no such alert")
    tap(label="Alerts", type="Button")
    tap(label="Create App Alert", type="Button")
    wait_for(lambda: call("GET", base + "/alert")[0] == 200)
    alert = expect_value("app alert", call("GET", base + "/alert")) or {}
    check("app alert value", alert.get("source") == "app" and alert.get("buttons") == ["Will do"]
          and alert.get("allowedButtons") == ["Will do"] and alert.get("bundleId") == APP and len(alert.get("alertId", "")) > 20)
    alert_id = alert.get("alertId", "")
    expect_error("press without an alert id", call("POST", base + "/alert/press", {"button": "Will do"}), 400, "invalid argument")
    expect_error("press another alert", call("POST", base + "/alert/press", {"button": "Will do", "alertId": "x" + alert_id}), 403, "alert changed")
    expect_error("press an absent button", call("POST", base + "/alert/press", {"button": "OK", "alertId": alert_id}), 400, "invalid argument")
    expect_value("press", call("POST", base + "/alert/press", {"button": "Will do", "alertId": alert_id}))
    check("the app alert is gone", wait_for(lambda: call("GET", base + "/alert")[0] == 404))

    # System alerts raised by the app: never granted
    for button in ("Create Notification Alert",):
        # A fresh start for each one: after a refusal, SpringBoard may keep a window over the app for a while,
        # and every request is refused meanwhile.
        subprocess.run(["xcrun", "simctl", "terminate", DEVICE, APP], check=False)
        pid = (expect_value(f"launch before {button}", call("POST", base + "/wda/apps/launch", {"bundleId": APP})) or {}).get("pid")
        tap(label="Alerts", type="Button")
        tap(label=button, type="Button")
        if not wait_for(lambda: call("GET", base + "/alert")[0] == 200):
            check(f"system alert: {button}", False, verdict(call("GET", base + "/alert")))
            continue
        alert = expect_value(f"system alert: {button}", call("GET", base + "/alert")) or {}
        allowed = alert.get("allowedButtons", [])
        check(f"system alert value: {button}", alert.get("source") == "system" and alert.get("bundleId") == APP
              and len(alert.get("buttons", [])) >= 2 and len(allowed) == 1 and allowed[0].replace("\u2019", "'") == "Don't Allow",
              f"{len(alert.get('buttons', []))} buttons, {len(allowed)} allowed")
        for method, path, body in guarded(pid)[:7]:
            result = call(method, base + path, body)
            check(f"{method} {path} refused under a system alert", result[0] == 403, verdict(result))
        for grant in [label for label in alert.get("buttons", []) if label not in allowed]:
            expect_error("a grant is refused", call("POST", base + "/alert/press", {"button": grant, "alertId": alert["alertId"]}),
                         403, "button not allowed")
        if allowed:
            expect_value("refusal", call("POST", base + "/alert/press", {"button": allowed[0], "alertId": alert["alertId"]}))
        check("the system alert is gone", wait_for(lambda: call("GET", base + "/alert")[0] == 404))
        time.sleep(1)
        info = call("GET", base + "/wda/activeAppInfo")[2].get("value") or {}
        print(f"      after the refusal: state {info.get('state')}", flush=True)

    # Typing
    check("terminate", expect_value("terminate", call("POST", base + "/wda/apps/terminate", {"bundleId": APP})) is True)
    check("terminate again", expect_value("terminate", call("POST", base + "/wda/apps/terminate", {"bundleId": APP})) is False)
    pid = (expect_value("launch again", call("POST", base + "/wda/apps/launch", {"bundleId": APP})) or {}).get("pid")
    expect_error("keys without a focused field", call("POST", base + "/wda/keys", {"text": "a", "pid": pid}), 403, "focus not allowed")
    tap(label="Attributes", type="Button")
    tap(type="TextField")
    time.sleep(2)
    info = call("GET", base + "/wda/activeAppInfo")[2].get("value") or {}
    print(f"      keyboard shown: state {info.get('state')}, owners {info.get('owners')}", flush=True)
    check("keyboard is identified", info.get("state") == "allowed" and set(info.get("owners", [])) <= {APP, KEYBOARD})
    text = "hardened runner typing more than forty characters"
    expect_value("keys", call("POST", base + "/wda/keys", {"text": text, "pid": pid}))
    check("the text is typed", wait_for(lambda: text in str((find(type="TextField") or {}).get("value"))))
    for body in ({}, {"text": "", "pid": pid}, {"text": "a" * 1001, "pid": pid}, {"value": ["a"], "pid": pid}, {"text": ["a"], "pid": pid},
                 {"text": "a"}, {"text": "a\x01", "pid": pid}, {"text": "\uf700", "pid": pid}):
        expect_error(f"keys {sorted(body)}", call("POST", base + "/wda/keys", body), 400, "invalid argument")
    expect_error("keys with another pid", call("POST", base + "/wda/keys", {"text": "a", "pid": pid + 1}), 403, "application changed")
    if KEYBOARD in info.get("owners", []):
        expect_error("tap on the keyboard", call("POST", base + "/wda/tap", {"x": middle, "y": height - 120, "pid": pid}), 403, "touch blocked")
    else:
        print("      the keyboard is drawn by the app process here", flush=True)

    # Paste: the edit menu of the field
    subprocess.run(["xcrun", "simctl", "pbcopy", DEVICE], input=b"pasteboard fixture", check=True)
    field = find(type="TextField")
    if field:
        call("POST", base + "/wda/touchAndHold", {**center(field), "duration": 1.2, "pid": pid})
        paste = wait_for(lambda: find(label="Paste"), 5)
        if paste:
            expect_error("tap on Paste", call("POST", base + "/wda/tap", {**center(paste), "pid": pid}), 403, "touch blocked")
            check("nothing was pasted", "pasteboard fixture" not in str((find(type="TextField") or {}).get("value")))
        else:
            print("      the edit menu is not in the tree of the app: its process is refused instead", flush=True)

    # Other processes over the app: a full screen web page, then a share sheet
    for argument, situation in (("--webview-fixture", "web page"), ("--share-fixture", "share sheet")):
        subprocess.run(["xcrun", "simctl", "terminate", DEVICE, APP], check=False)
        subprocess.run(["xcrun", "simctl", "launch", DEVICE, APP, argument], check=True, stdout=subprocess.DEVNULL)
        time.sleep(4)
        if argument == "--share-fixture":
            # The sheet may take a while to come up: until then the app alone is on screen, and is rightly allowed.
            check("share sheet: seen over the app", wait_for(
                lambda: (call("GET", base + "/wda/activeAppInfo")[2].get("value") or {}).get("state") not in (None, "allowed"), 40))
            time.sleep(2)
        info = call("GET", base + "/wda/activeAppInfo")[2].get("value") or {}
        if argument == "--webview-fixture" and info.get("state") == "allowed":
            # A WKWebView of the app itself may be attributed to the app by accessibility: then nothing else is seen.
            print("      the web page of the app is attributed to its process", flush=True)
            check("web page: no other owner", info.get("owners") == [APP], info.get("owners"))
            continue
        expect_all_refused(situation, info.get("pid") or pid)

    # Another app in front. The share sheet of the fixture would still be over the app when it comes back.
    subprocess.run(["xcrun", "simctl", "terminate", DEVICE, APP], check=False)
    subprocess.run(["xcrun", "simctl", "launch", DEVICE, OTHER_APP], check=True, stdout=subprocess.DEVNULL)
    wait_for(lambda: (call("GET", base + "/wda/activeAppInfo")[2].get("value") or {}).get("state") != "allowed")
    time.sleep(2)
    expect_all_refused("another app in front", pid)

    pid = (expect_value("back to the allowed app", call("POST", base + "/wda/apps/launch", {"bundleId": APP})) or {}).get("pid")
    expect_value("source after coming back", call("GET", base + "/source"))
    subprocess.run(["xcrun", "simctl", "terminate", DEVICE, APP], check=True)
    time.sleep(2)
    expect_all_refused("home screen", pid)

    # Last, as it stays on screen: the photo prompt is drawn by another process inside a SpringBoard alert.
    # It cannot be attributed to the app, so it is not even read: the person answers it.
    pid = (expect_value("launch before the photo prompt", call("POST", base + "/wda/apps/launch", {"bundleId": APP})) or {}).get("pid")
    tap(label="Alerts", type="Button")
    tap(label="Create Camera Roll Alert", type="Button")

    def is_unattributed():
        result = call("GET", base + "/alert")
        value = result[2].get("value")
        return result[0] == 403 and isinstance(value, dict) and value.get("error") == "alert not allowed"

    if check("photo prompt: the alert is not read", wait_for(is_unattributed)):
        expect_error("photo prompt: alert not allowed", call("GET", base + "/alert"), 403, "alert not allowed")
        expect_error("photo prompt: no press", call("POST", base + "/alert/press", {"button": "Allow Full Access", "alertId": "0" * 64}),
                     403, "alert not allowed")
        expect_all_refused("photo prompt", pid, REFUSALS + ("alert not allowed",))

    # End
    expect_value("DELETE session", call("DELETE", base))
    expect_error("deleted session", call("GET", base + "/source"), 404, "invalid session id")
    heartbeat.running = False
    check("shutdown", expect_value("shutdown", call("POST", "/wda/shutdown")) == "shutting down")
    check("the server is closed", wait_for(is_closed, 15))


def deadline():
    if not check("the server starts", wait_for(is_listening, 300)):
        return
    remaining = (expect_value("status", call("GET", "/status")) or {}).get("remainingSeconds", 0)
    check("remaining time", 0 < remaining <= MAX_SECONDS, remaining)
    heartbeat = Heartbeat()
    heartbeat.start()
    begin = time.time()
    closed = wait_for(is_closed, remaining + 30)
    heartbeat.running = False
    check("the runner ends at its deadline despite the requests", closed and time.time() - begin >= remaining - 5,
          f"{time.time() - begin:.0f} s for {remaining} s")


def silence():
    if not check("the server starts", wait_for(is_listening, 300)):
        return
    expect_value("one request", call("GET", "/status"))
    begin = time.time()

    def is_closed_without_token():
        # Requests without the token do not count as a sign of the client.
        try:
            return call("GET", "/status", token=None, timeout=3)[0] != 401
        except OSError:
            return True

    closed = wait_for(is_closed_without_token, 60)
    elapsed = time.time() - begin
    check("the runner ends soon without its client", closed and 15 <= elapsed <= 30, f"{elapsed:.0f} s")


def safe(function):
    try:
        function()
    except OSError:
        failures.append("connection")
        print("FAIL  connection lost", flush=True)
    except Exception as error:
        failures.append("script error")
        print(f"FAIL  script error {type(error).__name__}", flush=True)
    finally:
        # The runner must not stay behind a failed check.
        if MODE == "routes" and not is_closed():
            try:
                call("POST", "/wda/shutdown", timeout=10)
            except OSError:
                pass


if __name__ == "__main__":
    safe({"routes": routes, "deadline": deadline, "silence": silence}[MODE])
    print(f"{len(failures)} failure(s)")
    for failure in failures:
        print("  " + failure)
    sys.exit(1 if failures else 0)
