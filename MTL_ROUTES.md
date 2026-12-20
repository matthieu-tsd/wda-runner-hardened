# Runner HTTP contract (protocol 1)

This fork of [appium/WebDriverAgent](https://github.com/appium/WebDriverAgent) v16.15.3 lets a developer test
**their own apps on their own iPhone**. It keeps only the routes below. Everything else, including every other
WebDriverAgent route, the MJPEG stream, the pasteboard, Siri, URL opening, settings and element lookups, is removed
from the iOS build. Only the iOS targets are supported.

This file is the reference for clients.

## Launch environment

| Variable | Rule |
|---|---|
| `MTL_TOKEN` | Required. Exactly 64 hexadecimal characters. Use a new random value for each session. |
| `MTL_ALLOWED_BUNDLES` | Required. Bundle ids separated by a comma, without spaces, exact and case-sensitive. No wildcard. `com.apple.*` is refused. One invalid entry invalidates the whole list. |
| `USE_PORT` | Optional, default `8100`. There is no fallback to another port. |

If the token or the list is missing or invalid, the server does not start and the runner ends. `USE_IP` is ignored:
the listener is bound to `127.0.0.1` in code. The token is removed from the process environment once read and is
never logged by the runner. Once the server listens, the runner logs `MTL server ready`.

The runner also ends by itself after **30 minutes without an authenticated request**. `GET /status` counts as one.

## Requests

- HTTP/1.1, keep-alive supported. `Transfer-Encoding` is not supported: send `Content-Length`.
- Header `Authorization: Bearer <MTL_TOKEN>` on **every** request, keep-alive and pipelined ones included. The scheme
  is case-sensitive, with a single space. It is checked before the body is read and before routing.
- Bodies are JSON objects of at most 1 MiB. **Unknown keys are refused** (400), as are query parameters not listed here.
- Coordinates are in points, origin at the top left of the app window, in its current orientation (see `window/rect`).
- Handlers run one at a time, except `GET /status`, `DELETE /session/{id}` and the shutdown.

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

| HTTP | `error` | Meaning | Connection |
|---|---|---|---|
| 400 | `invalid argument` | Malformed HTTP or JSON, missing, unknown or out-of-range argument | closed if the HTTP framing is invalid |
| 401 | `unauthorized` | Missing or wrong token | **closed** |
| 403 | `foreground not allowed` | Another app, the home screen, the lock screen or system UI is in front, or covers the app | kept |
| 403 | `foreground undetermined` | The app in front cannot be told. Treat it as a refusal. May be retried | kept |
| 403 | `touch blocked` | Something other than the app is at the touch point, or a swipe starts in a system edge zone | kept |
| 403 | `bundle not allowed` | The bundle id is not in `MTL_ALLOWED_BUNDLES` | kept |
| 403 | `alert not allowed` | A system alert is present but does not name the allowed app in use. Nothing about it is returned | kept |
| 404 | `unknown command` | Route not in this list (`OPTIONS` included) | kept |
| 404 | `invalid session id` | Unknown or ended session | kept |
| 404 | `no such alert` | No alert | kept |
| 500 | `unable to capture screen` | Screenshot failure | kept |
| 500 | `unknown error` or another WebDriver code | Other failure, without detail | kept |

No CORS header is ever sent.

## Routes without a session

### `GET /status`
`value`: `{"ready": true, "protocol": 1, "wdaVersion": "16.15.3", "osVersion": "26.5"}`. Reads nothing from the screen.

### `POST /session`
Body: `{}` or none. No capability is accepted. `value`: `{"sessionId": "<uuid>"}`. Ends the previous session, if any.
Launches nothing.

### `POST /wda/shutdown` (or `GET`)
`value`: `"shutting down"`. The server stops, then the runner ends. If it has not ended within 5 seconds, it exits.

## Routes with a session

All are prefixed with `/session/{sessionId}`. "Guarded" means: refused with 403 unless an allowed app is in front.

### `DELETE /session/{sessionId}`
`value`: `null`. Does not close any app.

### `POST …/wda/apps/launch`
Body: `{"bundleId": "…"}`. Starts the app, or brings it back to the front if it runs. `arguments` and `environment` are
refused. Waits up to 10 seconds for the app to be in front.
`value`: `{"bundleId": "…", "state": "allowed" | "not allowed" | "undetermined"}`. `state` describes what is in front
afterwards: a permission prompt raised at launch gives `not allowed` or `undetermined`; see the alert routes.

### `POST …/wda/apps/terminate`
Body: `{"bundleId": "…"}`. `value`: `true` if the app was running, else `false`.

### `GET …/wda/activeAppInfo`
`value`: `{"state": "allowed", "bundleId": "…"}`, or `{"state": "not allowed" | "undetermined", "bundleId": null}`.
The identity of an app outside the list is never returned.

### `GET …/window/rect` (guarded)
`value`: `{"x": 0, "y": 0, "width": 430, "height": 932, "scale": 3, "orientation": 1, "bundleId": "…"}`.
`orientation` is a `UIInterfaceOrientation` (1 portrait, 2 upside down, 3 and 4 landscape). Screenshot pixels are points
multiplied by `scale`.

### `GET …/screenshot?format=png|jpeg` (guarded before and after)
Default `png`. `value`: `{"format": "png", "data": "<base64>", "bundleId": "…"}`.

### `GET …/source?format=json|xml` (guarded before and after)
Default `json`. `value`: `{"format": "json", "source": <object or XML string>, "bundleId": "…"}`. Only the tree of the
app in front, in WebDriverAgent's usual format (`type`, `label`, `name`, `value`, `rect`, `isVisible`, `children`…).

### `POST …/wda/tap` (guarded)
Body: `{"x": 100, "y": 200}`. `value`: `null`.

### `POST …/wda/touchAndHold` (guarded)
Body: `{"x": 100, "y": 200, "duration": 1.0}`. `duration` in seconds, 0.1 to 10. `value`: `null`.

### `POST …/wda/dragfromtoforduration` (guarded)
Body: `{"fromX": 200, "fromY": 600, "toX": 200, "toY": 200, "duration": 0.1}`. `duration` is the press before moving, in
seconds, 0 to 5. `value`: `null`. A start point less than 30 points from the top or 20 points from the bottom of the
window is refused (`touch blocked`): these zones open the system UI or leave the app.

All points must be inside the window, otherwise 400.

### `POST …/wda/keys` (guarded, again every 40 characters)
Body: `{"text": "hello"}`, 1 to 1000 characters. Types into the field that has the focus: tap it first. `\n` is Return,
`\b` is Delete. `value`: `null`. On a 403 the beginning of the text may have been typed.

### `GET …/alert`
Reads one alert: a dialog of the allowed app in front, or a **system** alert raised over it (a permission prompt).
`value`: `{"source": "app" | "system", "text": "…", "buttons": ["Don’t Allow", "Allow"], "bundleId": "…"}`.

A system alert is returned only if its text contains the display name of exactly one allowed app running in the
foreground, and no other app is active. Otherwise: `alert not allowed`. Examples refused: low battery, "Trust This Computer",
store sign-in, update reminders. Handle those by hand.

### `POST …/alert/press`
Body: `{"button": "<exact label>"}`, optionally with `"expectedText": "<text returned by GET alert>"`. Same conditions
as the read, checked again. There is no generic accept or dismiss: button order differs between prompts, so choose a
label from `buttons`. A label that is absent or present twice gives 400, as does a text that differs. `value`: `null`.

## How the app in front is determined

1. The screen must be unlocked.
2. The element at 20 % of the screen width from the top left corner must belong to a known process. That point lies
   under a notification banner.
3. That process must be an active app of the allow list. SpringBoard (home screen, Control Center, app switcher,
   notifications, system alerts) is always refused. Web content counts for the app only if it is the only active app.
4. The centre and the lower part of the screen must not belong to SpringBoard or to another active app.
5. Any error, timeout or unknown process is a refusal.

## Known limits

- The check and the action are two steps. A notification or an app switch between the two is possible. Reads are
  checked again afterwards and discarded; a touch cannot be undone.
- A system view hosted inside the app (photo picker, share sheet, Safari view) is refused when it covers the point of
  step 2. When it covers only part of the screen it can appear in a screenshot.
- The touch point itself is checked only in portrait.
- XCTest writes its own messages to the device log, which can include the label of a pressed alert button. The runner
  logs only fixed texts.
- The runner never logs the token, but the system can: on the simulator, the detailed log (`--info --debug`) holds the
  launch environment, token included. Use a new token for each launch.
- XCTest has no per-app sandbox. These checks are in the runner's code: they guard against mistakes and against
  anyone without the token, not against a modified runner.
