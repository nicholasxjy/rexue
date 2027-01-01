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
              local st = steps.new_state({ dwell_sec = 0 })
              for i, f in ipairs(frames) do
                steps.ingest_frame(st, agent, f, 1000 + i)
              end
              local d = steps.build_digest(st, { agent = agent, source = "L3" }, 1020)
              local out = { d.attention.reason, d.current.action }
              for _, m in ipairs(d.milestones) do out[#out + 1] = m.text end
              return st, d, table.concat(out, "\n")
            end
            local function assert_no_fffd(s, ctx)
              assert(not s:find("\239\191\189", 1, true), "U+FFFD found in " .. ctx .. ": " .. s)
            end

            -- 1. Claude: multi-step + diff flood + footer chrome
            local _, _, claude = run("claude", {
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
            local _, _, codex = run("codex", {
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
            local _, _, agy = run("agy", {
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

            -- 4. Pi: clean startup chrome emits zero milestones; real steps pass
            local st_pi_idle, d_pi_idle = run("pi", {
              table.concat({
                "  ────────────────────────────────────────────────────────────────────────────",
                "  ❯",
                "  ────────────────────────────────────────────────────────────────────────────",
                "   demo |  main         caller [OHY-2] | MCP 3 servers, 86 tools | Pi 1.12.0",
                "  GPT-6.3 Astra · ChatGPT | xhigh | ████████ 0% | In:0 | Out:0",
              }, "\n"),
            })
            assert(#st_pi_idle.milestones == 0 and #d_pi_idle.milestones == 0, "expected 0 pi idle milestones")
            local _, _, pi_run = run("pi", {
              "→ read rexue_notes.lua\n→ bash python3 tests/notes_store.py\nAll 14 tests OK",
            })
            assert(pi_run:find("read rexue_notes.lua", 1, true), pi_run)
            assert(pi_run:find("All 14 tests OK", 1, true), pi_run)

            -- 5. OpenCode: model status bar with ┃ MUST be suppressed; real tool step & prompt pass
            local _, d_oc, oc = run("opencode", {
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
            assert(d_oc.attention.level == "action" and d_oc.attention.kind == "permission", d_oc.attention.reason)
            assert(d_oc.attention.reason:find("Allow this command?", 1, true), d_oc.attention.reason)
            assert(not oc:find("GPT-6.1 Sol", 1, true), oc)
            assert(not oc:find("Ask anything", 1, true), oc)
            assert(not oc:find("/mcps", 1, true), oc)
            assert(not oc:find("Experiments", 1, true), oc)

            -- 6. Grok: compiler spam filtered, error and test result kept
            local _, _, grok = run("grok", {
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

    def test_spinner_stability_progress_cap_and_path_shortening(self):
        self.check(r"""
            local st = steps.new_state()
            assert(steps.ingest_frame(st, "agy", "▸ Reading rexue_agents.lua\n⠋ Thinking... 1.0s", 10))
            local item = { agent = "agy", state = "working", source = "L1" }
            local fp0 = steps.fingerprint(st, item, 10)
            assert(not steps.ingest_frame(st, "agy", "▸ Reading rexue_agents.lua\n⠙ Thinking... 1.5s", 11))
            assert(not steps.ingest_frame(st, "agy", "▸ Reading rexue_agents.lua\n⠹ Thinking... 2.0s", 12))
            assert(steps.fingerprint(st, item, 12) == fp0)

            -- OSC 9;4 progress updates structured current.progress in place without polluting milestones
            local ms_before = #st.milestones
            assert(steps.ingest_progress(st, { progress = 20, state = "normal" }, 13))
            assert(steps.ingest_progress(st, { progress = 55, state = "normal" }, 14))
            local d_prog = steps.build_digest(st, item, 14)
            assert(d_prog.current.progress and d_prog.current.progress.pct == 55 and d_prog.current.progress.state == "normal")
            assert(#st.milestones == ms_before, "progress polluted milestones")
            -- Error progress flags attention; remove clears both
            assert(steps.ingest_progress(st, { progress = 60, state = "error" }, 15))
            local d_perr = steps.build_digest(st, item, 15)
            assert(d_perr.attention.level == "error" and d_perr.attention.source == "progress")
            assert(steps.ingest_progress(st, { state = "remove" }, 16))
            local d_prem = steps.build_digest(st, item, 16)
            assert(d_prem.current.progress == nil and d_prem.attention.level == "none")

            -- Milestone ring strictly capped at MAX_MILESTONES (6)
            for i = 1, 15 do
              steps.ingest_frame(st, "codex", "• Running step_" .. tostring(i) .. ".py", 20 + i)
            end
            assert(#st.milestones == steps.MAX_MILESTONES, "expected cap " .. steps.MAX_MILESTONES .. ", got " .. #st.milestones)
            local d_cap = steps.build_digest(st, { agent = "codex", state = "working", source = "L1" }, 40)
            assert(d_cap.milestones[1].text:find("step_15.py", 1, true), "newest-first failed: " .. d_cap.milestones[1].text)

            -- Smart single-line path shortening + CJK width bound
            local short = steps.shorten_path_in_text("Read /Users/nick/Projects/rexue/sub/deep/rexue_agents.lua", 34, "/Users/nick")
            assert(rex.text.width(short) <= 34, "too wide: " .. short)
            assert(short:find("…", 1, true), "expected ellipsis in " .. short)
            local cjk = steps.shorten_path_in_text("正在检查窄屏排版与中英文混排截断行为测试", 20, "/Users/nick")
            assert(rex.text.width(cjk) <= 20, "CJK too wide: " .. cjk)
        """)

    def test_frame_diff_zero_failed_and_input_prompt_filtering(self):
        self.check(r"""
            -- 5 static read lines + ticking spinner fold into 1 read group, never evict L1 anchor, zero churn.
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
            assert(#st.milestones == 2, "expected 2 milestones (L1 + folded read group), got " .. #st.milestones)
            assert(st.milestones[1].text == "Compiling core", "L1 anchor evicted: " .. st.milestones[1].text)
            assert(st.milestones[2].count == 5 and st.milestones[2].text:find("Read 5 files", 1, true), st.milestones[2].text)
            assert(st.milestones[2].text:find("e.lua", 1, true), "expected latest file in group: " .. st.milestones[2].text)
            local item = { agent = "agy", state = "working", source = "L1" }
            local fp = steps.fingerprint(st, item, 2)
            assert(not steps.ingest_frame(st, "agy", five .. "\n⠙ Working... (2s)", 3))
            assert(not steps.ingest_frame(st, "agy", five .. "\n⠹ Working... (3s)", 4))
            assert(steps.fingerprint(st, item, 4) == fp, "fingerprint changed on timer tick")
            -- Transient blank frame must not reset diff baseline or drop current action.
            assert(not steps.ingest_frame(st, "agy", "", 5))
            assert(not steps.ingest_frame(st, "agy", five .. "\n⠸ Working... (4s)", 6))
            -- Real new step (phase escalation read -> edit) is captured immediately.
            assert(steps.ingest_frame(st, "agy", five .. "\n▸ Editing z.lua\n⠼ Working... (5s)", 7))
            local d7 = steps.build_digest(st, item, 7)
            assert(d7.current.action == "Editing z.lua" and d7.current.phase == "editing", d7.current.action)
            assert(d7.milestones[1].text == "Edited z.lua", d7.milestones[1].text)

            -- Zero-failure summaries are result/ok; non-zero failures are error/fail.
            local function cat_status(agent, line)
              local s = steps.new_state({ dwell_sec = 0 })
              assert(steps.ingest_frame(s, agent, line, 10), "line dropped: " .. line)
              return s.milestones[#s.milestones].category, s.milestones[#s.milestones].status
            end
            local c1, st1 = cat_status("grok", "test result: ok. 23 passed; 0 failed; 0 ignored")
            assert(c1 == "result" and st1 == "ok")
            local c2, st2 = cat_status("codex", "0 failed, 92 passed")
            assert(c2 == "result" and st2 == "ok")
            local c3, st3 = cat_status("codex", "1 failed, 91 passed")
            assert(c3 == "error" and st3 == "fail")
            local c4, st4 = cat_status("codex", "10 failed")
            assert(c4 == "error" and st4 == "fail")
            local c5, st5 = cat_status("grok", "test result: FAILED. 20 passed; 3 failed")
            assert(c5 == "error" and st5 == "fail")
            -- L3 viewport classifier catches Rust error[E...] and test result: FAILED too.
            local l3_rust = steps.classify_l3_viewport("error[E0308]: mismatched types in src/main.rs:42")
            assert(l3_rust.state == "error", l3_rust.state)
            local l3_fail = steps.classify_l3_viewport("test result: FAILED. 20 passed; 3 failed")
            assert(l3_fail.state == "error", l3_fail.state)

            -- User input prompt echoes filtered before classification; real permission prompts kept.
            local s4 = steps.new_state({ dwell_sec = 0 })
            assert(steps.is_prompt_input_echo("❯ 请检查我的输入回显"))
            assert(steps.is_prompt_input_echo("› 解释一下 authentication failed 的含义"))
            assert(steps.is_prompt_input_echo("> 检查此字符串 [y/n] 的解析"))
            assert(not steps.is_prompt_input_echo("Do you want to allow this? [y/n]"))
            assert(not steps.has_spinner_prefix("❯ 请检查我的输入回显"))
            assert(steps.has_spinner_prefix("⠋ Working..."))
            assert(not steps.ingest_frame(s4, "pi", table.concat({
              "❯ 请检查我的输入回显",
              "› 解释一下 authentication failed 的含义",
              "> 检查此字符串 [y/n] 的解析",
              "> please debug why tests failed",
            }, "\n"), 20))
            assert(#s4.milestones == 0, "expected 0 milestones for prompt echoes, got " .. #s4.milestones)
            for _, prompt_line in ipairs({
              "› Allow this command? [y/n]",
              "Do you want to allow this? [y/n]",
              "Trust this folder?",
            }) do
              local sp = steps.new_state({ dwell_sec = 0 })
              assert(steps.ingest_frame(sp, "codex", prompt_line, 21))
              local dp = steps.build_digest(sp, { agent = "codex", source = "L3" }, 21)
              assert(dp.attention.level == "action" and dp.attention.kind == "permission", prompt_line)
            end
        """)

    def test_streaming_merge_pi_tools_and_summary_cap(self):
        self.check(r"""
            -- Streaming prefix growth merges in place without half + full duplicates.
            local st = steps.new_state({ dwell_sec = 0 })
            assert(steps.ingest_frame(st, "pi", "我会按 commit 技能的流程核对工作区", 1))
            assert(steps.ingest_frame(st, "pi", "我会按 commit 技能的流程核对工作区，确认提交内容与刚才验收的版本一致，再创建本地提交。", 2))
            assert(#st.milestones == 1, "expected 1 merged milestone, got " .. #st.milestones)
            assert(st.milestones[1].text:find("再创建本地提交", 1, true), st.milestones[1].text)
            -- Reverse truncation is ignored.
            assert(not steps.ingest_frame(st, "pi", "我会按 commit 技能的流程核对工作区", 3))
            assert(#st.milestones == 1)

            local st2 = steps.new_state({ dwell_sec = 0 })
            assert(steps.ingest_frame(st2, "pi", "工作区已干净，本地领先 origin/main 两", 1))
            assert(steps.ingest_frame(st2, "pi", "工作区已干净，本地领先 origin/main 两个提交，尚未推送。", 2))
            assert(#st2.milestones == 1 and st2.milestones[1].text:find("两个提交", 1, true))

            -- Wrapped-line suffix merge eliminates re-flowed trailing fragments.
            local st4 = steps.new_state({ dwell_sec = 0 })
            assert(steps.ingest_frame(st4, "agy", "config check && rex config reload（已通过，重载至 generation: 62）。", 1))
            assert(steps.ingest_frame(st4, "agy", "已将工作区的 rexue_agents.lua 同步，并执行 rex config check && rex config reload（已通过，重载至 generation: 62）。", 2))
            assert(#st4.milestones == 1)

            -- Digit boundary guard: "Running step 1" must NOT merge into "Running step 10".
            local st5 = steps.new_state({ dwell_sec = 0 })
            assert(steps.ingest_frame(st5, "codex", "• Running step 1", 1))
            assert(steps.ingest_frame(st5, "codex", "• Running step 10", 2))
            assert(#st5.milestones == 2, "expected 2 milestones across digit boundary, got " .. #st5.milestones)

            -- Real pi screen markers: ▎ header & startup banner filtered; tool steps preserved under summary cap.
            assert(steps.is_prompt_input_echo("▎ 提交改动 7:16 PM"))
            local st6 = steps.new_state({ dwell_sec = 0 })
            assert(not steps.ingest_frame(st6, "pi", "    ✓ New session started\n  ▎ 提交改动 7:16 PM", 1))
            assert(#st6.milestones == 0)
            assert(steps.ingest_frame(st6, "pi", "  │ ✓ Skill commit\n  │ ✓ Ran 2 commands", 2))
            assert(#st6.milestones == 2)
            assert(st6.milestones[1].status == "ok" and st6.milestones[1].text == "Skill commit")
            assert(st6.milestones[2].status == "ok" and st6.milestones[2].text == "Ran 2 commands")
            for i = 1, 5 do
              steps.ingest_frame(st6, "pi", string.format("这是第 %d 条独立的中文说明摘要内容，用来验证上限。", i), 10 + i)
            end
            local summaries, tools = 0, 0
            local last_summary = ""
            for _, m in ipairs(st6.milestones) do
              if m.category == "summary" then
                summaries = summaries + 1
                last_summary = m.text
              end
              if m.text == "Skill commit" or m.text == "Ran 2 commands" then tools = tools + 1 end
            end
            assert(tools == 2, "tool milestones evicted by summaries: " .. tools)
            assert(summaries == steps.MAX_SUMMARIES, "expected summary cap " .. steps.MAX_SUMMARIES .. ", got " .. summaries)
            assert(last_summary:find("第 5 条", 1, true), last_summary)
        """)

    def test_status_transitions_distinct_tools_cross_source_and_banner(self):
        self.check(r"""
            -- Same-text tool status transitions update status/category/fp in place.
            local s1 = steps.new_state({ dwell_sec = 0 })
            assert(steps.ingest_frame(s1, "pi", "  │ ✓ Skill commit", 1))
            assert(#s1.milestones == 1 and s1.milestones[1].status == "ok" and s1.milestones[1].text == "Skill commit")
            local fp_ok = steps.fingerprint(s1)
            assert(steps.ingest_frame(s1, "pi", "  │ ✗ Skill commit", 2))
            assert(#s1.milestones == 1 and s1.milestones[1].status == "fail" and s1.milestones[1].category == "error")
            assert(steps.fingerprint(s1) ~= fp_ok)
            assert(not steps.ingest_frame(s1, "pi", "  │ ✗ Skill commit", 3))

            local s1b = steps.new_state({ dwell_sec = 0 })
            assert(steps.ingest_frame(s1b, "pi", "  │ ● Skill commit", 1))
            assert(s1b.milestones[1].status == "info")
            assert(steps.ingest_frame(s1b, "pi", "  │ ✓ Skill commit", 2))
            assert(#s1b.milestones == 1 and s1b.milestones[1].status == "ok")
            assert(steps.ingest_frame(s1b, "pi", "  │ ✗ Skill commit", 3))
            assert(#s1b.milestones == 1 and s1b.milestones[1].status == "fail")

            local s1d = steps.new_state({ dwell_sec = 0 })
            assert(steps.ingest_frame(s1d, "pi", "  │ ✗ Ran 2 commands: 0 passed", 1))
            assert(#s1d.milestones == 1 and s1d.milestones[1].category == "error" and s1d.milestones[1].status == "fail")

            -- Distinct paths & commands are never swallowed by streaming merge.
            local s2a = steps.new_state({ dwell_sec = 0 })
            assert(steps.ingest_frame(s2a, "agy", "▸ Reading src/foo\n▸ Reading src/foo.lua", 1))
            assert(#s2a.milestones == 1 and s2a.milestones[1].count == 2, "expected count=2 for distinct paths")
            local s2c = steps.new_state({ dwell_sec = 0 })
            assert(steps.ingest_frame(s2c, "codex", "• Running make\n• Reading docs", 1))
            assert(steps.ingest_frame(s2c, "codex", "• Running make\n• Reading docs\n• Running make test", 2))
            assert(#s2c.milestones == 3, "expected 3 distinct entries, got " .. #s2c.milestones)

            -- Cross-source exact-key dedup preserves authoritative L1 entry.
            local s3 = steps.new_state({ dwell_sec = 0 })
            assert(steps.ingest_l1(s3, { state = "done", msg = "Built auth module" }, 0))
            assert(not steps.ingest_frame(s3, "pi", "Built auth module", 1))
            assert(#s3.milestones == 1 and s3.milestones[1].source == "L1")

            -- Standalone startup banner suppressed; errors/commands mentioning it kept.
            local s4a = steps.new_state({ dwell_sec = 0 })
            assert(not steps.ingest_frame(s4a, "pi", "    ✓ New session started", 1))
            assert(#s4a.milestones == 0)
            local s4b = steps.new_state({ dwell_sec = 0 })
            assert(steps.ingest_frame(s4b, "pi", "Error: new session started unexpectedly", 1))
            assert(#s4b.milestones == 1 and s4b.milestones[1].category == "error")
            local s4c = steps.new_state({ dwell_sec = 0 })
            assert(steps.ingest_frame(s4c, "pi", "$ echo new session started", 1))
            assert(#s4c.milestones == 1 and s4c.milestones[1].category == "command")
        """)

    def test_same_name_tool_slot_binding(self):
        self.check(r"""
            local function statuses(st)
              local out = {}
              for i, m in ipairs(st.milestones) do out[i] = m.status end
              return table.concat(out, ",")
            end

            -- 1. Separated same-name simultaneous transition (fail, ok, ok)
            local a = steps.new_state({ dwell_sec = 0 })
            assert(steps.ingest_frame(a, "pi", "  │ ● Ran 2 commands\n  │ ● Write file\n  │ ● Ran 2 commands", 1))
            assert(#a.milestones == 3 and statuses(a) == "info,info,info", statuses(a))
            assert(steps.ingest_frame(a, "pi", "  │ ✗ Ran 2 commands\n  │ ✓ Write file\n  │ ✓ Ran 2 commands", 2))
            assert(#a.milestones == 3 and statuses(a) == "fail,ok,ok", statuses(a))
            assert(not steps.ingest_frame(a, "pi", "  │ ✗ Ran 2 commands\n  │ ✓ Write file\n  │ ✓ Ran 2 commands", 3))

            -- 2. Separated same-name incremental transitions
            local b = steps.new_state({ dwell_sec = 0 })
            assert(steps.ingest_frame(b, "pi", "  │ ● Ran 2 commands\n  │ ● Write file\n  │ ● Ran 2 commands", 1))
            assert(steps.ingest_frame(b, "pi", "  │ ✗ Ran 2 commands\n  │ ● Write file\n  │ ● Ran 2 commands", 2))
            assert(#b.milestones == 3 and statuses(b) == "fail,info,info", statuses(b))
            assert(steps.ingest_frame(b, "pi", "  │ ✗ Ran 2 commands\n  │ ● Write file\n  │ ✓ Ran 2 commands", 3))
            assert(#b.milestones == 3 and statuses(b) == "fail,info,ok", statuses(b))

            -- 3. Adjacent same-name tools
            local c = steps.new_state({ dwell_sec = 0 })
            assert(steps.ingest_frame(c, "pi", "  │ ● Ran 2 commands\n  │ ● Ran 2 commands", 1))
            assert(steps.ingest_frame(c, "pi", "  │ ✗ Ran 2 commands\n  │ ● Ran 2 commands", 2))
            assert(#c.milestones == 2 and statuses(c) == "fail,info", statuses(c))
            assert(steps.ingest_frame(c, "pi", "  │ ✗ Ran 2 commands\n  │ ✓ Ran 2 commands", 3))
            assert(#c.milestones == 2 and statuses(c) == "fail,ok", statuses(c))

            -- 4. Scrolled-off-top tail alignment preserves earlier ok and updates remaining line
            local e = steps.new_state({ dwell_sec = 0 })
            assert(steps.ingest_frame(e, "pi", "  │ ✓ Ran 2 commands\n  │ ● Write file\n  │ ● Ran 2 commands", 1))
            assert(steps.ingest_frame(e, "pi", "  │ ✓ Write file\n  │ ✗ Ran 2 commands", 2))
            assert(#e.milestones == 3 and statuses(e) == "ok,ok,fail", statuses(e))
        """)

    def test_canonical_digest_grouping_eviction_and_turn_reset(self):
        self.check(r"""
            -- Heavy 2-wave read session: global_fold + priority eviction keeps all key outcomes,
            -- deduplicates same-file edits, excludes generic L1 "Done", and outputs newest-first.
            local st = steps.new_state()
            steps.ingest_l1(st, { state = "working", title = "Refactor" }, 100)
            local lines = {}
            local t = 100
            local function push(line)
              t = t + 0.5
              lines[#lines + 1] = line
              local slice = {}
              for i = math.max(1, #lines - 15), #lines do slice[#slice + 1] = lines[i] end
              steps.ingest_frame(st, "agy", table.concat(slice, "\n") .. "\n⠋ Working... (" .. tostring(t) .. "s)", t)
            end
            for _, f in ipairs({ "a.lua", "b.lua", "c.lua", "d.lua", "e.lua", "f.lua", "g.lua" }) do
              push("▸ Reading /Users/nick/projects/rexue/" .. f)
            end
            push('▸ Search("render_message") in rexue_agents.lua')
            push("▸ Editing /Users/nick/projects/rexue/rexue_agents.lua")
            push("▸ Editing /Users/nick/projects/rexue/rexue_agents_steps.lua")
            push("▸ Running command: python3 tests/agents_steps.py")
            push("FAIL: test_silent_stall assertion failed")
            for _, f in ipairs({ "h.lua", "i.lua", "j.lua", "k.lua", "l.lua", "m.lua" }) do
              push("▸ Reading /Users/nick/projects/rexue/" .. f)
            end
            push("▸ Editing /Users/nick/projects/rexue/rexue_agents_steps.lua")
            push("▸ Running command: python3 tests/agents_steps.py")
            push("12 passed in 1.4s")
            push("已完成 Canonical Digest 模型重构，")
            lines[#lines] = "已完成 Canonical Digest 模型重构，12 项测试全部通过。"
            local slice = {}
            for i = math.max(1, #lines - 15), #lines do slice[#slice + 1] = lines[i] end
            steps.ingest_frame(st, "agy", table.concat(slice, "\n"), t + 0.5)

            steps.ingest_l1(st, { state = "done", msg = "Done" }, 130)
            local d = steps.build_digest(st, { agent = "agy", source = "L1" }, 130)
            assert(d.current.state == "done")
            assert(d.current.action:find("12 项测试全部通过", 1, true), d.current.action)
            -- Verbatim Hero duplicate is omitted from digest.milestones; all other key outcomes retained!
            assert(#d.milestones <= steps.MAX_MILESTONES, "cap exceeded: " .. #d.milestones)
            assert(d.totals.reads == 14 and d.totals.edits == 3 and d.totals.errors == 1 and d.totals.results == 1)
            local joined = {}
            for _, m in ipairs(d.milestones) do
              assert(m.text ~= "Done", "generic L1 Done leaked into milestones")
              assert(not m.text:find("12 项测试全部通过", 1, true), "Hero line duplicated in milestones")
              joined[#joined + 1] = m.text
            end
            local all_txt = table.concat(joined, "\n")
            assert(all_txt:find("12 passed in 1.4s", 1, true), all_txt)
            assert(all_txt:find("Edited rexue_agents_steps.lua (×2)", 1, true), all_txt)
            assert(all_txt:find("Edited rexue_agents.lua", 1, true), all_txt)
            assert(all_txt:find("FAIL: test_silent_stall", 1, true), all_txt)
            -- Newest-first ordering: 12 passed must precede earlier FAIL
            local idx_pass, idx_fail
            for i, m in ipairs(d.milestones) do
              if m.text:find("12 passed", 1, true) then idx_pass = i end
              if m.text:find("FAIL:", 1, true) then idx_fail = i end
            end
            assert(idx_pass and idx_fail and idx_pass < idx_fail, "expected newest-first order")

            -- New turn (done -> working) clears prior milestones WITHOUT re-ingesting old screen lines!
            steps.ingest_l1(st, { state = "working", title = "NextTask" }, 140)
            steps.ingest_frame(st, "agy", table.concat(slice, "\n") .. "\n⠋ Thinking... (1s)", 141)
            local d_new = steps.build_digest(st, { agent = "agy", source = "L1" }, 141)
            assert(#d_new.milestones == 0, "old scrollback re-ingested on new turn: " .. #d_new.milestones)
            -- Brand-new line on the new turn IS captured
            steps.ingest_frame(st, "agy", table.concat(slice, "\n") .. "\n▸ Editing brand_new.lua", 142)
            local d_new2 = steps.build_digest(st, { agent = "agy", source = "L1" }, 142)
            assert(#d_new2.milestones == 1 and d_new2.milestones[1].text == "Edited brand_new.lua")
        """)

    def test_l1_merge_handoffs_edge_states_and_anti_flicker(self):
        self.check(r"""
            -- format_l1_message preserves title + generic-msg merge and exact-match dedup
            local m1, f1 = steps.format_l1_message("reviewer", "Running")
            assert(m1 == "reviewer: Running" and not f1, m1)
            local m2, f2 = steps.format_l1_message("AI", "Failed")
            assert(m2 == "AI: Failed" and not f2, m2)
            local m3, f3 = steps.format_l1_message("IT", "Waiting")
            assert(m3 == "IT: Waiting" and not f3, m3)
            local m4 = steps.format_l1_message("Running", "Running")
            assert(m4 == "Running", m4)
            local m5 = steps.format_l1_message("AI", "Building auth")
            assert(m5 == "Building auth", m5)

            -- Closed-pane exited error handoff -> "dismiss" vs live pane -> "inspect"
            local st_ex = steps.new_state()
            steps.ingest_event(st_ex, "terminal.child_exited", { exit_code = 1, error = "Exited with code 1" }, 50)
            local d_closed = steps.build_digest(st_ex, { agent = "codex", exited = true, exit_code = 1, pane_alive = false }, 50)
            assert(d_closed.attention.level == "error" and d_closed.attention.kind == "exited")
            assert(d_closed.attention.handoff == "dismiss", tostring(d_closed.attention.handoff))
            assert(d_closed.meta.pane_alive == false)
            local d_alive = steps.build_digest(st_ex, { agent = "codex", exited = true, exit_code = 1, pane_alive = true }, 50)
            assert(d_alive.attention.handoff == "inspect", tostring(d_alive.attention.handoff))

            -- Idle with L1 msg ("Awaiting input") vs idle with empty msg -> calm prompt, 0 milestones
            local d_idle_msg = steps.build_digest(nil, { agent = "pi", state = "idle", source = "L1", msg = "Awaiting input" }, 60)
            assert(d_idle_msg.current.action == "Awaiting input" and #d_idle_msg.milestones == 0)
            local d_idle_empty = steps.build_digest(nil, { agent = "pi", state = "idle", source = "L1", msg = "" }, 60)
            assert(d_idle_empty.current.action == "Ready — waiting for prompt" and #d_idle_empty.milestones == 0)

            -- Unknown L3 state still surfaces captured milestones cleanly
            local st_unk = steps.new_state({ dwell_sec = 0 })
            steps.ingest_frame(st_unk, "codex", "• Reading plan.py\n❯ 请检查我的输入回显", 70)
            local d_unk = steps.build_digest(st_unk, { agent = "codex", state = "unknown", source = "L3" }, 70)
            assert(d_unk.current.state == "unknown" and #d_unk.milestones == 1 and d_unk.milestones[1].text == "Reading plan.py")
            local sl = steps.steps_list(st_unk, { state = "unknown" }, 70)
            assert(#sl == 1 and sl[1] == "Reading plan.py")

            -- Desktop notification permission alert vs L1 idle authority
            local st_n = steps.new_state()
            steps.ingest_notification(st_n, "Claude", "Needs permission to run bash", 80)
            local dn1 = steps.build_digest(st_n, { agent = "claude", source = "L3" }, 80)
            assert(dn1.attention.level == "action" and dn1.attention.kind == "permission" and dn1.attention.source == "notify")
            steps.ingest_l1(st_n, { state = "idle" }, 81)
            local dn2 = steps.build_digest(st_n, { agent = "claude", source = "L1" }, 81)
            assert(dn2.attention.level == "none")

            -- Anti-flicker: L3 working holds across 2 non-working frames (l3_down=3),
            -- streaming CJK doesn't churn mid-stream, urgent permission fires with 0 delay!
            local st_f = steps.new_state()
            steps.ingest_frame(st_f, "codex", "• Reading a.lua\n⠋ Working (1s)", 200.0)
            local d_w1 = steps.build_digest(st_f, { agent = "codex", source = "L3" }, 200.0)
            assert(d_w1.current.state == "working")
            -- 1-frame L3 spinner drop must NOT blip to unknown
            steps.ingest_frame(st_f, "codex", "• Reading a.lua\noutput line 1", 200.5)
            local d_w2 = steps.build_digest(st_f, { agent = "codex", source = "L3" }, 200.5)
            assert(d_w2.current.state == "working", "L3 blipped on 1 frame")
            -- Streaming CJK word-by-word: zero mid-stream milestone commits
            steps.ingest_frame(st_f, "codex", "• Reading a.lua\n正在检查窄屏", 201.0)
            steps.ingest_frame(st_f, "codex", "• Reading a.lua\n正在检查窄屏排版行为。", 201.5)
            assert(#st_f.milestones == 1, "streaming summary flushed mid-stream")
            -- Urgent permission prompt surfaces with 0ms delay
            steps.ingest_frame(st_f, "codex", "• Reading a.lua\nDo you want to allow this? [y/n]", 202.0)
            local d_urg = steps.build_digest(st_f, { agent = "codex", source = "L3" }, 202.0)
            assert(d_urg.attention.level == "action" and d_urg.attention.kind == "permission")
        """)

    def test_silent_stall_thresholds_coarsening_and_o1_guards(self):
        self.check(r"""
            local spinners = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧" }

            -- S1: Frozen unrecognized prompt -> quiet at 15s, stalled at 30s, coarsened fp (no 1s churn!), 0s recovery.
            local s1 = steps.new_state()
            local item1 = { agent = "claude", state = "working", source = "L1" }
            steps.ingest_l1(s1, { state = "working", title = "Deploy" }, 0)
            steps.ingest_frame(s1, "claude", "⏺ Bash(git push)\nEnter SSH passphrase:", 0)
            local fp_changes = 0
            local last_fp = steps.fingerprint(s1, item1, 0)
            local quiet_at, stall_at
            for sec = 1, 90 do
              steps.ingest_frame(s1, "claude", "⏺ Bash(git push)\nEnter SSH passphrase:", sec)
              local d = steps.build_digest(s1, item1, sec)
              if d.meta.fp ~= last_fp then
                fp_changes = fp_changes + 1
                last_fp = d.meta.fp
              end
              if d.freshness.status == "quiet" and not quiet_at then quiet_at = sec end
              if d.attention.kind == "silent_stall" and not stall_at then stall_at = sec end
            end
            assert(quiet_at == 15, "expected quiet at 15s, got " .. tostring(quiet_at))
            assert(stall_at == 30, "expected frozen stall at 30s, got " .. tostring(stall_at))
            assert(fp_changes <= 8, "too many fp changes during 90s stall (1s churn?): " .. fp_changes)
            local d_at_30 = steps.build_digest(s1, item1, 30)
            assert(d_at_30.freshness.silent_label == "30s+", d_at_30.freshness.silent_label)
            assert(d_at_30.attention.handoff == "check")
            -- 0s recovery on real output
            steps.ingest_frame(s1, "claude", "⏺ Bash(git push)\nPushed to origin/main\nDone!", 91)
            local d_rec = steps.build_digest(s1, item1, 91)
            assert(d_rec.attention.kind ~= "silent_stall" and d_rec.freshness.status == "live")

            -- S2: Hung spinner-only -> stalled at 60s, stays sticky on continued spinner ticks.
            local s2 = steps.new_state()
            local item2 = { agent = "agy", state = "working", source = "L1" }
            steps.ingest_l1(s2, { state = "working", title = "Plan" }, 0)
            steps.ingest_frame(s2, "agy", "▸ Reading main.lua\n⠋ Thinking... (0s)", 0)
            local s2_stall
            for sec = 1, 70 do
              local sp = spinners[(sec % #spinners) + 1]
              steps.ingest_frame(s2, "agy", "▸ Reading main.lua\n" .. sp .. " Thinking... (" .. sec .. "s)", sec)
              local d = steps.build_digest(s2, item2, sec)
              if d.attention.kind == "silent_stall" and not s2_stall then s2_stall = sec end
              if s2_stall and sec > s2_stall then
                assert(d.attention.kind == "silent_stall", "spinner tick cleared stall at " .. sec)
              end
            end
            assert(s2_stall == 60, "expected spinner stall at 60s, got " .. tostring(s2_stall))

            -- S3: Legit 35s deep reasoning (spinner alive) -> NO false positive.
            local s3 = steps.new_state()
            local item3 = { agent = "codex", state = "working", source = "L1" }
            steps.ingest_l1(s3, { state = "working" }, 0)
            steps.ingest_frame(s3, "codex", "• Inspecting arch.md\n⠋ Thinking... (0s)", 0)
            for sec = 1, 35 do
              local sp = spinners[(sec % #spinners) + 1]
              steps.ingest_frame(s3, "codex", "• Inspecting arch.md\n" .. sp .. " Thinking... (" .. sec .. "s)", sec)
              assert(steps.build_digest(s3, item3, sec).attention.kind ~= "silent_stall")
            end

            -- S4: Legit 55s cargo test subprocess -> NO false positive (stalls only at 90s).
            local s4 = steps.new_state()
            local item4 = { agent = "grok", state = "working", source = "L1", subproc = "cargo" }
            steps.ingest_l1(s4, { state = "working" }, 0)
            steps.ingest_event(s4, "terminal.process_changed", { subproc = "cargo" }, 0)
            steps.ingest_frame(s4, "grok", "$ cargo test --workspace", 0)
            for sec = 1, 55 do
              steps.ingest_frame(s4, "grok", "$ cargo test --workspace", sec)
              assert(steps.build_digest(s4, item4, sec).attention.kind ~= "silent_stall")
            end
            assert(steps.build_digest(s4, item4, 90).attention.kind == "silent_stall")

            -- S5: Newly selected / re-selected pane working 120s ago -> NO false positive on selection!
            local s5 = steps.new_state()
            local item5 = { agent = "claude", state = "working", source = "L1", updated_at_sec = 0 }
            steps.ingest_l1(s5, { state = "working", updated_at_sec = 0 }, 0)
            steps.ingest_frame(s5, "claude", "⏺ Running build", 120)
            assert(steps.build_digest(s5, item5, 120).attention.kind ~= "silent_stall")
            -- Re-selecting after looking away for 100s resets selection observation window via on_select
            steps.on_select(s5, 220)
            assert(steps.build_digest(s5, item5, 220).attention.kind ~= "silent_stall")

            -- S6: Unselected pane (never sampled) working 180s ago -> status="unobserved", NO false positive!
            local s6 = steps.new_state()
            local item6 = { agent = "claude", state = "working", source = "L1", updated_at_sec = 0 }
            steps.ingest_l1(s6, { state = "working", updated_at_sec = 0 }, 0)
            local d6 = steps.build_digest(s6, item6, 180)
            assert(d6.freshness.status == "unobserved" and d6.attention.kind ~= "silent_stall")
        """)

    def test_bare_invalidation_events_and_live_item_precedence(self):
        self.check(r"""
            -- 1. Bare terminal.program_status_changed invalidation ({ session_id, block_id, origin="event" })
            --    must NOT coerce state=nil -> "idle", clear progress, or wipe mid-turn milestones!
            local st = steps.new_state({ dwell_sec = 0 })
            assert(steps.ingest_l1(st, { state = "working", title = "Build", progress = 40 }, 10))
            assert(steps.ingest_frame(st, "claude", "⏺ Editing rexue_agents.lua\n  ⎿  12 passed in 1.1s", 11))
            assert(steps.ingest_event(st, "terminal.process_changed", { subproc = "cargo" }, 11))
            assert(#st.milestones == 2)
            assert(not steps.ingest_l1(st, { session_id = "s1", block_id = "b1", origin = "event" }, 12))
            assert(st.l1_state == "working", "bare invalidation corrupted l1_state: " .. tostring(st.l1_state))
            assert(st.progress and st.progress.pct == 40, "bare invalidation wiped progress")
            -- Subsequent L1 working update keeps all milestones intact
            assert(steps.ingest_l1(st, { state = "working", title = "Build", msg = "Step 2", progress = 70 }, 13))
            assert(#st.milestones == 2, "mid-turn working update wiped milestones: " .. #st.milestones)
            assert(st.progress and st.progress.pct == 70)

            -- 2. Bare terminal.child_exited / terminal.process_changed invalidation events are ignored
            assert(not steps.ingest_event(st, "terminal.child_exited", { session_id = "s1", block_id = "b1", origin = "event" }, 14))
            assert(not st.exited, "bare child_exited corrupted st.exited")
            assert(not steps.ingest_event(st, "terminal.process_changed", { session_id = "s1", block_id = "b1", origin = "event" }, 14))
            assert(st.subproc == "cargo", "bare process_changed cleared active st.subproc")
            local d_live = steps.build_digest(st, { agent = "claude", state = "working", source = "L1", exited = false }, 14)
            assert(d_live.current.state == "working" and d_live.attention.level == "none" and d_live.current.detail == "cargo")

            -- 3. Explicit subproc clear ("" or st.subproc=nil) clears detail and reverts stall threshold
            assert(steps.ingest_event(st, "terminal.process_changed", { subproc = "" }, 15))
            assert(st.subproc == nil)
            local d_cleared = steps.build_digest(st, { agent = "claude", state = "working", source = "L1", exited = false }, 15)
            assert(d_cleared.current.detail == nil)
            -- Explicit item.subproc="" also overrides stale st.subproc
            st.subproc = "pytest"
            local d_item_clear = steps.build_digest(st, { agent = "claude", state = "working", source = "L1", exited = false, subproc = "" }, 15)
            assert(d_item_clear.current.detail == nil)

            -- 4. Explicit item.exited == false overrides stale st.exited (e.g., reused pane)
            assert(steps.ingest_event(st, "terminal.child_exited", { exit_code = 1, error = "old crash" }, 20))
            assert(st.exited == true and st.exit_code == 1)
            local d_reused = steps.build_digest(st, { agent = "claude", state = "working", source = "L1", exited = false }, 21)
            assert(d_reused.current.state == "working" and d_reused.current.exited == false and d_reused.current.exit_code == nil)
            assert(d_reused.attention.level == "none", "stale st.exited leaked over explicit exited=false")
            -- When item.exited is nil, st.exited still applies
            local d_fallback = steps.build_digest(st, { agent = "claude", source = "L1" }, 21)
            assert(d_fallback.current.state == "error" and d_fallback.attention.kind == "exited")
        """)

    def test_cross_cli_structural_equivalence_typed_blocks(self):
        self.check(r"""
            local function ir_sig(blocks)
              local parts = {}
              for _, b in ipairs(blocks) do
                if b.type == "tool_call" then
                  parts[#parts + 1] = string.format("tc(%s,%s,%s,c=%d)", b.name, b.status, b.result and "res" or "no", b.count or 1)
                elseif b.type == "prompt_card" then
                  parts[#parts + 1] = string.format("prompt(%s,opts=%d)", b.kind, #(b.options or {}))
                elseif b.type == "error_block" then
                  parts[#parts + 1] = string.format("err(%s)", b.kind)
                else
                  parts[#parts + 1] = b.type
                end
              end
              return table.concat(parts, "->")
            end

            local clis = { "claude", "codex", "agy", "pi", "opencode", "grok" }

            -- Scenario 1: working + paired tool_call + EN/CJK assistant_reply + live thinking (no per-sec timer!)
            local s1 = {
              claude = table.concat({
                "╭─ Claude Code v2.1 ──────────────────────────────────╮",
                "│ ~/projects/rexue                                    │",
                "╰─────────────────────────────────────────────────────╯",
                "⏺ Bash(pytest tests/agents_steps.py)",
                "  ⎿  10 passed in 4.0s",
                "",
                "Updated the stream parser and verified all unit tests pass.",
                "已更新流式解析器并验证全部测试通过。",
                "⠋ Thinking… (18s)",
                "────────────────────────────────────────────────────────",
                "> ",
                "  ? for shortcuts · shift+tab to accept edits",
              }, "\n"),
              codex = table.concat({
                "• Ran pytest tests/agents_steps.py",
                "  └ 10 passed in 4.0s",
                "",
                "Updated the stream parser and verified all unit tests pass.",
                "已更新流式解析器并验证全部测试通过。",
                "⠋ Working (18s • esc to interrupt)",
                "› Ask Codex to do anything",
                "  tab to queue · 100% context left",
              }, "\n"),
              agy = table.concat({
                "▸ Running command: pytest tests/agents_steps.py",
                "10 passed in 4.0s",
                "",
                "  Updated the stream parser and verified all unit tests pass.",
                "  已更新流式解析器并验证全部测试通过。",
                "⠋ Thinking... 18.0s",
                "────────────────────────────────────────────────────────",
                "> ",
                "──── ctx 29% ────",
                "● Swarm(3 workers) · ● Agent(modeler)",
                "────────────────────────────────────────────────────────",
                "󰉋 ~/Projects/rexue |  main | ● working",
                "Orchestrator (Neon) | default | ██░░░░ 29% | In:146k | Out:41k",
              }, "\n"),
              pi = table.concat({
                "  ▎ 修复流式解析器 8:10 PM",
                "  ┃ ✓ Bash pytest tests/agents_steps.py",
                "  ┃ 10 passed in 4.0s",
                "",
                "  Updated the stream parser and verified all unit tests pass.",
                "  已更新流式解析器并验证全部测试通过。",
                "⠋ Thinking... 18s",
                "────────────────────────────────────────────────────────",
                "  ❯",
                "────────────────────────────────────────────────────────",
                "   rexue | main | MCP 3 servers",
                "  GPT-6.3 Astra · xhigh | In:12k | Out:4k",
              }, "\n"),
              opencode = table.concat({
                "┃ Bash(pytest tests/agents_steps.py)",
                "10 passed in 4.0s",
                "",
                "Updated the stream parser and verified all unit tests pass.",
                "已更新流式解析器并验证全部测试通过。",
                "⠋ Working...",
                "   ┃  Ask anything…",
                "   ┃  Build auto · GPT-6.1 Sol · xhigh",
                "   ⊙ 3 MCP /mcps",
                " ✓ Server  ○ UI  Theme  Tools  Experiments",
              }, "\n"),
              grok = table.concat({
                "$ pytest tests/agents_steps.py",
                "   Compiling helper v0.1.0",
                "10 passed in 4.0s",
                "",
                "Updated the stream parser and verified all unit tests pass.",
                "已更新流式解析器并验证全部测试通过。",
                "⠋ Thinking... (18s)",
                "grok-1.0.116 · shift+enter newline · esc stop",
              }, "\n"),
            }
            local ref1
            for _, cli in ipairs(clis) do
              local st = steps.new_state({ dwell_sec = 0 })
              steps.ingest_frame(st, cli, s1[cli], 100)
              local d = steps.build_digest(st, { agent = cli, state = "working", source = "L1" }, 100)
              local sig = ir_sig(d.blocks)
              if not ref1 then ref1 = sig end
              assert(sig == ref1, cli .. " mismatch: " .. sig .. " vs " .. ref1)
              -- Guardrail #3: thinking block must NOT include per-second "(18s)" timer!
              local last_b = d.blocks[#d.blocks]
              assert(last_b.type == "thinking" and not last_b.text:find("18s", 1, true), last_b.text)
            end
            assert(ref1 == "tc(Bash,ok,res,c=1)->assistant_reply->thinking", ref1)

            -- Scenario 2: blocked 3-option prompt_card (identical across all 6 CLIs + attention.card.id matches!)
            local s2 = {
              claude   = "Do you want to proceed?\n❯ 1. Yes\n  2. Yes, allow all\n  3. No\n? for shortcuts",
              codex    = "Do you want to allow this command?\n1. Yes\n2. Allow always\n3. No\ntab to queue",
              agy      = "Do you want to run this command?\n1. Allow once\n2. Allow always\n3. Deny\n──── ctx 20% ────",
              pi       = "Permission required: Allow bash?\n1. Yes\n2. Always\n3. Cancel\n───\n❯",
              opencode = "Permission required: Allow this command?\n1. Allow once\n2. Allow always\n3. Reject\n⊙ 3 MCP /mcps",
              grok     = "Trust this folder?\n1. Yes\n2. Always\n3. No\ngrok-1.0.116 · esc stop",
            }
            local ref2
            for _, cli in ipairs(clis) do
              local st = steps.new_state({ dwell_sec = 0 })
              steps.ingest_frame(st, cli, s2[cli], 200)
              local d = steps.build_digest(st, { agent = cli, source = "L3" }, 200)
              local sig = ir_sig(d.blocks)
              if not ref2 then ref2 = sig end
              assert(sig == ref2, cli .. " prompt mismatch: " .. sig .. " vs " .. ref2)
              assert(d.attention.level == "action" and d.attention.card and d.attention.card.type == "prompt_card")
              assert(#d.attention.card.options == 3)
              assert(d.attention.card.id == d.blocks[1].id, "attention.card.id must match block.id for UI dedup")
            end
            assert(ref2 == "prompt(permission,opts=3)", ref2)

            -- Scenario 3: error_block + failed tool_call (identical across all 6 CLIs)
            local s3 = {
              claude   = "⏺ Bash(cargo test)\n  ⎿  error[E0308]: mismatched types\n? for shortcuts",
              codex    = "• Ran cargo test\n  └ error[E0308]: mismatched types\ntab to queue",
              agy      = "▸ Running command: cargo test\nerror[E0308]: mismatched types\n──── ctx 20% ────",
              pi       = "  ┃ ✗ Bash cargo test\n  ┃ error[E0308]: mismatched types\n───\n❯",
              opencode = "┃ Bash(cargo test)\nerror[E0308]: mismatched types\n⊙ 3 MCP /mcps",
              grok     = "$ cargo test\nerror[E0308]: mismatched types\ngrok-1.0.116 · esc stop",
            }
            local ref3
            for _, cli in ipairs(clis) do
              local st = steps.new_state({ dwell_sec = 0 })
              steps.ingest_frame(st, cli, s3[cli], 300)
              local d = steps.build_digest(st, { agent = cli, source = "L3" }, 300)
              local sig = ir_sig(d.blocks)
              if not ref3 then ref3 = sig end
              assert(sig == ref3, cli .. " err mismatch: " .. sig .. " vs " .. ref3)
              assert(d.attention.level == "error" and d.attention.card and d.attention.card.type == "error_block")
            end
            assert(ref3 == "tc(Bash,fail,res,c=1)->err(error)", ref3)

            -- Choice 3A: consecutive Read blocks merge with full items list for `e` expand; Edit/Bash stay individual
            local st3a = steps.new_state({ dwell_sec = 0 })
            steps.ingest_frame(st3a, "claude", table.concat({
              "⏺ Read(rexue_agents.lua)",
              "⏺ Read(rexue_diff.lua)",
              "⏺ Read(rexue_agents_kitty.lua)",
              "⏺ Edit(rexue_agents.lua)",
              "⏺ Bash(pytest tests/agents_steps.py)",
              "  ⎿  10 passed in 4.0s",
            }, "\n"), 400)
            local d3a = steps.build_digest(st3a, { agent = "claude", state = "done", source = "L1" }, 400)
            assert(#d3a.blocks == 3, "expected 3 blocks (Readx3, Edit, Bash), got " .. #d3a.blocks)
            assert(d3a.blocks[1].name == "Read" and d3a.blocks[1].count == 3 and #d3a.blocks[1].items == 3)
            assert(d3a.blocks[1].result == "3 files" and d3a.blocks[1].detail:find("rexue_agents.lua", 1, true))
            assert(d3a.blocks[2].name == "Edit" and d3a.blocks[2].count == 1)
            assert(d3a.blocks[3].name == "Bash" and d3a.blocks[3].result == "10 passed in 4.0s")
        """)

    def test_real_capture_precision_recall_and_zero_chrome_leaks(self):
        self.check(r"""
            -- Real-capture anatomy checks: Agy 9-row Swarm footer + Pi ┃ failed tool card + ▎ user prompt
            -- + OSC/APC injection + diff spam + 0 failed summary.
            local agy_real = table.concat({
              "  │ quoted task line",
              "> user prompt echo should never leak",
              "▸ Reading /Users/nick/Projects/rexue/rexue_agents.lua",
              "▸ Editing /Users/nick/Projects/rexue/rexue_agents.lua",
              "@@ -10,2 +10,4 @@",
              "+local diff_noise_line = 1",
              "▸ Running command: python3 tests/acceptance.py -k agents",
              "24 passed, 0 failed",
              "",
              "  All 24 acceptance tests passed with zero RGB leaks.",
              "  已完成全部 24 项验收测试，亮暗主题均正常。",
              "\27]2;EVIL_OSC\7\27_Ga=T;AAAA\27\\",
              "────────────────────────────────────────────────────────",
              "> ",
              "──── ctx 42% ────",
              "● Swarm(4 workers) · ● Agent(verifier)",
              "────────────────────────────────────────────────────────",
              "󰉋 ~/Projects/rexue |  main | ● working",
              "Orchestrator (Neon) | default | ██░░░░ 42% | In:146k | Cache:1.6M | Out:41.1k",
            }, "\n")
            local st_a = steps.new_state({ dwell_sec = 0 })
            steps.ingest_frame(st_a, "agy", agy_real, 10)
            local da = steps.build_digest(st_a, { agent = "agy", state = "done", source = "L1" }, 10)
            local found_reply, found_bash_ok, found_err = false, false, false
            for _, b in ipairs(da.blocks) do
              local blob = (b.text or "") .. " " .. (b.target or "") .. " " .. (b.result or "") .. " " .. (b.title or "")
              for _, bad in ipairs({ "Swarm(", "Agent(", "Orchestrator", "ctx 42%", "diff_noise_line",
                                     "user prompt echo", "quoted task line", "EVIL_OSC", "_Ga=T", "\27", "\239\191\189" }) do
                assert(not blob:find(bad, 1, true), "leaked '" .. bad .. "' in: " .. blob)
              end
              if b.type == "assistant_reply" and b.text:find("All 24 acceptance tests", 1, true)
                and b.text:find("已完成全部 24 项", 1, true) then
                found_reply = true
              end
              if b.type == "tool_call" and b.name == "Bash" and b.status == "ok" and b.result == "24 passed, 0 failed" then
                found_bash_ok = true
              end
              if b.type == "error_block" then found_err = true end
            end
            assert(found_reply, "missed EN+CJK assistant_reply")
            assert(found_bash_ok, "missed paired Bash + 0 failed result")
            assert(not found_err, "0 failed falsely triggered error_block")

            -- Pi ┃-railed failed tool card + ▎ user prompt rail + CJK/EN reply + 5-row bottom chrome
            local pi_real = table.concat({
              "  ▎ 请运行测试并检查失败原因 8:20 PM",
              "  │ ✓ Read rexue_agents.lua",
              "  ┃ ✗ Bash",
              "  ┃ $ python3 tests/agents_steps.py",
              "  ┃ AssertionError: expected 0 RGB",
              "  ┃ … (14 lines truncated)",
              "",
              "  Found an RGB style leak in the divider row.",
              "  已定位到分隔线中的硬编码颜色问题。",
              "────────────────────────────────────────────────────────",
              "  ❯",
              "────────────────────────────────────────────────────────",
              "   rexue | main | MCP 3 servers, 86 tools | Pi 1.12.0",
              "  GPT-6.3 Astra · ChatGPT | xhigh | ████████ 12% | In:14k | Out:2k",
            }, "\n")
            local st_p = steps.new_state({ dwell_sec = 0 })
            steps.ingest_frame(st_p, "pi", pi_real, 20)
            local dp = steps.build_digest(st_p, { agent = "pi", state = "error", source = "L3" }, 20)
            local has_pi_card, has_pi_err, has_pi_reply = false, false, false
            for _, b in ipairs(dp.blocks) do
              local blob = (b.text or "") .. " " .. (b.target or "") .. " " .. (b.result or "") .. " " .. (b.title or "")
              for _, bad in ipairs({ "请运行测试", "GPT-6.3 Astra", "MCP 3 servers" }) do
                assert(not blob:find(bad, 1, true), "pi leaked '" .. bad .. "' in: " .. blob)
              end
              if b.type == "tool_call" and b.name == "Bash" and b.status == "fail"
                and b.target == "python3 tests/agents_steps.py"
                and b.result == "AssertionError: expected 0 RGB" then
                has_pi_card = true
              end
              if b.type == "error_block" and b.title == "AssertionError: expected 0 RGB" then
                has_pi_err = true
              end
              if b.type == "assistant_reply" and b.text:find("Found an RGB style leak", 1, true)
                and b.text:find("硬编码颜色问题", 1, true) then
                has_pi_reply = true
              end
            end
            assert(has_pi_card, "missed Pi ┃ failed tool card")
            assert(has_pi_err, "missed Pi error_block")
            assert(has_pi_reply, "missed Pi EN+CJK assistant_reply")
        """)

    def test_hybrid_claude_jsonl_same_cwd_fail_closed_isolation(self):
        self.check(r"""
            local home = rex.fs.home_dir()
            local repo = home .. "/iso-repo"
            local enc = repo:gsub("[/_%.]", "-")
            local sess_dir = home .. "/.claude/sessions"
            local proj_dir = home .. "/.claude/projects/" .. enc
            rex.fs.mkdir(sess_dir)
            rex.fs.mkdir(proj_dir)

            -- Two concurrent Claude transcripts in the EXACT SAME cwd
            local path_a = proj_dir .. "/sess-A.jsonl"
            local path_b = proj_dir .. "/sess-B.jsonl"
            rex.fs.write(path_a, table.concat({
              rex.json.encode({
                type = "assistant",
                message = {
                  role = "assistant",
                  content = {
                    { type = "tool_use", id = "tu1", name = "Bash", input = { command = "pytest tests/a.py" } },
                  },
                },
              }),
              rex.json.encode({
                type = "user",
                message = {
                  role = "user",
                  content = {
                    { type = "tool_result", tool_use_id = "tu1", content = "8 passed in 0.4s", is_error = false },
                  },
                },
              }),
              rex.json.encode({
                type = "assistant",
                message = {
                  role = "assistant",
                  content = {
                    { type = "text", text = "Pane A finished cleanly." },
                  },
                },
              }),
            }, "\n") .. "\n")
            rex.fs.write(path_b, rex.json.encode({
              type = "assistant",
              message = { role = "assistant", content = { { type = "text", text = "Pane B secret reply." } } },
            }) .. "\n")

            -- PID 1001 -> valid PID + matching cwd -> binds to sess-A
            rex.fs.write(sess_dir .. "/1001.json", rex.json.encode({ pid = 1001, sessionId = "sess-A", cwd = repo }))
            -- PID 1003 -> OS PID reuse with DIFFERENT cwd -> MUST fail closed!
            rex.fs.write(sess_dir .. "/1003.json", rex.json.encode({ pid = 1003, sessionId = "sess-B", cwd = home .. "/other-repo" }))
            -- PID 1002 -> NO PID file -> MUST fail closed (never guess sess-B by cwd/mtime!)

            -- 1. PID 1001 binds cleanly & pairs tool_use + tool_result + text; 0-delta tick returns false
            local st1 = steps.new_state({ dwell_sec = 0 })
            local item1 = { agent = "claude", pid = 1001, cwd = repo, state = "working", source = "L1" }
            assert(steps.ingest_local_stream(st1, item1, 100, { home_dir = home }))
            assert(not steps.ingest_local_stream(st1, item1, 101, { home_dir = home }), "0-byte delta must return false")
            local d1 = steps.build_digest(st1, item1, 101)
            assert(d1.meta.stream_source == "hybrid_jsonl" and d1.meta.bound_session_id == "sess-A")
            assert(#d1.blocks == 2, "expected 2 blocks (Bash + reply), got " .. #d1.blocks)
            assert(d1.blocks[1].type == "tool_call" and d1.blocks[1].name == "Bash"
              and d1.blocks[1].status == "ok" and d1.blocks[1].result == "8 passed in 0.4s")
            assert(d1.blocks[2].type == "assistant_reply" and d1.blocks[2].text == "Pane A finished cleanly.")
            -- Deduplication against live TUI frame containing the same tool + reply
            steps.ingest_frame(st1, "claude", "⏺ Bash(pytest tests/a.py)\n  ⎿  8 passed in 0.4s\n\nPane A finished cleanly.", 102)
            local d1_dedup = steps.build_digest(st1, item1, 102)
            assert(#d1_dedup.blocks == 2, "TUI duplicated JSONL blocks: " .. #d1_dedup.blocks)

            -- 2. PID 1002 (same cwd, no PID file) fails closed -> 0 cross-contamination from sess-A/sess-B!
            local st2 = steps.new_state({ dwell_sec = 0 })
            local item2 = { agent = "claude", pid = 1002, cwd = repo, state = "working", source = "L1" }
            assert(not steps.ingest_local_stream(st2, item2, 100, { home_dir = home }))
            local d2 = steps.build_digest(st2, item2, 100)
            assert(d2.meta.bound_session_id == nil and #d2.blocks == 0)

            -- 3. PID 1003 (mismatched cwd — PID reuse) fails closed!
            local st3 = steps.new_state({ dwell_sec = 0 })
            local item3 = { agent = "claude", pid = 1003, cwd = repo, state = "working", source = "L1" }
            assert(not steps.ingest_local_stream(st3, item3, 100, { home_dir = home }))
            assert(st3.bound_session_id == nil)

            -- 4. Remote pane fails closed even when local PID file matches!
            local st_rem = steps.new_state({ dwell_sec = 0 })
            assert(not steps.ingest_local_stream(st_rem, item1, 100, { home_dir = home, is_remote = true }))
            assert(st_rem.bound_session_id == nil)

            -- 5. Non-Claude CLIs fail closed!
            for _, other in ipairs({ "codex", "agy", "pi", "opencode", "grok" }) do
              local sto = steps.new_state({ dwell_sec = 0 })
              assert(not steps.ingest_local_stream(sto, { agent = other, pid = 1001, cwd = repo }, 100, { home_dir = home }))
            end
        """)

    def test_rex_lua_latency_budget_under_2ms(self):
        self.check(r"""
            -- Micro-benchmark on real Rex Lua runtime: 8 KiB viewport parse < 2.0ms p95 across all 6 CLIs,
            -- and 1 MB JSONL incremental tail < 0.5ms p95.
            local sample = table.concat({
              "▸ Running command: pytest tests/agents_steps.py",
              "10 passed in 4.0s",
              "",
              "  Updated the stream parser and verified all unit tests pass.",
              "  已更新流式解析器并验证全部测试通过。",
              "⠋ Thinking... 2.0s",
              "────────────────────────────────────────────────────────",
              "> ",
              "──── ctx 29% ────",
              "● Swarm(3 workers) · ● Agent(modeler)",
              "────────────────────────────────────────────────────────",
              "󰉋 ~/Projects/rexue |  main | ● working",
              "Orchestrator (Neon) | default | ██░░░░ 29% | In:146k | Out:41k",
            }, "\n")
            local big_8k = string.rep(sample .. "\n", 22):sub(1, 8192)
            assert(#big_8k == 8192)

            local iters = 60
            for _, cli in ipairs({ "claude", "codex", "agy", "pi", "opencode", "grok" }) do
              local times = {}
              for i = 1, iters do
                local t0 = rex.time.monotonic()
                steps.parse_tui(cli, big_8k, 1000)
                times[i] = (rex.time.monotonic() - t0) * 1000.0
              end
              table.sort(times)
              local p95 = times[math.floor(iters * 0.95)]
              assert(p95 < 2.0, string.format("%s 8KiB parse_tui p95=%.3fms >= 2.0ms", cli, p95))
            end

            -- 1 MB JSONL incremental tailing (0-byte steady tick)
            local home = rex.fs.home_dir()
            local repo = home .. "/bench-repo"
            local enc = repo:gsub("[/_%.]", "-")
            rex.fs.mkdir(home .. "/.claude/sessions")
            rex.fs.mkdir(home .. "/.claude/projects/" .. enc)
            local jpath = home .. "/.claude/projects/" .. enc .. "/bench.jsonl"
            local row = '{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"Benchmark line payload text"}]}}\n'
            local f = io.open(jpath, "w")
            for _ = 1, 8000 do f:write(row) end
            f:close()
            rex.fs.write(home .. "/.claude/sessions/9001.json", rex.json.encode({ pid = 9001, sessionId = "bench", cwd = repo }))

            local st = steps.new_state({ dwell_sec = 0 })
            local item = { agent = "claude", pid = 9001, cwd = repo }
            steps.ingest_local_stream(st, item, 100, { home_dir = home })
            local jtimes = {}
            for i = 1, iters do
              local t0 = rex.time.monotonic()
              steps.ingest_local_stream(st, item, 100 + i, { home_dir = home })
              jtimes[i] = (rex.time.monotonic() - t0) * 1000.0
            end
            table.sort(jtimes)
            local jp95 = jtimes[math.floor(iters * 0.95)]
            assert(jp95 < 0.5, string.format("1MB JSONL steady tail p95=%.3fms >= 0.5ms", jp95))
        """)

    def test_utf8_cjk_byte_cap_safety_across_tui_and_jsonl(self):
        self.check(r"""
            -- Strict UTF-8 validator: asserts zero truncated codepoints and zero U+FFFD.
            local function assert_valid_utf8(s, ctx)
              assert(type(s) == "string", ctx .. " not string")
              assert(not s:find("\239\191\189", 1, true), "U+FFFD in " .. ctx .. ": " .. s)
              local i, len = 1, #s
              while i <= len do
                local b = s:byte(i)
                if b < 0x80 then
                  i = i + 1
                elseif b >= 0xC2 and b <= 0xDF then
                  assert(i + 1 <= len, "truncated 2-byte UTF-8 in " .. ctx)
                  local b2 = s:byte(i + 1)
                  assert(b2 >= 0x80 and b2 <= 0xBF, "bad cont byte in " .. ctx)
                  i = i + 2
                elseif b >= 0xE0 and b <= 0xEF then
                  assert(i + 2 <= len, "truncated 3-byte UTF-8 in " .. ctx)
                  local b2, b3 = s:byte(i + 1), s:byte(i + 2)
                  assert(b2 >= 0x80 and b2 <= 0xBF and b3 >= 0x80 and b3 <= 0xBF, "bad 3-byte cont in " .. ctx)
                  i = i + 3
                elseif b >= 0xF0 and b <= 0xF4 then
                  assert(i + 3 <= len, "truncated 4-byte UTF-8 in " .. ctx)
                  local b2, b3, b4 = s:byte(i + 1), s:byte(i + 2), s:byte(i + 3)
                  assert(b2 >= 0x80 and b2 <= 0xBF and b3 >= 0x80 and b3 <= 0xBF and b4 >= 0x80 and b4 <= 0xBF, "bad 4-byte cont in " .. ctx)
                  i = i + 4
                else
                  error("invalid UTF-8 lead byte " .. tostring(b) .. " at " .. i .. " in " .. ctx)
                end
              end
            end

            -- 1. >600-byte CJK assistant_reply + CJK tool/error/prompt via TUI parser
            local long_cjk = string.rep("已完成多端流式输出块解析与亮暗终端主题验证测试", 12) -- ~828 bytes (3-byte CJK)
            assert(#long_cjk > 600)
            local st_tui = steps.new_state({ dwell_sec = 0 })
            steps.ingest_frame(st_tui, "agy", table.concat({
              "▸ Editing /Users/nick/项目/" .. string.rep("长路径目录中文名称", 8) .. "/测试.lua",
              "",
              long_cjk,
              "Permission required: 请确认是否允许执行" .. string.rep("中文权限提示内容", 6) .. "？ [y/n]",
            }, "\n"), 100)
            local d_tui = steps.build_digest(st_tui, { agent = "agy", source = "L3" }, 100)
            assert(d_tui.attention.card)
            assert_valid_utf8(d_tui.attention.card.id, "tui attention.card.id")
            assert_valid_utf8(d_tui.attention.card.question, "tui attention.card.question")
            local saw_reply = false
            for _, b in ipairs(d_tui.blocks) do
              assert_valid_utf8(b.id, "tui block.id")
              if b.text then assert_valid_utf8(b.text, "tui block.text") end
              if b.target then assert_valid_utf8(b.target, "tui block.target") end
              if b.type == "assistant_reply" then
                saw_reply = true
                assert(#b.text <= 512 and b.text:sub(-3) == "...", "expected <=512 capped reply")
              end
            end
            assert(saw_reply, "missing capped CJK TUI reply")
            -- Round-trip entire digest through rex.json.encode (verifies valid UTF-8 for snapshot JSON)
            assert_valid_utf8(rex.json.encode(d_tui), "tui digest json")

            -- 2. >600-byte CJK assistant_reply + >200-byte CJK tool target & result via Claude JSONL
            local home = rex.fs.home_dir()
            local repo = home .. "/cjk-repo"
            local enc = repo:gsub("[/_%.]", "-")
            rex.fs.mkdir(home .. "/.claude/sessions")
            rex.fs.mkdir(home .. "/.claude/projects/" .. enc)
            local long_target = "/tmp/" .. string.rep("中文目标文件名测试", 12) .. ".lua"
            local long_result = "Error: " .. string.rep("中文错误输出详情验证", 12)
            assert(#long_target > 200 and #long_result > 200)
            rex.fs.write(home .. "/.claude/projects/" .. enc .. "/cjk-sess.jsonl", table.concat({
              rex.json.encode({
                type = "assistant",
                message = {
                  role = "assistant",
                  content = {
                    { type = "tool_use", id = "tu_cjk", name = "Edit", input = { file_path = long_target } },
                    { type = "text", text = long_cjk },
                  },
                },
              }),
              rex.json.encode({
                type = "user",
                message = {
                  role = "user",
                  content = {
                    { type = "tool_result", tool_use_id = "tu_cjk", content = long_result, is_error = true },
                  },
                },
              }),
            }, "\n") .. "\n")
            rex.fs.write(home .. "/.claude/sessions/7777.json", rex.json.encode({ pid = 7777, sessionId = "cjk-sess", cwd = repo }))

            local st_j = steps.new_state({ dwell_sec = 0 })
            local item_j = { agent = "claude", pid = 7777, cwd = repo, state = "error", source = "L1" }
            assert(steps.ingest_local_stream(st_j, item_j, 200, { home_dir = home }))
            local d_j = steps.build_digest(st_j, item_j, 200)
            assert(#d_j.blocks == 3, "expected tool_call + reply + error_block, got " .. #d_j.blocks)
            for _, b in ipairs(d_j.blocks) do
              assert_valid_utf8(b.id, "jsonl block.id")
              if b.text then assert_valid_utf8(b.text, "jsonl block.text"); assert(#b.text <= 512) end
              if b.target then assert_valid_utf8(b.target, "jsonl block.target"); assert(#b.target <= 160) end
              if b.result then assert_valid_utf8(b.result, "jsonl block.result"); assert(#b.result <= 160) end
              if b.title then assert_valid_utf8(b.title, "jsonl block.title") end
            end
            assert_valid_utf8(rex.json.encode(d_j), "jsonl digest json")
        """)

    def test_review_1_session_repoint_pid_change_and_cli_switch_isolation(self):
        self.check(r"""
            local home = rex.fs.home_dir()
            local repo = home .. "/rev1-repo"
            local enc = repo:gsub("[/_%.]", "-")
            local sess_dir = home .. "/.claude/sessions"
            local proj_dir = home .. "/.claude/projects/" .. enc
            rex.fs.mkdir(sess_dir)
            rex.fs.mkdir(proj_dir)

            local function write_reply(sid, text)
              rex.fs.write(proj_dir .. "/" .. sid .. ".jsonl", rex.json.encode({
                type = "assistant",
                message = { role = "assistant", content = { { type = "text", text = text } } },
              }) .. "\n")
            end
            write_reply("sess-A", "Private reply from Session A.")
            write_reply("sess-B", "Private reply from Session B.")
            write_reply("sess-C", "Private reply from Session C.")
            rex.fs.write(sess_dir .. "/5001.json", rex.json.encode({ pid = 5001, sessionId = "sess-A", cwd = repo }))
            rex.fs.write(sess_dir .. "/5002.json", rex.json.encode({ pid = 5002, sessionId = "sess-C", cwd = repo }))

            -- 1. Bind PID 5001 -> sess-A; normal selection switch preserves history
            local st = steps.new_state({ dwell_sec = 0 })
            local item_a = { agent = "claude", pid = 5001, cwd = repo, state = "working", source = "L1" }
            assert(steps.ingest_local_stream(st, item_a, 10, { home_dir = home }))
            steps.on_select(st, 11)
            assert(not steps.sync_identity(st, item_a))
            local da = steps.build_digest(st, item_a, 11)
            assert(da.meta.bound_session_id == "sess-A" and #da.blocks == 1 and da.blocks[1].text == "Private reply from Session A.")

            -- 2. Repoint sessions/5001.json A -> B for the SAME PID & cwd: wipes A, loads ONLY B!
            rex.fs.write(sess_dir .. "/5001.json", rex.json.encode({ pid = 5001, sessionId = "sess-B", cwd = repo }))
            assert(steps.ingest_local_stream(st, item_a, 12, { home_dir = home }))
            local db = steps.build_digest(st, item_a, 12)
            assert(db.meta.bound_session_id == "sess-B" and #db.blocks == 1, "expected only B, got " .. #db.blocks)
            assert(db.blocks[1].text == "Private reply from Session B.", db.blocks[1].text)

            -- 3. Invalidate sessions/5001.json (removed): clears B's stale transcript & unbinds
            rex.fs.remove(sess_dir .. "/5001.json")
            assert(steps.ingest_local_stream(st, item_a, 13, { home_dir = home }))
            local d_inv = steps.build_digest(st, item_a, 13)
            assert(d_inv.meta.bound_session_id == nil and #d_inv.blocks == 0, "stale B leaked after invalidation")

            -- 4. Rebind 5001 -> A, then PID change 5001 -> 5002 on same block: zero A/C mixing!
            rex.fs.write(sess_dir .. "/5001.json", rex.json.encode({ pid = 5001, sessionId = "sess-A", cwd = repo }))
            assert(steps.ingest_local_stream(st, item_a, 14, { home_dir = home }))
            local item_c = { agent = "claude", pid = 5002, cwd = repo, state = "working", source = "L1" }
            assert(steps.ingest_local_stream(st, item_c, 15, { home_dir = home }))
            local dc = steps.build_digest(st, item_c, 15)
            assert(dc.meta.bound_session_id == "sess-C" and #dc.blocks == 1 and dc.blocks[1].text == "Private reply from Session C.")

            -- 5. CLI switch claude -> codex on the same block clears all old Claude replies & binding
            local item_cx = { agent = "codex", pid = 5003, cwd = repo, state = "working", source = "L3" }
            assert(steps.sync_identity(st, item_cx))
            local dcx = steps.build_digest(st, item_cx, 16)
            assert(dcx.meta.bound_session_id == nil and #dcx.blocks == 0, "old claude blocks leaked into codex")
        """)

    def test_claude_transcript_replacement_and_failed_revalidation(self):
        self.check(r"""
            local home = rex.fs.home_dir()
            local cwd = home .. "/replacement"
            local dir = home .. "/.claude/projects/" .. cwd:gsub("[/_%.]", "-")
            rex.fs.mkdir(dir)
            rex.fs.mkdir(home .. "/.claude/sessions")
            local meta = home .. "/.claude/sessions/5500.json"
            local path = dir .. "/fixture.jsonl"
            local item = { agent = "claude", cwd = cwd, pid = 5500 }
            local st = steps.new_state()
            local function bind()
              rex.fs.write(meta, rex.json.encode({ pid = item.pid, cwd = cwd, sessionId = "fixture" }))
            end
            local function reply(text, sid)
              return rex.json.encode({ type = "assistant", sessionId = sid,
                message = { content = { { type = "text", text = text } } } }) .. "\n"
            end
            local function expect(text)
              assert(steps.ingest_local_stream(st, item, 12, { home_dir = home }))
              local d = steps.build_digest(st, item, 12)
              if text then
                assert(d.meta.bound_session_id == "fixture" and #d.blocks == 1 and d.blocks[1].text == text,
                  rex.json.encode(d.blocks))
              else
                assert(not st.jsonl_cursor and not d.meta.bound_session_id and #d.blocks == 0, rex.json.encode(d))
              end
            end
            bind()
            rex.fs.write(path, reply("Old secret") .. '{"partial"')
            expect("Old secret")
            steps.ingest_frame(st, "claude", "Old secret", 12)
            rex.fs.write(path, reply("New page"))
            expect("New page")
            steps.ingest_frame(st, "claude", "Old secret", 13)
            assert(#steps.build_digest(st, item, 15).blocks == 1, "old viewport replayed after reset")
            rex.fs.write(path, reply("Same len"))
            expect("Same len")
            rex.fs.write(path, reply("Longer replacement page") .. reply("Wrong session", "unrelated"))
            expect("Longer replacement page")
            rex.fs.write(path, "")
            assert(steps.ingest_local_stream(st, item, 16, { home_dir = home }))
            assert(#st.stream_blocks == 0 and st.bound_session_id == "fixture")
            rex.fs.write(path, reply("New content"))
            expect("New content")
            rex.fs.write(meta, '{"pid":')
            expect(nil)
            bind()
            expect("New content")
            rex.fs.remove(path)
            expect(nil)
            rex.fs.write(path, reply("Recovered"))
            expect("Recovered")
            assert(steps.sync_identity(st, { agent = "claude", pid = item.pid, cwd = cwd .. "/other" }))
            assert(not st.jsonl_cursor and not st.bound_session_id and #st.stream_blocks == 0)
            expect("Recovered")
            item.is_remote = true
            expect(nil)
            item.is_remote = false
            rex.fs.write(meta, rex.json.encode({ pid = item.pid, cwd = cwd, sessionId = "../" .. cwd:gsub("[/_%.]", "-") .. "/fixture" }))
            assert(not steps.ingest_local_stream(st, item, 17, { home_dir = home }))
            assert(not st.jsonl_cursor)
        """)

    def test_review_2_jsonl_pending_tools_binding_and_tui_before_jsonl(self):
        self.check(r"""
            local home = rex.fs.home_dir()
            local repo = home .. "/rev2-repo"
            local enc = repo:gsub("[/_%.]", "-")
            rex.fs.mkdir(home .. "/.claude/sessions")
            rex.fs.mkdir(home .. "/.claude/projects/" .. enc)
            local jpath = home .. "/.claude/projects/" .. enc .. "/s2.jsonl"
            rex.fs.write(home .. "/.claude/sessions/6001.json", rex.json.encode({ pid = 6001, sessionId = "s2", cwd = repo }))

            -- Case A: 3 distinct JSONL tool IDs: make test (ok) -> git status (ok) -> make test (fail)
            -- Must NOT turn git status fail or leave the 2nd make test stuck in running!
            rex.fs.write(jpath, table.concat({
              rex.json.encode({ type = "assistant", message = { role = "assistant", content = {
                { type = "tool_use", id = "id1", name = "Bash", input = { command = "make test" } },
              } } }),
              rex.json.encode({ type = "user", message = { role = "user", content = {
                { type = "tool_result", tool_use_id = "id1", content = "all green", is_error = false },
              } } }),
              rex.json.encode({ type = "assistant", message = { role = "assistant", content = {
                { type = "tool_use", id = "id2", name = "Bash", input = { command = "git status" } },
              } } }),
              rex.json.encode({ type = "user", message = { role = "user", content = {
                { type = "tool_result", tool_use_id = "id2", content = "working tree clean", is_error = false },
              } } }),
              rex.json.encode({ type = "assistant", message = { role = "assistant", content = {
                { type = "tool_use", id = "id3", name = "Bash", input = { command = "make test" } },
              } } }),
              rex.json.encode({ type = "user", message = { role = "user", content = {
                { type = "tool_result", tool_use_id = "id3", content = "FAIL: test_foo", is_error = true },
              } } }),
            }, "\n") .. "\n")

            local st = steps.new_state({ dwell_sec = 0 })
            local item = { agent = "claude", pid = 6001, cwd = repo, state = "working", source = "L1" }
            assert(steps.ingest_local_stream(st, item, 10, { home_dir = home }))
            local d = steps.build_digest(st, item, 10)
            local tcs = {}
            for _, b in ipairs(d.blocks) do
              if b.type == "tool_call" then tcs[#tcs + 1] = b end
            end
            assert(#tcs == 3, "expected 3 distinct tool_calls, got " .. #tcs)
            assert(tcs[1].target == "make test" and tcs[1].status == "ok" and tcs[1].result == "all green")
            assert(tcs[2].target == "git status" and tcs[2].status == "ok" and tcs[2].result == "working tree clean",
              "git status corrupted: " .. tostring(tcs[2].status) .. " / " .. tostring(tcs[2].result))
            assert(tcs[3].target == "make test" and tcs[3].status == "fail" and tcs[3].result == "FAIL: test_foo",
              "2nd make test not marked fail: " .. tostring(tcs[3].status))

            -- Case B: TUI-before-JSONL arrival binds pending_tools[id] cleanly without downgrading or duplicating
            local jpath2 = home .. "/.claude/projects/" .. enc .. "/s2b.jsonl"
            rex.fs.write(home .. "/.claude/sessions/6002.json", rex.json.encode({ pid = 6002, sessionId = "s2b", cwd = repo }))
            rex.fs.write(jpath2, rex.json.encode({ type = "assistant", message = { role = "assistant", content = {
              { type = "tool_use", id = "tu_late", name = "Bash", input = { command = "pytest tests/a.py" } },
            } } }) .. "\n")

            local st2 = steps.new_state({ dwell_sec = 0 })
            local item2 = { agent = "claude", pid = 6002, cwd = repo, state = "working", source = "L1" }
            -- TUI arrives first
            steps.ingest_frame(st2, "claude", "⏺ Bash(pytest tests/a.py)", 20)
            -- JSONL tool_use arrives second (must adopt TUI block, NOT downgrade ok->running, and bind pending_tools)
            steps.ingest_local_stream(st2, item2, 21, { home_dir = home })
            local d2a = steps.build_digest(st2, item2, 21)
            assert(#d2a.blocks == 1 and d2a.blocks[1].status == "ok", "TUI-before-JSONL duplicated or downgraded")
            -- JSONL tool_result arrives third and enriches the bound block!
            local f = io.open(jpath2, "a")
            f:write(rex.json.encode({ type = "user", message = { role = "user", content = {
              { type = "tool_result", tool_use_id = "tu_late", content = "9 passed in 0.3s", is_error = false },
            } } }) .. "\n")
            f:close()
            assert(steps.ingest_local_stream(st2, item2, 22, { home_dir = home }))
            local d2b = steps.build_digest(st2, item2, 22)
            assert(#d2b.blocks == 1 and d2b.blocks[1].status == "ok" and d2b.blocks[1].result == "9 passed in 0.3s",
              "late JSONL tool_result dropped: " .. tostring(d2b.blocks[1].result))
        """)

    def test_claude_repeated_tool_use_pairing_in_both_arrival_orders(self):
        self.check(r"""
            local home = rex.fs.home_dir()
            local cwd = home .. "/pairing"
            local dir = home .. "/.claude/projects/" .. cwd:gsub("[/_%.]", "-")
            rex.fs.mkdir(dir)
            rex.fs.mkdir(home .. "/.claude/sessions")
            local path = dir .. "/pair.jsonl"
            local item = { agent = "claude", cwd = cwd, pid = 6800, state = "working" }
            rex.fs.write(home .. "/.claude/sessions/6800.json", rex.json.encode({ pid = item.pid, cwd = cwd, sessionId = "pair" }))
            local function use(id, cmd, name)
              return rex.json.encode({ type = "assistant", message = { content = {
                { type = "tool_use", id = id, name = name or "Bash", input = { command = cmd } }
              } } }) .. "\n"
            end
            local function result(id, text, failed)
              return rex.json.encode({ type = "user", message = { content = {
                { type = "tool_result", tool_use_id = id, content = text, is_error = failed }
              } } }) .. "\n"
            end
            local screen = "⏺ Bash(make test)\n  ⎿  10 passed\n⏺ Bash(git status)\n  ⎿  clean\n⏺ Bash(make test)\n  ⎿  1 failed"
            rex.fs.write(path, use("a", "make test") .. result("a", "10 passed") .. use("b", "git status")
              .. result("b", "clean") .. use("c", "make test") .. result("c", "1 failed", true))
            for _, tui_first in ipairs({true, false}) do
              local st = steps.new_state()
              if tui_first then steps.ingest_frame(st, "claude", screen, 100) end
              assert(steps.ingest_local_stream(st, item, 100, { home_dir = home }))
              if not tui_first then steps.ingest_frame(st, "claude", screen, 100) end
              local blocks = steps.build_digest(st, item, 100).blocks
              assert(#blocks == 4 and blocks[4].type == "error_block", rex.json.encode(blocks))
              assert(blocks[1].id == "jsonl:a" and blocks[1].result == "10 passed" and blocks[1].status == "ok")
              assert(blocks[2].id == "jsonl:b" and blocks[2].result == "clean")
              assert(blocks[3].id == "jsonl:c" and blocks[3].result == "1 failed" and blocks[3].status == "fail")
              steps.ingest_frame(st, "claude", screen .. "\n⏺ Bash(make test)", 101)
              local retry = steps.build_digest(st, item, 101).blocks
              assert(#retry == 5 and retry[5].id ~= "jsonl:c" and retry[3].status == "fail")
            end

            -- The selected-pane sampler can see a structured tool before its TUI-only preamble.
            local mixed = steps.new_state()
            rex.fs.write(path, use("t", "make test"))
            assert(steps.ingest_local_stream(mixed, item, 101, { home_dir = home }))
            steps.ingest_frame(mixed, "claude", "I will now run the suite.\n⏺ Bash(make test)", 101)
            local ordered = steps.build_digest(mixed, item, 101).blocks
            assert(#ordered == 2 and ordered[1].type == "assistant_reply" and ordered[2].id == "jsonl:t",
              rex.json.encode(ordered))

            -- Separate raw Read slots even when the digest folds them. Results complete in reverse order.
            local st = steps.new_state()
            steps.ingest_frame(st, "claude", "⏺ Read(a.lua)\n⏺ Read(b.lua)", 102)
            assert(steps.build_digest(st, item, 102).blocks[1].count == 2)
            rex.fs.write(path, use("r1", "a.lua", "Read") .. use("r2", "b.lua", "Read")
              .. result("r2", "access denied", true) .. result("r1", "20 lines"))
            assert(steps.ingest_local_stream(st, item, 103, { home_dir = home }))
            local reads = steps.build_digest(st, item, 103).blocks
            assert(#reads == 3 and reads[1].id == "jsonl:r1" and reads[1].result == "20 lines")
            assert(reads[2].id == "jsonl:r2" and reads[2].status == "fail" and reads[2].result == "access denied")
        """)

    def test_review_3_unterminated_jsonl_linear_time_no_backtracking(self):
        self.check(r"""
            local home = rex.fs.home_dir()
            local repo = home .. "/rev3-repo"
            local enc = repo:gsub("[/_%.]", "-")
            rex.fs.mkdir(home .. "/.claude/sessions")
            rex.fs.mkdir(home .. "/.claude/projects/" .. enc)
            rex.fs.write(home .. "/.claude/sessions/7001.json", rex.json.encode({ pid = 7001, sessionId = "s3", cwd = repo }))
            local jpath = home .. "/.claude/projects/" .. enc .. "/s3.jsonl"

            local st = steps.new_state({ dwell_sec = 0 })
            local item = { agent = "claude", pid = 7001, cwd = repo, state = "working", source = "L1" }

            -- Test 8 KiB and 16 KiB unterminated JSONL lines (no trailing '\n'): must be O(N), never quadratic!
            for _, pad_len in ipairs({ 8192, 16384 }) do
              local prefix = '{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"'
              local partial = prefix .. string.rep("x", pad_len)
              rex.fs.write(jpath, partial)
              st.jsonl_cursor = nil -- fresh scan
              local t0 = rex.time.monotonic()
              assert(not steps.ingest_local_stream(st, item, 100, { home_dir = home }))
              local dt_ms = (rex.time.monotonic() - t0) * 1000.0
              assert(dt_ms < 25.0, string.format("unterminated %dB took %.2fms (quadratic?)", pad_len, dt_ms))

              -- 30 repeated zero-new-bytes ticks must skip reading/scanning completely
              local t1 = rex.time.monotonic()
              for k = 1, 30 do
                assert(not steps.ingest_local_stream(st, item, 100 + k, { home_dir = home }))
              end
              local idle_ms = (rex.time.monotonic() - t1) * 1000.0
              assert(idle_ms < 25.0, string.format("30 idle ticks on unterminated %dB took %.2fms", pad_len, idle_ms))
            end

            -- A byte-at-a-time writer should only scan the delta on each tick.
            local open = io.open
            local bytes = 0
            io.open = function(path, mode)
              local file = open(path, mode)
              if path ~= jpath or mode ~= "r" then return file end
              return {
                seek = function(_, ...) return file:seek(...) end,
                close = function() return file:close() end,
                read = function(_, ...)
                  local chunk = file:read(...)
                  bytes = bytes + #(chunk or "")
                  return chunk
                end,
              }
            end
            local size = st.jsonl_cursor.last_seen_size
            for i = 1, 128 do
              local f = assert(io.open(jpath, "a"))
              f:write("y")
              f:close()
              assert(not steps.ingest_local_stream(st, item, 150, { home_dir = home }))
              assert(st.jsonl_cursor.last_seen_size == size + i and st.jsonl_cursor.offset == 0)
            end

            io.open = open
            assert(bytes < 128 * 1500, "rescanned an unfinished line on append: " .. bytes .. " bytes")

            -- Once '\n' arrives, the completed line is parsed cleanly!
            local f = io.open(jpath, "a")
            f:write('"}]}}\n')
            f:close()
            assert(steps.ingest_local_stream(st, item, 200, { home_dir = home }))
            local d = steps.build_digest(st, item, 200)
            assert(#d.blocks == 1 and d.blocks[1].type == "assistant_reply" and d.blocks[1].text:find("xxxx", 1, true))
        """)

    def test_review_4_l3_permission_card_question_not_option_and_l1_authority(self):
        self.check(r"""
            local screen = table.concat({
              "Do you want to allow this command?",
              "1. Yes",
              "2. Allow always",
              "3. No",
            }, "\n")

            -- classify_l3_viewport must skip option lines ("2. Allow always") and return the real question!
            local l3 = steps.classify_l3_viewport(screen)
            assert(l3.state == "blocked" and l3.kind == "permission")
            assert(l3.msg == "Do you want to allow this command?", "got option instead of question: " .. l3.msg)

            -- Pure L3 digest shows real question + 3 options (even if an older caller passed option as item.msg)
            local st = steps.new_state({ dwell_sec = 0 })
            steps.ingest_frame(st, "codex", screen, 10)
            local d_l3 = steps.build_digest(st, { agent = "codex", state = "blocked", kind = "permission", msg = "2. Allow always", source = "L3" }, 10)
            assert(d_l3.attention.reason == "Do you want to allow this command?", d_l3.attention.reason)
            assert(d_l3.attention.card.question == "Do you want to allow this command?", d_l3.attention.card.question)
            assert(#d_l3.attention.card.options == 3)

            -- A selected permission option also identifies a less conventional question.
            local custom = "Run the migration now?\n1. Yes\n❯ 2. Allow always\n3. No"
            assert(steps.classify_l3_viewport(custom).msg == "Run the migration now?")
            local custom_st = steps.new_state()
            steps.ingest_frame(custom_st, "codex", custom, 10)
            local card = steps.build_digest(custom_st, { agent = "codex" }, 10).attention.card
            assert(card.question == "Run the migration now?" and #card.options == 3)
            assert(steps.classify_l3_viewport("2. Allow always").msg ~= "2. Allow always")

            -- L1 authority is preserved when source == "L1"
            local d_l1 = steps.build_digest(st, { agent = "codex", state = "blocked", kind = "permission", msg = "Allow write to README?", source = "L1" }, 10)
            assert(d_l1.attention.reason == "Allow write to README?", d_l1.attention.reason)
            local d_idle = steps.build_digest(st, { agent = "codex", state = "idle", msg = "", source = "L1" }, 10)
            assert(d_idle.current.state == "idle" and d_idle.attention.level == "none")
        """)

    def test_review_5_6_8_multiframe_result_repeated_calls_and_dwell_order(self):
        self.check(r"""
            -- #5: Cross-frame Codex tool_call result propagation when status stays "ok"
            local st5 = steps.new_state({ dwell_sec = 0 })
            steps.ingest_frame(st5, "codex", "• Ran pytest tests", 10)
            local d5a = steps.build_digest(st5, { agent = "codex", state = "working", source = "L1" }, 10)
            assert(#d5a.blocks == 1 and d5a.blocks[1].result == nil)
            assert(steps.ingest_frame(st5, "codex", "• Ran pytest tests\n  └ 10 passed", 11))
            local d5b = steps.build_digest(st5, { agent = "codex", state = "working", source = "L1" }, 11)
            assert(#d5b.blocks == 1, "duplicated block on result arrival: " .. #d5b.blocks)
            assert(d5b.blocks[1].result == "10 passed", "result stayed nil across frames: " .. tostring(d5b.blocks[1].result))

            local expanded = "• Ran pytest tests\n  └ 10 passed\n  └ coverage: 98%"
            assert(steps.ingest_frame(st5, "codex", expanded, 12))
            local d5c = steps.build_digest(st5, { agent = "codex", state = "working", source = "L1" }, 12)
            assert(#d5c.blocks == 1 and d5c.blocks[1].detail:find("coverage: 98%", 1, true))
            assert(d5c.meta.fp ~= d5b.meta.fp, "detail-only change failed to trigger redraw")

            -- #6: Repeated same-name/same-target calls (make fail -> Edit main.c -> make ok) stay distinct & ordered!
            local st6 = steps.new_state({ dwell_sec = 0 })
            local f1 = "⏺ Bash(make)\n  ⎿  Error: undefined symbol"
            local f2 = f1 .. "\n⏺ Edit(main.c)"
            local f3 = f2 .. "\n⏺ Bash(make)\n  ⎿  12 passed in 0.5s"
            steps.ingest_frame(st6, "claude", f1, 20)
            steps.ingest_frame(st6, "claude", f2, 21)
            steps.ingest_frame(st6, "claude", f3, 22)
            local d6 = steps.build_digest(st6, { agent = "claude", state = "done", source = "L1" }, 22)
            local tcs6 = {}
            for _, b in ipairs(d6.blocks) do
              if b.type == "tool_call" then tcs6[#tcs6 + 1] = b end
            end
            assert(#tcs6 == 3, "expected 3 tool_calls [make fail, Edit main.c, make ok], got " .. #tcs6)
            assert(tcs6[1].name == "Bash" and tcs6[1].target == "make" and tcs6[1].status == "fail")
            assert(tcs6[2].name == "Edit" and tcs6[2].target == "main.c" and tcs6[2].status == "ok")
            assert(tcs6[3].name == "Bash" and tcs6[3].target == "make" and tcs6[3].status == "ok" and tcs6[3].result == "12 passed in 0.5s")
            assert(tcs6[1].id ~= tcs6[3].id, "repeated invocations must have distinct ids")

            -- Scrolling drops the first Bash row as a new Bash invocation appears below Edit.
            local shifted = steps.new_state()
            steps.ingest_frame(shifted, "claude", f2, 20)
            local tail = "⏺ Edit(main.c)\n⏺ Bash(make)\n  ⎿  12 passed"
            steps.ingest_frame(shifted, "claude", tail, 21)
            steps.ingest_frame(shifted, "claude", tail .. "\n", 22)
            local shifted_blocks = steps.build_digest(shifted, { agent = "claude" }, 22).blocks
            assert(#shifted_blocks == 4 and shifted_blocks[1].status == "fail" and shifted_blocks[4].result == "12 passed",
              rex.json.encode(shifted_blocks))

            local sliding = steps.new_state()
            steps.ingest_frame(sliding, "claude", f3, 22)
            steps.ingest_frame(sliding, "claude", tail .. "\n⏺ Bash(make)", 23)
            local more = steps.build_digest(sliding, { agent = "claude" }, 23).blocks
            assert(#more == 5 and more[4].result == "12 passed" and not more[5].result)

            -- #8: Default dwell_sec=1.0 must NOT invert reply + subsequent tool_call order (same-frame & split-frame)!
            local st8a = steps.new_state() -- default dwell_sec = 1.0
            steps.ingest_frame(st8a, "codex", "I will now run the test suite.\n• Ran pytest tests\n  └ 10 passed", 30.0)
            local d8a = steps.build_digest(st8a, { agent = "codex", state = "working", source = "L1" }, 30.0)
            assert(#d8a.blocks == 2, "expected 2 blocks, got " .. #d8a.blocks)
            assert(d8a.blocks[1].type == "assistant_reply" and d8a.blocks[1].text:find("run the test suite", 1, true),
              "reply overtaken by tool: blocks[1]=" .. tostring(d8a.blocks[1].type))
            assert(d8a.blocks[2].type == "tool_call" and d8a.blocks[2].result == "10 passed")

            -- Split-frame within dwell window (0.5s apart)
            local st8b = steps.new_state() -- default dwell_sec = 1.0
            steps.ingest_frame(st8b, "codex", "I will now run the test suite.", 40.0)
            steps.ingest_frame(st8b, "codex", "I will now run the test suite.\n• Ran pytest tests\n  └ 10 passed", 40.5)
            local d8b = steps.build_digest(st8b, { agent = "codex", state = "working", source = "L1" }, 40.5)
            assert(#d8b.blocks == 2 and d8b.blocks[1].type == "assistant_reply" and d8b.blocks[2].type == "tool_call",
              "split-frame dwell inverted reply and tool")
        """)

    def test_summary_thinking_stability_phase_boundaries_and_turn_reset(self):
        self.check(r"""
            -- Nil state still produces a valid zeroed summary.
            local d_nil = steps.build_digest(nil, { agent = "pi", state = "idle", source = "L1", msg = "" }, 10)
            assert(d_nil.summary and d_nil.summary.thinking.count == 0 and d_nil.summary.thinking.active == false)
            assert(d_nil.summary.tools.total == 0 and d_nil.summary.replies == 0)

            -- 0.5s spinner ticks + 1-frame blank blink + 7-read batch with bottom spinner all stay thinking.count == 1.
            local st = steps.new_state({ dwell_sec = 0 })
            local item = { agent = "agy", state = "working", source = "L1" }
            steps.ingest_l1(st, { state = "working", title = "Audit" }, 100)
            assert(steps.ingest_frame(st, "agy", "▸ Reading a.lua\n⠋ Thinking... (1s)", 100.0))
            local d0 = steps.build_digest(st, item, 100.0)
            assert(d0.summary.thinking.count == 1 and d0.summary.thinking.active == true)
            local fp0 = d0.meta.fp

            -- Repeated 0.5s spinner ticks: zero inflation, zero fp churn.
            assert(not steps.ingest_frame(st, "agy", "▸ Reading a.lua\n⠙ Thinking... (1.5s)", 100.5))
            assert(not steps.ingest_frame(st, "agy", "▸ Reading a.lua\n⠹ Thinking... (2.0s)", 101.0))
            assert(steps.fingerprint(st, item, 101.0) == fp0, "spinner tick churned fp")

            -- Transient 1-frame blank blink must not inflate thinking count or churn fp.
            assert(not steps.ingest_frame(st, "agy", "", 101.5))
            assert(not steps.ingest_frame(st, "agy", "▸ Reading a.lua\n⠸ Thinking... (2.5s)", 102.0))
            assert(steps.build_digest(st, item, 102.0).summary.thinking.count == 1)
            assert(steps.fingerprint(st, item, 102.0) == fp0)

            -- 7 consecutive unsettled Read frames with persistent bottom spinner stay 1 thinking burst.
            local lines = { "▸ Reading a.lua" }
            for idx, name in ipairs({ "b.lua", "c.lua", "d.lua", "e.lua", "f.lua", "g.lua" }) do
              lines[#lines + 1] = "▸ Reading " .. name
              steps.ingest_frame(st, "agy", table.concat(lines, "\n") .. "\n⠼ Working... (" .. tostring(idx + 3) .. "s)", 102.0 + idx * 0.5)
            end
            local d_reads = steps.build_digest(st, item, 106.0)
            assert(d_reads.summary.thinking.count == 1, "read batch inflated thinking: " .. d_reads.summary.thinking.count)
            assert(d_reads.summary.tools.total == 7 and d_reads.summary.tools.ok == 7)

            -- Settled tool result + subsequent spinner opens thinking phase #2.
            lines[#lines + 1] = "▸ Running command: pytest tests/a.py"
            lines[#lines + 1] = "10 passed in 1.2s"
            steps.ingest_frame(st, "agy", table.concat(lines, "\n") .. "\n⠴ Working... (7s)", 107.0)
            local d_p2 = steps.build_digest(st, item, 107.0)
            assert(d_p2.summary.thinking.count == 2, "expected thinking=2 after settled tool, got " .. d_p2.summary.thinking.count)

            -- New assistant_reply + subsequent spinner opens thinking phase #3.
            lines[#lines + 1] = ""
            lines[#lines + 1] = "I found the root cause and will patch it now."
            steps.ingest_frame(st, "agy", table.concat(lines, "\n") .. "\n⠦ Working... (8s)", 108.0)
            local d_p3 = steps.build_digest(st, item, 108.0)
            assert(d_p3.summary.thinking.count == 3, "expected thinking=3 after reply, got " .. d_p3.summary.thinking.count)

            -- Spinner-only arrival when non-spinner content is unchanged still opens a thinking phase.
            local st_sp = steps.new_state({ dwell_sec = 0 })
            steps.ingest_frame(st_sp, "codex", "• Ran pytest tests\n  └ 5 passed", 10)
            assert(steps.build_digest(st_sp, { agent = "codex", state = "working", source = "L1" }, 10).summary.thinking.count == 0)
            assert(steps.ingest_frame(st_sp, "codex", "• Ran pytest tests\n  └ 5 passed\n⠋ Working (1s)", 11))
            local d_sp = steps.build_digest(st_sp, { agent = "codex", state = "working", source = "L1" }, 11)
            assert(d_sp.summary.thinking.count == 1 and d_sp.summary.thinking.active == true)
            assert(not steps.ingest_frame(st_sp, "codex", "• Ran pytest tests\n  └ 5 passed\n⠙ Working (2s)", 12))

            -- Done state clears active thinking; L1 done -> working resets turn thinking count to 0.
            steps.ingest_l1(st, { state = "done", msg = "Done" }, 110)
            local d_done = steps.build_digest(st, { agent = "agy", state = "done", source = "L1" }, 110)
            assert(d_done.summary.thinking.active == false and d_done.summary.thinking.count == 3)
            steps.ingest_l1(st, { state = "working", title = "Next" }, 120)
            local d_reset = steps.build_digest(st, { agent = "agy", state = "working", source = "L1" }, 120)
            assert(d_reset.summary.thinking.count == 0 and d_reset.summary.tools.total == 0)
        """)

    def test_summary_claude_jsonl_thinking_and_hybrid_dedup(self):
        self.check(r"""
            local home = rex.fs.home_dir()
            local repo = home .. "/think-repo"
            local enc = repo:gsub("[/_%.]", "-")
            rex.fs.mkdir(home .. "/.claude/sessions")
            rex.fs.mkdir(home .. "/.claude/projects/" .. enc)

            -- 1. Pure Claude JSONL: thinking -> tool_use -> tool_result -> redacted_thinking -> text => thinking.count == 2
            local j1 = home .. "/.claude/projects/" .. enc .. "/th1.jsonl"
            rex.fs.write(home .. "/.claude/sessions/8101.json", rex.json.encode({ pid = 8101, sessionId = "th1", cwd = repo }))
            rex.fs.write(j1, table.concat({
              rex.json.encode({ type = "assistant", message = { content = {
                { type = "thinking", thinking = "Inspecting tests first..." },
                { type = "tool_use", id = "tu1", name = "Read", input = { file_path = "a.lua" } },
              } } }),
              rex.json.encode({ type = "user", message = { content = {
                { type = "tool_result", tool_use_id = "tu1", content = "ok", is_error = false },
              } } }),
              rex.json.encode({ type = "assistant", message = { content = {
                { type = "redacted_thinking", data = "opaque" },
                { type = "text", text = "Read completed cleanly." },
              } } }),
            }, "\n") .. "\n")

            local st1 = steps.new_state({ dwell_sec = 0 })
            local it1 = { agent = "claude", pid = 8101, cwd = repo, state = "done", source = "L1" }
            assert(steps.ingest_local_stream(st1, it1, 10, { home_dir = home }))
            local d1 = steps.build_digest(st1, it1, 10)
            assert(d1.summary.thinking.count == 2 and d1.summary.thinking.active == false,
              "expected 2 JSONL thinking phases, got " .. d1.summary.thinking.count)
            assert(d1.summary.tools.total == 1 and d1.summary.tools.ok == 1 and d1.summary.replies == 1)
            -- Internal thinking_phase must NOT leak into legacy digest.blocks.
            assert(#d1.blocks == 2 and d1.blocks[1].type == "tool_call" and d1.blocks[2].type == "assistant_reply")

            -- 2. Hybrid TUI-first then JSONL: must pair to thinking.count == 1 (zero double-count).
            local j2 = home .. "/.claude/projects/" .. enc .. "/th2.jsonl"
            rex.fs.write(home .. "/.claude/sessions/8102.json", rex.json.encode({ pid = 8102, sessionId = "th2", cwd = repo }))
            rex.fs.write(j2, rex.json.encode({ type = "assistant", message = { content = {
              { type = "thinking", thinking = "Planning read..." },
              { type = "tool_use", id = "tu2", name = "Read", input = { file_path = "a.lua" } },
            } } }) .. "\n")
            local st2 = steps.new_state({ dwell_sec = 0 })
            local it2 = { agent = "claude", pid = 8102, cwd = repo, state = "working", source = "L1" }
            steps.ingest_frame(st2, "claude", "⠋ Thinking… (1s)\n⏺ Read(a.lua)", 20)
            steps.ingest_local_stream(st2, it2, 21, { home_dir = home })
            local d2 = steps.build_digest(st2, it2, 21)
            assert(d2.summary.thinking.count == 1, "TUI-first hybrid double-counted thinking: " .. d2.summary.thinking.count)
            assert(d2.summary.tools.total == 1)

            -- 3. Hybrid JSONL-first then TUI: must pair to thinking.count == 1 (zero double-count).
            local st3 = steps.new_state({ dwell_sec = 0 })
            steps.ingest_local_stream(st3, it2, 30, { home_dir = home })
            steps.ingest_frame(st3, "claude", "⏺ Read(a.lua)\n⠋ Thinking… (1s)", 31)
            local d3 = steps.build_digest(st3, it2, 31)
            assert(d3.summary.thinking.count == 1, "JSONL-first hybrid double-counted thinking: " .. d3.summary.thinking.count)
            assert(d3.summary.tools.total == 1)
        """)

    def test_summary_tool_aggregation_invariants_and_done_running_settlement(self):
        self.check(r"""
            -- Read x3 (merged in digest.blocks) + Edit + Bash(fail) + standalone error_block + Bash(running).
            local st = steps.new_state({ dwell_sec = 0 })
            steps.ingest_frame(st, "pi", table.concat({
              "Error: disk quota warning",
              "  │ ✓ Read a.lua",
              "  │ ✓ Read b.lua",
              "  │ ✓ Read c.lua",
              "  │ ✓ Edit a.lua",
              "  ┃ ✗ Bash",
              "  ┃ $ make test",
              "  ┃ Error: unit test failed",
              "  │ ● Bash pytest tests/slow.py",
            }, "\n"), 10)

            local d_work = steps.build_digest(st, { agent = "pi", state = "working", source = "L1" }, 10)
            -- digest.blocks folds Read x3 into 1 display block, while summary counts all 6 invocations pre-merge.
            assert(d_work.blocks[1].type == "error_block" and d_work.blocks[1].tool_id == nil)
            assert(d_work.blocks[2].name == "Read" and d_work.blocks[2].count == 3)
            local t = d_work.summary.tools
            assert(t.total == 6 and t.ok == 4 and t.fail == 1 and t.running == 1,
              string.format("bad tools summary: total=%d ok=%d fail=%d run=%d", t.total, t.ok, t.fail, t.running))
            assert(t.total == t.ok + t.fail + t.running)
            assert(t.active_label == "Bash pytest tests/slow.py", tostring(t.active_label))
            -- 2 error_blocks (1 paired + 1 standalone), neither inflates tools.fail!
            assert(d_work.summary.errors == 2, "expected 2 errors, got " .. d_work.summary.errors)

            -- When turn finishes (done/idle), lingering running tool never produces a phantom running count.
            local d_done = steps.build_digest(st, { agent = "pi", state = "done", source = "L1" }, 11)
            assert(d_done.summary.tools.running == 0 and d_done.summary.tools.active_label == nil)
            assert(d_done.summary.tools.total == 6 and d_done.summary.tools.ok == 5 and d_done.summary.tools.fail == 1)
            local d_idle = steps.build_digest(st, { agent = "pi", state = "idle", source = "L1" }, 12)
            assert(d_idle.summary.tools.running == 0 and d_idle.summary.tools.total == 6)
        """)

    def test_summary_smart_eviction_preserves_replies_errors_and_counts(self):
        self.check(r"""
            -- Reply #1 + 30 Read calls + failed Bash + Reply #2 (> MAX_BLOCKS=24):
            -- Smart eviction keeps BOTH replies, the failed tool, and its error_block, while preserving exact total=31!
            local st = steps.new_state({ dwell_sec = 0 })
            steps.ingest_l1(st, { state = "working", title = "DeepAudit" }, 10)
            steps.ingest_frame(st, "claude", "I will inspect all 30 source files first.", 10)
            for i = 1, 30 do
              steps.ingest_frame(st, "claude", string.format("⏺ Read(src/file_%02d.lua)", i), 10 + i)
            end
            steps.ingest_frame(st, "claude", "⏺ Bash(make check)\n  ⎿  Error: lint failed\n\nFinished auditing all files.", 45)
            local d = steps.build_digest(st, { agent = "claude", state = "done", source = "L1" }, 46)
            assert(d.summary.tools.total == 31 and d.summary.tools.ok == 30 and d.summary.tools.fail == 1 and d.summary.tools.running == 0,
              string.format("bad evicted totals: total=%d ok=%d fail=%d", d.summary.tools.total, d.summary.tools.ok, d.summary.tools.fail))
            assert(d.summary.replies == 2, "reply evicted by tool burst: " .. d.summary.replies)
            assert(d.summary.errors == 1, "error evicted by tool burst: " .. d.summary.errors)
            local saw_r1, saw_r2, saw_err = false, false, false
            for _, b in ipairs(d.blocks) do
              if b.type == "assistant_reply" and b.text:find("inspect all 30", 1, true) then saw_r1 = true end
              if b.type == "assistant_reply" and b.text:find("Finished auditing", 1, true) then saw_r2 = true end
              if b.type == "error_block" and b.title == "Error: lint failed" then saw_err = true end
            end
            assert(saw_r1 and saw_r2 and saw_err, "lost reply or error under >MAX_BLOCKS tool burst")

            -- New turn resets evicted_summary too.
            steps.ingest_l1(st, { state = "done", msg = "Done" }, 47)
            steps.ingest_l1(st, { state = "working", title = "Turn2" }, 50)
            local d2 = steps.build_digest(st, { agent = "claude", state = "working", source = "L1" }, 50)
            assert(d2.summary.tools.total == 0 and d2.summary.replies == 0 and d2.summary.errors == 0)
        """)

    def test_summary_failed_tool_visibility_tool_id_and_jsonl_empty_error(self):
        self.check(r"""
            -- 1. All 6 CLIs tag paired error_block.tool_id == tc.id; standalone errors keep tool_id == nil.
            local fail_frames = {
              claude   = "⏺ Bash(cargo test)\n  ⎿  error[E0308]: mismatched types",
              codex    = "• Ran cargo test\n  └ error[E0308]: mismatched types",
              agy      = "▸ Running command: cargo test\nerror[E0308]: mismatched types",
              pi       = "  ┃ ✗ Bash cargo test\n  ┃ error[E0308]: mismatched types",
              opencode = "┃ Bash(cargo test)\nerror[E0308]: mismatched types",
              grok     = "$ cargo test\nerror[E0308]: mismatched types",
            }
            for cli, frame in pairs(fail_frames) do
              local st = steps.new_state({ dwell_sec = 0 })
              steps.ingest_frame(st, cli, frame .. "\n\nError: standalone failure", 10)
              local d = steps.build_digest(st, { agent = cli, state = "error", source = "L3" }, 10)
              local tc, paired_eb, stand_eb
              for _, b in ipairs(d.blocks) do
                if b.type == "tool_call" then tc = b end
                if b.type == "error_block" and b.title:find("E0308", 1, true) then paired_eb = b end
                if b.type == "error_block" and b.title:find("standalone", 1, true) then stand_eb = b end
              end
              assert(tc and paired_eb and paired_eb.tool_id == tc.id, cli .. " missing tool_id on paired error")
              assert(stand_eb and stand_eb.tool_id == nil, cli .. " standalone error wrongly got tool_id")
            end

            -- 2. Claude JSONL: empty content with is_error=true emits fallback error_block with tool_id;
            --    non-adjacent parallel tool_result failure still binds the exact tool_id!
            local home = rex.fs.home_dir()
            local repo = home .. "/err-repo"
            local enc = repo:gsub("[/_%.]", "-")
            rex.fs.mkdir(home .. "/.claude/sessions")
            rex.fs.mkdir(home .. "/.claude/projects/" .. enc)
            local jp = home .. "/.claude/projects/" .. enc .. "/e1.jsonl"
            rex.fs.write(home .. "/.claude/sessions/8201.json", rex.json.encode({ pid = 8201, sessionId = "e1", cwd = repo }))
            rex.fs.write(jp, table.concat({
              rex.json.encode({ type = "assistant", message = { content = {
                { type = "tool_use", id = "p1", name = "Bash", input = { command = "make lint" } },
                { type = "tool_use", id = "p2", name = "Read", input = { file_path = "ok.lua" } },
              } } }),
              rex.json.encode({ type = "user", message = { content = {
                { type = "tool_result", tool_use_id = "p1", content = "", is_error = true },
                { type = "tool_result", tool_use_id = "p2", content = "20 lines", is_error = false },
              } } }),
            }, "\n") .. "\n")

            local stj = steps.new_state({ dwell_sec = 0 })
            local itj = { agent = "claude", pid = 8201, cwd = repo, state = "working", source = "L1" }
            assert(steps.ingest_local_stream(stj, itj, 20, { home_dir = home }))
            local dj = steps.build_digest(stj, itj, 20)
            assert(dj.summary.tools.total == 2 and dj.summary.tools.fail == 1 and dj.summary.tools.ok == 1)
            assert(dj.summary.errors == 1, "empty JSONL tool_result error was silently hidden!")
            local eb = dj.blocks[#dj.blocks]
            assert(eb.type == "error_block" and eb.tool_id == "jsonl:p1" and eb.title:find("make lint", 1, true),
              rex.json.encode(eb))
        """)

    def test_reply_quality_claude_codex_bullets_streaming_dwell_and_cross_cli_summary(self):
        self.check(r"""
            -- 1. Claude ⏺ and Codex • non-tool prose route to assistant_reply (not tool_call("Tool")).
            local st_c = steps.new_state({ dwell_sec = 0 })
            steps.ingest_frame(st_c, "claude", table.concat({
              "⏺ Read(rexue_agents.lua)",
              "⏺ I have updated the highlight styles and verified both themes.",
              "All 24 acceptance checks passed.",
            }, "\n"), 10)
            local dc = steps.build_digest(st_c, { agent = "claude", state = "done", source = "L1" }, 10)
            assert(dc.summary.tools.total == 1 and dc.summary.replies == 1, rex.json.encode(dc.summary))
            assert(dc.blocks[2].type == "assistant_reply"
              and dc.blocks[2].text:find("updated the highlight styles", 1, true)
              and dc.blocks[2].text:find("24 acceptance checks", 1, true), dc.blocks[2].text)

            local st_x = steps.new_state({ dwell_sec = 0 })
            steps.ingest_frame(st_x, "codex", table.concat({
              "• Ran pytest tests/agents_steps.py",
              "  └ 22 passed",
              "• All unit tests pass and the diff is ready for review.",
            }, "\n"), 10)
            local dx = steps.build_digest(st_x, { agent = "codex", state = "done", source = "L1" }, 10)
            assert(dx.summary.tools.total == 1 and dx.summary.replies == 1, rex.json.encode(dx.summary))
            assert(dx.blocks[2].type == "assistant_reply"
              and dx.blocks[2].text:find("ready for review", 1, true), dx.blocks[2].text)

            -- 2. Continuous 0.5s streaming reply under default dwell_sec=1.0 flushes within 1s (no starvation!)
            --    with streaming=true, merges in place (replies==1), and settles streaming=false on quiet/done.
            local st_s = steps.new_state() -- default dwell_sec = 1.0
            local it_s = { agent = "codex", state = "working", source = "L1" }
            steps.ingest_frame(st_s, "codex", "I am updating", 100.0)
            assert(steps.build_digest(st_s, it_s, 100.0).summary.replies == 0)
            steps.ingest_frame(st_s, "codex", "I am updating the parser", 100.5)
            assert(steps.build_digest(st_s, it_s, 100.5).summary.replies == 0)
            steps.ingest_frame(st_s, "codex", "I am updating the parser and tests", 101.0)
            local ds1 = steps.build_digest(st_s, it_s, 101.0)
            assert(ds1.summary.replies == 1 and ds1.blocks[1].streaming == true,
              "streaming reply starved or missing streaming flag")
            steps.ingest_frame(st_s, "codex", "I am updating the parser and tests right now.", 101.5)
            steps.ingest_frame(st_s, "codex", "I am updating the parser and tests right now. Done.", 102.5)
            local ds2 = steps.build_digest(st_s, it_s, 102.5)
            assert(ds2.summary.replies == 1 and ds2.blocks[1].text:find("Done.", 1, true))
            local ds_done = steps.build_digest(st_s, { agent = "codex", state = "done", source = "L1" }, 103.0)
            assert(ds_done.summary.replies == 1 and ds_done.blocks[1].streaming == false)

            -- Digit-boundary guard in pending_reply: "Step 1" must not be swallowed by "Step 10".
            local st_dig = steps.new_state()
            steps.ingest_frame(st_dig, "pi", "Finished Step 1", 10.0)
            steps.ingest_frame(st_dig, "pi", "Finished Step 1\n\nFinished Step 10", 10.5)
            local d_dig = steps.build_digest(st_dig, { agent = "pi", state = "done", source = "L1" }, 12.0)
            assert(d_dig.summary.replies == 2, "expected 2 replies across digit boundary, got " .. d_dig.summary.replies)

            -- Streaming reply + persistent bottom spinner (both dwell_sec=1.0 and dwell_sec=0):
            -- Must merge in place (replies==1), keep thinking.count==1, and clear streaming=false on quiet dwell!
            local st_sp1 = steps.new_state() -- default dwell_sec = 1.0
            local it_sp1 = { agent = "codex", state = "working", source = "L1" }
            steps.ingest_frame(st_sp1, "codex", "I am updating\n⠋ Working (1s)", 100.0)
            steps.ingest_frame(st_sp1, "codex", "I am updating the parser\n⠙ Working (1.5s)", 100.5)
            steps.ingest_frame(st_sp1, "codex", "I am updating the parser and tests\n⠹ Working (2s)", 101.0)
            steps.ingest_frame(st_sp1, "codex", "I am updating the parser and tests right now.\n⠸ Working (2.5s)", 101.5)
            steps.ingest_frame(st_sp1, "codex", "I am updating the parser and tests right now. Done.\n⠼ Working (3.5s)", 102.5)
            local dsp1 = steps.build_digest(st_sp1, it_sp1, 102.5)
            assert(dsp1.summary.replies == 1, "dwell=1+spinner duplicated replies: " .. dsp1.summary.replies)
            assert(dsp1.summary.thinking.count == 1, "dwell=1+spinner inflated thinking: " .. dsp1.summary.thinking.count)
            assert(dsp1.blocks[1].type == "assistant_reply" and dsp1.blocks[1].text:find("Done.", 1, true)
              and dsp1.blocks[1].streaming == true)
            -- Quiet dwell (spinner keeps ticking with no new reply text) settles streaming=false!
            steps.ingest_frame(st_sp1, "codex", "I am updating the parser and tests right now. Done.\n⠴ Working (5.5s)", 104.5)
            local dsp1_quiet = steps.build_digest(st_sp1, it_sp1, 104.5)
            assert(dsp1_quiet.summary.replies == 1 and dsp1_quiet.summary.thinking.count == 1)
            assert(dsp1_quiet.blocks[1].streaming == false, "streaming stayed true after quiet dwell with trailing spinner")

            local st_sp0 = steps.new_state({ dwell_sec = 0 })
            local it_sp0 = { agent = "agy", state = "working", source = "L1" }
            steps.ingest_frame(st_sp0, "agy", "Updating the steps module\n⠋ Thinking... (1s)", 10.0)
            steps.ingest_frame(st_sp0, "agy", "Updating the steps module and unit tests\n⠙ Thinking... (2s)", 11.0)
            steps.ingest_frame(st_sp0, "agy", "Updating the steps module and unit tests cleanly.\n⠹ Thinking... (3s)", 12.0)
            local dsp0 = steps.build_digest(st_sp0, it_sp0, 12.0)
            assert(dsp0.summary.replies == 1, "dwell=0+spinner duplicated replies: " .. dsp0.summary.replies)
            assert(dsp0.summary.thinking.count == 1, "dwell=0+spinner inflated thinking: " .. dsp0.summary.thinking.count)
            assert(dsp0.blocks[1].type == "assistant_reply" and dsp0.blocks[1].text:find("cleanly.", 1, true))

            -- 3. All 6 CLIs produce 100% identical digest.summary on the canonical trajectory.
            local frames = {
              claude   = "⏺ Bash(pytest)\n  ⎿  10 passed\n\nAll checks passed cleanly.\n⠋ Thinking… (5s)",
              codex    = "• Ran pytest\n  └ 10 passed\n\nAll checks passed cleanly.\n⠋ Working (5s • esc to interrupt)",
              agy      = "▸ Running command: pytest\n10 passed\n\nAll checks passed cleanly.\n⠋ Thinking... 5.0s",
              pi       = "  ┃ ✓ Bash pytest\n  ┃ 10 passed\n\nAll checks passed cleanly.\n⠋ Thinking... 5s",
              opencode = "┃ Bash(pytest)\n10 passed\n\nAll checks passed cleanly.\n⠋ Working...",
              grok     = "$ pytest\n10 passed\n\nAll checks passed cleanly.\n⠋ Thinking... (5s)",
            }
            local ref_json
            for _, cli in ipairs({ "claude", "codex", "agy", "pi", "opencode", "grok" }) do
              local s = steps.new_state({ dwell_sec = 0 })
              steps.ingest_frame(s, cli, frames[cli], 50)
              local d = steps.build_digest(s, { agent = cli, state = "working", source = "L1" }, 50)
              local enc_sum = rex.json.encode(d.summary)
              if not ref_json then ref_json = enc_sum end
              assert(enc_sum == ref_json, cli .. " summary mismatch: " .. enc_sum .. " vs " .. ref_json)
            end
        """)


if __name__ == "__main__":
    unittest.main()
