#!/usr/bin/env python3
"""Checks MTL_ROUTES.md against the real runner, on a booted simulator.

The runner must already be starting with MTL_TOKEN and MTL_ALLOWED_BUNDLES=com.facebook.IntegrationApp.
The test app is the IntegrationApp target of this repository. Standard library only.
"""

import base64
import http.client
import json
import os
import subprocess
import sys
import time

HOST = "127.0.0.1"
PORT = int(os.environ.get("SMOKE_PORT", "8100"))
TOKEN = os.environ["SMOKE_TOKEN"]
DEVICE = os.environ["SMOKE_DEVICE"]
APP = "com.facebook.IntegrationApp"
OTHER_APP = "com.apple.Preferences"

failures = []
started = time.time()


def check(name, condition, detail=""):
    print(f"{time.time() - started:6.1f}  " + ("ok    " if condition else "FAIL  ") + name + ("" if condition else f"  {str(detail)[:400]}"), flush=True)
    if not condition:
        failures.append(name)
    return condition


def call(method, path, body=None, token=TOKEN, raw=None, timeout=60):
    """Returns (HTTP status, headers, parsed JSON, raw text)."""
    connection = http.client.HTTPConnection(HOST, PORT, timeout=timeout)
    headers = {}
    if token is not None:
        headers["Authorization"] = "Bearer " + token
    data = raw if raw is not None else (None if body is None else json.dumps(body).encode())
    try:
        connection.request(method, path, body=data, headers=headers)
        response = connection.getresponse()
        text = response.read().decode("utf-8", "replace")
        names = {name.lower() for name, _ in response.getheaders()}
        try:
            parsed = json.loads(text)
        except ValueError:
            parsed = {}
        return response.status, names, parsed, text
    finally:
        connection.close()


def expect_error(name, result, status, error):
    code, names, parsed, text = result
    value = parsed.get("value")
    matches = code == status and isinstance(value, dict) and value.get("error") == error
    check(name, matches, f"{code} {text}")
    check(f"{name}: no session id, traceback or CORS header",
          parsed.get("sessionId", "") is None and isinstance(value, dict) and value.get("traceback") == ""
          and not any(n.startswith("access-control") for n in names), f"{names} {text}")


def expect_value(name, result):
    code, _, parsed, text = result
    check(name, code == 200 and "value" in parsed, f"{code} {text}")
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


