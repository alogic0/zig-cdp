# CLI browser sessions

Build with the pinned Zig compiler using `zig build -Doptimize=ReleaseSafe`.
Use `zig-out/bin/zig-cdp` directly or install with a prefix of your choice:
`zig build -Doptimize=ReleaseSafe --prefix /your/prefix`.
Restart `serve` to pick up commands added by a rebuild; existing owners continue
running their original code.

## A complete session

In terminal one, start the owner process. Choose a directory that does not
already exist:

```sh
./zig-out/bin/zig-cdp --session /tmp/cdp-demo serve
```

It prints a JSON readiness record with the browser version, owned browser PID,
profile, `persistent_profile` flag, free loopback `port`, and session directory.
Keep this process running. In terminal two:

```sh
cdp=./zig-out/bin/zig-cdp
session=/tmp/cdp-demo

"$cdp" --session "$session" content '<label>Name<input id="name"></label><button id="save">Save</button><p id="result"></p>'
"$cdp" --session "$session" eval 'document.querySelector("#save").onclick=()=>document.querySelector("#result").textContent=document.querySelector("#name").value; true'
"$cdp" --session "$session" fill '#name' 'Sample'
"$cdp" --session "$session" click '#save'
"$cdp" --session "$session" text '#result'
"$cdp" --session "$session" screenshot /tmp/cdp-example.png
"$cdp" --session "$session" close
```

The `text` command prints `{"ok":true,"result":"Sample"}`. Commands run in
separate processes and act on the selected tab, preserving its variables and DOM.
This fixture needs no web server. By default a session uses a fresh browser
profile and isolated context.

## Use an existing profile

Pass the existing Chrome user-data directory to preserve login state:

```sh
./zig-out/bin/zig-cdp --session /tmp/cdp-saved serve --headed \
  --user-data-dir /absolute/path/to/profile --allow https://app.example
```

Then run `open https://app.example/` against `/tmp/cdp-saved`. The CLI controls
the startup blank tab in the profile's normal context, using its cookies and
local storage. It does not create an extra incognito window. Existing restored
tabs are left in place. The profile must exist and be unlocked; close Chrome
using it first. `ProfileInUse` leaves an existing lock untouched, including a
stale lock that needs manual inspection. This launches an owned Chrome process;
it does not attach to an already-running Chrome instance.

Chrome selects a free port with `--remote-debugging-port=0`, bound to loopback.
Both readiness and `status` report `port`, `profile`, and `persistent_profile`.
No fixed port or stale `DevToolsActivePort` is reused. `close`, signals, launch
failures, and idle expiry preserve the supplied profile. Download staging uses
a separate private temporary directory. Normal browser activity still updates
the profile, and the CLI closes its owned browser when the session ends.

## Navigate your application

Start the application's web server separately. With a running session (start a
new one if you closed the example above), allow its origin, then navigate:

```sh
"$cdp" --session "$session" allow http://127.0.0.1:4180
"$cdp" --session "$session" open http://127.0.0.1:4180/
"$cdp" --session "$session" wait 'document.querySelector("#app") !== null'
```

You can also repeat `--allow ORIGIN` when starting `serve`. Add API, asset, and
redirect origins as needed. Origins have no path or trailing slash. Hostnames
must match browser URLs: `localhost` differs from `127.0.0.1`. Use canonical
origins (for example, omit the default `:80` for HTTP and `:443` for HTTPS).
The CLI rejects navigation to an unlisted HTTP(S) origin with `OriginNotAllowed`.
Page interception blocks other unlisted requests. `about:blank`, `data:`, and
`blob:` are allowed. This is page interception, not network containment of the
whole browser process.

## Tabs

```sh
"$cdp" --session "$session" tabs
"$cdp" --session "$session" new-tab
"$cdp" --session "$session" new-tab http://127.0.0.1:4180/
```

`tabs` returns an array of `{id,title,url,selected}` objects. The `id` is Chrome's
stable target ID, not an index. `new-tab` accepts zero or one URL, selects the new
tab, and returns its object in the same shape. A supplied URL must already be
allowed, just like `open`; a denied URL creates no tab.

Record an ID from the JSON response as `tab_id` and pass it to:

```sh
"$cdp" --session "$session" switch-tab "$tab_id"
"$cdp" --session "$session" eval 'document.title'
"$cdp" --session "$session" close-tab "$tab_id"
```

