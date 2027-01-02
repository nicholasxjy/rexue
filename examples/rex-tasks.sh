# In Bash or Zsh, source examples/rex-tasks.sh after registering rexue_tasks.
# Use `command rex` to bypass this function or `unset -f rex` to remove it.
if alias rex >/dev/null 2>&1 || typeset -f rex >/dev/null 2>&1; then
    printf '%s\n' 'Rexue Tasks skipped: rex is already an alias or function.' >&2
    return 1
fi

rex() {
    if [ "${1-}" = tasks ]; then
        shift
        if [ "$#" -eq 0 ]; then
            command rex do rexue_tasks >/dev/null
            return $?
        fi
        set -- do rexue_tasks "$@"
    fi
    command rex "$@"
}
