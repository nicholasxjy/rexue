# In Nushell, source examples/rex-tasks.nu after registering rexue_tasks.
def --wrapped "rex tasks" [...args] {
    if ($args | is-empty) {
        ^rex do rexue_tasks out> /dev/null
    } else {
        ^rex do rexue_tasks ...$args
    }
}