`switch-tab` brings the tab forward and directs subsequent page commands to it.
Its response is `{id,title,url,selected:true}`. It attaches to an existing page
without reloading it, so DOM state and form values remain. `status.tab_id` also
reports the selected ID. Selection belongs to the CLI: manually clicking another
Chrome tab does not change which tab a later CLI command controls.

Use `new-tab [URL] --background` to create the tab without activating it.
It still becomes the owned session's CLI-selected tab. `switch-tab ID
--background` changes only that selection. Explicit `--tab ID` page commands
attach without activation, as do automatic selection recovery and last-tab
replacement. This intentionally removes implicit foreground changes from
recovery. Chrome may select another tab when a visible tab closes; the CLI does
not request window activation. Initial window creation and native dialogs can
still affect focus.

`close-tab [ID]` closes only that tab; omitting ID uses the selected tab. The
reply is `{closed:ID,selected:ID}`. Closing an inactive tab preserves selection;
closing the selected tab selects a surviving tab. Closing the final tab first
creates a blank replacement to keep the browser and shared context alive.
`close` still shuts down the whole browser session.

Only page targets in the session's browser context are listed and selectable.
Temporary sessions share one isolated context. Saved-profile sessions use the
default context and can list/select tabs opened manually or restored by Chrome.
Browser UI, workers, other contexts, and other browser sessions are excluded.
Unknown, closed, or out-of-context IDs fail with `TabNotFound`.

All tabs in this context share cookies and origin storage. `allow` and `timeout`
apply to existing controlled tabs and later attachments. Interception starts
when the CLI attaches to a tab. Between commands the owner pumps every attached
page, including inactive tabs, so their background requests can finish. Commands
remain serial; a long-running command postpones servicing other pages. A tab
closed externally is removed and a surviving tab is selected automatically; if
Chrome itself exits, start a new session.

## Commands

Put `--session PATH` before the command. Quote CSS, HTML, and JavaScript so the
shell passes each as one argument. Existing positional CSS commands remain valid.

Element commands also accept one named locator: `--selector CSS`,
`--role ROLE [--name EXACT_NAME]`, or `--text EXACT_TEXT`. Role/name matching
uses Chrome's accessibility tree. Text matching normalizes whitespace and selects
the deepest exact matches. Missing and ambiguous targets return distinct errors;
the tool never silently chooses the first match.

When a button overlays a separate label, clicking the label can return
`ElementCovered`. Inspect `snapshot` and target the button by role and accessible
name. For example, `click --role button --name 'Open folder'` also finds a
button named by a sibling through `aria-labelledby`. The click still checks
that the control is visible, stable, enabled and uncovered.

```sh
"$cdp" --session "$session" snapshot --limit 20000
"$cdp" --session "$session" read --limit 10000
"$cdp" --session "$session" fill --role textbox --name Name --value Sample
"$cdp" --session "$session" click --role button --name Save
"$cdp" --session "$session" select --role combobox --name Choice --value b
"$cdp" --session "$session" press --selector '#name' --key Control+a
"$cdp" --session "$session" wait --selector '#result' --state visible --timeout 5000
```

`read` returns UTF-8 text, byte counts and an explicit `truncated` flag.
`snapshot` returns accessibility nodes with IDs, roles, names, values, states,
parent IDs and backend DOM IDs. Its byte budget covers serialized nodes; the
small JSON envelope is additional. Both default to 20,000 bytes and accept
`--limit` from 1 to 1,048,576. Snapshot node IDs are observations of the current
document and must be refreshed after navigation. Neither locator type promises
implicit iframe or shadow-root traversal; use `--frame` and `--shadow` for explicit scope.

`--tab ID` targets a page without changing the session's selection.
`--timeout MS` overrides the operation budget without changing the session
default. Locator waits accept `visible`, `hidden`, `attached`, or `detached`;
hidden and detached waits succeed when no element matches.

`fill` and `select` accept `--value-file PATH` or `--value-file -` to read stdin.
`eval --script PATH|-` accepts a file or stdin as an alternative to inline code.
Input files are limited to 1 MiB; trailing newlines are preserved. Use `--` before
positional arguments that begin with two hyphens. `-h`, `--help`, and
`help [COMMAND]` (for example `zig-cdp protocol --help`, `zig-cdp observe -h`,
`zig-cdp screenshot --help`, or `zig-cdp sequence -h`) print usage to stdout and
exit 0 without requiring `--session` or `--endpoint`; `-h` and `--help` after
`--` remain literal positional arguments. `--out PATH` saves command JSON
to a private file. Screenshots accept `--out PATH`, either `--viewport` or
`--full-page`, and optional `--emulate-viewport WIDTHxHEIGHT` (`160..7680` ×
`160..4320`); a full-page capture uses the document's content dimensions and
excludes browser scrollbars. `--emulate-viewport` sets `deviceScaleFactor: 1`
and `mobile: false` on the target page connection and unconditionally runs
`Emulation.clearDeviceMetricsOverride` before returning, without activating the
tab or resizing the OS/browser window. Output parent directories must exist.

Keyboard combinations accept Control/Ctrl, Alt, Meta and Shift, followed by an
ASCII character or Enter, Tab, Escape, Backspace, Delete, ArrowLeft/Up/Right/Down,
Home, End, PageUp, PageDown, or Space. Input and mouse actions use CDP browser
input. Selecting an option dispatches DOM input/change events.

| Command | Behavior |
| --- | --- |
| `status` | Return browser version, selected `tab_id`, URL, origins, timeout, profile, and CDP port. |
| `tabs` | List tab IDs, titles, URLs, and CLI selection in this context. |
| `new-tab [URL]` | Create and select a tab; defaults to `about:blank`. |
| `switch-tab ID` | Select an existing tab without reloading it. |
| `close-tab [ID]` | Close one tab; defaults to the selected tab. |
| `allow ORIGIN` | Add an origin for all controlled tabs in this session. |
| `open URL` | Navigate and wait for the new document to finish loading. |
| `reload` | Reload the current page. |
| `content HTML` | Replace the document with fixture HTML. |
| `eval JAVASCRIPT` | Evaluate JavaScript and await a returned promise. |
| `click CSS` | Scroll, check actionability, and send browser mouse input. |
| `fill CSS TEXT` | Fill a form input using browser text input. |
| `text CSS` | Read one element's `innerText`. |
| `read [LOCATOR]` | Read bounded rendered text with truncation metadata. |
| `snapshot` | Read a bounded Chrome accessibility tree. |
| `select CSS VALUE` | Select one enabled native option. |
| `press KEY` | Send a key or modifier combination, optionally to a locator. |
| `wait JAVASCRIPT` | Wait for the expression to return boolean `true`. |
| `timeout MILLISECONDS` | Set the timeout for session tabs, from 1 to 120000. |
| `screenshot PATH` | Write a PNG. |
| `upload CSS PATH` | Set a file input to an existing local file. |
| `download CSS PATH` | Click a control and save the completed download. |
| `close` | Ask the owner to shut down and clean up. |

Headless pages use a fixed 1280 × 720 viewport. With `--headed`, the page follows
the window's available content size and native display scale, including resizes.
Use `read` and `snapshot` for bounded inspection, `eval` for additional DOM
queries, and the library for additional CDP methods, multiple contexts, or structured
HTTP response observations. A successful `eval` may return `null` for values CDP
cannot serialize by value; prefer plain JSON-compatible results. Application
assertions belong in your script: evaluating `false` is successful evaluation,
whereas `wait 'false'` eventually fails.

Paths for screenshots, uploads, and downloads are made absolute in the client
before being sent to the owner. This lets commands work from different working
directories. Parent output directories must exist. Existing outputs are
overwritten, and files outside the temporary browser profile survive shutdown.
Downloads are limited to 20 MiB; the reply reports the suggested filename,
destination path, and byte count.

## Results and failures

Each client command writes one JSON object to stdout:

```json
{"ok":true,"result":42}
```

Failures exit with status 1 and report an error name:

```json
{"ok":false,"err":"ElementNotActionable"}
```

Command errors also include an `error` object containing `code`, `phase`,
`match_count`, `action`, `step`, `steps`, `input_release`, `viewport_cleanup`,
and `exception`. The action field is `not_started`,
`possibly_dispatched`, or `completed`; it describes input dispatch, not an
application assertion. When `eval` (or an `eval` step inside `sequence`) fails
with `BrowserEvaluationFailed`, `error.exception` (and the failing step's
`exception` in `error.steps`) reports `{summary, line, column, truncated}` with
0-based `line`/`column` when available and a UTF-8-valid `summary` capped at 512
bytes (ASCII C0/DEL control bytes other than `\n` and `\t` stripped;
`truncated: true` when clipped). Other error codes keep `exception: null`.
Inspect the page before repeating a write after an
uncertain result. Ordinary locator failures leave the session usable.

Diagnostics from browser operations go to the owner's stderr. A rejected command,
locator timeout, or JavaScript exception normally leaves the session usable.
If a wire connection has failed, close the session and start a new one. Do not
dump authenticated page data or request captures into logs without considering
what they contain.

The transport allows one command per connection, at most 1 MiB of request JSON
and 16 MiB of response JSON. The server allows five seconds to receive a complete
request; clients allow 180 seconds for a reply. Commands default to 30 seconds,
with `--timeout MS` overriding the budget (1..120000). Owned sessions can change
their default with `timeout MS`. Discovery, tab operations and nested CDP calls
share the budget. Final RPC reads allow 100 ms of grace, object cleanup up to
200 ms, and whole-command cancellation a 300 ms grace before joining work. Commands run
serially. The CLI is intended for trusted clients under the same user account.

### Background evaluation

Chrome can pause `requestAnimationFrame` in a hidden tab. A promise that needs
the next frame can then exhaust the command timeout. Use `--emulate-focus` on
a standalone `eval` or `wait` when the page needs to render in the background.

```sh
"$cdp" --endpoint "$endpoint" eval --tab "$tab_id" --emulate-focus \
  'new Promise(resolve => requestAnimationFrame(() => resolve(document.readyState)))'
