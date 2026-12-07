---
description: Copy the plugin into grandMA3's plugin library, ready to import
---
Copy the plugin into grandMA3's plugin library on this computer, to try it in grandMA3.

1. **Check it**: `lua5.4 tests/harness.lua`. If it fails, stop and say what, rather than install it.
2. **Copy it**: `MA3RestAPI.lua` and `MA3RestAPI.xml` into the plugin library, replacing what's there:
   - onPC on Windows: `C:\ProgramData\MALightingTechnology\gma3_library\datapools\plugins`
   - onPC on macOS: `~/MALightingTechnology/gma3_library/datapools/plugins`
   If neither is there, stop and ask where grandMA3 is.
3. **Say what to do in grandMA3**: grandMA3 keeps the copy it imported, so the plugin has to be imported again (edit its pool item, Import, **MA3 REST API**), then started. Say what's in it that isn't committed, if anything.
