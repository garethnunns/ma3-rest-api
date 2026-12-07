## What this changes

<!-- What it does, and why. If it fixes an issue, say which: Fixes #123 -->

## How it was tested

<!-- What you ran or tried, beyond the checks below: which grandMA3 version, onPC or a console, and roughly how big a show. -->

## Checklist

- [ ] `lua5.4 tests/harness.lua` passes
- [ ] Tests cover what's changed
- [ ] Tried in grandMA3 itself, not only the harness
- [ ] Anything that changes the show needs the right permission (create, update or delete)
- [ ] Nothing under `/api/v1` is renamed, removed or changes meaning - or, if it does, that's explained above
- [ ] If the logo changed, `assets/logo.svg`, `assets/logo.png` and the plugin were all updated (`python3 scripts/embed_logo.py`)
- [ ] The README and `docs/openapi.yaml` are updated if this changes what they describe

See [CONTRIBUTING.md](../CONTRIBUTING.md) for more.