"$cdp" --session "$session" wait --emulate-focus --role button --name 'Open folder' --timeout 3000
```

The option temporarily enables Chrome's focus emulation for a hidden tab.
During the command, scripts may observe a visible, focused document and run
focus or visibility event handlers. The CLI releases emulation during command
cleanup without switching tabs or moving desktop focus. This applies to the
whole tab even when `--frame` scopes the expression. Leave the flag off to
inspect native visibility. A promise that never settles can still exhaust
the socket deadline and require a new owned session.

## Session lifecycle

`serve` stays in the foreground. Run it in a terminal or under a supervisor you
control. Options:

```text
--allow ORIGIN          Repeat for every required origin
--browser PATH         Explicit Chrome/Chromium executable
--headed               Show the browser (requires a graphical session)
--user-data-dir PATH    Existing unlocked profile; preserved on shutdown
--idle-timeout SECONDS  Close after no client connections; default 900, max 86400
```

The owner exclusively creates a mode-0700 directory and a Unix control socket
inside it. A second owner using the same directory fails without removing the
existing session. Separate directories create isolated browser sessions.

`close`, idle expiry, Ctrl+C, and SIGTERM trigger page/browser cleanup, join the
owned browser process, and remove the temporary workspace, socket, and session
directory. A supplied user-data directory is preserved. `close`
acknowledges the shutdown request; wait for the owner process to exit before
reusing its directory. SIGKILL or machine failure cannot run cleanup. Inspect
stale directories and the PID/profile from the prior readiness record yourself;
the CLI never deletes pre-existing session directories automatically.

Results and inspection data are reclaimed after each command. Closed tab
connections release their storage. The owner retains at most 64 controlled tabs
and 128 allowed origins; exceeding these yields `TabLimitExceeded` or
`OriginLimitExceeded`. It services origin-policy events between commands without
retaining network bodies or exception histories. Journey library observation
APIs keep their separate arena-based contract.

Owned sessions allow downloads only during an explicit `download` command and
remove private staging files afterward. Capture retains at most 256 download
events/2 MiB and reads at most 20 MiB of output. Attached download capture bounds
its event stream to 4,096 events/8 MiB and leaves Chrome's default directory
unchanged. Temporary request memory is still proportional to a bounded CDP frame
(up to 64 MiB) and is released on completion. Repeated-workflow tests measure the
owner process; these limits do not bound Chrome's own page/application memory.
Headless automation and cleanup have finite test coverage. Automated Xvfb checks
cover native viewport resizing in default and isolated contexts. One X11
saved-profile window was also checked manually. These checks do not establish
all graphical session behavior or every Chrome version.

## Existing-browser attachment

Use `--endpoint http://127.0.0.1:PORT` or a loopback browser WebSocket URL in
place of `--session PATH`. HTTP discovery uses `/json/version`. Only `localhost`
and `127.0.0.1` endpoints are accepted. Authentication, URL queries, fragments,
non-root HTTP paths, and page WebSocket URLs are rejected.

