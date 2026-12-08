# Contributing

Thanks for wanting to help. Bug reports, ideas and pull requests are all welcome. For anything big, open an issue first so we can agree on the approach before you put the time in.

## Reporting a bug or asking for something

Use the [bug report or feature request forms](https://github.com/garethnunns/ma3-rest-api/issues/new/choose). Issues are public, so leave out anything from a show you can't share.

For a security problem, such as a way round what the plugin allows, don't open an issue. Report it privately from the repository's **Security** tab instead.

## Setting up

You'll need Lua 5.4 or 5.5 to run the tests (grandMA3 2.5 runs 5.5, and the checks run them in both), and Python 3 only to change the logo.

```sh
git clone https://github.com/garethnunns/ma3-rest-api.git
cd ma3-rest-api
lua5.4 tests/harness.lua
```

To try it in grandMA3, copy `plugin/MA3RestAPI.lua` and `plugin/MA3RestAPI.xml` into the plugin library and import it, as the [README](README.md#installing) says. After you change the Lua, import it again: grandMA3 keeps the copy it imported, not the file.

## How it fits together

- `plugin/MA3RestAPI.lua` is the whole plugin: the HTTP server, the routes, the JSON, its window and the embedded logo. grandMA3 loads it as one file, so it stays as one file.
- `plugin/MA3RestAPI.xml` is what grandMA3 imports. It names the Lua file and holds the plugin's version.
- `tests/harness.lua` runs the plugin outside grandMA3, against a small stand-in for a show, and checks what each route answers.
- `tests/live.lua` asks a running plugin every route over HTTP, and checks the shape of each answer and how long it took.
- `assets/` has the logo, and `scripts/embed_logo.py` writes `assets/logo.png` into the plugin.
- `.claude/LEARNINGS.md` is what grandMA3 has been seen to do that its documentation doesn't say. Add to it whenever grandMA3 surprises you.

## The API docs

[`docs/openapi.yaml`](docs/openapi.yaml) is an OpenAPI 3.1 spec of every route. The API docs workflow lints it with [Redocly](https://redocly.com/docs/cli/) and builds it into the [API docs](https://garethnunns.github.io/ma3-rest-api/) with Redoc, on GitHub Pages, whenever it changes on `main` and once the Release workflow has published a release (on `main`, as only `main` may deploy to Pages). [`scripts/build_docs.sh`](scripts/build_docs.sh) builds every version each time: the latest release at the top, each release from its tag at `/<version>/`, and `main` at `/main/`, each page's intro linking the others, and with its title, description, canonical address and link preview (the share picture) in its metadata, and a sitemap of the releases. A change to it can be tried without Redoc by putting a stand-in `npx` first in the `PATH`. A change to a route changes it, and the README's table, too. Every field and response in it has a description, and every plain value an example that looks like a real answer (made up, not from a real show): `lua5.4 tests/spec.lua` checks, as CI does. A mention of another route or section is a link to it, as `[`GET /info`](#/info/getinfo)`: the Redoc the docs are built with anchors a route as `#/<tag>/<operationId>` and a tag as `#/<tag>`, both in lower case, and the README's table links each route to the same place in the API docs. To check it before pushing: `npx @redocly/cli lint docs/openapi.yaml`, and `npx @redocly/cli build-docs docs/openapi.yaml` writes the page to `redoc-static.html` to look at.

## Running the tests

```sh
lua5.4 tests/harness.lua
```

It prints `ok` or `FAIL` for each check, and exits with an error if any failed. The same runs for every pull request and has to pass.

Add checks for what you change. If a route needs something from the show that the stand-in doesn't have yet, add it to the fake show in the harness rather than leaving it untested. Then try the change in grandMA3 itself: the stand-in only does what we've told it the console does.

### Against grandMA3

```sh
lua5.4 tests/live.lua [http://127.0.0.1:8089]
```

With the plugin imported and started in grandMA3, in any show, this asks it every route over HTTP: run it on each new version of grandMA3 to see nothing has changed under the plugin. It checks each answer has the fields it should, of the right kinds, and names any route slower than the README's yardstick (0.66 s). Numbers for the routes that read one thing come from the show's own lists, so it works with any show; what the show hasn't got is skipped and says so. It only reads, and asks for a change only when that isn't allowed, to see it refused, so the show is left as it was. It needs curl.

`--playback` also tries every route that plays something, and checks what changed through the routes that read. Run it only in a throwaway show, with everything allowed in the plugin's window: it stores a sequence (its cues storing whatever's in the programmer), an executor page, a timer, a macro and a timecode, all numbered 9001, plays each, and deletes them. It moves the grand master and puts it back.

A new route goes in it as well as in the harness.

## Changing the logo

1. Change `assets/logo.svg`.
2. Render it to a 128 pixel `assets/logo.png`.
3. Run `python3 scripts/embed_logo.py`, which writes it into `plugin/MA3RestAPI.lua` between the `-- logo:begin` and `-- logo:end` markers.

Commit all three together. The checks fail if the logo in the plugin doesn't match `assets/logo.png`.

## Releasing

1. Change `PLUGIN_VERSION` in `plugin/MA3RestAPI.lua` and `Version` in `plugin/MA3RestAPI.xml`: `0.2.0` in the Lua is `0.2.0.0` in the XML.
2. Write its release notes in `docs/release-notes/0.2.0.md`: `## New`, `## Improved` and `## Fixed`, a line for each change, as someone using it would notice it. Anything people have to do first goes under `## Before updating` at the top.
3. Commit that to `main`.
4. Tag it and push the tag: `git tag v0.2.0 && git push origin v0.2.0`.

The Release workflow runs the checks, and makes sure both versions match the tag and the release notes are there. Then it creates the GitHub release with those notes, and attaches the two files and a zip of both. If anything's wrong, nothing is released: fix it, delete the tag (`git tag -d v0.2.0 && git push --delete origin v0.2.0`) and tag again.

If you use Claude Code, `/patch`, `/minor` and `/major` do all of this up to pushing the tag, and ask before that.

## The rules that matter most

These keep people's shows safe, so a pull request that breaks one will be asked to change:

- **Nothing changes the show unless it's been allowed.** Creating, updating, deleting and playback are each off until someone allows them on the console. A new route that changes the show needs the right permission (playback for going, stopping and faders), and anything that can do all of it, like `POST /command`, needs creating, updating and deleting.
- **Requests stay small.** Each one is answered on grandMA3's own thread, so the console stands still while it's answered. Anything that could walk a whole show needs a limit.
- **The API doesn't break.** Everything is under `/api/v1`. Adding a field or a route is fine; renaming or removing one, or changing what it means, needs a new API version and talking about first.
- **Versions stay in step.** A release changes `PLUGIN_VERSION` in `plugin/MA3RestAPI.lua` and `Version` in `plugin/MA3RestAPI.xml` together.

And for the words people read: UK English, single dashes rather than double, and plain language.

## Licence

MA3 REST API is licensed under the [MIT licence](LICENSE). By opening a pull request you agree that what you contribute is under that licence too.
