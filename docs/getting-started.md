1. Unzip the download and put `MAson.lua` and `MAson.xml` in grandMA3's plugin library:
   - onPC on Windows: `C:\ProgramData\MALightingTechnology\gma3_library\datapools\plugins`
   - onPC on macOS: `~/MALightingTechnology/gma3_library/datapools/plugins`
   - A console: `grandMA3/gma3_library/datapools/plugins` on a USB stick
2. In grandMA3, edit an empty Plugins pool item, choose Import and pick **MAson** (or `Import Plugin <no> /File "MAson.xml"`).
3. Tap it. Its window starts and stops it, says the addresses it can be reached on, and sets its port (8089 unless changed) and what it allows. It has to be started again after loading a show or restarting grandMA3.

`Plugin "MAson" "start"` and `"stop"` do the same without the window, and `Plugin "MAson" "8090"` starts it on another port. The port and what it allows are kept in the show's global variables (`MAson_*`).

The first time it starts in a show it adds its logo: an Image and an Appearance named MAson, put on its pool item.

Reading is always allowed; creating, updating, deleting and playback are each off until allowed in its window. The [API docs](https://garethnunns.github.io/mason/) have every route, what it takes and what it answers, and the [README](https://github.com/garethnunns/mason#routes) lists them.
