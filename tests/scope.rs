use clap::{CommandFactory, Parser};
use rexue::{cli::Cli, config::Config};
use std::fs;

fn load(text: &str) -> anyhow::Result<Config> {
    let dir = tempfile::tempdir()?;
    let path = dir.path().join("rexue.toml");
    fs::write(&path, text)?;
    Config::load(Some(&path))
}

#[test]
fn public_commands_cover_only_sessions_worktrees_and_completion() {
    let command = Cli::command();
    let names: Vec<_> = command
        .get_subcommands()
        .filter(|sub| !sub.is_hide_set())
        .map(|sub| sub.get_name())
        .collect();
    assert_eq!(
        names,
        [
            "list",
            "connect",
            "picker",
            "preview",
            "last",
            "worktree",
            "rename",
            "completion"
        ]
    );
    for removed in [
        "root", "r", "window", "w", "clone", "cl", "mkdir", "md", "doctor", "cache",
    ] {
        assert!(
            Cli::try_parse_from(["rexue", removed]).is_err(),
            "{removed}"
        );
    }
    for args in [
        vec!["list", "--panes"],
        vec!["list", "--zoxide"],
        vec!["list", "--config"],
        vec!["list", "--hide-duplicates"],
        vec!["picker", "--zoxide"],
        vec!["picker", "--config"],
        vec!["picker", "--no-cache"],
        vec!["list", "--tmux"],
        vec!["connect", "project", "--switch"],
        vec!["rename", "project", "--enrich"],
    ] {
        assert!(Cli::try_parse_from(std::iter::once("rexue").chain(args)).is_err());
    }
    assert!(Cli::try_parse_from(["rexue", "rename", "project", "--to", "new name"]).is_ok());
}

#[test]
fn picker_shortcuts_can_preserve_the_invoking_pane() {
    let cli =
        Cli::try_parse_from(["rexue", "picker", "--focus-pane", "block:origin-full"]).unwrap();
    let Some(rexue::cli::Commands::Picker(args)) = cli.command else {
        panic!("expected picker");
    };
    assert_eq!(args.focus_pane.as_deref(), Some("block:origin-full"));
}

#[test]
fn removed_configuration_is_rejected_without_compatibility_mapping() {
    for setting in [
        "vcs='git'",
        "terminal='Rex'",
        "[[window]]\nname='editor'",
        "[default_session]\nwindows=['editor']",
        "[tui]\nshow_windows=true",
        "[tui]\ngroup_separator=true",
        "[tui]\ngroup_separator=false",
        "[tui]\nwindow_name_format='{name}'",
        "[icons.tmux]\nicon='X'",
        "sort_order=['tmux']",
        "sort_order=['zoxide']",
        "[icons.zoxide]\nicon='X'",
        "cache=true",
        "[frecency]\nlist_command='true'",
        "[icons.rex-block]\nicon='X'",
        "[[worktree]]\npath='/project'\nbase_branch='main'",
    ] {
        assert!(
            load(&format!("strict_mode=true\n{setting}")).is_err(),
            "{setting}"
        );
    }
    let ignored = load("vcs='git'\nterminal='Rex'\n[[window]]\nname='editor'\n[default_session]\nwindows=['editor']").unwrap();
    assert!(ignored.session.is_empty());
    let ignored = load("[tui]\ngroup_separator=true\nshow_icons=false").unwrap();
    assert!(!ignored.tui.show_icons);
}

#[test]
fn session_wildcard_metadata_and_startup_inherit_without_window_templates() {
    let cfg = load(
        r#"
strict_mode=true
[default_session]
startup_command='default'
preview_command='default-preview'
[[wildcard]]
pattern='/projects/**'
startup_command='wildcard'
preview_command='wildcard-preview'
icon='G'
[[wildcard]]
pattern='/projects/**'
startup_command='wrong-second'
[[session]]
name='app'
path='/projects/app'
startup_command=''
preview_command=''
alias='a'
alias_auto_connect=true
"#,
    )
    .unwrap();
    let resolved = cfg.resolve("/projects/app".as_ref(), Some("app")).unwrap();
    assert_eq!(resolved.startup_command.as_deref(), Some("wildcard"));
    assert_eq!(
        resolved.preview_command.as_deref(),
        Some("wildcard-preview")
    );
    let entries = cfg.entries().unwrap();
    assert_eq!(entries[0].icon.as_deref(), Some("G"));
    assert_eq!(entries[0].alias.as_deref(), Some("a"));
    assert!(entries[0].alias_auto_connect);
    let json = serde_json::to_value(&entries[0]).unwrap();
    assert!(json.get("window_names").is_none());
    assert!(json.get("active_window_name").is_none());
}