`tabs`, `status`, `new-tab [URL]`, `switch-tab ID`, `close-tab ID`, and `close`
operate directly on the external browser. Every page command requires `--tab
ID`; there is no selection stored between invocations. `switch-tab` activates
that tab in Chrome. `new-tab` creates a default-context tab and returns its ID.
`close` disconnects, while `close-tab` deliberately closes the specified target.
`new-tab --background` creates a background tab. Endpoint `switch-tab
--background` fails with `EndpointRequiresExplicitTab`; use `--tab ID` on each
operation instead. Ordinary endpoint operations never request activation.
`allow`, `timeout` and `serve` are session commands; use `--timeout MS` for an
attached command's budget (30 seconds by default).

Attached inspection and actions do not change device metrics, inject persistent
helpers, set a download directory, or install background network interception.
Passing `--emulate-viewport WIDTHxHEIGHT` on `screenshot` or `sequence`
explicitly opts into a temporary device-metrics override (`160..7680` ×
`160..4320`, `deviceScaleFactor: 1`, `mobile: false`) that is unconditionally
cleared with `Emulation.clearDeviceMetricsOverride` on completion, error,
timeout, or signal cancellation without activating or resizing the window.
An explicit `download LOCATOR PATH` temporarily intercepts attachment responses
to copy up to 20 MiB to PATH, then removes its interception. Blob/data downloads
are copied from the page; Chrome may also save its usual copy. Other requests
continue normally. This finite download support does not cover arbitrary
application streaming protocols. Files are created with private permissions.

