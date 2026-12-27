# In Nushell, source examples/rex-notes.nu after registering rexue_notes.
def --wrapped "rex notes" [...args] {
    if ($args | is-empty) {
        ^rex do rexue_notes out> /dev/null
    } else {
        ^rex do rexue_notes ...$args
    }
}
