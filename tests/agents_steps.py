"""Unit tests for rexue_agents_steps.lua on the isolated Rex Lua runtime."""

import unittest

from acceptance import RexueBase


class AgentsSteps(RexueBase):
    def check(self, body):
        self.rex("do", "-e", """
            local steps = dofile(rex.fs.home_dir() .. '/rexue_agents_steps.lua')
        """ + body + "\nreturn {ok=true}")

    def test_six_cli_trajectories_noise_and_utf8_safety(self):
        self.check(r"""
            local bar = string.rep("─", 78)
            local function run(agent, frames)
              local st = steps.new_state()
              for _, f in ipairs(frames) do
                steps.ingest_frame(st, agent, f, 1000)
              end
              local out = {}
              for _, e in ipairs(st.ring) do out[#out + 1] = e.text end
              return st, table.concat(out, "\n")
            end
            local function assert_no_fffd(s, ctx)
              assert(not s:find("\239\191\189", 1, true), "U+FFFD found in " .. ctx .. ": " .. s)
            end

            -- 1. Claude: multi-step + diff flood + footer chrome
            local _, claude = run("claude", {
              table.concat({
                "╭─ Claude Code v2.1 ──────────────────────────────────╮",
                "│ ~/projects/app                                      │",
                "╰─────────────────────────────────────────────────────╯",
                "⏺ Reading rexue_agents.lua",
                "⠋ Thinking… (1s · ↑ 120 tokens)",
                bar, "> ", bar,
                "  ? for shortcuts · shift+tab to accept edits · ctrl+c to exit",
              }, "\n"),
              table.concat({
                "⏺ Bash(pytest tests/acceptance.py)",
                "  ⎿  FAIL: missing tail",
                "@@ -1,4 +1,6 @@",
                "+    local noise_var = 1",
                "-    local old_var = 0",
                "  ? for shortcuts · shift+tab to accept edits · ctrl+c to exit",
              }, "\n"),
              "⏺ Editing rexue_agents.lua\n  ⎿  12 passed in 1.4s\n",
            })
            assert(claude:find("Reading rexue_agents.lua", 1, true), claude)
            assert(claude:find("FAIL: missing tail", 1, true), claude)
            assert(claude:find("12 passed in 1.4s", 1, true), claude)
            assert(not claude:find("shift+tab", 1, true), claude)
            assert(not claude:find("noise_var", 1, true), claude)
            assert_no_fffd(claude, "claude")

            -- 2. Codex: spinner + diff + CJK summary
            local _, codex = run("codex", {
              "• Inspecting git status\n⠋ Working (0s • esc to interrupt)\n› Ask Codex to do anything\n  tab to queue · 100% context left · ? for shortcuts",
              "• Ran npm test\n  └ 18 passed, 0 failed\n+const diff_noise = 1;\n已修复窄屏截断问题，并补充了 CJK 宽度测试。",
            })
            assert(codex:find("Inspecting git status", 1, true), codex)
            assert(codex:find("18 passed", 1, true), codex)
            assert(codex:find("已修复窄屏截断问题", 1, true), codex)
            assert(not codex:find("tab to queue", 1, true), codex)
            assert(not codex:find("diff_noise", 1, true), codex)
            assert_no_fffd(codex, "codex")

            -- 3. Agy: ANSI/OSC/Kitty APC injection + CJK quoted prompt suppression + real action summary
            local _, agy = run("agy", {
              table.concat({
                "  │ 2. 原生 Rex.app 检查清单与结果",
                "> 按照重写prompt来实现",
                "▸ Reading rexue_agents.lua (lines 1-800)",
                "\27[31mError: unknown flag: --json\27[0m\27]2;EVIL_TITLE\7\27_Ga=T,f=100;AAAA\27\\",
                "▾ 15 more actions (1 read, 2 edits, 11 commands, 1 tool: 3 failed) …",
                "──── ctx 29% ────",
                "󰉋 ~/Projects/rexue |  main | ● working",
                "Orchestrator (Neon) | default | ██░░░░ 29% | In:146k | Cache:1.6M | Out:41.1k",
              }, "\n"),
            })
            assert(agy:find("Reading rexue_agents.lua", 1, true), agy)
            assert(agy:find("Error: unknown flag: --json", 1, true), agy)
            assert(agy:find("15 more actions", 1, true), agy)
            assert(not agy:find("EVIL_TITLE", 1, true), agy)
            assert(not agy:find("_Ga=T", 1, true), agy)
            assert(not agy:find("\27", 1, true), agy)
            assert(not agy:find("按照重写prompt", 1, true), agy)
            assert(not agy:find("原生 Rex.app 检查清单", 1, true), agy)
            assert(not agy:find("In:146k", 1, true), agy)
            assert_no_fffd(agy, "agy")

            -- 4. Pi: clean startup chrome emits zero false positives; real steps pass
            local _, pi_idle = run("pi", {
              table.concat({
                "  ────────────────────────────────────────────────────────────────────────────",
                "  ❯",
                "  ────────────────────────────────────────────────────────────────────────────",
                "   demo |  main         caller [OHY-2] | MCP 3 servers, 86 tools | Pi 1.12.0",
                "  GPT-6.3 Astra · ChatGPT | xhigh | ████████ 0% | In:0 | Out:0",
              }, "\n"),
            })
            assert(pi_idle == "", "expected empty pi idle, got: " .. pi_idle)
            local _, pi_run = run("pi", {
              "→ read rexue_notes.lua\n→ bash python3 tests/notes_store.py\nAll 14 tests OK",
            })
            assert(pi_run:find("read rexue_notes.lua", 1, true), pi_run)
            assert(pi_run:find("All 14 tests OK", 1, true), pi_run)

            -- 5. OpenCode: model status bar with ┃ MUST be suppressed; real tool step passes
            local _, oc = run("opencode", {
              table.concat({
                "   ┃  Ask anything… \"Fix a TODO in the codebase\"",
                "   ┃  Build auto · GPT-6.1 Sol · ChatGPT magpie · xhigh",
                "   ⊙ 3 MCP /mcps                                                          2.6.7",
                " ✓ Server  ○ UI  Theme  Tools  Experiments",
                "┃ Grep \"FORMAT_MAX_BYTES\" in rexue_agents.lua",
                "Permission required: Allow this command? [y/n]",
              }, "\n"),
            })
            assert(oc:find("Grep", 1, true), oc)
            assert(oc:find("Allow this command?", 1, true), oc)
            assert(not oc:find("GPT-6.1 Sol", 1, true), oc)
            assert(not oc:find("Ask anything", 1, true), oc)
            assert(not oc:find("/mcps", 1, true), oc)
            assert(not oc:find("Experiments", 1, true), oc)

            -- 6. Grok: compiler spam filtered, error and test result kept
            local _, grok = run("grok", {
              table.concat({
                "$ cargo test --workspace",
                "   Compiling crate_a v0.1.0",
                "error[E0308]: mismatched types in src/main.rs:42",
                "test result: ok. 23 passed; 0 failed",
                "grok-1.0.116 · shift+enter newline · esc stop",
              }, "\n"),
            })
            assert(grok:find("cargo test", 1, true), grok)
            assert(grok:find("error[E0308]", 1, true), grok)
            assert(grok:find("test result: ok", 1, true), grok)
            assert(not grok:find("Compiling crate_a", 1, true), grok)
            assert(not grok:find("shift+enter", 1, true), grok)
        """)

    def test_spinner_stability_ring_cap_and_path_shortening(self):
        self.check(r"""
            local st = steps.new_state()
            assert(steps.ingest_frame(st, "agy", "▸ Reading rexue_agents.lua\n⠋ Thinking... 1.0s", 10))
            local fp0 = steps.fingerprint(st)
            assert(not steps.ingest_frame(st, "agy", "▸ Reading rexue_agents.lua\n⠙ Thinking... 1.5s", 11))
            assert(not steps.ingest_frame(st, "agy", "▸ Reading rexue_agents.lua\n⠹ Thinking... 2.0s", 12))
            assert(steps.fingerprint(st) == fp0)

            -- Progress anchor updates in place instead of flooding the ring buffer
            assert(steps.push_anchor(st, "Progress 20%", "step", "progress", 13))
            assert(steps.push_anchor(st, "Progress 55%", "step", "progress", 14))
            local prog_count = 0
            for _, e in ipairs(st.ring) do
              if e.source == "progress" then prog_count = prog_count + 1 end
            end
            assert(prog_count == 1, "expected 1 progress entry, got " .. prog_count)

            -- Ring buffer strictly capped at MAX_STEPS (8)
            for i = 1, 15 do
              steps.ingest_frame(st, "codex", "• Running step_" .. tostring(i) .. ".py", 20 + i)
            end
            assert(#st.ring == steps.MAX_STEPS, "expected ring cap " .. steps.MAX_STEPS .. ", got " .. #st.ring)
            assert(st.ring[#st.ring].text:find("step_15.py", 1, true))

            -- Smart single-line path shortening + CJK width bound
            local short = steps.shorten_path_in_text("Read /Users/nick/Projects/rexue/sub/deep/rexue_agents.lua", 34, "/Users/nick")
            assert(rex.text.width(short) <= 34, "too wide: " .. short)
            assert(short:find("…", 1, true), "expected ellipsis in " .. short)
            local cjk = steps.shorten_path_in_text("正在检查窄屏排版与中英文混排截断行为测试", 20, "/Users/nick")
            assert(rex.text.width(cjk) <= 20, "CJK too wide: " .. cjk)
        """)

    def test_frame_diff_zero_failed_and_input_prompt_filtering(self):
        self.check(r"""
            -- Item 2: 5 static step lines + ticking spinner MUST NOT duplicate or evict L1 anchor.
            local st = steps.new_state()
            assert(steps.push_anchor(st, "Compiling core", "L1", "L1", 1))
            local five = table.concat({
              "▸ Reading a.lua",
              "▸ Reading b.lua",
              "▸ Reading c.lua",
              "▸ Reading d.lua",
              "▸ Reading e.lua",
            }, "\n")
            assert(steps.ingest_frame(st, "agy", five .. "\n⠋ Working... (1s)", 2))
            assert(#st.ring == 6, "expected 6 entries (1 L1 + 5 steps), got " .. #st.ring)
            assert(st.ring[1].text == "Compiling core", "L1 anchor evicted: " .. st.ring[1].text)
            local fp = steps.fingerprint(st)
            assert(not steps.ingest_frame(st, "agy", five .. "\n⠙ Working... (2s)", 3))
            assert(not steps.ingest_frame(st, "agy", five .. "\n⠹ Working... (3s)", 4))
            assert(#st.ring == 6, "duplicates appended on timer tick: " .. #st.ring)
            assert(st.ring[1].text == "Compiling core", "L1 anchor evicted on tick")
            assert(steps.fingerprint(st) == fp, "fingerprint changed on timer tick")
            -- Transient blank frame must not reset diff baseline.
            assert(not steps.ingest_frame(st, "agy", "", 5))
            assert(not steps.ingest_frame(st, "agy", five .. "\n⠸ Working... (4s)", 6))
            -- Real new step is still captured.
            assert(steps.ingest_frame(st, "agy", five .. "\n▸ Editing z.lua\n⠼ Working... (5s)", 7))
            assert(st.ring[#st.ring].text == "Editing z.lua", "got: " .. st.ring[#st.ring].text)

            -- Item 3: zero-failure summaries are "result", non-zero failures are "error".
            local function kind_of(agent, line)
              local s = steps.new_state()
              assert(steps.ingest_frame(s, agent, line, 10), "line dropped: " .. line)
              return s.ring[#s.ring].kind
            end
            assert(kind_of("grok", "test result: ok. 23 passed; 0 failed; 0 ignored") == "result")
            assert(kind_of("codex", "0 failed, 92 passed") == "result")
            assert(kind_of("codex", "1 failed, 91 passed") == "error")
            assert(kind_of("codex", "10 failed") == "error")
            assert(kind_of("grok", "test result: FAILED. 20 passed; 3 failed") == "error")

            -- Item 4 & A: user input prompt echoes filtered before classification; real permission prompts kept.
            local s4 = steps.new_state()
            assert(steps.is_prompt_input_echo("❯ 请检查我的输入回显"))
            assert(steps.is_prompt_input_echo("› 解释一下 authentication failed 的含义"))
            assert(steps.is_prompt_input_echo("> 检查此字符串 [y/n] 的解析"))
            assert(not steps.is_prompt_input_echo("Do you want to allow this? [y/n]"))
            assert(not steps.has_spinner_prefix("❯ 请检查我的输入回显"))
            assert(not steps.has_spinner_prefix("› 解释一下 authentication failed 的含义"))
            assert(steps.has_spinner_prefix("⠋ Working..."))
            assert(not steps.ingest_frame(s4, "pi", table.concat({
              "❯ 请检查我的输入回显",
              "› 解释一下 authentication failed 的含义",
              "> 检查此字符串 [y/n] 的解析",
              "> please debug why tests failed",
            }, "\n"), 20))
            assert(#s4.ring == 0, "expected 0 entries for prompt echoes, got " .. #s4.ring)
            assert(steps.ingest_frame(s4, "codex", "› Allow this command? [y/n]", 21))
            assert(s4.ring[#s4.ring].kind == "prompt")
            assert(steps.ingest_frame(s4, "codex", "Do you want to allow this? [y/n]", 22))
            assert(s4.ring[#s4.ring].kind == "prompt")
            assert(steps.ingest_frame(s4, "grok", "Trust this folder?", 23))
            assert(s4.ring[#s4.ring].kind == "prompt")
        """)


if __name__ == "__main__":
    unittest.main()