#[test]
fn imports_append_session_wildcard_and_worktree_definitions_once() {
    let dir = tempfile::tempdir().unwrap();
    let imported = dir.path().join("projects.toml");
    fs::write(&imported, "import=['missing.toml']\n[default_session]\nstartup_command='ignored'\n[[session]]\nname='imported'\npath='/imported'\n[[wildcard]]\npattern='/imported/**'\nicon='I'\n[[worktree]]\npath='/imported/repository'\n").unwrap();
    let config = dir.path().join("rexue.toml");
    fs::write(&config, format!("strict_mode=true\nimport=[{}]\n[default_session]\nstartup_command='main'\n[[session]]\nname='main'\npath='/main'\n", serde_json::to_string(&imported).unwrap())).unwrap();
    let cfg = Config::load(Some(&config)).unwrap();
    assert_eq!(
        cfg.session
            .iter()
            .map(|s| s.name.as_str())
            .collect::<Vec<_>>(),
        ["main", "imported"]
    );
    assert_eq!(cfg.default_session.startup_command.as_deref(), Some("main"));
    assert_eq!(cfg.wildcard.len(), 1);
    assert_eq!(cfg.worktree[0].path, "/imported/repository");
}

#[test]
fn picker_tab_visibility_defaults_to_false_and_requires_a_boolean() {
    for text in [
        "",
        "strict_mode=true\n[tui]",
        "strict_mode=true\n[tui]\nshow_tabs=false",
    ] {
        assert!(!load(text).unwrap().tui.show_tabs);
    }
    assert!(
        load("strict_mode=true\n[tui]\nshow_tabs=true")
            .unwrap()
            .tui
            .show_tabs
    );
    for value in ["''", "'false'", "0", "[]"] {
        assert!(
            load(&format!("[tui]\nshow_tabs={value}")).is_err(),
            "{value}"
        );
    }
}

#[test]
fn picker_initial_expansion_distinguishes_omitted_and_explicit_booleans() {
    for (text, expected) in [
        ("", None),
        ("strict_mode=true\n[tui]", None),
        (
            "strict_mode=true\n[tui]\nexpand_all_on_start=true",
            Some(true),
        ),
        (
            "strict_mode=true\n[tui]\nexpand_all_on_start=false",
            Some(false),
        ),
    ] {
        assert_eq!(load(text).unwrap().tui.expand_all_on_start, expected);
    }
    for value in ["''", "'false'", "0", "[]"] {
        assert!(
            load(&format!("[tui]\nexpand_all_on_start={value}")).is_err(),
            "{value}"
        );
    }
}

#[test]
fn picker_keybindings_keep_defaults_and_override_individual_actions() {
    let defaults = load("strict_mode=true").unwrap();
    assert_eq!(defaults.tui.keybindings.keys("rename"), ["ctrl-r"]);
    assert_eq!(
        defaults.tui.keybindings.keys("cancel"),
        ["esc", "ctrl-c", "ctrl-g", "ctrl-q"]
    );
    assert_eq!(defaults.tui.keybindings.keys("select_2"), ["2"]);
    assert_eq!(defaults.tui.keybindings.keys("toggle_agents"), ["@"]);
    assert_eq!(defaults.tui.keybindings.keys("expand"), ["ctrl-alt-l"]);
    assert_eq!(defaults.tui.keybindings.keys("collapse"), ["ctrl-alt-h"]);
    assert_eq!(
        load("[tui.keybindings]")
            .unwrap()
            .tui
            .keybindings
            .keys("toggle_agents"),
        ["@"]
    );
    assert!(
        load("[tui.keybindings]\ntoggle_agents=[]")
            .unwrap()
            .tui
            .keybindings
            .keys("toggle_agents")
            .is_empty()
    );
    let configured = load("strict_mode=true\n[tui.keybindings]\nrename=['alt-r', 'f2']\ntoggle_agents=['alt-a']\ntoggle_preview=[]\nexpand=['alt-l']\ncollapse=[]\nselect_2=['alt-2', 'f3']\naccept=['return']\n").unwrap();
    assert_eq!(configured.tui.keybindings.keys("toggle_agents"), ["alt-a"]);
    assert_eq!(configured.tui.keybindings.keys("expand"), ["alt-l"]);
    assert!(configured.tui.keybindings.keys("collapse").is_empty());
    assert_eq!(configured.tui.keybindings.keys("rename"), ["alt-r", "f2"]);
    assert!(configured.tui.keybindings.keys("toggle_preview").is_empty());
    assert_eq!(configured.tui.keybindings.keys("accept"), ["enter"]);
    assert_eq!(configured.tui.keybindings.keys("remove"), ["ctrl-x"]);
    assert_eq!(
        load("[tui.keybindings]")
            .unwrap()
            .tui
            .keybindings
            .keys("rename"),
        ["ctrl-r"]
    );
}

