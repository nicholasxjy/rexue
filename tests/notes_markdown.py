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


if __name__ == '__main__':
    unittest.main()
