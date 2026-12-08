# What grandMA3 does

What grandMA3 has been seen to do that its documentation doesn't say, or says differently. Add to it whenever grandMA3 surprises you, with the version it was seen on. The harness's fake show follows what's here.

Seen on grandMA3 onPC 2.5.1 unless it says otherwise; every route answered the same on 2.5.1.1, and on onPC 2.4.2.2 (`tests/live.lua` all passed, none slow).

## Plugins

- Each call of a plugin is a fresh run of its `Main`, but the file's upvalues are shared between calls. That's how a second call (`Plugin "MA3 REST API" "stop"`) reaches the running server.
- grandMA3 keeps the copy of the Lua it imported, not the file: a change to the file needs the plugin imported again.
- `coroutine.yield(seconds)` hands control back to grandMA3 for that long. A plugin that loops without yielding freezes the console.
- LuaSocket is there, as `require 'socket'`. With `settimeout(0)` on the server, `accept()` answers at once, so the loop can yield between checks.
- A plugin isn't running after a show is loaded or grandMA3 restarts: it has to be started again.
- `Import Plugin <no>` into an empty slot, while a plugin of the same name is still in the pool, names the new one `<name>#2`, and `Plugin "<name>"` won't find it until it is labelled back (`Label Plugin <no> "<name>"`). Seen on 2.4.2.2.
- grandMA3 2.5 runs Lua 5.5, where a `for` loop's variable is read-only: assigning to one won't compile there, though it does in the Lua 5.4 the tests use.
- grandMA3 2.4 runs Lua 5.4 (seen on 2.4.2.2), as the tests do.
- Lua runs about a hundred times slower in grandMA3 than on its own: a million additions take 640 ms, a hundred thousand `string.format`s 190 ms. Encoding JSON is most of what a big answer costs (about 1 ms for every 1.4 KB), so answers that list everything stay lean, and the detail is in the route for one.

## The plugin's window

- `MessageBox` shows its tick boxes (`states`) sorted by name, in a grid of its own: their order and layout can't be set. A window built from UI objects can: a `BaseInput` on `GetFocusDisplay().ScreenOverlay`, with a `TitleBar`, a `DialogFrame` and `UILayoutGrid`s of `CheckBox`es, `LineEdit`s and `Button`s. A control's `PluginComponent` is the plugin's component (`select(4, ...)`) and its `Clicked` a name in the plugin's signal table (`select(3, ...)`). A `CheckBox` doesn't tick itself: its handler flips `State`. Closing it with its ✕ removes it from the overlay, which is how the plugin sees it was closed.
- A row sized `Content` crops text over two lines: size it `Fixed` to the lines it holds.
- Colours are the theme's, `Root().ColorTheme.ColorGroups.<group>.<name>`, given as handles: `Button.BackgroundPlease` is the green of Please, `Button.BackgroundClear` red, `Global.SuccessText` green, `Global.LabelText` grey, `Global.Bright` white.
- A `Button`'s `Icon` is centred under its text unless `IconAlignmentH` is `Left`; then `IconOffsetH` moves it in from the edge, and the text stays put. Fonts are `Regular9` to `Regular32`, `console8` to `console32` and one `Medium20`, the nearest to bold.
- A ticked `CheckBox` is drawn in its `ActiveBackColor` and `ActiveTextColor` (yellow), not its `BackColor` and `TextColor`, and its tick in `SelectedIconColor` (yellow too; `ActiveIconColor` does nothing to it).
- A picture in the UI is a texture from `Root().GraphicsRoot.TextureCollect.Textures`. An Image from the show's pool isn't drawn as a `Texture` or `Icon`. A `Texture` appended while grandMA3 runs does load, if its `FileName` is a TGA under `GetPath(Enums.PathType.Textures)` (grandMA3's own `shared/resource/textures`, per version; a subfolder is fine): a PNG there draws nothing. Textures added that way are gone when grandMA3 restarts.
- `Root().Interfaces` lists the computer's network interfaces, each with `Link` (`Yes` or `No`) and `NetworkIP` children with their `IP`: what the window lists it as running on.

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
- `sequence:IsRunningPlayback()` says whether it's running. `HasActivePlayback()` does too, but on 2.5.1.1 writes `LUA API function "HasActivePlayback" is deprecated` to the System Monitor each time, so a list of every sequence floods it. `sequence.CurrentCue` is its current cue, as an object, whether it's running or not. `sequence:GetFader({})` is its master level, 0 to 100.
- `SelectedSequence()` and `CurrentExecPage()` are the selected sequence and the executor page in use.
- `object:ToAddr()` is its command-line address: `Sequence 7`, `Page 30.101`, `Macro 1`, `Timecode 1`, `Timer 1`, `Master 2.1` (the grand master). A cue's is `Sequence 1.1000`, its `no`, so a cue is addressed by hand: `Sequence 1 Cue 1`.
- `GetFader({token = ...})` and `SetFader({value, token, faderEnabled})` take `FaderMaster`, `FaderX`, `FaderTemp`, `FaderRate`, `FaderSpeed`, `FaderCrossFade`; an unknown token is read as the master, without an error. Masters answer `GetFader` too.
- `Cmd` answers `OK` on 2.5.1.1 (not `Ok`), `Failed` for a `Go+` past the last cue, and `Object not found` for what isn't there.
- What a command or `SetFader` does shows only once the Lua that ran it hands control back to grandMA3: read straight after, in the same request, a sequence is still where it was and a fader still says its old value.
- `Go+`, `Go-`, `Goto Sequence 7 Cue 3`, `Pause` and `Off` on a sequence, `Go+ Page 1.101` and `Off Page 1.101` on an executor, all do what they say. `Off` puts its rate fader back to 50. Storing a cue starts the sequence running.
- `SetFader` without a token sets the master; an executor's fader is its sequence's master. What it reads back is a float a little under what was set (`59.999996`).
- An executor's key: `KeyPress` is its function (`Top`, `Go+`, `Flash`), `KeyUnpress` what it does on release, and with `KeyUseCustomCommand` `Yes`, `KeyCommand` is run instead: read back with the executor in it already (`Goto Cue 3` reads `Goto Page 9001.101 Cue 3`), as `KeyAddExecutor` is `Yes`. On the command line, `Flash`, `Temp` and `Black` take `On` and `Off` (`Flash Page 1.101` alone latches it on), and `Swop` is `Swap` (`Swop On` isn't found). `Select Page 1.101` makes it the selected sequence.
- `Highlight`, `Solo`, `Freeze`, `Preview` and `Blind` each toggle alone and take `On` and `Off`. grandMA3 adds the default object to a keyword that can take one: `Highlight On` runs as `Highlight On Selection`, `Solo On` as `Solo On Selection`, `Freeze On` as `Freeze On Executor`. Which are on can't be read from Lua: only the command line's status bar shows them, as `StatusIcon`s (`Highlight`, `Solo`, `Blind`, `Preview`) whose `Visible` follows a redraw or more late, on the focused display; Freeze has no icon. `Clear` clears as the key does (selection, then active values, then all); `ClearSelection`, `ClearActive` and `ClearAll` each do one.
- A timer: `Go+` starts it, `Pause` holds it, `Off` resets it to `0.00`. `HasActivePlayback()` and `IsRunningPlayback()` answer nothing at all on one.
- A page's children are its `Executor`s, numbered as on the console (101 and up), each with the `Object` assigned to it and `GetFader({})`.

