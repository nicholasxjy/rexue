# Rexue

Rexue is a Rex Lua extension. The two Command Palette actions are defined in `rexue.lua`.

- Use Git's worktree registry for checkout identity. Apply the managed directory layout when creating a checkout and checking deletion eligibility.
- Keep path arguments separate. Never interpolate project paths, selections or branch names into shell commands.
- Labels are display data. Keep full session, window and block IDs and recheck live state before closing anything.
- Keep the settings and registration in `examples/` consistent with the README and tests.
- Run `python3 tests/acceptance.py` for isolated acceptance with real Git and a private Rex server. See the README for the native client checks. Report the two kinds of evidence separately.