#[test]
fn picker_keybindings_reject_invalid_keys_types_and_conflicts() {
    for settings in [
        "rename='alt-r'",
        "rename=['']",
        "rename=['ctrl-nope']",
        "rename=['ctrl-alt-space']",
        "rename=['ctrl-alt-/']",
        "rename=['start']",
        "rename=['ctrl-r:execute(touch INJECTED)']",
        "rename=['alt-r', 'alt-r']",
        "rename=['ctrl-x']",
        "rename=['ctrl-alt-h']",
        "rename=['ctrl-alt-backspace']",
        "rename=['ctrl-alt-l']",
        "rename=['ctrl-m']",
        "accept=['enter', 'return']",
        "confirm_yes=['ctrl-i']",
        "select_2=['1']",
        "confirm_yes=['tab']",
        "cancel=['ctrl-j']",
        "toggle_agents=['ctrl-r']",
        "rename=['@']",
    ] {
        assert!(
            load(&format!("[tui.keybindings]\n{settings}")).is_err(),
            "{settings}"
        );
    }
    assert!(load("[tui.keybindings]\nrename=['alt-backspace']").is_ok());
    assert!(load("strict_mode=true\n[tui.keybindings]\nrenmae=['f2']").is_err());
    let ignored = load("[tui.keybindings]\nrenmae=['f2']").unwrap();
    assert_eq!(ignored.tui.keybindings.keys("rename"), ["ctrl-r"]);
    // These pairs belong to different picker contexts and may share keys.
    assert!(
        load("[tui.keybindings]\nrename=['ctrl-r']\nrefresh=['ctrl-r']\nconfirm_yes=['ctrl-r']")
            .is_ok()
    );
}

#[test]
fn editable_configuration_example_loads_with_keybinding_defaults() {
    let cfg = load(include_str!("../examples/rexue.toml")).unwrap();
    assert!(!cfg.tui.show_tabs);
    assert_eq!(cfg.tui.expand_all_on_start, None);
    assert_eq!(cfg.tui.keybindings.keys("rename"), ["ctrl-r"]);
    assert_eq!(cfg.tui.keybindings.keys("toggle_agents"), ["@"]);
    assert_eq!(cfg.tui.keybindings.keys("expand"), ["ctrl-alt-l"]);
    assert_eq!(cfg.tui.keybindings.keys("collapse"), ["ctrl-alt-h"]);
}

#[test]
fn picker_defaults_and_numeric_normalization_survive_config_loading() {
    let cfg = load("strict_mode=true\ndir_length=-1\ngit_dir_length=0\n[tui]\nprompt=''\npointer='too wide'\npreview_width=1000\npreview_min_width=-1\nalias_auto_connect_delay='-1ms'").unwrap();
    assert_eq!((cfg.dir_length, cfg.git_dir_length), (1, 1));
    assert_eq!(cfg.tui.prompt, "> ");
    assert_eq!(cfg.tui.pointer, "> ");
    assert_eq!(
        (cfg.tui.preview_width, cfg.tui.preview_min_width),
        (90, 100)
    );
}
