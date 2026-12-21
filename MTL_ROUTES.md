# Runner HTTP contract (protocol 2)

This fork of [appium/WebDriverAgent](https://github.com/appium/WebDriverAgent) v16.15.3 lets a developer test
**their own apps on their own iPhone**. It keeps only the routes below. Everything else, including every other
WebDriverAgent route, the MJPEG stream, the pasteboard, Siri, URL opening, settings and element lookups, is removed
from the iOS build. Only the iOS targets are supported.

Design rule: what the runner cannot prove safe is refused, even at the cost of a feature. This file is the reference
for clients.

## Launch environment

| Variable | Rule |
|---|---|
| `MTL_TOKEN` | Required. Exactly 64 hexadecimal characters. Use a new random value for each launch. |
| `MTL_ALLOWED_BUNDLES` | Required. Bundle ids separated by a comma, without spaces, exact and case-sensitive. No wildcard. `com.apple.*` is refused. One invalid entry invalidates the whole list. |
| `MTL_MAX_SECONDS` | Required. Absolute lifetime of the runner, 60 to 7200, digits only, no leading zero. |
| `MTL_ALLOW_SCREENSHOTS` | Optional. `1` enables `GET …/screenshot`; `0` or absent disables it. Any other value: the server does not start. |
| `USE_PORT` | Optional, default `8100`. There is no fallback to another port. |

If a required variable is missing or invalid, the server does not start and the runner ends. `USE_IP` is ignored: the
listener is bound to `127.0.0.1` in code. The token is removed from the process environment once read and is never
logged by the runner. Once the server listens, the runner logs `MTL server ready`.

## Lifetime and stop

The runner has its own clock, independent of the PC:

- It **exits** (`_exit`) when `MTL_MAX_SECONDS` have passed since it started.
- It **exits** after **20 seconds without an authenticated request** (heartbeat). A client sends `GET /status` every
  few seconds while it works; if the client is killed, the runner ends within about 20 seconds.
- `POST /wda/shutdown` is **irreversible**: from that moment every action route answers `403 runner stopping`, and the
  runner exits within 2 seconds.

Once stopping, expired or silent, the state never goes back to running. `GET /status` reports `ready: false` and the
remaining seconds.

## Requests

- HTTP/1.1, keep-alive supported. `Transfer-Encoding` is not supported: send `Content-Length`. At most 16 connections
  at once; the others are closed.
- Header `Authorization: Bearer <MTL_TOKEN>` on **every** request, keep-alive and pipelined ones included. The scheme
  is case-sensitive, with a single space. It is checked before the body is read and before routing.
- Bodies are JSON objects of at most 1 MiB (the limit cannot be raised). **Unknown keys are refused** (400), as are
  query parameters not listed here, a query parameter given twice, a query parameter named `sessionID` or named like a
  path parameter.
- Coordinates are in points, origin at the top left of the screen, **portrait only**.
- Handlers run one at a time, except `GET /status`, `DELETE /session/{id}` and the shutdown.

### Proving the runner's identity before sending the token

Another process could listen on the forwarded port. Before it sends the token, a client proves that the runner knows
it, without revealing it:

1. Send any request **without** `Authorization`, with header `X-MTL-Challenge: <64 lowercase hex characters>`, random.
2. The 401 answer carries `X-MTL-Proof: <hex HMAC-SHA256>`, keyed with the token's ASCII bytes, over
   `"mtl-runner-proof:" + challenge`.
3. The client checks it in constant time. If it is absent or wrong, it does not send the token.

A malformed or repeated challenge header gives 400.

## Responses

Success, always 200:

```json
{ "sessionId": "…or null", "value": … }
```

Error:

```json
{ "sessionId": null, "value": { "error": "<code>", "message": "<fixed text>", "traceback": "" } }
```

`message` is a fixed text. It never holds screen content, typed text, a bundle id or the token. Rely on `error`.
Clients must **fail closed**: an answer that does not match this file (unexpected status, envelope, key or type) ends
the session.

| HTTP | `error` | Meaning |
|---|---|---|
| 400 | `invalid argument` | Malformed HTTP or JSON, missing, unknown, repeated or out-of-range argument |
| 401 | `unauthorized` | Missing or wrong token. The connection is closed |
| 403 | `runner stopping` | The runner is stopping, expired or silent. Final |
| 403 | `foreground not allowed` | Something other than the allowed app is on screen or under one of the sampled points |
| 403 | `foreground undetermined` | An owner could not be identified. Treat it as a refusal |
| 403 | `orientation not supported` | The app in front is not in portrait or does not fill the screen |
| 403 | `application changed` | The process in front is not the `pid` given, or changed during a read |
| 403 | `touch blocked` | A point of the touch or of the drag path is not the app's, is in an edge zone, or is on a paste command |
| 403 | `focus not allowed` | No field of the app has the focus, or the focus changed while typing |
| 403 | `bundle not allowed` | The bundle id is not in `MTL_ALLOWED_BUNDLES` |
| 403 | `screenshots disabled` | The runner was started without `MTL_ALLOW_SCREENSHOTS=1` |
| 403 | `alert not allowed` | An alert is present but cannot be attributed without ambiguity. Nothing about it is returned |
| 403 | `alert changed` | The alert is not the one read with this `alertId` |
| 403 | `button not allowed` | The button grants something, or pastes: only a person may press it |
| 404 | `unknown command` | Route not in this list (`OPTIONS` included) |
| 404 | `invalid session id` | Unknown or ended session |
| 404 | `no such alert` | No alert |
| 500 | `unable to capture screen` / `unknown error` | Failure, without detail |

No CORS header is ever sent.

## Routes without a session

### `GET /status`
`value`: `{"ready": true, "protocol": 2, "wdaVersion": "16.15.3", "osVersion": "26.5", "remainingSeconds": 812,
"screenshots": false}`. Reads nothing from the screen. Counts as the heartbeat.

### `POST /session`
Body: `{}` or none. `value`: `{"sessionId": "<uuid>"}`. Ends the previous session, if any. Launches nothing.

### `POST /wda/shutdown`
Body: none or `{}`, no query. `value`: `"shutting down"`. Irreversible (see above). `GET` is refused.

## Routes with a session

All are prefixed with `/session/{sessionId}`. Answers of guarded routes carry `bundleId`, `pid` (the process of the
app in front) and `owners` (sorted bundle ids of every process found under the sampled points: the app, and
`com.apple.InputUI` when the keyboard is up). A client rejects an answer whose `owners` holds anything else.

### `DELETE /session/{sessionId}`
`value`: `null`. Does not close any app.

### `POST …/wda/apps/launch`
Body: `{"bundleId": "…"}`. Starts the app with no argument and no environment, or brings it to the front. Waits up to
10 seconds. `value`: `{"bundleId": "…", "state": "allowed" | "not portrait" | "not allowed" | "undetermined",
"pid": 123 | null}`. `pid` is set only when that app is in front; pass it to the action routes.

### `POST …/wda/apps/terminate`
Body: `{"bundleId": "…"}`. `value`: `true` if the app was running, else `false`.

### `GET …/wda/activeAppInfo`
`value`: `{"state": "allowed", "bundleId": "…", "pid": 123, "owners": […]}`, or `state` `not portrait`, `not allowed`,
`undetermined` with `bundleId` and `pid` null. The identity of an app outside the list is never returned.

### `GET …/window/rect` (guarded)
`value`: `{"x": 0, "y": 0, "width": 402, "height": 874, "scale": 3, "orientation": 1, …}`. Always portrait.

### `GET …/screenshot?format=png|jpeg` (guarded before and after, opt-in)
Refused unless `MTL_ALLOW_SCREENSHOTS=1`. The top 62 points (status bar, Dynamic Island, banners) are painted black.
`value`: `{"format": "png", "data": "<base64>", …}`.

### `GET …/source` (guarded before and after)
No query: JSON only. `value`: `{"source": {…}, "omitted": 0, …}`. The tree of the app in front, in WebDriverAgent's
format (`type`, `label`, `name`, `value`, `rect`, `isVisible`, `children`…). Subtrees owned by another process are
removed and counted in `omitted`.

### `POST …/wda/tap` (guarded, needs `pid`)
Body: `{"x": 100, "y": 200, "pid": 123}`. `value`: `null`. Sent as a raw 0.05 s touch at the exact point checked.

### `POST …/wda/touchAndHold` (guarded, needs `pid`)
Body: `{"x": 100, "y": 200, "duration": 1.0, "pid": 123}`. `duration` in seconds, 0.1 to 10.

### `POST …/wda/dragfromtoforduration` (guarded, needs `pid`)
Body: `{"fromX": 200, "fromY": 600, "toX": 200, "toY": 300, "duration": 0.1, "pid": 123}`. `duration` is the press
before moving, 0 to 5 s; the move runs at 500 points per second. The start, the end and a point every 20 points of
the path must all belong to the app. Start and end must lie between 72 points from the top and 44 points from the
bottom (system edge zones).

Points must lie inside the screen (400). A tap or hold less than 62 points from the top is `touch blocked`.

### `POST …/wda/keys` (guarded, needs `pid`)
Body: `{"text": "hello", "pid": 123}`, 1 to 1000 UTF-16 units. Control characters other than `\n` (Return), `\t` and
`\b` (Delete), private-use characters and lone surrogates give 400. Types into the focused field, which must belong
to the app; checked again every 40 characters, and the field must stay the same. On a 403 the beginning of the text
may have been typed.

### `GET …/alert`
`value`: `{"alertId": "<hex>", "source": "app" | "system", "text": "…", "buttons": […], "allowedButtons": […],
"bundleId": "…"}`.

- **App alert**: exactly one alert or action sheet, owned entirely by the allowed app in front, which stays the same
  during the read. `allowedButtons`: every button except paste and autofill commands.
- **System alert** (permission prompt): exactly one alert in SpringBoard, owned entirely by SpringBoard, while exactly
  one allowed app is in front in portrait, no other app is active (keyboard aside), and the first quoted name in the
  text is that app's display name. `allowedButtons`: **refusal labels only** ("Don’t Allow", "Ne pas autoriser",
  "Not Now", "Ask App Not to Track"… in six languages). An agent can never grant a permission.