Disconnect, errors, SIGINT and SIGTERM leave the external browser and its profile
alive. Page changes and explicitly created/closed tabs remain as requested.
Timeout after dispatch can leave an action in progress: inspect before retrying.
A command requiring a promise that never settles can seal its own connection;
the next endpoint command establishes a fresh connection.

## Acceptance checks

Run `zig build test-cli` or `zig build test-cli -Doptimize=ReleaseSafe` for the
native subprocess suite. Chrome is required; Python is not. The suite covers
owned sessions and external attachment, actions and output files, tabs and saved
profiles, malformed requests, discovery faults, signals and timeout recovery.
It retains the 720-command/36-tab resource workload and verifies canceled
downloads stop receiving data and remove staging. Tests use fresh private
profiles and ephemeral loopback ports. `zig build test-headed` separately checks
native window sizing under Xvfb.

See the [scenario map](plans/2026-10-21-native-cli-migration.md) for the preserved
reference coverage and parity evidence.

## Observation across commands

Start `observe` in a retained foreground process, read its stdout readiness
record (`ok:true, ready:true`), then issue actions from separate processes:

```sh
zig-cdp --endpoint "$endpoint" observe --tab "$tab_id" \
  --events console,exceptions,network --duration 30000 --out "$capture" \
  --body-method POST --body-url 'https://example.test/api/save' \
  --body-method GET --body-url 'https://example.test/api/detail?id=42'
# After readiness, from another shell/tool invocation:
zig-cdp --endpoint "$endpoint" click --tab "$tab_id" --role button --name Save
```

The same syntax works with `--session PATH`. An explicit tab is required; the
owner resolves it once and the observer borrows an independent connection.
Observation does not occupy the owner's command loop, install interception,
change download paths, replay requests or acquire browser ownership. The default
`--targets page` captures only the selected page connection. Add `--targets related`
for recursive iframe and dedicated-worker capture; select shared/service workers
by explicit `--worker ID`. Existing owner origin restrictions remain active.

`--out` must name a new file, created with mode 0600. It contains JSON Lines,
version 1, with `tab`, actual source `target`, `target_type`, `session`, increasing
`seq`, Unix `observed_ms`, `kind`, and `data`.
Kinds include console, exception, request, response, redirect, finished, failed,
body, target-ready and target-lost. Network records correlate `session`,
`request_id` and redirect `hop`; request and
response records include frame/loader IDs when available. CDP timestamps retain
their original units (network seconds, Runtime milliseconds). Console records
include bounded argument descriptions and the first source location; objects
are not recursively expanded. Metadata omits headers, credentials, query,
fragment and payloads. Console/exception text itself may contain secrets.

Both `--body-method` (uppercase) and `--body-url` (exact full HTTP(S) URL,
including query, with no credentials or fragment) are required for body capture.
You may repeat `--body-method METHOD --body-url EXACT_URL` pairs (up to 8 pairs)
in a single `observe` invocation; unpaired options, invalid methods or URLs, and
more than 8 pairs fail before the capture file is created. Matching is done before URL
redaction. Bodies are retrieved after completion, never by repeating the
request. A body record reports `complete`, `unavailable`, `oversized`, or
`binary`; only complete UTF-8 text is emitted. Chrome can evict a body before
retrieval. Downloads can be observed but do not promise readable response bodies.

Limits (options may lower these ceilings):

