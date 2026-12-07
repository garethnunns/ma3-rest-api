# What grandMA3 does

What grandMA3 has been seen to do that its documentation doesn't say, or says differently. Add to it whenever grandMA3 surprises you, with the version it was seen on. The harness's fake show follows what's here.

Seen on grandMA3 onPC 2.5.1 unless it says otherwise.

## Plugins

- Each call of a plugin is a fresh run of its `Main`, but the file's upvalues are shared between calls. That's how a second call (`Plugin "MA3 REST API" "stop"`) reaches the running server.
- grandMA3 keeps the copy of the Lua it imported, not the file: a change to the file needs the plugin imported again.
- `coroutine.yield(seconds)` hands control back to grandMA3 for that long. A plugin that loops without yielding freezes the console.
- LuaSocket is there, as `require 'socket'`. With `settimeout(0)` on the server, `accept()` answers at once, so the loop can yield between checks.
- A plugin isn't running after a show is loaded or grandMA3 restarts: it has to be started again.
- grandMA3 2.5 runs Lua 5.5, where a `for` loop's variable is read-only: assigning to one won't compile there, though it does in the Lua 5.4 the tests use.
- Lua runs about a hundred times slower in grandMA3 than on its own: a million additions take 640 ms, a hundred thousand `string.format`s 190 ms. Encoding JSON is most of what a big answer costs (about 1 ms for every 1.4 KB), so answers that list everything stay lean, and the detail is in the route for one.

## Show data

- Reading a property an object doesn't have can throw, rather than answer nil: every read goes through `pcall`.
- Properties come back as grandMA3 displays them, units and padding included: `"  30.00°"`, `"1.00m"`, `"-7.676"`.
- An object with no name of its own comes back with one made up, in angle brackets: `"<Sequence 3>"`. A cue without one is just `Cue 1`.
- `Get(name)` without the display role answers grandMA3's own value: a cue part's `CueInFade` is `0.5`, where the displayed one is `"0.50"`.
- A pool holds only what's in it: `Children()` of the Sequences pool gives the sequences that exist, though `Count()` and the pool's `NO` say 9999. A child's place is not its number, so `DataPools.2` is the Preview pool, number 128. `no` is the number; `addr` uses it too (`14.14.128`).
- A patch address is `"<universe>.<address>"`, the address padded to three places: `"40.001"`.
- A fixture can hold grouped fixtures as well as its own subfixtures.
- A geometry's name, as a channel gives it, is the path through the geometries, the last one last: `"Geometry 6 'Body'.Beam 1 'Main Module'"`.
- Most pixel fixtures use one geometry through many geometry references. Each reference is a pixel of its own, its channels moved on by the reference's break offset, and placed by its grid position. The references' footprint can reach past the template's channels.

## Sequences and playback

- Every sequence starts with `OffCue` (no number) and `CueZero` (number 0); the cues after them are numbered in thousandths: cue 1 is `no` 1000, cue 1.5 is 1500.
- A cue's timing, command and note are on its parts, part 0 first. A part's `no` is its part number (0, 10, 15), not its place.
- `sequence:HasActivePlayback()` says whether it's running, and `sequence.CurrentCue` is its current cue, as an object, whether it's running or not. `sequence:GetFader({})` is its master level, 0 to 100.
- `SelectedSequence()` and `CurrentExecPage()` are the selected sequence and the executor page in use.
- A page's children are its `Executor`s, numbered as on the console (101 and up), each with the `Object` assigned to it and `GetFader({})`.

## Variables

- `GetVar` answers nothing at all, not even `nil`, for a variable that isn't set, so pass its answer on with care: `tonumber(GetVar(...) or '')`.

## Images

- An Image's `FileSize` is how to tell it loaded: empty or `0` means it didn't. Setting `FilePath` and `FileName` isn't relied on to load it: if it hasn't, the plugin falls back to `Import Image ... /File ... /Path ... /NoConfirm`.

## The network

- Chrome asks a page from elsewhere on the network (a Disguise Designer plugin, say) for `Access-Control-Allow-Private-Network: true` before it lets it reach the console.