- Anything else, including a second alert, an alert of another app, or a system alert without the app's name
  (low battery, "Trust This Computer", sign-in), is `alert not allowed`: a person handles it.

### `POST …/alert/press`
Body: `{"alertId": "…", "button": "<exact label>"}`. The alert is read again; its `alertId` must match (`alert
changed`), the label must appear exactly once (400) and be in `allowedButtons` (`button not allowed`). The centre of
the button must still belong to the alert's process. `value`: `null`.

## How the screen is checked

1. The device must be unlocked.
2. The front point (20 % of the width, below the status bar) and a grid of points across the whole screen (at most
   44 points apart, 6 points from the edges, below the status bar) are hit-tested at once; every answer must arrive.
   A grid point outside the rounded corners of the display (radius up to 62 points), where nothing is shown and no
   process answers, is moved inside along the diagonal of its corner.
3. Every point must belong to the app's process, except points on the keyboard, accepted only when their process is
   positively identified as `com.apple.InputUI`. Any unknown or unidentified process is a refusal.
4. The front process must be an active app of the allow list. SpringBoard (home screen, Control Center, app switcher,
   notifications, system alerts) is always refused. No other app may be active (SpringBoard, the runner and the
   keyboard aside).
5. The app must be in portrait and fill the screen. The size of the screen comes from the frame of SpringBoard, not from UIKit: the host app of the runner has no launch screen and UIKit gives it a letterboxed screen. A frame which does not look like a phone screen makes every check fail.
6. Actions name the `pid` they saw; the points touched are hit-tested again just before the event.

