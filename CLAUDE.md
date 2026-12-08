# MA3 REST API

A grandMA3 plugin that serves the show over plain HTTP. See README.md for what it does and its routes, CONTRIBUTING.md for how it's worked on, and .claude/LEARNINGS.md for grandMA3's quirks: add to it whenever grandMA3 surprises you.

- `plugin/MA3RestAPI.lua` is the whole plugin and stays one file, as grandMA3 loads it. `plugin/MA3RestAPI.xml` is what grandMA3 imports.
- `tests/harness.lua` runs it outside grandMA3 against a fake show. What the fake does is only what grandMA3 has been seen to do: a new behaviour goes in the harness with its learning in .claude/LEARNINGS.md.

## At the start of a session

Run `/pull` in full before anything else, unless it has already been run this session: whatever was asked for waits until it has said what it found.

## Rules

- Nothing changes the show unless it's been allowed. Reading is always on; creating, updating, deleting and playback (going, stopping, faders) are each off until allowed on the console. A route that changes the show checks the permission it needs, and one that can do anything (`POST /command`) needs creating, updating and deleting. Never loosen a default.
- Each request is answered on grandMA3's own thread, and the console stands still until it's done. Anything that could walk a whole show has a limit, and a change to how much a route reads is timed against a big show in grandMA3 (the README's 640 fixtures in 0.66 s is the yardstick).
- The API doesn't break. Everything is under `/api/v1`: adding a field or a route is fine, but renaming or removing one, or changing what it means, is a new API version (`API_VERSION`, `/api/v2`) and is talked about first.
- The version is in three places that stay in step: `PLUGIN_VERSION` in `plugin/MA3RestAPI.lua` (`0.2.0`), `Version` in `plugin/MA3RestAPI.xml` (`0.2.0.0`) and `info.version` in `docs/openapi.yaml`. The release workflow refuses a tag they don't match.
- Every route is in the README's table and in `docs/openapi.yaml`, the OpenAPI 3.1 spec the API docs are built from, with what it needs and what it answers. A change to a route changes both. Every field and response in the spec has a description, and every plain value a realistic example (made up, never from a real show): `lua5.4 tests/spec.lua` checks, and so does CI. Where the docs or README mention a route, a section or something outside, it's a link: a route in the spec as `[`GET /info`](#/info/getinfo)` (the tag and operationId, lower case; a tag alone is `#/show`), and in the README's table to the same place in the API docs. The API docs workflow lints the spec and publishes it to GitHub Pages with `scripts/build_docs.sh`: the latest release at the top, each release at `/<version>/`, and main, not released yet, at `/main/`.
- Run `lua5.4 tests/harness.lua` after every change, and add checks for what changed. A new route also goes in `tests/live.lua`, which asks a running plugin every route over HTTP: run it on each new version of grandMA3. The harness only says it works against the fake: anything that touches grandMA3's objects in a new way is tried in grandMA3 itself (`/install`), and what it did there goes in .claude/LEARNINGS.md if it surprised.
- Once the plugin has been installed in grandMA3 during a session (`/install`), install it again after every change that follows, as soon as the tests pass, without being asked: what's in the library should always be the latest, ready to import.
- The logo is `assets/logo.svg`, rendered to a 128 pixel `assets/logo.png` and written into the plugin by `python3 scripts/embed_logo.py`, never by hand. Commit all three together; the checks fail if the plugin's copy doesn't match `assets/logo.png`.
- Never send a real show anywhere, or put one in git: they're other people's work. The harness's fake show is made up.
- User-facing text (the README, the plugin's window and messages, error answers) and comments use UK English and single dashes, never double.
- Things are called what grandMA3's manual calls them (Running Playbacks, timecode shows, DMX modes, the page pool), in the docs, the README and the plugin's text, linking the manual where it helps. Field and route names are the API's and stay as they are.
- Commit messages are short, to the point and witty if possible, with all the detail in the body; one that changes the version has it in its subject (`Hello, console; 0.1.0`). Commit messages never carry a `Co-Authored-By` line, or any other attribution to Claude, and neither do pull requests, their comments or reviews: no "Generated with Claude Code".
- A release needs `docs/release-notes/<version>.md`: the release workflow publishes it as the release's notes, and refuses a tag without one.
- `/commit` commits that way, and pushes. `/patch`, `/minor` and `/major` make a release, the version up 0.0.1, 0.1.0 or 1.0.0, with its release notes drafted and everything else it needs (`.claude/release.md`), stopping before it is tagged. `/pull` brings in changes from git. `/install` copies the plugin into grandMA3's plugin library.
