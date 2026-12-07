---
description: Copy the plugin into grandMA3's plugin library, ready to import
---
Copy the plugin into grandMA3's plugin library on this computer, to try it in grandMA3.

1. **Check it**: `lua5.4 tests/harness.lua`. If it fails, stop and say what, rather than install it.
2. **Look first**: compare the library's `MA3RestAPI.lua` with `plugin/MA3RestAPI.lua`. If the library's has changes the repo hasn't (another session working on it there, say), bring them into the repo first, rather than overwrite them.
3. **Copy it**: `plugin/MA3RestAPI.lua` and `plugin/MA3RestAPI.xml` into the plugin library, replacing what's there:
   - onPC on Windows: `C:\ProgramData\MALightingTechnology\gma3_library\datapools\plugins`
   - onPC on macOS: `~/MALightingTechnology/gma3_library/datapools/plugins`
   If neither is there, stop and ask where grandMA3 is.
4. **Say what to do in grandMA3**: grandMA3 keeps the copy it imported, so the plugin has to be imported again (edit its pool item, Import, **MA3 REST API**), then started. Say what's in it that isn't committed, if anything.