## Paste and the clipboard

The runner has no clipboard route. It refuses to touch, drag over or press an alert button labelled as a paste or
autofill command (`Paste`, `Coller`, `Pegar`, `Einsetzen`, `Incolla`, `Colar`, `Plakken`, `AutoFill`…), checked on the
element under the point and on every element of the app within 6 points. Limits: a paste command without an
accessibility label, or labelled in another language, is not recognised; and the agent can still paste with a long
press if iOS shows the menu without a label. Do not keep secrets in the clipboard while an agent runs.

## Known limits

- The check and the action are two steps. A notification or an app switch between them is possible; the window is
  a few milliseconds. Reads are checked again afterwards and discarded; a touch cannot be undone.
- Hit-testing samples points: an overlay smaller than the grid step, or one without accessibility, can be missed.
- Web content and system views hosted inside the app (photo picker, share sheet, Safari view) run in other processes:
  they are refused, including any point where they appear.
- After a permission prompt is refused, SpringBoard may keep a window over the app for a while (seen on the
  simulator): every request is refused meanwhile. Relaunching the app ends it.
- XCTest writes its own messages to the device log, which can include the label of a pressed alert button. The runner
  logs only fixed texts.
- The runner never logs the token, but the system can: on the simulator, the detailed log (`--info --debug`) holds the
  launch environment, token included. Use a new token for each launch.
- XCTest has no per-app sandbox. These checks are in the runner's code: they guard against mistakes and against
  anyone without the token, not against a modified runner or someone with a terminal on the PC.
- Tested on the iOS simulator in CI only. Behaviour on a real device is not proven.

## Settings of the phone

The runner never writes iOS settings. Upstream WebDriverAgent turned off keyboard autocorrection and prediction for the whole
phone at start and never restored them; that call and the setters behind it are now no-ops, and `Scripts/ci/no-device-settings.sh`
fails the build if a write comes back. Running a UI test still needs the iOS developer setting "Enable UI Automation", which the
person turns on once on the phone.