| Option | Default | Ceiling |
| --- | --- | --- |
| `--duration` milliseconds | 30000 | 120000 |
| `--max-events` output records | 4096 | 4096 |
| `--max-bytes` capture bytes | 8388608 | 8388608 |
| `--body-limit` decoded body bytes | 1048576 | 1048576 |
| `--body-method` / `--body-url` pairs | 0 | 8 |
| `--max-targets` attached child targets | 64 | 64 |

At most 4096 active requests are retained. Individual incoming events are
limited to 2 MiB; metadata output records to 64 KiB. Console text is limited to
4096 bytes and 32 arguments. The transport's existing 64 MiB frame bound also
applies. Per-round-trip storage is reclaimed; this does not bound Chrome's
application memory. There is a six-second startup allowance around the finite
capture duration. Expiry is successful completion; interrupted/disconnected,
failed output, overflow, truncated text or unavailable requested bodies produce
a nonzero result. Limits stop capture rather than silently dropping an unlimited
stream. Stdout ends with a summary containing `reason`, record/byte counts,
`dropped`, `truncated`, and `unavailable_bodies`. This readiness + summary stream
is the exception to the ordinary one-result stdout contract. SIGINT/SIGTERM
release only observer sockets and preserve the browser and partial file.

## Held input and sequences

`drag SOURCE_CSS DESTINATION_CSS` resolves strict, stable, enabled, uncovered
controls, holds the left button, moves incrementally and releases it. Semantic
locators work with `--selector`/`--role`/`--text` for the source and
`--to-selector`/`--to-role`/`--to-name`/`--to-text` for the destination.
`--hold MS` defaults to 300 (maximum 10000); `--steps N` defaults to 12 (2–120).
Movement steps are separated by 16 ms, within the overall command deadline.
Background input temporarily enables page focus emulation and compositor frames;
these are cleared on completion. It does not activate Chrome's tab/window or
change viewport metrics. Application focus/visibility callbacks can run during
this emulation. Drag geometry is local to the page, never desktop coordinates.

`protocol METHOD --params FILE|-` accepts a JSON object (default `{}`). The
initial supported methods are `Input.dispatchMouseEvent`,
`Input.dispatchKeyEvent`, `Input.insertText`, `DOM.getDocument`,
`DOM.querySelector`, `DOM.querySelectorAll`, `DOM.getBoxModel`,
`Page.getLayoutMetrics`, and `Accessibility.getFullAXTree`. Parameters and method
scope are validated before dispatch. Mouse input supports moved/pressed/released/
wheel events, left/right/middle buttons, coordinates, buttons, clickCount,
modifiers and wheel deltas. Key input supports type/key/code/text/unmodifiedText,
virtual key codes, modifiers, repeat/keypad/system flags and location. DOM tree
depth is capped at 32; piercing and browser/context lifecycle calls are excluded.
Use typed `open`, `new-tab`, `close-tab` and `close` for lifecycle operations.

Use `sequence --file FILE|- --timeout MS` to retain one connection and input
state across steps. Example file:

```json
{"version":1,"steps":[
  {"command":"fill","locator":{"role":"textbox","name":"Name"},"args":["Sample"]},
  {"command":"protocol","args":["Input.dispatchKeyEvent"],"params":{"type":"keyDown","key":"Shift","code":"ShiftLeft","windowsVirtualKeyCode":16}},
  {"command":"pause","args":["150"]},
  {"command":"protocol","args":["Input.dispatchKeyEvent"],"params":{"type":"keyUp","key":"Shift","code":"ShiftLeft","windowsVirtualKeyCode":16}},
  {"command":"click","locator":{"role":"button","name":"Save"}},
  {"command":"read"}
]}
```

The document is at most 1 MiB and contains 1–128 steps, all checked before
execution. Step fields match command requests: `command`, string-array `args`,
optional `locator`, `destination`, `hold_ms`, `steps`, `params`, `limit`, `state`,
and `full_page`. Step-local tabs, deadlines, background flags, viewport overrides,
nested sequences,
owner commands and downloads are rejected; pass `--emulate-viewport WIDTHxHEIGHT`
(`160..7680` × `160..4320`) on the outer `sequence` command when responsive
metrics should span its steps. Supported named steps are open,
reload, content, eval, click, fill, text, read, snapshot, select, press, wait,
screenshot, upload and drag; protocol and pause complete the list. A pause is
0–10000 ms. Relative file paths resolve against the invoking client. There is
one overall deadline and an 8 MiB result budget. No loops, branching, host code,
result binding or automatic replay are provided. Validation cannot predict
future page state; actionability is checked when each step executes.

