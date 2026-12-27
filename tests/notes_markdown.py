"""Renderer checks using the same isolated Rex Lua runtime as acceptance.py."""

import unittest

from acceptance import RexueBase


class NotesMarkdown(RexueBase):
    def check(self, body):
        self.rex("do", "-e", """
            local md = dofile(rex.fs.home_dir() .. '/rexue_notes_markdown.lua')
            local function visible(row)
              local parts = {}
              for _, span in ipairs(row.spans) do parts[#parts + 1] = span.text end
              return table.concat(parts)
            end
        """ + body + "\nreturn {ok=true}")

    def test_task_metadata_and_toggle(self):
        self.check(r"""
            local link = '- [x](https://example.org/a(b))'
            local prefix = link .. '\n- [ ]missing-gap\n~~~\n- [ ] code\n~~~\n'
            local task = '\t*\t[\t]\t中文 long task\r\n'
            local text = prefix .. task .. '+ [X]\n'
            local lines = {}
            for _, row in ipairs(md.preview(text, 8)) do
              if row.task_line then
                assert(row.task_line == row.src_line and not lines[row.task_line])
                lines[row.task_line] = row.task_col
              end
            end
            assert(lines[6] == 2 and lines[7] == 1)
            for n in pairs(lines) do assert(n == 6 or n == 7, 'false task on line ' .. n) end
            assert(not md.toggle_task(text, 1) and not md.toggle_task(text, 2))
            assert(md.toggle_task(text, 6) == prefix .. '\t*\t[x]\t中文 long task\r\n+ [X]\n')
            assert(md.toggle_task(text, 7) == prefix .. task .. '+ [ ]\n')
            assert(md.summary(link):find('☑', 1, true) == nil)
            local linked
            for _, span in ipairs(md.source(link, 80)[1].spans) do
              if span.role == 'link' then linked = span.text end
            end
            assert(linked == 'x')
            local ctx = md.line_context(text, #prefix + 1)
            assert(ctx.is_list and not ctx.in_fence and ctx.line_start == #prefix)
        """)

    def test_source_offsets_controls_and_graphemes(self):
        self.check(r"""
            local family = '👨‍👨‍👦‍👦'
            local joined = string.rep(family, 6)
            local text = joined .. '\n# 中\t' .. utf8.char(155) .. '31m\27' .. 'é\n\n'
            local rows = md.source(text, 8)
            assert(rows[1].text == rex.text.truncate(joined, 8))
            assert(rows[2].offset == #family * 4 and rows[#rows].offset == #text)
            for _, row in ipairs(rows) do
              local raw = text:sub(row.offset + 1, row.offset + #row.text)
              assert(row.text == md.display(raw) and visible(row) == row.text)
              assert(not row.text:find('%c') and not row.text:find(utf8.char(155)))
              assert(utf8.len(row.text) and rex.text.width(row.text) <= 8)
            end
            assert(not md.summary(text:sub(#joined + 2)):find(utf8.char(155)))
            assert(md.source('a ́c', 2)[1].text == 'a ́')
        """)

    def test_narrow_prefixes_and_wide_text(self):
        self.check(r"""
            local indent = string.rep(' ', 50)
            local text = indent .. '- [ ] 你好\n' .. indent .. '- 中文\n123456789. 👩‍🎨\n```verylonglang\n文字'
            for _, cols in ipairs({2, 3, 8, 30}) do
              local rows = md.preview(text, cols)
              assert(rows[1].task_col and rows[1].task_col <= cols)
              local parts = {}
              for _, row in ipairs(rows) do
                local s = visible(row)
                assert(rex.text.width(s) <= cols, s)
                parts[#parts + 1] = s
              end
              assert(table.concat(parts):find('👩‍🎨', 1, true))
            end
        """)

    def test_long_whitespace_and_unmatched_delimiters(self):
        self.check(r"""
            local gap = string.rep(' ', 65000)
            local line = 'a' .. gap .. 'b' .. string.rep('[a](', 5000)
            local text = line .. '\n```Lua' .. gap .. 'info' .. string.rep('\nprint(42)', 8000)
            local source, preview = md.source(text, 64), md.preview(text, 64)
            assert(source[#source].offset == #text - #'print(42)')
            assert(source[#source].spans[1].role == 'src_code_func')
            assert(visible(preview[#preview-1]) == '│ print(42)')
            assert(visible(preview[#preview-8001]):find('╭─ Lua', 1, true))
        """)

    def test_summary_underscore_and_incremental_source(self):
        self.check(r"""
            -- Task summary strips inline Markdown.
            local s = md.summary("- [ ] Task with **bold** and [link](https://example.org)")
            assert(s:find("☐ Task with bold", 1, true), s)
            assert(not s:find("**", 1, true), s)

            -- Mid-word underscores do not italicize.
            local prow = md.preview("Here is _foo_bar test.", 40)
            for _, sp in ipairs(prow[1].spans) do
              assert(sp.role ~= "italic", "unexpected italic: " .. sp.text)
            end

            -- Incremental source matches full source across edits and fence toggles.
            local t1 = "# Title\n\n```lua\nlocal x = 1\n```\n\n中文测试 paragraph\n"
            local r1, c1 = md.source_incremental(nil, t1, 40)
            local t2 = "# Title\n\n```lua\nlocal x = 222 中文\n```\n\n中文测试 paragraph\n"
            local r2, c2 = md.source_incremental(c1, t2, 40)
            local full2 = md.source(t2, 40)
            assert(#r2 == #full2)
            for i = 1, #full2 do
              assert(r2[i].offset == full2[i].offset and r2[i].text == full2[i].text)
            end
            assert(c2.words == md.stats(t2).words and c2.lines == md.stats(t2).lines)
            local t3 = "# Title\n\nlocal plain = 1\n```\n\n中文测试 paragraph\n"
            local r3, c3 = md.source_incremental(c2, t3, 40)
            local full3 = md.source(t3, 40)
            assert(#r3 == #full3)
            for i = 1, #full3 do
              assert(r3[i].offset == full3[i].offset and r3[i].text == full3[i].text)
            end
            assert(c3.words == md.stats(t3).words)

            -- Changing fence opener language must re-highlight unchanged interior lines.
            local function check_same_spans(a_rows, b_rows, label)
              assert(#a_rows == #b_rows, label .. " row count")
              for i = 1, #a_rows do
                assert(a_rows[i].offset == b_rows[i].offset and a_rows[i].text == b_rows[i].text, label .. " text@" .. i)
                assert(#a_rows[i].spans == #b_rows[i].spans, label .. " span count@" .. i)
                for j = 1, #a_rows[i].spans do
                  assert(a_rows[i].spans[j].role == b_rows[i].spans[j].role
                    and a_rows[i].spans[j].text == b_rows[i].spans[j].text,
                    label .. " span@" .. i .. "," .. j .. ": " .. a_rows[i].spans[j].role .. " vs " .. b_rows[i].spans[j].role)
                end
              end
            end
            local f_lua = "```lua\nlocal x = 1\n```"
            local f_plain = "```plain\nlocal x = 1\n```"
            local rl, cl = md.source_incremental(nil, f_lua, 40)
            local rp, cp = md.source_incremental(cl, f_plain, 40)
            check_same_spans(rp, md.source(f_plain, 40), "lua->plain")
            local has_plain = false
            for _, sp in ipairs(rp[2].spans) do
              if sp.role == "src_code_plain" then has_plain = true end
              assert(sp.role ~= "src_code_keyword", "stale lua keyword after switch to plain")
            end
            assert(has_plain, "expected src_code_plain in plain fence")
            local rl2 = md.source_incremental(cp, f_lua, 40)
            check_same_spans(rl2, md.source(f_lua, 40), "plain->lua")
        """)


if __name__ == '__main__':
    unittest.main()