## Timecodes

- A timecode holds track groups, each of tracks: a marker track (no target) and those driving a `Target` (a sequence, say). A track holds time ranges, each of `CmdSubTrack`s, each of `CmdEvent`s.
- An event's `time` is seconds from the timecode's start, and set as seconds (`'5.5'`). Its `Token` is what it fires: a number natively, `Go+` shown; setting it (`'Goto'`, `'Off'`) renames the event to match. Its `CueDestination` is the cue, as an object, and has to be set as one (`event.CueDestination = cue`): given as text, `'3'` is read as Root's third child (Interfaces) and `'Cue 3'` as nothing. Events aren't always in time order.
- `Acquire()` on a `CmdSubTrack` adds an event (`Go+`, no cue), and on the `MarkerTrack` a `Marker`. A marker holds `Start` (ticks natively, seconds shown and set) and `Duration` (seconds); a new one's duration is `57595d15h36m12.00`, grandMA3's no length, and it won't take `0` or `0.0` back, only `0.01` and up.
- A cue part's `CueInFade`, `CueOutFade`, `CueInDelay` and `CueOutDelay` are set as seconds (`'2.5'`).
- `RawOffsetTCSlot` is the offset in ticks, 2^24 a second. `Duration` can be nonsense (`57595d15h36m12:00`).
- `SelectedTimecode()` is the timecode selected by the user running the plugin.
- `Cursor` is where a timecode is, as it shows it (`4m14:28`: minutes, seconds and frames at its readout's rate; `12:15` is 12.5 s at 30 fps), with or without the display role. Setting it to seconds (`'12.5'`) moves it, playing or not; `Goto Timecode 1 Time 20` answers `OK` but doesn't. `Go+` and `Off` start and stop one (its `HasActivePlayback()`), but an empty one has no length, so its cursor can't move until it has a `Duration`.

## Other pools

- An appearance's `Color` is `"r,g,b,a"`, each 0 to 1; `ImageRGBA` and `BackRGBA` are hex (`FFFFFFFF`), or `None`. `Image` is the image, as an object.
- `Get(name)` without the display role gives a setting with a list of choices as a number that means nothing on its own (`PresetMode` 1 for "Selective"): read those displayed.
- A timer's own numbers aren't always seconds: one counting down from `2:00.00` says `2`, another showing `10.00` says `10`. Its times are read as displayed.
- A group's fixtures are in `group.selectiondata`, a plain Lua table, one entry for each fixture in the group's order: `sf_index`, its subfixture index, and `grid` (`x`, `y`, `z`, `inv`, `x_inv`, `y_inv`, `z_inv`). `GetSubfixture(sf_index)` gives the fixture, or the pixel subfixture (no `fid`, named like `[Instance4#3]`). It doesn't change the selection. `Get('SelectionData')` gives an empty string, `GetReferences()` and `GetDependencies()` empty tables, so only the property itself has them. A group of pixels can hold 11,000: listing 2000 of them, `href`s and all, took 0.8 s.
- A master's `NormedValue` is its level, 0 to 100. Masters are in pools by kind (`Grand`, `Speed`, `Playback`, `Timing`, `Selected`).

## Media

- `ShowData().MediaPools` holds Gobos (`GoboImages`, 811 of grandMA3's own), Symbols, Images, `MeshImagePool` (mesh textures), Videos and Sounds; the 3D meshes are in `ShowData().Meshes`. Each item has `FileName`, `FilePath`, `FileSize` (`14kB`), `Source` (`Showfile`, `Resource`, `NDI`) and `IsResource`; an NDI video's `FileName` is its source's.
- `FileContent` is there, but stops at the file's first zero byte however it's read (`Get`, the display role, the field): 8 bytes of a 14 kB PNG. A file can't be served from it.

## Variables

- `GetVar` answers nothing at all, not even `nil`, for a variable that isn't set, so pass its answer on with care: `tonumber(GetVar(...) or '')`.

## Images

- An Image's `FileSize` is how to tell it loaded: empty or `0` means it didn't. Setting `FilePath` and `FileName` isn't relied on to load it: if it hasn't, the plugin falls back to `Import Image ... /File ... /Path ... /NoConfirm`.

## The network

- Chrome asks a page from elsewhere on the network (a Disguise Designer plugin, say) for `Access-Control-Allow-Private-Network: true` before it lets it reach the console.

## What it's running on

- `HostType()` is `onPC` on onPC and `HostOS()` `Windows`; `HostSubType()` is `Undefined` there (on a console it names the model). Seen on onPC 2.5.1.1.
- `GetPath(Enums.PathType.Library)` is `C:/ProgramData/MALightingTechnology/gma3_library` on onPC; a media item's `FilePath` is its folder (`.../gma3_library/media/images`), with `FileName` separate. Not every `PathType` name exists: `Images`, `Shows`, `Plugins` and `Media` are nil.
- A console's SFTP (user and password `madata`) shows grandMA3's own folder, the one `gma3_library` is in, as `/`. onPC doesn't serve SFTP.
- The Command Line History and System Monitor draw nothing for characters their font hasn't got: a line of block characters (`█`, `▀`) prints as a blank line. `#` and `@` draw.
- `Printf` and `ErrPrintf` (red) write to the command line history and the System Monitor; `Echo` and `ErrEcho` to the System Monitor alone.
- A mailbox script's `_ENV` isn't a plugin's: to change a global a plugin sees (to make it fail on purpose, say), set it on `_G`, and put it back.

## System Info

What the System Info window shows, read from Lua (onPC 2.5.1.1):
- `BuildDetails()` is a table: `BigVersion`, `CodeType`, `CompileDate` (`Oct  6 2026`, two spaces before a single-digit day), `CompileTime`, `GitHash`, `GitDate` (`2026-10-06 09:55:15 +0200`). `SerialNumber()`, `ReleaseType()` and `HostRevision()` (`Rev1`) are functions too.
- Parameters used is the LivePatch's `CountUIChannels` (with `CountFixtures`, `CountSubFixtures`); ShowData's `ParameterCount` is the Available figure (0 on onPC).
- Memory is `MemoryFootprint` and `MemoryLimit` in bytes, on ShowData and on its MediaPools.
- Drives are `Root().Temp.DriveCollect`'s children: `Name`, `DriveType` (`Internal`, `Removeable`, spelt so), and `FreeSpace`/`TotalSpace` rounded to GB; the methods `GetMBFreeSpace()` and `GetMBTotalSpace()` give MB. `SelectedDrive()` is the one selected.
- The network is `Root().MAnetSocket`: `HostName`, `Session`, `Status`, `PrimaryIP` (`No Cable` without one), `EnableSFTP` (Yes on onPC too), and `HostTypes`, one child per kind of station (`Console`, `onPC`, `PU`, `NetworkNode` and more) whose children are the stations in the session. System Info's bracketed counts (`0(8)`) aren't among them.
