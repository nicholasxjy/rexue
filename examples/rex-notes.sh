# In Bash or Zsh, source examples/rex-notes.sh after registering rexue_notes.
# Use `command rex` to bypass this function or `unset -f rex` to remove it.
if alias rex >/dev/null 2>&1 || typeset -f rex >/dev/null 2>&1; then
    printf '%s\n' 'Rexue Notes skipped: rex is already an alias or function.' >&2
    return 1
fi

rex() {
    if [ "${1-}" = notes ]; then
        shift
        if [ "$#" -eq 0 ]; then
            command rex do rexue_notes >/dev/null
            return $?
        fi
        set -- do rexue_notes "$@"
    fi
    command rex "$@"
}
