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
4. **Import it again and restart it, if grandMA3 can be reached.** grandMA3 keeps the copy it imported, so the plugin has to be imported again and restarted. If the ClaudeMailbox plugin is running in grandMA3 (its `heartbeat` file under the plugin library is under 15 s old: `claude_mailbox/v25` for grandMA3 2.5, `claude_mailbox` itself for 2.4), do it through that, but only if the plugin was running (`GET http://127.0.0.1:<port>/api/v1/info` answers; its port is in the window, 8089 unless changed): it starts with what's allowed in its window, as before. A request is Lua written to `requests/<id>.tmp`, then renamed to `<id>.lua`; its answer is `responses/<id>.json`. Send each step on its own, about 2 s apart, as one sent too soon after the last doesn't take:
   1. `return Cmd('Plugin "MA3 REST API" "stop"')`
   2. Find its pool number (`for _, p in ipairs(DataPool().Plugins:Children()) do if p.name == 'MA3 REST API' then return p.no end end`), then `return Cmd('Import Plugin <no> /File "MA3RestAPI.xml" /Overwrite /NoConfirm')`
   3. `CmdIndirect('Plugin "MA3 REST API" "start"')`
   Then check `/api/v1/info` answers again. Each request has globals of its own: setting one doesn't reach the plugin, but a table read from one (`MA3RestAPIState`) is the plugin's own.
5. **Otherwise, say what to do in grandMA3**: import it again (edit its pool item, Import, **MA3 REST API**), then start it. Either way, say what's in it that isn't committed, if anything.