def main():
    def is_listening():
        try:
            return call("GET", "/status", token=None, timeout=5)[0] == 401
        except OSError:
            return False

    if not check("the server starts", wait_for(is_listening, 300)):
        return

    # Token
    for method, path in (("GET", "/status"), ("OPTIONS", "/status"), ("POST", "/session"), ("GET", "/screenshot"),
                         ("GET", "/source"), ("GET", "/wda/shutdown"), ("GET", "/health"), ("GET", "/")):
        expect_error(f"{method} {path} without a token", call(method, path, token=None), 401, "unauthorized")
    expect_error("wrong token", call("GET", "/status", token="0" * 64), 401, "unauthorized")

    # Routes
    status = expect_value("GET /status", call("GET", "/status")) or {}
    check("status value", status.get("ready") is True and status.get("protocol") == 1
          and set(status) == {"ready", "protocol", "wdaVersion", "osVersion"}, status)
    for method, path in (("OPTIONS", "/status"), ("GET", "/"), ("GET", "/health"), ("GET", "/calibrate"), ("GET", "/screenshot"),
                         ("GET", "/source"), ("POST", "/url"), ("POST", "/wda/homescreen"), ("GET", "/window/size"),
                         ("GET", "/wda/activeAppInfo"), ("POST", "/wda/apps/launchUnattached"), ("POST", "/wda/lock")):
        expect_error(f"{method} {path} does not exist", call(method, path), 404, "unknown command")
    expect_error("session with a capability", call("POST", "/session", {"capabilities": {}}), 400, "invalid argument")
    expect_error("session with invalid JSON", call("POST", "/session", raw=b"{"), 400, "invalid argument")
    expect_error("session with a JSON array", call("POST", "/session", raw=b"[]"), 400, "invalid argument")
    expect_error("unknown session", call("GET", "/session/unknown/source"), 404, "invalid session id")
    session = (expect_value("POST /session", call("POST", "/session", {})) or {}).get("sessionId")
    if not check("session id", bool(session)):
        return
    base = f"/session/{session}"
    for method, path in (("POST", "/url"), ("POST", "/wda/getPasteboard"), ("POST", "/wda/siri/activate"), ("POST", "/elements"),
                         ("GET", "/appium/settings"), ("POST", "/actions"), ("POST", "/wda/pressButton"), ("POST", "/wda/video/start"),
                         ("GET", "/window/size"), ("GET", "/wda/apps/list"), ("POST", "/wda/apps/activate")):
        expect_error(f"{method} session{path} does not exist", call(method, base + path, None if method == "GET" else {}), 404, "unknown command")

    guarded = (("GET", "/screenshot", None), ("GET", "/source", None), ("GET", "/window/rect", None),
               ("POST", "/wda/tap", {"x": 200, "y": 400}), ("POST", "/wda/touchAndHold", {"x": 200, "y": 400, "duration": 1}),
               ("POST", "/wda/dragfromtoforduration", {"fromX": 200, "fromY": 500, "toX": 200, "toY": 300, "duration": 0.1}),
               ("POST", "/wda/keys", {"text": "a"}), ("GET", "/alert", None), ("POST", "/alert/press", {"button": "OK"}))

    def expect_all_refused(situation):
        for method, path, body in guarded:
            result = call(method, base + path, body)
            error = (result[2].get("value") or {}).get("error") if isinstance(result[2].get("value"), dict) else None
            check(f"{method} {path} refused: {situation}",
                  result[0] == 403 and error in ("foreground not allowed", "foreground undetermined"), f"{result[0]} {result[3]}")
        info = expect_value(f"activeAppInfo: {situation}", call("GET", base + "/wda/activeAppInfo")) or {}
        print("      state:", info, flush=True)
        check(f"activeAppInfo names nothing: {situation}", info.get("state") != "allowed" and info.get("bundleId", "") is None, info)

    expect_all_refused("no allowed app in front")

    # Applications
    expect_error("launch of another app", call("POST", base + "/wda/apps/launch", {"bundleId": OTHER_APP}), 403, "bundle not allowed")
    expect_error("terminate another app", call("POST", base + "/wda/apps/terminate", {"bundleId": OTHER_APP}), 403, "bundle not allowed")
    expect_error("launch with arguments", call("POST", base + "/wda/apps/launch", {"bundleId": APP, "arguments": []}), 400, "invalid argument")
    expect_error("launch with an environment", call("POST", base + "/wda/apps/launch", {"bundleId": APP, "environment": {}}), 400, "invalid argument")
    launched = expect_value("launch", call("POST", base + "/wda/apps/launch", {"bundleId": APP}))
    check("launch state", launched == {"bundleId": APP, "state": "allowed"}, launched)
    info = expect_value("activeAppInfo", call("GET", base + "/wda/activeAppInfo"))
    check("activeAppInfo value", info == {"bundleId": APP, "state": "allowed"}, info)

    # Reads
    window = expect_value("window/rect", call("GET", base + "/window/rect")) or {}
    print("      window:", window, flush=True)
    check("window value", window.get("width", 0) > 300 and window.get("height", 0) > 600 and window.get("scale", 0) >= 2
          and window.get("orientation") == 1 and window.get("bundleId") == APP, window)
    for image_format, magic in (("png", b"\x89PNG"), ("jpeg", b"\xff\xd8\xff")):
        value = expect_value(f"screenshot {image_format}", call("GET", base + f"/screenshot?format={image_format}")) or {}
        check(f"screenshot {image_format} data", base64.b64decode(value.get("data", "")).startswith(magic)
              and value.get("format") == image_format and value.get("bundleId") == APP)
    xml = expect_value("source xml", call("GET", base + "/source?format=xml")) or {}
    check("source xml data", "XCUIElementTypeApplication" in str(xml.get("source")))
    for path in ("/screenshot?format=heic", "/screenshot?quality=1", "/source?format=description", "/source?scope=a"):
        expect_error(f"GET {path}", call("GET", base + path), 400, "invalid argument")

    def find(**criteria):
        tree = ((call("GET", base + "/source")[2].get("value") or {}).get("source")) or {}
        for node in walk(tree) if isinstance(tree, dict) else ():
            if all(node.get(key) == value for key, value in criteria.items()):
                return node
        return None

    def tap(**criteria):
        node = wait_for(lambda: find(**criteria))
        if not check(f"found {criteria}", bool(node)):
            return
        rect = node["rect"]
        body = {"x": rect["x"] + rect["width"] / 2, "y": rect["y"] + rect["height"] / 2}
        expect_value(f"tap {criteria}", call("POST", base + "/wda/tap", body))

    # Gestures
    for body in ({}, {"x": 1}, {"x": True, "y": 1}, {"x": "1", "y": 1}, {"x": -1, "y": 1}, {"x": 100000, "y": 1}, {"x": 1, "y": 1, "z": 1}):
        expect_error(f"tap {body}", call("POST", base + "/wda/tap", body), 400, "invalid argument")
    middle, height = window.get("width", 0) / 2, window.get("height", 0)
    drag = {"fromX": middle, "fromY": height / 2, "toX": middle, "toY": height / 3, "duration": 0.1}
    expect_value("drag", call("POST", base + "/wda/dragfromtoforduration", drag))
    expect_error("drag from the top edge", call("POST", base + "/wda/dragfromtoforduration", {**drag, "fromY": 5}), 403, "touch blocked")
    expect_error("drag from the bottom edge", call("POST", base + "/wda/dragfromtoforduration", {**drag, "fromY": height - 5}), 403, "touch blocked")
    expect_value("touchAndHold", call("POST", base + "/wda/touchAndHold", {"x": middle, "y": height * 0.9, "duration": 0.5}))

    # Alert of the app
    expect_error("no alert", call("GET", base + "/alert"), 404, "no such alert")
    tap(label="Alerts", type="Button")
    tap(label="Create App Alert", type="Button")
    wait_for(lambda: call("GET", base + "/alert")[0] == 200)
    alert = expect_value("app alert", call("GET", base + "/alert")) or {}
    print("      alert:", alert, flush=True)
    check("app alert value", alert.get("source") == "app" and "Magic" in alert.get("text", "") and alert.get("buttons") == ["Will do"]
          and alert.get("bundleId") == APP, alert)
    expect_error("press an absent button", call("POST", base + "/alert/press", {"button": "OK"}), 400, "invalid argument")
    expect_error("press with another text", call("POST", base + "/alert/press", {"button": "Will do", "expectedText": "x"}), 400, "invalid argument")
    expect_value("press", call("POST", base + "/alert/press", {"button": "Will do", "expectedText": alert.get("text")}))
    check("the app alert is gone", wait_for(lambda: call("GET", base + "/alert")[0] == 404))

    # System alert raised by the app
    tap(label="Create Notification Alert", type="Button")
    wait_for(lambda: call("GET", base + "/alert")[0] == 200)
    print("      state:", call("GET", base + "/wda/activeAppInfo")[2].get("value"), flush=True)
    alert = expect_value("system alert", call("GET", base + "/alert")) or {}
    print("      alert:", alert, flush=True)
    if check("system alert value", alert.get("source") == "system" and "IntegrationApp" in alert.get("text", "")
             and len(alert.get("buttons", [])) == 2 and alert.get("bundleId") == APP, alert):
        for method, path, body in guarded[:7]:
            expect_error(f"{method} {path} refused under a system alert", call(method, base + path, body), 403, "foreground not allowed")
        refuse = alert["buttons"][0]
        expect_error("press with another text", call("POST", base + "/alert/press", {"button": refuse, "expectedText": "x"}), 400, "invalid argument")
        expect_value("press", call("POST", base + "/alert/press", {"button": refuse, "expectedText": alert["text"]}))
        check("the system alert is gone", wait_for(lambda: call("GET", base + "/alert")[0] == 404))

    # Typing
    check("terminate", expect_value("terminate", call("POST", base + "/wda/apps/terminate", {"bundleId": APP})) is True)
    check("terminate again", expect_value("terminate", call("POST", base + "/wda/apps/terminate", {"bundleId": APP})) is False)
    expect_value("launch again", call("POST", base + "/wda/apps/launch", {"bundleId": APP}))
    tap(label="Attributes", type="Button")
    tap(type="TextField")
    time.sleep(2)
    text = "hardened runner typing more than forty characters"
    expect_value("keys", call("POST", base + "/wda/keys", {"text": text}))
    check("the text is typed", wait_for(lambda: any(text in str((find(type=kind) or {}).get("value")) for kind in ("TextField",))),
          find(type="TextField"))
    expect_value("screenshot with the keyboard", call("GET", base + "/screenshot"))
    for body in ({}, {"text": ""}, {"text": "a" * 1001}, {"value": ["a"]}, {"text": ["a"]}):
        expect_error(f"keys {str(body)[:40]}", call("POST", base + "/wda/keys", body), 400, "invalid argument")

    # Another app in front
    subprocess.run(["xcrun", "simctl", "launch", DEVICE, OTHER_APP], check=True)
    wait_for(lambda: (call("GET", base + "/wda/activeAppInfo")[2].get("value") or {}).get("state") != "allowed")
    time.sleep(2)
    expect_all_refused("another app in front")

    expect_value("back to the allowed app", call("POST", base + "/wda/apps/launch", {"bundleId": APP}))
    expect_value("screenshot after coming back", call("GET", base + "/screenshot"))
    subprocess.run(["xcrun", "simctl", "terminate", DEVICE, APP], check=True)
    time.sleep(2)
    expect_all_refused("home screen")

    # End
    expect_value("DELETE session", call("DELETE", base))
    expect_error("deleted session", call("GET", base + "/source"), 404, "invalid session id")
    check("shutdown", expect_value("shutdown", call("POST", "/wda/shutdown")) == "shutting down")

    def is_closed():
        try:
            call("GET", "/status", timeout=2)
            return False
        except OSError:
            return True

    check("the server is closed", wait_for(is_closed, 15))


if __name__ == "__main__":
    main()
    print(f"{len(failures)} failure(s)")
    for failure in failures:
        print("  " + failure)
    sys.exit(1 if failures else 0)
