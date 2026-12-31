"""Unit tests for rexue_agents_vt.lua on the isolated Rex Lua runtime."""

import unittest

from acceptance import RexueBase


class AgentsVT(RexueBase):
    def check(self, body):
        self.rex("do", "-e", """
            local vt = dofile(rex.fs.home_dir() .. '/rexue_agents_vt.lua')
        """ + body + "\nreturn {ok=true}")

    def test_sgr_parsing_resets_colors_and_undercurl_degradation(self):
        self.check(r"""
            local f = vt.parse(
              "\27[1;38;2;255;100;50mRGB\27[0m " ..
              "\27[2;3;4:3;9;48;5;236mDICS\27[0m " ..
              "\27[7;31;42mREV\27[27;39;49mNORM " ..
              "\27[38:2::10:20:30;48:5:196mCOLON\27[0m " ..
              "\27[93;104mBRIGHT\27[0m " ..
              "\27[58;2;255;0;0;4:3mRED_CURL\27[0m"
            )
            assert(f.has_visible_text)
            local runs = f.lines[1]
            local function find(txt)
              for _, r in ipairs(runs) do
                if r.text:find(txt, 1, true) then return r end
              end
              error("missing run: " .. txt)
            end
            local rgb = find("RGB")
            assert(rgb.bold and rgb.fg == "#ff6432" and not rgb.dim, "bad RGB")
            local dics = find("DICS")
            assert(dics.dim and dics.italic and dics.underline and dics.strike and dics.bg == 236, "bad DICS")
            local rev = find("REV")
            assert(rev.reverse and rev.fg == 1 and rev.bg == 2, "bad REV")
            local norm = find("NORM")
            assert(not norm.reverse and norm.fg == nil and norm.bg == nil, "bad NORM")
            local col = find("COLON")
            assert(col.fg == "#0a141e" and col.bg == 196, "bad COLON")
            local br = find("BRIGHT")
            assert(br.fg == 11 and br.bg == 12, "bad BRIGHT")
            local rc = find("RED_CURL")
            assert(rc.underline and rc.fg == nil and rc.bg == nil, "58;2 leaked into fg/bg")
        """)

    def test_cuf_cursor_visibility_alt_screen_and_has_visible_text(self):
        self.check(r"""
            local f = vt.parse("\27[?1049h\27[?25l\27[1;33mA\27[0m\27[4CB\r\n\27[3C> Option\27[2;12H")
            assert(f.alt_screen == true)
            assert(f.cursor_visible == false)
            assert(f.cursor_row == 2 and f.cursor_col == 12)
            assert(f.has_visible_text == true)
            -- CUF spaces must have default style (not inherit bold/yellow from A); coalesced with default 'B'.
            assert(f.lines[1][2].text == "    B" and f.lines[1][2].fg == nil and not f.lines[1][2].bold)
            assert(f.lines[2][1].text == "   > Option")

            local f2 = vt.parse("\27[?1049l\27[?25h   \r\n\t  ")
            assert(f2.alt_screen == false)
            assert(f2.cursor_visible == true)
            assert(f2.has_visible_text == false)
        """)

    def test_adversarial_escape_stripping_and_utf8_safety(self):
        self.check(r"""
            local evil = "\27[2J\27[1;5r\27[6n\27[c\27]52;c;ZXZpbA==\7\27]7501;state=error\7\27]8;;https://example.com\27\\LINK\27]8;;\27\\\27_Ga=T;AAAA\27\\OK"
              .. "\228\184\r\n中文\27[38;2"
            local f = vt.parse(evil)
            local all = {}
            for _, line in ipairs(f.lines) do
              for _, r in ipairs(line) do all[#all + 1] = r.text end
            end
            local joined = table.concat(all, "\n")
            assert(joined:find("LINKOK", 1, true), joined)
            assert(joined:find("中文", 1, true), joined)
            assert(not joined:find("ZXZpbA", 1, true), joined)
            assert(not joined:find("7501", 1, true), joined)
            assert(not joined:find("example.com", 1, true), joined)
            assert(not joined:find("_Ga=T", 1, true), joined)
            assert(not joined:find("\27", 1, true), joined)
            assert(not joined:find("\239\191\189", 1, true), "unexpected U+FFFD")
            assert(f.stats.stripped_osc >= 4, f.stats.stripped_osc)
            assert(f.stats.stripped_csi >= 5, f.stats.stripped_csi)
            local decoded = vt.parse("A\239\191\189中文B")
            assert(decoded.lines[1][1].text == "A 中文B")
        """)

    def test_compute_viewport_follow_pan_and_clamp(self):
        self.check(r"""
            -- Follow mode with cursor below/right of viewport anchors cursor into view.
            local sx, sy, ex, ey, mx, my = vt.compute_viewport(120, 40, 40, 15, 75, 28, 0, 0, true)
            assert(sx == 35 and sy == 13 and ex == 74 and ey == 27 and mx == 80 and my == 25)
            -- Follow mode without cursor anchors bottom-left.
            sx, sy, ex, ey = vt.compute_viewport(120, 40, 40, 15, nil, nil, 0, 0, true)
            assert(sx == 0 and sy == 25 and ex == 39 and ey == 39)
            -- Manual pan clamps strictly to [0..max_x, 0..max_y].
            sx, sy, ex, ey = vt.compute_viewport(120, 40, 40, 15, 1, 1, 999, -5, false)
            assert(sx == 80 and sy == 0 and ex == 119 and ey == 14)
            -- Target smaller than viewport clamps to 0 and full target bounds.
            sx, sy, ex, ey, mx, my = vt.compute_viewport(30, 10, 80, 24, 5, 5, 10, 10, false)
            assert(sx == 0 and sy == 0 and ex == 29 and ey == 9 and mx == 0 and my == 0)
        """)

    def test_slice_line_runs_cjk_left_and_right_boundaries(self):
        self.check(r"""
            local function flat(runs)
              local p = {}
              for _, r in ipairs(runs) do p[#p + 1] = r.text end
              return table.concat(p)
            end
            -- Exact column layout:
            -- R1: AAAAAAA(0..6) 测(7..8) 试(9..10) 0(11) 123456789(12..20)
            -- R2: BBBBBBBB(0..7) 123456789(8..16)
            -- R3: AAAAAA(0..5) 汉(6..7) 123456789(8..16)
            -- R4: 测试测试测试(0..11) 0123456789(12..21)
            local f = vt.parse(
              "AAAAAAA\27[44m测试\27[0m0123456789\r\n" ..
              "BBBBBBBB123456789\r\n" ..
              "AAAAAA汉123456789\r\n" ..
              "测试测试测试0123456789"
            )
            local s1 = vt.slice_line_runs(f.lines[1], 8, 12)
            assert(flat(s1) == " 试012345678", "R1 left-crop mismatch: " .. string.format("%q", flat(s1)))
            -- Leading pad space preserves the split wide char's background style.
            assert(s1[1].bg == 4, "left pad lost bg style")
            local s2 = vt.slice_line_runs(f.lines[2], 8, 12)
            assert(flat(s2) == "123456789", "R2 crop mismatch: " .. string.format("%q", flat(s2)))
            local s3 = vt.slice_line_runs(f.lines[3], 8, 12)
            assert(flat(s3) == "123456789", "R3 crop mismatch: " .. string.format("%q", flat(s3)))
            local s4 = vt.slice_line_runs(f.lines[4], 8, 5)
            assert(flat(s4) == "测试0", "R4 crop mismatch: " .. string.format("%q", flat(s4)))
            -- Right boundary splitting '试' (cols 10..11) emits 1 trailing space, never overflowing width 3.
            local s4r = vt.slice_line_runs(f.lines[4], 8, 3)
            assert(flat(s4r) == "测 ", "R4 right-crop mismatch: " .. string.format("%q", flat(s4r)))
            -- Verify '0' in R1 starts at exact viewport column 3 (0-based), matching target column 8+3=11.
            local col = 0
            local zero_col
            for _, r in ipairs(s1) do
              local idx = r.text:find("0", 1, true)
              if idx then
                zero_col = col + rex.text.width(r.text:sub(1, idx - 1))
                break
              end
              col = col + rex.text.width(r.text)
            end
            assert(zero_col == 3, "expected '0' at viewport col 3, got " .. tostring(zero_col))
            assert(not flat(s1):find("\239\191\189", 1, true), "unexpected U+FFFD")
        """)


if __name__ == "__main__":
    unittest.main()