Results contain per-step results, zero-based step reports, `input_release`, and
`viewport_cleanup`. A failure includes
`error.step`, reports for every step (`action`, optional `err`, and optional
`exception` on `BrowserEvaluationFailed`), `input_release`: `not_needed`,
`complete`, or `incomplete`, and `viewport_cleanup`: `not_needed`, `complete`,
or `incomplete`. Later steps remain
`not_started`. Cleanup attempts mouse/key release on the same target for up to
200 ms and clears any temporary `--emulate-viewport` override with
`Emulation.clearDeviceMetricsOverride` within a 500 ms cleanup allowance. Hidden
tabs briefly use page-local focus emulation and a screencast; native geometry
gets up to 100 ms to settle before an unclipped view capture is requested if
needed. No tab/window activation or native window resizing is used. A lost connection reports
incomplete cleanup without replacing the
original error. Up to one mouse button and 16 keys may be held. Outstanding
input and temporary viewport overrides are also cleared at successful sequence
completion; use a sequence to
hold input or emulated metrics between calls. Endpoint SIGINT/SIGTERM cancels
and performs this
cleanup. Disconnecting an owned drag, sequence, or emulated-viewport client
cancels its in-flight work and runs cleanup. Inspect page state and step reports
before retrying a write.

## Multiple-file upload

```sh
zig-cdp --endpoint "$endpoint" upload --tab "$tab_id" --selector 'input[type=file]' \
  --file './first file.txt' --file './другий файл.txt'
```

Repeat `--file` for 1–64 regular readable files, at most 32 KiB of total path
text. Paths resolve in the invoking client's working directory. The complete
list is validated before changing the control; one `DOM.setFileInputFiles` call
replaces its existing selection, preserving supplied order. Hidden file inputs
are supported; disabled inputs, non-file controls and ambiguous locators fail.
More than one file requires the control's `multiple` attribute. Positional
`upload CSS PATH` and `upload LOCATOR PATH` remain supported; do not mix positional
files with `--file`. Sequence upload steps accept a `files` array instead of
positional file arguments. Every sequence file list is checked before its first
step; Chrome opens the files when the upload runs.

See the [complete native browser workflow](browser-workflow.md) for the combined
scenario, verification commands and consumer adoption boundary.

## Frames

```sh
zig-cdp --endpoint "$endpoint" frames --tab "$tab_id"
zig-cdp --endpoint "$endpoint" snapshot --tab "$tab_id" --frame "$frame_id"
zig-cdp --endpoint "$endpoint" fill --tab "$tab_id" --frame "$frame_id" \
  --role textbox --name Name --value Ada
zig-cdp --endpoint "$endpoint" click --tab "$tab_id" --frame "$frame_id" \
  --role button --name Save
```

`frames` returns `id`, `parent`, `name`, `url` and the flattened CDP `session`
(empty for the main page connection). Record IDs from discovery, never list
positions. `--frame ID` works in owned and endpoint modes and selects the
document for evaluation, CSS/text/role locators, snapshots, normal input,
upload/download, wait and drag. `open` and `reload` navigate only that frame.
No frame option means the main document. Missing/detached frames fail without
falling back to another document. Context tracking uses unique context IDs to
avoid reused numeric execution-context IDs after process changes.

Same-process, out-of-process and nested frames are supported. Named pointer
actions translate local geometry through frame borders and scale to the tab's
viewport, checking ancestor clipping and occlusion. Rotated, skewed, reflected
or 3-D frame transforms fail with `FrameTransformUnsupported` before input.
Ancestor inert/disabled state also blocks fill, select, press and uploads.
A key without a locator requires a focused control in the selected frame; use
`--selector` or another locator to focus a specific control first. Geometry
polling uses the command budget and preserves the last observed actionability
failure when another compound sample cannot fit.
Raw `protocol Input.*` calls retain CDP's top-level viewport coordinates;
`DOM.getDocument` and DOM/accessibility inspection use the selected frame.
`Page.getLayoutMetrics` reports top-level tab metrics.

Pass `--frame` on the outer `sequence` command; steps inherit it and cannot
change documents independently. Screenshots and tab/browser lifecycle remain
top-level operations: their `--frame` option is rejected, and frame-scoped
sequences reject screenshots before their first step. A frame's page can still
navigate or remove it during an operation; failures are reported without replay.
Navigation during a held drag reports `DocumentChanged` and attempts input
release before returning.

