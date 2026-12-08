# MA3 REST API

<img src="assets/logo.svg" alt="MA3 REST API logo" width="80" align="left">

### grandMA3 over plain HTTP
[![Checks](https://github.com/garethnunns/ma3-rest-api/actions/workflows/ci.yml/badge.svg)](https://github.com/garethnunns/ma3-rest-api/actions/workflows/ci.yml) [![Release](https://img.shields.io/github/v/release/garethnunns/ma3-rest-api?display_name=tag&cacheSeconds=3600)](https://github.com/garethnunns/ma3-rest-api/releases/latest) [![grandMA3](https://img.shields.io/badge/grandMA3-2.5.1.1-397dff)](#installing) [![Lua](https://img.shields.io/badge/Lua-5.5-000080)](plugin/MA3RestAPI.lua) [![API docs](https://img.shields.io/badge/API-docs-397dff)](https://garethnunns.github.io/ma3-rest-api/) [![License: MIT](https://img.shields.io/github/license/garethnunns/ma3-rest-api)](LICENSE)

<br clear="left">

A grandMA3 plugin that serves the show data over plain HTTP, so other programs can read it and, once allowed, change it. grandMA3 has no network API for its show data (OSC takes commands in, and the web remote is a picture of the screen); this plugin answers from inside MA.

- **Reading is always allowed**; **creating, updating, deleting and playback are each off** until allowed on the console. A command line needs creating, updating and deleting.
- Plain HTTP and JSON, with CORS open, so a web page can ask it as well as a script.
- Tested on grandMA3 onPC 2.5.1 and 2.5.1.1.

![The plugin's window in grandMA3, running on three addresses on port 8089, with updating and playback allowed](docs/screenshots/share.png)

## Installing

1. Download `MA3RestAPI.lua` and `MA3RestAPI.xml`, or the zip of both, from the [latest release](https://github.com/garethnunns/ma3-rest-api/releases/latest), and put them in grandMA3's plugin library:
   - onPC on Windows: `C:\ProgramData\MALightingTechnology\gma3_library\datapools\plugins`
   - onPC on macOS: `~/MALightingTechnology/gma3_library/datapools/plugins`
   - A console: `grandMA3/gma3_library/datapools/plugins` on a USB stick
2. In grandMA3, edit an empty Plugins pool item, choose Import and pick **MA3 REST API** (or `Import Plugin <no> /File "MA3RestAPI.xml"`).
3. Tap it. Its window starts and stops it, says the addresses it can be reached on, and sets its port (8089 unless changed) and what it allows. It has to be started again after loading a show or restarting grandMA3.

`Plugin "MA3 REST API" "start"` and `"stop"` do the same without the window, and `Plugin "MA3 REST API" "8090"` starts it on another port. The port and what it allows are kept in the show's global variables (`MA3RestAPI_*`).

The first time it starts in a show it adds its logo: an Image and an Appearance named MA3 REST API, put on its pool item.

## Routes

The [API docs](https://garethnunns.github.io/ma3-rest-api/) have every route, what it takes and what it answers, with examples, for the latest release. Each release has its own, at [`/0.2.0/`](https://garethnunns.github.io/ma3-rest-api/0.2.0/) and so on, and what the next one will have is at [`/main/`](https://garethnunns.github.io/ma3-rest-api/main/). [`docs/openapi.yaml`](docs/openapi.yaml) is the same as an OpenAPI 3.1 spec, for generating a client or trying it in Postman or Insomnia; each release has its own attached.

Everything is under `/api/v1`. Errors come back as `{"error": "..."}` with a status: 400 for a request it can't read, 403 for what isn't allowed, 404 for what isn't there. A 500 is the plugin going wrong: it has a `report` link to [the issues](https://github.com/garethnunns/ma3-rest-api/issues), where it's worth saying so, and is written in red to grandMA3's command line history, with that link. Tick **Log requests to the System Monitor** in the plugin's window to have every request written there too.

| Route | Needs | What it answers |
|---|---|---|
| [`GET /`](https://garethnunns.github.io/ma3-rest-api/#/info/getwelcome) | - | `name`, `version`, `api`, `docs` (a link to the API docs) and `info` (`/api/v1/info`), at the root of the port as well as at `/api/v1`: what someone who opens the address in a browser sees |
| [`GET /info`](https://garethnunns.github.io/ma3-rest-api/#/info/getinfo) | - | `name`, `version` (the plugin's), `api` (1), `grandMA3` (its version), `host` (`type`: `onPC` or `Console`; `model`, which console; `os`), `show`, and `allowed`: `read` (always true), `create`, `update`, `delete`, `playback`. Ask this first: a client checks `version` against the least it needs |
| [`GET /system`](https://garethnunns.github.io/ma3-rest-api/#/info/getsystem) | read | What grandMA3's System Info window shows: `serialNumber`; `host` with its `revision`; `software` (`version`, `releaseType`, when it was `built`, `gitHash`); `parameters` `used` and `available`; how many `fixtures` and `subfixtures` are patched; `memory` used by the show and the media pools; each of the `drives` with its free and total space; and the `network`: its session, whether SFTP is on, and its stations |
| [`GET /log`](https://garethnunns.github.io/ma3-rest-api/#/info/getlog) | read | The last 100 requests, newest first, while the plugin runs: each one's `time`, `method`, `path`, `status`, `ms` and `error` if it had one; and `logging`, whether they're going to the System Monitor too |
| [`GET /show/<path>`](https://garethnunns.github.io/ma3-rest-api/#/show/getshowobject) | read | Anything in the show, from ShowData down, by names and numbers split by slashes: `/show/Appearances/3`, `/show/DataPool/Sequences/646/2` (cue 2 of sequence 646 in the data pool in use), `/show/LivePatch/FixtureTypes/2`. A number is what grandMA3 numbers it by, not its place: a pool item's number, a cue's number (`1.5`), a part's number. Answers as `GET /object` does, with an `href` for it and each child, its link here. `/show` alone is ShowData |
| [`PATCH /show/<path>`](https://garethnunns.github.io/ma3-rest-api/#/show/updateshowobject) | update | Sets the body's `properties` on it, as `PATCH /object` does |
| [`POST /show/<path>`](https://garethnunns.github.io/ma3-rest-api/#/show/addshowchild) | create | Adds a child to it, with the body's `properties` set on it |
| [`DELETE /show/<path>`](https://garethnunns.github.io/ma3-rest-api/#/show/deleteshowobject) | delete | Deletes it |
| [`GET /sequences`](https://garethnunns.github.io/ma3-rest-api/#/playback/listsequences) | read | Every sequence: `no`, `name`, `href`, `cueCount`, whether it's `running`, its `currentCue` (`number`, `name`, `href`) and `fader` (0 to 100). `running=1` lists only those running |
| [`GET /sequences/<no>`](https://garethnunns.github.io/ma3-rest-api/#/playback/getsequence) | read | One sequence, with its settings (`priority`, `tracking`, `wrapAround`, `autoStart`, `autoStop`, `restartMode`) and its `cues`: each one's `number`, `name`, `trigger` (`type`, `time`), `inFade`, `outFade`, `inDelay`, `outDelay` (seconds), `command`, `note`, and its `parts` with their own timing |
| [`PATCH /sequences/<no>/cues/<number>`](https://garethnunns.github.io/ma3-rest-api/#/playback/updatecue) | update | Changes a cue: `inFade`, `outFade`, `inDelay`, `outDelay`, `command`, `commandDelay` (on its part 0, as they're read), `name` and `note`, each only if given. Answers the cue. Cues are added with `POST /command` (`Store Sequence 7 Cue 5`) |
| [`PATCH /sequences/<no>/cues/<number>/parts/<part>`](https://garethnunns.github.io/ma3-rest-api/#/playback/updatecuepart) | update | Changes one part's timing and command the same way, and answers the part |
| [`GET /playback`](https://garethnunns.github.io/ma3-rest-api/#/playback/getplayback) | read | The `running` sequences, as the [Running Playbacks](https://help.malighting.com/grandMA3/2.0/HTML/executor_running_playbacks.html) window lists them and [`GET /sequences`](https://garethnunns.github.io/ma3-rest-api/#/playback/listsequences) describes them; the `selectedSequence`; and the `page` in use |
| [`GET /timecodes`](https://garethnunns.github.io/ma3-rest-api/#/timecodes/listtimecodes) | read | Every timecode show: `no`, `name`, `href`, `offsetSeconds` (the incoming timecode its time 0 sits at), `frameReadout`, its `cursor` as it shows it (`4m14:28`) and `cursorSeconds`, and its `tracks`: each one's `key` (`<track group>.<track>`), `group`, `name`, `target` (what it drives, with its `href`), `eventCount`, and `cueCount` when it drives a sequence. With `selectedTimecode`, the pool number of the one selected |
| [`GET /timecodes/<no>`](https://garethnunns.github.io/ma3-rest-api/#/timecodes/gettimecode) | read | One timecode, as listed |
| [`GET /timecodes/<no>/tracks/<key>/events`](https://garethnunns.github.io/ma3-rest-api/#/timecodes/gettrackevents) | read | A track's `events` in time order: each one's `id` (to change it by), `href`, `timeSeconds`, `token` (what it fires: `Go+`, `Off`) and, when it fires a cue, its `cue` (`number`, `name`, `href`). The marker track's are its markers: `timeSeconds`, `name` and `durationSeconds` (left out for one with no length). With the timecode's `offsetSeconds` and the track's `target` |
| [`POST /timecodes/<no>/tracks/<key>/events`](https://garethnunns.github.io/ma3-rest-api/#/timecodes/addtrackevent) | create | Adds an event at `{"timeSeconds": 92.4}`, with its `cue` (by number, in the sequence the track drives) and `token` if given, or a marker with its `name` and `durationSeconds`. Answers it with its `id`. A track with no events yet has nowhere to put one: record one in grandMA3 first |
| [`PATCH /timecodes/<no>/tracks/<key>/events/<id>`](https://garethnunns.github.io/ma3-rest-api/#/timecodes/updatetrackevent) | update | Changes an event's or marker's `timeSeconds`, `cue`, `token`, `name` or `durationSeconds`, each only if given (grandMA3 won't take a duration of 0) |
| [`DELETE /timecodes/<no>/tracks/<key>/events/<id>`](https://garethnunns.github.io/ma3-rest-api/#/timecodes/deletetrackevent) | delete | Deletes it, and answers what it was. The `id`s after it in its sub-track move down one |
| [`GET /appearances`](https://garethnunns.github.io/ma3-rest-api/#/pools/listappearances) | read | Every appearance: `no`, `name`, `href`, `color` (`r`, `g`, `b`, `a` from 0 to 1, and `hex`), `imageColor`, `backColor` (hex), `imageMode` and its `image` |
| [`GET /macros`](https://garethnunns.github.io/ma3-rest-api/#/pools/listmacros) | read | Every macro: `no`, `name`, `href`, `appearance`, `note`, `lineCount` |
| [`GET /macros/<no>`](https://garethnunns.github.io/ma3-rest-api/#/pools/getmacro) | read | One macro, with its `lines`: each one's `no`, `command`, `wait`, `enabled` |
| [`GET /groups`](https://garethnunns.github.io/ma3-rest-api/#/pools/listgroups) | read | Every group: `no`, `name`, `href`, `appearance`, `note`, `fixtureCount` |
| [`GET /groups/<no>`](https://garethnunns.github.io/ma3-rest-api/#/pools/getgroup) | read | One group, with its `fixtures` in order: each one's `fid`, `cid`, `name`, `href` and `grid` place (`x`, `y`, `z`); a subfixture has no `fid`. Without selecting them, so the operator's selection is left alone. 500 at a time: `limit` and `offset` page through a big group |
| [`GET /presets`](https://garethnunns.github.io/ma3-rest-api/#/pools/listpresetpools) | read | Every preset pool (Dimmer, Position, Color and so on): `no`, `name`, `href`, `count` |
| [`GET /presets/<pool>`](https://garethnunns.github.io/ma3-rest-api/#/pools/getpresetpool) | read | One preset pool, by number or name (`/presets/4`, `/presets/Color`), with its `presets` |
| [`GET /pages`](https://garethnunns.github.io/ma3-rest-api/#/playback/listpages) | read | Every page: `no`, `name`, `href`, `executorCount` |
| [`GET /pages/<no>`](https://garethnunns.github.io/ma3-rest-api/#/playback/getpage) | read | One page, with its `executors`: each one's `no`, `id` (`1.101`), the `object` it runs, its `fader` (0 to 100), what its `key` and fader do (`faderFunction`), and whether it's `running` when it runs a sequence |
| [`GET /timers`](https://garethnunns.github.io/ma3-rest-api/#/pools/listtimers) | read | Every timer: `no`, `name`, `href`, `mode`, and `elapsed`, `remaining` and `countdown` as the timer shows them |
| [`GET /images`](https://garethnunns.github.io/ma3-rest-api/#/media/listimages), [`/gobos`](https://garethnunns.github.io/ma3-rest-api/#/media/listgobos), [`/symbols`](https://garethnunns.github.io/ma3-rest-api/#/media/listsymbols), [`/videos`](https://garethnunns.github.io/ma3-rest-api/#/media/listvideos), [`/sounds`](https://garethnunns.github.io/ma3-rest-api/#/media/listsounds), [`/meshes`](https://garethnunns.github.io/ma3-rest-api/#/media/listmeshes) | read | Every item of that media pool: `no`, `name`, `href`, `fileName`, `fileSize` (as grandMA3 shows it: `14kB`) and its `source` (`Showfile`, `Resource`, `NDI`). An empty pool is an empty list |
| [`GET /images/<no>`](https://garethnunns.github.io/ma3-rest-api/#/media/getimage) (and the others) | read | One item, with its `filePath`, on a console its `sftpPath` (where [SFTP](https://help.malighting.com/grandMA3/2.5/HTML/fm_sftp.html) finds the file, as `madata`), and whether it's a grandMA3 `resource`; an image's `width` and `height` when known, a video's or sound's `duration` (seconds) and `ndiSource`, a mesh's `vertices`, `triangles`, `dimension` and `boundingBox`. The file itself isn't served. To rename or delete one, `PATCH` or `DELETE` its `href` (`/show/MediaPools/Images/2`); `POST /show/MediaPools/Images` adds an empty one |
| [`GET /masters`](https://garethnunns.github.io/ma3-rest-api/#/playback/getmasters) | read | The masters, by pool (`grand`, `speed`, `playback`, `timing`, `selected`): each one's `no`, `name`, `href` and `value` from 0 to 100 |
| [`POST /sequences/<no>/<action>`](https://garethnunns.github.io/ma3-rest-api/#/control/sequencego) | playback | Plays a sequence as an operator would: `go` (`Go+`), `goback` (`Go-`), `pause`, `off`, and `goto` with `{"cue": 1.5}`. Answers the `command` it ran and grandMA3's `result`; one grandMA3 refuses is a 400 |
| [`POST /sequences/<no>/fader`](https://garethnunns.github.io/ma3-rest-api/#/control/sequencefader) | playback | Sets a fader: `{"value": 50}` for its master, or `"fader"`: `x`, `temp`, `rate`, `speed`, `crossfade` for another. Answers the `fader` and the `value` set: grandMA3 moves it once the request is answered |
| [`POST /pages/<page>/executors/<no>/<action>`](https://garethnunns.github.io/ma3-rest-api/#/control/executorgo) | playback | An executor (`/pages/1/executors/201/go`): `go`, `goback`, `pause`, `off`, `fader` as a sequence has, and `press` and `release`, which do what its key is set to: its custom command, or its key function (`Flash` and the others that act while held are on until released). A key set to `Goto` is a 400, as it asks for a cue |
| [`POST /masters/<pool>/<no>/fader`](https://garethnunns.github.io/ma3-rest-api/#/control/masterfader) | playback | Sets a master, by its pool as `GET /masters` names it (`/masters/grand/1/fader`) and number: `{"value": 50}` |
| [`POST /timecodes/<no>/<action>`](https://garethnunns.github.io/ma3-rest-api/#/control/timecodego) | playback | `go` plays it, `pause`, `off` stops it, and `goto` with `{"seconds": 12.5}` moves its cursor there |
| [`POST /timers/<no>/<action>`](https://garethnunns.github.io/ma3-rest-api/#/control/timergo) | playback | `go` starts it, `pause`, `off` stops it |
| [`POST /programmer/<mode>`](https://garethnunns.github.io/ma3-rest-api/#/control/programmermode) | playback | Turns `highlight`, `solo`, `freeze`, `preview` or `blind` on with `{"on": true}`, off with `{"on": false}`, or toggles it as its key does with no body. Answers the command it ran. Which are on can't be read back: grandMA3 shows them only on its screen |
| [`POST /programmer/clear`](https://garethnunns.github.io/ma3-rest-api/#/control/programmerclear) | playback | Clears as the Clear key does (the selection, then active values, then everything), or `{"scope": "selection"}`, `"active"` or `"all"` |
| [`POST /macros/<no>/go`](https://garethnunns.github.io/ma3-rest-api/#/control/macrogo) | playback | Runs it |
| [`GET /object`](https://garethnunns.github.io/ma3-rest-api/#/objects/getobject) | read | Any object of the show and its children: `class`, `name`, `no`, `addr`, `path`, `childCount`, `properties` (each as grandMA3 shows it), and `children` to the `depth` asked for (1 unless given, 10 at most). Find it by `path`, names or numbers from the root split by dots (`Patch.FixtureTypes.2`, `ShowData.DataPools.1.Sequences`; a number is a child's place from 1), or by `addr`, as an earlier answer gave it. `props=0` leaves the properties out, `only=NAME,FID` gives just those, `limit` is the most children of one object listed (200 unless given: a pool's are heavy), and `offset` skips that many of its own, to page through; `truncated` says there were more |
| [`GET /patch`](https://garethnunns.github.io/ma3-rest-api/#/patch/getpatch) | read | Every fixture of every stage, however it is grouped: `fid`, `cid`, `name`, `guid` (as MVR has it), `fixtureType` and `mode` (each with `no`, `name`, `addr`), `patch` (`universe`, `address`), `breaks`, `position` (metres), `rotation` (degrees), `stage`, `layer`, `subfixtures`. `patched=1` leaves out what isn't patched |
| [`GET /fixturetypes`](https://garethnunns.github.io/ma3-rest-api/#/patch/listfixturetypes) | read | Every fixture type with its modes |
| [`GET /fixturetypes/<no>/modes/<no>/pixels`](https://garethnunns.github.io/ma3-rest-api/#/patch/getmodepixels) | read | Where a DMX mode's pixels are: for each geometry with colour channels on it (each use of one through a geometry reference is a pixel of its own), the offsets of its `r`, `g`, `b` (and `w`, `a`) channels from 1, `rFine` and so on for 16 bit, its `grid` place and `position`. With the mode's `footprint` and `bits` |
| [`PATCH /object`](https://garethnunns.github.io/ma3-rest-api/#/objects/updateobject) | update | Sets the body's `properties` (`{"properties": {"Name": "Wash 1"}}`) on the object found as `GET /object` finds it, and answers it |
| [`POST /object/children`](https://garethnunns.github.io/ma3-rest-api/#/objects/addobjectchild) | create | Adds a child to the object, with the body's `properties` set on it |
| [`DELETE /object`](https://garethnunns.github.io/ma3-rest-api/#/objects/deleteobject) | delete | Deletes the object |
| [`POST /command`](https://garethnunns.github.io/ma3-rest-api/#/commands/runcommand) | create, update and delete | Runs `{"command": "..."}` as typed on the command line |

Each request is answered on grandMA3's own thread, between its frames, so keep them small: the whole patch of a show of 640 fixtures took 0.66 s to answer, and the console stands still for that long.

## Contributing

Bug reports, ideas and pull requests are welcome: [CONTRIBUTING.md](CONTRIBUTING.md) covers running the tests, changing the logo and the rest.

## Licence

MIT: see [LICENSE](LICENSE).
