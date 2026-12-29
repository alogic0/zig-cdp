# zig-cdp

Native Chrome DevTools Protocol automation for Zig, with owned browser sessions,
existing-browser connections and a command-line interface. Linux, Zig **0.17.1**, and an installed Chrome or
Chromium are required. The compiler version is pinned in `.zigversion`.

The reusable `cdp` module has no GUI framework dependency. Browser process
ownership comes from [`zig-process`](https://github.com/alogic0/zig-process),
and the WebSocket transport comes from [zig-ws](https://github.com/alogic0/zig-ws).
The manifest pins a Git revision and package hash for each.
Node.js and a browser-driver service are not required.

Version **0.5.3**, licensed under the [MIT License](LICENSE).

## Install

With Zig 0.17.1 and Chrome or Chromium installed:

```sh
git clone https://github.com/alogic0/zig-cdp.git
cd zig-cdp
zig build -Doptimize=ReleaseSafe
./zig-out/bin/zig-cdp --version
```

The executable is `zig-out/bin/zig-cdp`. For library use, see the
[package integration guide](docs/library.md#package-integration).

## For agents

Use the **CLI through shell/exec tools** for browser control. You do not need to
write or compile a Zig program for each task. This executable is not an MCP
server. Build it once with `zig build -Doptimize=ReleaseSafe` from this repository
if `zig-out/bin/zig-cdp` is missing. Run `zig-out/bin/zig-cdp --help` (or
subcommand help such as `zig-out/bin/zig-cdp protocol --help` or `observe -h`,
which need no `--session` or `--endpoint`) to discover commands and options.
After rebuilding, start a new `serve` process to use new
commands; an already-running owner keeps its original executable code.

### Use an existing browser

If Chrome already exposes a loopback debugging endpoint, no session owner is
needed. List its tabs, record a target ID, then address that tab explicitly:

```sh
"$cdp_bin" --endpoint http://127.0.0.1:9239 tabs
"$cdp_bin" --endpoint http://127.0.0.1:9239 new-tab --background
"$cdp_bin" --endpoint http://127.0.0.1:9239 snapshot --tab "$tab_id"
"$cdp_bin" --endpoint http://127.0.0.1:9239 fill --tab "$tab_id" --role textbox --name Name --value Sample
"$cdp_bin" --endpoint http://127.0.0.1:9239 click --tab "$tab_id" --role button --name Save
"$cdp_bin" --endpoint http://127.0.0.1:9239 read --tab "$tab_id"
```

A browser WebSocket URL also works. Each command disconnects when finished;
`close` only disconnects. The browser, profile, viewport and unrelated tabs stay
in place. `close-tab` explicitly closes a target. Attachment uses the browser's
normal network policy. See the [attachment guide](docs/cli.md#existing-browser-attachment)
for downloads and ownership details.

Use `new-tab --background` and then explicit `--tab ID` commands to keep the
browser behind your current window. In owned sessions, `switch-tab ID
--background` changes CLI selection only. Unqualified tab creation/switching
still requests foreground activation. Ordinary attachment and recovery do not.

Chrome can pause animation callbacks in a hidden tab. If a script or control
needs an animation frame, use `eval --emulate-focus` or `wait --emulate-focus`.
This temporarily exposes the tab as focused to page scripts while keeping
the user's current tab selected. See [background evaluation](docs/cli.md#background-evaluation).

Observe across separate action commands with `observe --tab ID --out NEW_PATH`.
Wait for its readiness record before acting. See [capture options and bounds](docs/cli.md#observation-across-commands), including repeatable exact `--body-method` / `--body-url` response-body filter pairs (up to 8 pairs).

Use `drag`, `protocol --params FILE|-`, and `sequence --file FILE|-` for held
input and bounded action sequences. Pass `--emulate-viewport WIDTHxHEIGHT` (for
example `390x844`) on `screenshot` or `sequence` for scoped, auto-clearing
responsive layout checks that restore device metrics before returning without
activating or resizing the browser window. See [the sequence format and cleanup contract](docs/cli.md#held-input-and-sequences).

For multiple uploads, repeat `--file PATH` on `upload`; the complete list is
validated before replacing the file input selection.

The [complete native workflow](docs/browser-workflow.md) includes endpoint
discovery, observer readiness, response verification and copyable commands.

Use `frames --tab ID` to discover embedded documents, then pass `--frame FRAME_ID`
to page actions. Same-origin, cross-origin and nested frames use the same CLI
commands; [frame scope and limits](docs/cli.md#frames) explain navigation and input.
Use `shadow-roots` to discover open/closed author components, then repeat
`--shadow HOST_CSS` to scope the same actions to a nested component.
[Shadow scope](docs/cli.md#shadow-roots) also works inside selected frames.
Use `observe --targets related` for iframe and dedicated-worker evidence, and
`workers` plus repeated `--worker ID` for explicit shared/service workers.
[Worker observation](docs/cli.md#worker-observation) explains readiness and lifetimes.

### Start and retain a session

Record three absolute paths in your task state:

- `cdp_bin`: this repository's `zig-out/bin/zig-cdp` executable.
- `cdp_artifacts`: a fresh temporary directory you create, for example with
  `mktemp -d /tmp/zig-cdp-agent.XXXXXX`.
- `cdp_session`: `cdp_artifacts` plus `/session`. This child directory **must not
  exist yet**; `serve` creates it.

The examples below use these names as shell variables. If separate tool calls
start fresh shells, set them again or substitute the recorded absolute paths.
Keep the same `cdp_session` for every command in the workflow.

Start the owner with your shell tool's persistent-process or terminal facility:

```sh
"$cdp_bin" --session "$cdp_session" serve
```

Retain the returned process/terminal handle. `serve` remains running; readiness
is a stdout JSON record containing `"ok":true` and `"ready":true`, **not process
exit**. Wait for that record before issuing client commands from another tool
call. A short-lived exec environment that kills the owner on return cannot
support this workflow. Do not put blocking `serve` before client commands in the
same sequential shell script.

If the user supplies a Chrome profile, pass `--user-data-dir /absolute/profile`
to `serve`. Use that exact existing directory; do not substitute a fresh profile.
This mode controls the startup tab in the profile's normal context, retaining its
cookies and local storage. Add `--headed` for a visible window; the page follows
the window's content size and native display scale. Chrome must be
closed for that profile; `ProfileInUse` means it has a lock. The CLI never deletes
the supplied profile. Both modes select a free loopback debugging port, reported
as `port` in the readiness record and `status` result.

For a real application, start its server separately, run `allow ORIGIN` for the
page/API/asset origins it needs, and then `open URL`. Origins have no path or
trailing slash. For example, allow `http://127.0.0.1:4180` before opening
`http://127.0.0.1:4180/`. Add redirect origins when needed. After navigation, use
`wait` for an application-specific ready condition.

### Manage tabs

Use these commands with the same session path:

```sh
"$cdp_bin" --session "$cdp_session" tabs
"$cdp_bin" --session "$cdp_session" new-tab
```

`tabs` returns objects with `id`, `title`, `url`, and `selected`. `new-tab` opens
and selects a blank tab; optionally pass an allowed URL. Record the returned
`id` as `tab_id`, then use it directly:

```sh
"$cdp_bin" --session "$cdp_session" switch-tab "$tab_id"
"$cdp_bin" --session "$cdp_session" close-tab "$tab_id"
```

Page commands act on the CLI-selected tab. Clicking another tab in Chrome does
not change this selection. Tab IDs stay stable until closed; never use a list
position as an ID. Tabs share the session's browser context, cookies, allowed
origins, and timeout. Their DOM state is preserved when switching.

`close-tab` without an ID closes the selected tab and selects a remaining tab.
Closing the last tab creates a blank replacement so the session remains usable.
Use `close` to shut down the entire session. See the [tab guide](docs/cli.md#tabs)
for context scope, externally opened tabs, and result shapes.

### Inspect, act, and verify

For a self-contained practice session, create this fixture. `content` replaces
the document; use `open` when working with an actual application.

```sh
"$cdp_bin" --session "$cdp_session" content '<label>Name<input id="name"></label><button id="save">Save</button><p id="result"></p>'
"$cdp_bin" --session "$cdp_session" eval 'document.querySelector("#save").onclick=()=>document.querySelector("#result").textContent=document.querySelector("#name").value; true'
```

Inspect the page before acting. The built-in commands return bounded text and
Chrome accessibility roles, names, states and node IDs:

```sh
"$cdp_bin" --session "$cdp_session" snapshot --limit 20000
"$cdp_bin" --session "$cdp_session" read --limit 10000
```

Element commands accept CSS selectors, Chrome role/name locators, or exact
normalized text. For example, `click --role button --name Save` acts on exactly
one matching button. Missing and ambiguous matches fail explicitly. If you need
visual context, save a screenshot and open the returned local PNG path with your
image-viewing tool; the command's JSON reply does not itself display an image.

Using the IDs observed in the fixture:

```sh
"$cdp_bin" --session "$cdp_session" fill '#name' 'Sample'
"$cdp_bin" --session "$cdp_session" click '#save'
"$cdp_bin" --session "$cdp_session" wait 'document.querySelector("#result")?.textContent === "Sample"'
"$cdp_bin" --session "$cdp_session" text '#result'
"$cdp_bin" --session "$cdp_session" screenshot "$cdp_artifacts/result.png"
```

Check each command's exit status and JSON `ok` field before continuing. `text`
should return `{"ok":true,"result":"Sample"}`. A successful `eval` returning
`false` means the expression evaluated successfully, not that your assertion
passed. Check its `result`, or use `wait` for an expected condition. Verify the
effect after each meaningful action; dispatching a click does not establish
that the application completed its work.

On `OriginNotAllowed`, add the required origin with `allow`. On
`ElementNotActionable` or a wait timeout, inspect the current DOM/screenshot
before retrying. A failed wire connection or `SessionFailed` requires closing
the session and starting a new one. If the owner exited, use a fresh session;
session state is not restored automatically. See the
[CLI guide](docs/cli.md#results-and-failures) for limits and error behavior.

### Finish

Always close the session, including when the task fails:

```sh
"$cdp_bin" --session "$cdp_session" close
```

`close` acknowledges the shutdown request. Wait for the retained owner process
to exit; it removes its temporary workspace, control socket, and session
directory. A profile supplied with `--user-data-dir` remains on disk.
If commands cannot reach it, terminate **your recorded owner process** with
SIGTERM and wait for it. Keep or remove your artifact directory according to the
task. Sessions otherwise expire after 900 seconds without client activity.

## Command line

Build once:

```sh
zig build -Doptimize=ReleaseSafe
```

The executable is `zig-out/bin/zig-cdp`. Start a session in one terminal, using a
directory that does not yet exist:

```sh
./zig-out/bin/zig-cdp --session /tmp/cdp-demo serve \
  --allow http://127.0.0.1:4180
```

After the JSON readiness message, use another terminal to control that browser:

```sh
./zig-out/bin/zig-cdp --session /tmp/cdp-demo open http://127.0.0.1:4180/
./zig-out/bin/zig-cdp --session /tmp/cdp-demo eval 'document.title'
./zig-out/bin/zig-cdp --session /tmp/cdp-demo screenshot /tmp/page.png
./zig-out/bin/zig-cdp --session /tmp/cdp-demo close
```

Start your web application separately. Page commands use the selected tab; use
`new-tab` or `switch-tab` to change it. Use `serve --headed` for a visible browser.
`--help` lists commands; the [CLI guide](docs/cli.md) includes a complete example without a
server, saved-profile usage, JSON results, uploads/downloads, and session cleanup.

## Library

Run the self-contained example:

```sh
zig build example
```

It starts a fresh headless browser, creates a fixture, enters text using browser
input, clicks Save, checks the DOM, and closes the browser. See
[`examples/smoke.zig`](examples/smoke.zig) and the
[library guide](docs/library.md) for package integration and additional actions.

## Package version

Run `zig build version` or `zig build version -- get` to check and print
the package version. CI rejects disagreements between `build.zig.zon`,
the CLI's `--version` response and the release line in this README.
Run `zig build version -- set X.Y.Z` with the intended numeric version
to update all three, then rebuild the CLI. The [configuration](versions.zon)
leaves historical release notes intact. Only the explicit version command
starts the separate [release tool build](tools/version/build.zig.zon).
Run it online once to populate `tools/version/zig-pkg` before using the
version command with `--system`. Library consumers do not need the tool.

## Verify

```sh
zig build test check example --summary all
zig build test check example -Doptimize=ReleaseSafe --summary all
zig build test-cli --summary all
zig build test-cli -Doptimize=ReleaseSafe --summary all
zig build test-headed --summary all
zig build test-headed -Doptimize=ReleaseSafe --summary all
zig build test-focus --summary all
zig build test-focus -Doptimize=ReleaseSafe --summary all
```

The CLI acceptance runner is native Zig and invokes the built CLI as separate
processes. Building, using and testing require no Python interpreter. It uses
pinned shared HTTP fixtures and test-support packages and always executes its
browser scenarios, even when compilation is cached. To run one group, use
`zig build test-cli -- --case resources`; the groups are `contract`, `agent`,
`lifecycle`, `shutdown`, `discovery`, `endpoint`, `resources`, `shadows`,
`frames`, `workflow`, `upload`, `input`, `workers`, and `observe`. The separate
`test-focus` gate runs the `focus` group with Xvfb,
Openbox and `xprop` to observe native focus throughout the background workflow.
`test-headed` requires `xvfb-run` and tests
window resizing on a separate virtual X display. The independent package check
runs with `zig build test` from `tests/package` in either optimization profile.

GitHub Actions runs library, CLI, example, package, and headed Xvfb checks on
Ubuntu in Debug and ReleaseSafe with the compiler pinned in `.zigversion`.
It also checks Zig formatting. The workflow runs on pushes and pull requests
and supports manual dispatch.

The compiler uses `-O debug` and `-O safe` for direct compiler invocations;
`zig build` uses `-Doptimize=Debug` and `-Doptimize=ReleaseSafe`.
See [CURRENT_STATUS.md](CURRENT_STATUS.md) for finite verification evidence and
[DESIGN.md](DESIGN.md) for ownership and delivery boundaries.

## Source basis

The protocol, locators, and initial journey fixtures were extracted from zg-gui
commit `f0cbdc4302787cf1fa576f95b77ae1887545261c`. This package adds independent
build metadata, process ownership, and its own command-line interface. The
original consumer remains unchanged; adoption is a separate task.