Routing retains at most 64 related target sessions and 256 default execution
contexts. Frame discovery is capped at 128 frames and 16 nesting levels.
Attachments preserve desktop focus. Owned sessions keep interception on related
frame sessions and apply the existing explicit origin allowlist.

## Shadow roots

```sh
zig-cdp --endpoint "$endpoint" shadow-roots --tab "$tab_id" --frame "$frame_id"
zig-cdp --endpoint "$endpoint" fill '#name' Alice --tab "$tab_id" \
  --frame "$frame_id" --shadow '#account-panel' --shadow '#editor'
zig-cdp --endpoint "$endpoint" click --role button --name Save --tab "$tab_id" \
  --frame "$frame_id" --shadow '#account-panel' --shadow '#editor'
```

Repeat `--shadow HOST_CSS` from outermost to innermost host. Each host selector
must match exactly once in its current root. Open and closed author roots work
through CDP handles; the page's `attachShadow` function is unchanged.
`shadow-roots` returns `roots: [{hosts: [...], type: "open"|"closed"}]` with host
chains suitable for repeated `--shadow` options. Discovery is scoped to the
selected document/root and excludes user-agent roots. Paths describe the current
DOM and should be rediscovered after structural changes.

CSS, normalized text and role/name locators, read, snapshot, click, fill, select,
press, upload/download, locator waits and drag use the selected root. Assigned
slot content is included; nested shadow roots require another host option.
Default CSS remains document-only. Read without a locator reads the selected
root's rendered text. A key without a locator requires focus inside that root.
Ancestor inert/disabled state, motion and hit testing include shadow hosts and
slots, including closed roots. Missing or ambiguous hosts fail explicitly.

Document operations (`eval`, expression waits, open/reload/content), raw protocol,
status and screenshots reject `--shadow`; omit it to operate on the selected
frame/document. A sequence inherits its outer frame and shadow chain, and rejects
unsupported document steps before dispatching any step. Step-local scope changes
are invalid. Scope selection never replays a failed write.

A chain has at most 16 hosts of at most 8192 bytes each. Discovery visits at most
10,000 DOM nodes, 128 DOM levels and 64 author roots; it fails explicitly on a
limit instead of returning an incomplete path list. `--limit` bounds discovery
JSON bytes (default 20,000; maximum 1 MiB). The existing operation deadline and
transport message bounds apply throughout.


## Worker observation

```sh
zig-cdp --endpoint "$endpoint" workers
zig-cdp --endpoint "$endpoint" observe --tab "$tab_id" \
  --targets related --worker "$shared_id" --worker "$service_id" \
  --duration 30000 --out "$capture" \
  --body-method POST --body-url 'https://example.test/api/save'
```

`workers` lists IDs, types, URLs, titles, context IDs and opener IDs when Chrome
provides them. This is browser-wide discovery; it can include extensions and
other contexts. Select the exact intended IDs. The observer never guesses a
shared/service worker's association from URL or origin. Repeated `--worker ID`
can also select a dedicated worker explicitly, independently of `--targets`.
Duplicate IDs and non-worker targets are rejected before readiness.

`--targets related` recursively observes the selected page's out-of-process
iframes and dedicated/nested workers. Shared/service workers require explicit
selection. Newly created targets are briefly paused while Runtime/Network are
enabled, then resumed; failures and teardown release this observer's attachment.
When Chrome pauses an excluded dedicated worker, the tracker resumes and
immediately detaches without enabling observation. Worker code, network policy,
caches and downloads are unchanged by observation.

The stdout readiness record lists configured initial targets. Later attachments
produce `target-ready`; detachments produce `target-lost` and release request
metadata. A late event from an unknown session ends capture as incomplete with
`UnknownTargetSession`. Replacement related targets get new IDs/sessions and
are attached again. An explicitly selected shared/service ID refers to that target's lifetime;
if it is replaced, discover the new ID and start a new capture. No pre-attachment
history is promised. Application startup already underway before attachment may
have emitted events that cannot be recovered.

Record budgets, active-request bounds and duration are global across targets.
The 64-child-target cap excludes the selected page; the frame-context map has
256 entries. A pending matched body lost to detach, load failure or capture end
reports `unavailable` and makes completion unsuccessful. Normal termination of a
worker with no pending matched body leaves other targets observable. Root-tab
closure ends capture. Cancellation and limits leave the borrowed browser and
unrelated workers running. These limits bound the observer's retained state;
they do not limit application memory in Chrome.
