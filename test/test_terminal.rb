require "test_helper"

class TestTerminal < Minitest::Test
  def test_writes_plain_text_into_buffer
    t = Muxr::Terminal.new(rows: 5, cols: 10)
    t.feed("hi")
    assert_equal "h", t.cell(0, 0).char
    assert_equal "i", t.cell(0, 1).char
    assert_equal 0, t.cursor_row
    assert_equal 2, t.cursor_col
  end

  def test_line_feed_advances_row
    # VT100 LF advances the row but preserves the column (line-discipline
    # ONLCR is the layer responsible for the implicit CR).
    t = Muxr::Terminal.new(rows: 3, cols: 5)
    t.feed("a\r\nb")
    assert_equal "a", t.cell(0, 0).char
    assert_equal "b", t.cell(1, 0).char
  end

  def test_carriage_return_resets_column
    t = Muxr::Terminal.new(rows: 3, cols: 5)
    t.feed("ab\rX")
    assert_equal "X", t.cell(0, 0).char
    assert_equal "b", t.cell(0, 1).char
  end

  def test_csi_cursor_position
    t = Muxr::Terminal.new(rows: 5, cols: 10)
    t.feed("\e[3;5HX")
    assert_equal "X", t.cell(2, 4).char
  end

  def test_dsr_cursor_position_report
    # `\e[6n` (CPR) is how programs like the AWS CLI probe terminal
    # geometry. Without a reply they print "your terminal doesn't support
    # cursor position requests (CPR)" and fall back.
    t = Muxr::Terminal.new(rows: 5, cols: 10)
    t.feed("\e[3;5H\e[6n")
    assert_equal "\e[3;5R", t.take_pending_replies!
    assert_nil t.take_pending_replies!
  end

  def test_dsr_device_status_ok
    t = Muxr::Terminal.new(rows: 5, cols: 10)
    t.feed("\e[5n")
    assert_equal "\e[0n", t.take_pending_replies!
  end

  def test_erase_display_to_end
    t = Muxr::Terminal.new(rows: 4, cols: 5)
    t.feed("abcd\r\nfghi\r\nklmn")
    t.feed("\e[1;3H\e[0J") # cursor home -> (0,0), then (0;2), then erase to end
    assert_equal "a", t.cell(0, 0).char
    assert_equal "b", t.cell(0, 1).char
    assert_equal " ", t.cell(0, 2).char
    assert_equal " ", t.cell(1, 0).char
  end

  def test_sgr_color_persists
    t = Muxr::Terminal.new(rows: 1, cols: 4)
    t.feed("\e[31mAB")
    assert_equal 1, t.cell(0, 0).fg
    assert_equal "A", t.cell(0, 0).char
    assert_equal 1, t.cell(0, 1).fg
  end

  def test_sgr_reset
    t = Muxr::Terminal.new(rows: 1, cols: 4)
    t.feed("\e[31mA\e[0mB")
    assert_equal 1, t.cell(0, 0).fg
    assert_nil t.cell(0, 1).fg
  end

  def test_sgr_dim
    # Claude Code emits SGR 2 for placeholder/suggestion text. Without the
    # DIM attribute, it'd be silently dropped and the placeholder would
    # render at normal intensity.
    t = Muxr::Terminal.new(rows: 1, cols: 4)
    t.feed("\e[2mA\e[22mB")
    assert_equal Muxr::Terminal::DIM, t.cell(0, 0).attrs & Muxr::Terminal::DIM
    assert_equal 0, t.cell(0, 1).attrs & Muxr::Terminal::DIM
  end

  def test_resize_preserves_content_within_bounds
    t = Muxr::Terminal.new(rows: 4, cols: 5)
    t.feed("abc\r\ndef")
    t.resize(4, 5)
    assert_equal "a", t.cell(0, 0).char
    assert_equal "d", t.cell(1, 0).char
    t.resize(5, 6)
    assert_equal "a", t.cell(0, 0).char
    assert_equal "d", t.cell(1, 0).char
  end

  def test_sgr_colon_form_disables_underline
    # `\e[4:0m` is the colon-subparameter form for "no underline". Without
    # explicit colon handling, csi_params collapses "4:0" to 4 and we'd
    # erroneously turn underline ON.
    t = Muxr::Terminal.new(rows: 1, cols: 4)
    t.feed("\e[4mA\e[4:0mB")
    assert_equal Muxr::Terminal::UNDERLINE, t.cell(0, 0).attrs & Muxr::Terminal::UNDERLINE
    assert_equal 0, t.cell(0, 1).attrs & Muxr::Terminal::UNDERLINE
  end

  def test_sgr_colon_form_curly_underline_renders_as_underline
    t = Muxr::Terminal.new(rows: 1, cols: 2)
    t.feed("\e[4:3mA")
    assert_equal Muxr::Terminal::UNDERLINE, t.cell(0, 0).attrs & Muxr::Terminal::UNDERLINE
  end

  def test_sgr_underline_color_semicolon_does_not_leak_into_attrs
    # `\e[58;5;4m` sets the underline color (index 4). The trailing `4` must
    # NOT be re-interpreted as SGR 4 (underline on).
    t = Muxr::Terminal.new(rows: 1, cols: 2)
    t.feed("\e[58;5;4mA")
    assert_equal 0, t.cell(0, 0).attrs & Muxr::Terminal::UNDERLINE
    assert_nil t.cell(0, 0).fg
  end

  def test_sgr_underline_color_rgb_does_not_leak_into_attrs
    # `\e[58;2;1;4;7m` sets RGB underline color. Without consuming the color
    # parameters, the `1`, `4`, and `7` would each toggle BOLD, UNDERLINE,
    # and REVERSE respectively.
    t = Muxr::Terminal.new(rows: 1, cols: 2)
    t.feed("\e[58;2;1;4;7mA")
    assert_equal 0, t.cell(0, 0).attrs
  end

  def test_modify_other_keys_does_not_leak_into_sgr
    # `\e[>4;2m` is xterm's modifyOtherKeys mode set. The `>` prefix marks
    # it as a private/extended CSI, NOT standard SGR. If we strip the `>`
    # and route to apply_sgr, the `4` latches UNDERLINE on globally — which
    # is exactly what was making every character in the Claude Code UI
    # underlined.
    t = Muxr::Terminal.new(rows: 1, cols: 4)
    t.feed("\e[>4;2mABCD")
    4.times do |c|
      assert_equal 0, t.cell(0, c).attrs, "cell #{c} should have no attrs"
    end
  end

  def test_private_mode_r_does_not_set_scroll_region
    # `\e[?2026r` is XTRESTORE for DEC private mode 2026 (synchronized
    # output). The `?` prefix must keep it out of DECSTBM's lap.
    t = Muxr::Terminal.new(rows: 5, cols: 5)
    t.feed("\e[?2026r")
    t.feed("X")
    # Cursor should still be at (0, 0) writing X, not relocated by a
    # spurious scroll-region reset.
    assert_equal "X", t.cell(0, 0).char
  end

  def test_bracketed_paste_mode_tracks_decset_2004
    t = Muxr::Terminal.new(rows: 5, cols: 5)
    refute t.bracketed_paste?, "starts disabled"
    t.feed("\e[?2004h")
    assert t.bracketed_paste?, "enabled by \\e[?2004h"
    t.feed("\e[?2004l")
    refute t.bracketed_paste?, "disabled by \\e[?2004l"
  end

  def test_bracketed_paste_and_sync_modes_are_independent
    # A combined DECSET shouldn't bleed one mode into the other.
    t = Muxr::Terminal.new(rows: 5, cols: 5)
    t.feed("\e[?2026h")
    assert t.sync_pending?
    refute t.bracketed_paste?
    t.feed("\e[?2004h")
    assert t.bracketed_paste?
    assert t.sync_pending?
  end

  def test_sgr_colon_extended_foreground_color
    t = Muxr::Terminal.new(rows: 1, cols: 2)
    t.feed("\e[38:5:9mA")
    assert_equal [:c256, 9], t.cell(0, 0).fg
  end

  def test_autowrap_at_right_edge
    t = Muxr::Terminal.new(rows: 2, cols: 3)
    t.feed("abcd")
    assert_equal "a", t.cell(0, 0).char
    assert_equal "b", t.cell(0, 1).char
    assert_equal "c", t.cell(0, 2).char
    assert_equal "d", t.cell(1, 0).char
  end

  def test_scrollback_captures_lines_scrolled_off_top
    t = Muxr::Terminal.new(rows: 2, cols: 3)
    # Three lines into a 2-row grid: the first line gets pushed into
    # scrollback, the last two stay on the visible grid.
    t.feed("aaa\r\nbbb\r\nccc")
    assert_equal 1, t.scrollback_size
    # Visible grid (offset 0) shows the latest two rows.
    assert_equal "b", t.visible_cell(0, 0).char
    assert_equal "c", t.visible_cell(1, 0).char
  end

  def test_scroll_back_reveals_history
    t = Muxr::Terminal.new(rows: 2, cols: 3)
    t.feed("aaa\r\nbbb\r\nccc")
    t.scroll_back(1)
    assert_equal 1, t.view_offset
    # Top visible row now sources from scrollback, bottom row from the grid.
    assert_equal "a", t.visible_cell(0, 0).char
    assert_equal "b", t.visible_cell(1, 0).char
  end

  def test_scroll_back_clamps_to_scrollback_size
    t = Muxr::Terminal.new(rows: 2, cols: 3)
    t.feed("aaa\r\nbbb\r\nccc")
    t.scroll_back(99)
    assert_equal 1, t.view_offset
  end

  def test_view_offset_bumps_when_scrolled_back_and_new_row_arrives
    # When the user is scrolled back, fresh output must not shift the visible
    # content out from under them — view_offset compensates by tracking the
    # newly-pushed scrollback rows.
    t = Muxr::Terminal.new(rows: 2, cols: 3)
    t.feed("aaa\r\nbbb\r\nccc") # scrollback: [aaa], grid: [bbb, ccc]
    t.scroll_back(1)            # top visible = aaa
    assert_equal "a", t.visible_cell(0, 0).char
    t.feed("\r\nddd")           # scrollback: [aaa, bbb], grid: [ccc, ddd]
    assert_equal 2, t.scrollback_size
    assert_equal 2, t.view_offset
    # Top of view should STILL be aaa — frozen on the same content.
    assert_equal "a", t.visible_cell(0, 0).char
  end

  def test_scroll_to_top_and_bottom
    t = Muxr::Terminal.new(rows: 2, cols: 3)
    t.feed("aaa\r\nbbb\r\nccc\r\nddd")
    t.scroll_to_top
    assert_equal 2, t.view_offset
    assert_equal "a", t.visible_cell(0, 0).char
    t.scroll_to_bottom
    assert_equal 0, t.view_offset
    assert_equal "c", t.visible_cell(0, 0).char
    assert_equal "d", t.visible_cell(1, 0).char
  end

  def test_scrollback_evicts_oldest_at_cap
    cap = Muxr::Terminal.scrollback_max
    t = Muxr::Terminal.new(rows: 2, cols: 3)
    # cap+5 lines worth of scrollback pushes — oldest fall off, newest stays.
    lines = Array.new(cap + 5) { |i| format("%03d", i % 1000) }
    t.feed(lines.join("\r\n"))
    assert_equal cap, t.scrollback_size
  end

  def test_partial_scroll_region_does_not_pollute_scrollback
    t = Muxr::Terminal.new(rows: 4, cols: 3)
    # \e[1;3r sets DECSTBM scroll region to rows 1..3 (1-based); CSI r also
    # homes the cursor. Then four LFs would scroll within rows 0..2 — nothing
    # should reach scrollback.
    t.feed("\e[1;3r")
    4.times { t.feed("a\r\n") }
    assert_equal 0, t.scrollback_size
  end

  def test_visible_cell_falls_back_to_blank_for_narrow_scrollback_row
    t = Muxr::Terminal.new(rows: 2, cols: 3)
    t.feed("aa\r\nbb\r\ncc")
    t.scroll_back(1)
    # The scrollback row is 3 cols wide; reading past it should still work.
    cell = t.visible_cell(0, 2)
    assert_equal " ", cell.char
  end

  def test_selection_extract_single_row
    t = Muxr::Terminal.new(rows: 2, cols: 6)
    t.feed("hello\r\nworld")
    t.start_selection_at_visible(0, 0)
    t.move_selection_cursor_by(0, 4) # extend to col 4 (inclusive)
    assert t.selection_active?
    assert_equal "hello", t.extract_selection_text
  end

  def test_selection_extract_multi_row_strips_trailing_whitespace
    t = Muxr::Terminal.new(rows: 3, cols: 8)
    t.feed("one\r\ntwo\r\nthree")
    t.start_selection_at_visible(0, 0)
    t.move_selection_cursor_by(2, 7) # row 2 col 7 (end of row)
    assert_equal "one\ntwo\nthree", t.extract_selection_text
  end

  def test_selection_extract_handles_reverse_anchor_cursor_order
    # Anchor below cursor: extract should still be in reading order.
    t = Muxr::Terminal.new(rows: 2, cols: 5)
    t.feed("aaaaa\r\nbbbbb")
    t.start_selection_at_visible(1, 4)
    t.move_selection_cursor_by(-1, -4) # back to (0,0)
    assert_equal "aaaaa\nbbbbb", t.extract_selection_text
  end

  def test_selection_spans_scrollback_and_live_buffer
    t = Muxr::Terminal.new(rows: 2, cols: 5)
    t.feed("aaaaa\r\nbbbbb\r\nccccc")
    # scrollback: [aaaaa], grid: [bbbbb, ccccc]. Anchor on scrollback row.
    t.scroll_back(1)                       # view: [aaaaa, bbbbb]
    t.start_selection_at_visible(0, 0)     # timeline row 0 (aaaaa), col 0
    t.scroll_to_bottom                     # back to view: [bbbbb, ccccc]
    t.move_selection_cursor_by(2, 4)       # to bottom row col 4 (ccccc end)
    assert_equal "aaaaa\nbbbbb\nccccc", t.extract_selection_text
  end

  def test_selection_cursor_movement_auto_scrolls_view
    t = Muxr::Terminal.new(rows: 2, cols: 3)
    t.feed("aaa\r\nbbb\r\nccc")
    t.scroll_back(1)                       # view: [aaa, bbb]
    t.start_selection_at_visible(0, 0)     # on aaa
    assert_equal 1, t.view_offset
    t.move_selection_cursor_by(2, 0)       # cursor jumps to ccc — must scroll forward
    assert_equal 0, t.view_offset
  end

  def test_clear_selection_removes_state
    t = Muxr::Terminal.new(rows: 2, cols: 3)
    t.feed("aa\r\nbb")
    t.start_selection_at_visible(0, 0)
    t.move_selection_cursor_by(1, 1)
    t.clear_selection
    refute t.selection_active?
    assert_equal "", t.extract_selection_text
  end

  def test_selected_at_visible_marks_cells_inside_range
    t = Muxr::Terminal.new(rows: 2, cols: 4)
    t.feed("abcd\r\nefgh")
    t.start_selection_at_visible(0, 1)
    t.move_selection_cursor_by(1, 1) # (1,2)
    assert t.selected_at_visible?(0, 1)
    assert t.selected_at_visible?(0, 3)
    assert t.selected_at_visible?(1, 2)
    refute t.selected_at_visible?(0, 0)
    refute t.selected_at_visible?(1, 3)
  end

  def test_selection_cursor_visible_returns_nil_when_off_screen
    # Anchor cursor on a scrollback row, then page forward past it so the
    # cursor is no longer inside the viewport. Auto-follow keeps the cursor
    # visible when the user moves IT — but plain scrolling should not.
    t = Muxr::Terminal.new(rows: 2, cols: 3)
    t.feed("aaa\r\nbbb\r\nccc\r\nddd")
    t.scroll_back(2)                       # view: [aaa, bbb]
    t.start_selection_at_visible(0, 0)     # cursor on aaa (timeline row 0)
    refute_nil t.selection_cursor_visible
    t.scroll_to_bottom                     # view: [ccc, ddd], cursor at aaa is off-screen
    assert_nil t.selection_cursor_visible
  end

  def test_resize_clears_selection
    t = Muxr::Terminal.new(rows: 3, cols: 5)
    t.feed("abc\r\ndef")
    t.start_selection_at_visible(0, 0)
    t.move_selection_cursor_by(1, 2)
    assert t.selection_active?
    t.resize(4, 6)
    refute t.selection_active?
  end

  def test_place_selection_cursor_does_not_activate_selection
    t = Muxr::Terminal.new(rows: 2, cols: 3)
    t.feed("aa\r\nbb")
    t.place_selection_cursor(0, 0)
    refute t.selection_active?
    # Cursor is movable even without an anchor.
    t.move_selection_cursor_by(1, 1)
    refute t.selection_active?
    refute_nil t.selection_cursor_visible
  end

  def test_anchor_selection_after_navigation
    t = Muxr::Terminal.new(rows: 2, cols: 4)
    t.feed("abcd\r\nefgh")
    t.place_selection_cursor(0, 1)
    t.anchor_selection!
    assert t.selection_active?
    assert_equal :linear, t.selection_mode
    t.move_selection_cursor_by(1, 1) # extend to (1, 2)
    assert_equal "bcd\nefg", t.extract_selection_text
  end

  def test_clear_anchor_keeps_cursor
    t = Muxr::Terminal.new(rows: 2, cols: 3)
    t.feed("aa\r\nbb")
    t.start_selection_at_visible(0, 0)
    t.move_selection_cursor_by(1, 1)
    t.clear_anchor!
    refute t.selection_active?
    refute_nil t.selection_cursor_visible
  end

  def test_block_selection_extracts_rectangle
    t = Muxr::Terminal.new(rows: 3, cols: 6)
    t.feed("abcdef\r\nghijkl\r\nmnopqr")
    t.place_selection_cursor(0, 1)
    t.anchor_selection!(mode: :block)
    t.move_selection_cursor_by(2, 2) # rect: rows 0..2, cols 1..3
    assert_equal :block, t.selection_mode
    assert_equal "bcd\nhij\nnop", t.extract_selection_text
  end

  def test_block_selection_handles_reverse_corners
    # Anchor in the bottom-right, cursor moves to top-left → still extracts
    # the natural rectangle in reading order.
    t = Muxr::Terminal.new(rows: 3, cols: 6)
    t.feed("abcdef\r\nghijkl\r\nmnopqr")
    t.place_selection_cursor(2, 3) # anchor at bottom-right corner
    t.anchor_selection!(mode: :block)
    t.move_selection_cursor_by(-2, -2) # cursor to (0, 1)
    assert_equal "bcd\nhij\nnop", t.extract_selection_text
  end

  def test_block_selection_selected_at_visible_marks_rectangle_only
    t = Muxr::Terminal.new(rows: 3, cols: 4)
    t.feed("abcd\r\nefgh\r\nijkl")
    t.place_selection_cursor(0, 1)
    t.anchor_selection!(mode: :block)
    t.move_selection_cursor_by(2, 1) # rows 0..2, cols 1..2
    assert t.selected_at_visible?(0, 1)
    assert t.selected_at_visible?(1, 2)
    assert t.selected_at_visible?(2, 1)
    # Outside the rectangle, including cells inside the linear-mode reading
    # path: (0, 3) is between top-left and bottom-right when read linearly,
    # but is NOT in the block rectangle.
    refute t.selected_at_visible?(0, 3)
    refute t.selected_at_visible?(1, 0)
    refute t.selected_at_visible?(2, 3)
  end

  def test_anchor_selection_is_a_noop_without_a_placed_cursor
    t = Muxr::Terminal.new(rows: 2, cols: 3)
    t.feed("aa\r\nbb")
    t.anchor_selection!
    refute t.selection_active?
  end

  def test_word_forward_skips_to_next_word_start
    t = Muxr::Terminal.new(rows: 1, cols: 20)
    t.feed("hello world foo")
    t.place_selection_cursor(0, 0)
    t.selection_cursor_word_forward
    assert_equal [0, 6], t.selection_cursor_visible # 'w' of "world"
    t.selection_cursor_word_forward
    assert_equal [0, 12], t.selection_cursor_visible # 'f' of "foo"
  end

  def test_word_forward_stops_at_punctuation_boundary
    t = Muxr::Terminal.new(rows: 1, cols: 20)
    t.feed("foo,bar baz")
    t.place_selection_cursor(0, 0)
    t.selection_cursor_word_forward
    assert_equal [0, 3], t.selection_cursor_visible # comma is its own word
    t.selection_cursor_word_forward
    assert_equal [0, 4], t.selection_cursor_visible # 'b' of "bar"
  end

  def test_word_forward_big_treats_punct_and_alnum_as_one_word
    t = Muxr::Terminal.new(rows: 1, cols: 20)
    t.feed("foo,bar baz")
    t.place_selection_cursor(0, 0)
    t.selection_cursor_word_forward(big: true)
    assert_equal [0, 8], t.selection_cursor_visible # 'b' of "baz"
  end

  def test_word_end_moves_to_end_of_word
    t = Muxr::Terminal.new(rows: 1, cols: 20)
    t.feed("hello world")
    t.place_selection_cursor(0, 0)
    t.selection_cursor_word_end
    assert_equal [0, 4], t.selection_cursor_visible # 'o' of "hello"
    t.selection_cursor_word_end
    assert_equal [0, 10], t.selection_cursor_visible # 'd' of "world"
  end

  def test_word_backward_returns_to_word_start
    t = Muxr::Terminal.new(rows: 1, cols: 20)
    t.feed("hello world foo")
    t.place_selection_cursor(0, 14) # on the last 'o' of "foo"
    t.selection_cursor_word_backward
    assert_equal [0, 12], t.selection_cursor_visible # 'f'
    t.selection_cursor_word_backward
    assert_equal [0, 6], t.selection_cursor_visible # 'w'
    t.selection_cursor_word_backward
    assert_equal [0, 0], t.selection_cursor_visible # 'h'
  end

  def test_word_backward_big_skips_punctuation
    t = Muxr::Terminal.new(rows: 1, cols: 20)
    t.feed("foo,bar baz")
    t.place_selection_cursor(0, 10) # 'z' of "baz"
    t.selection_cursor_word_backward(big: true)
    assert_equal [0, 8], t.selection_cursor_visible # 'b' of "baz"
    t.selection_cursor_word_backward(big: true)
    assert_equal [0, 0], t.selection_cursor_visible # 'f' of "foo,bar" (one WORD)
  end

  def test_first_non_blank_skips_leading_whitespace
    t = Muxr::Terminal.new(rows: 1, cols: 10)
    t.feed("   hello")
    t.place_selection_cursor(0, 0)
    t.selection_cursor_to_first_non_blank
    assert_equal [0, 3], t.selection_cursor_visible
  end

  def test_viewport_jump_places_cursor_on_visible_lines
    t = Muxr::Terminal.new(rows: 3, cols: 5)
    t.feed("aaaaa\r\n bbbb\r\n  ccc")
    t.place_selection_cursor(0, 4)
    t.selection_cursor_to_viewport(:top)
    assert_equal [0, 0], t.selection_cursor_visible
    t.selection_cursor_to_viewport(:middle)
    assert_equal [1, 1], t.selection_cursor_visible # first non-blank of " bbbb"
    t.selection_cursor_to_viewport(:bottom)
    assert_equal [2, 2], t.selection_cursor_visible # first non-blank of "  ccc"
  end

  def test_word_forward_crosses_row_boundary
    # "hello" fills the full row, no internal whitespace, so the next word
    # start is the 'w' that starts on the row below.
    t = Muxr::Terminal.new(rows: 3, cols: 5)
    t.feed("hello\r\nworld\r\nbye")
    t.place_selection_cursor(0, 0)
    t.selection_cursor_word_forward
    assert_equal [1, 0], t.selection_cursor_visible
    t.selection_cursor_word_forward
    assert_equal [2, 0], t.selection_cursor_visible
  end

  def test_osc_8_hyperlink_stamps_cells_with_payload
    t = Muxr::Terminal.new(rows: 1, cols: 5)
    t.feed("\e]8;;https://example.com\e\\link\e]8;;\e\\")
    payload = t.cell(0, 0).hyperlink
    assert_equal "8;;https://example.com", payload
    # All four chars of "link" share the same interned payload object.
    assert_same payload, t.cell(0, 1).hyperlink
    assert_same payload, t.cell(0, 2).hyperlink
    assert_same payload, t.cell(0, 3).hyperlink
    # Outside the link, no hyperlink is attached.
    assert_nil t.cell(0, 4).hyperlink
  end

  def test_osc_8_hyperlink_survives_autowrap
    # The defining bug: a URL that wraps across rows. After autowrap, the
    # cells on the second row must still carry the hyperlink so the renderer
    # can re-wrap them in one OSC 8 region.
    t = Muxr::Terminal.new(rows: 2, cols: 3)
    t.feed("\e]8;;https://example.com/longpath\e\\abcdef\e]8;;\e\\")
    assert_equal "8;;https://example.com/longpath", t.cell(0, 0).hyperlink
    assert_equal t.cell(0, 0).hyperlink, t.cell(1, 0).hyperlink
    assert_equal "f", t.cell(1, 2).char
    assert_equal t.cell(0, 0).hyperlink, t.cell(1, 2).hyperlink
  end

  def test_osc_8_bel_terminator_is_accepted
    # OSC may be closed by BEL (0x07) instead of ST (ESC \). Older tools
    # commonly emit the BEL form.
    t = Muxr::Terminal.new(rows: 1, cols: 3)
    t.feed("\e]8;;https://x\x07ab\e]8;;\x07c")
    assert_equal "8;;https://x", t.cell(0, 0).hyperlink
    assert_equal "8;;https://x", t.cell(0, 1).hyperlink
    assert_nil t.cell(0, 2).hyperlink
  end

  def test_osc_8_empty_uri_closes_link
    t = Muxr::Terminal.new(rows: 1, cols: 3)
    t.feed("\e]8;;https://x\e\\a\e]8;;\e\\bc")
    assert_equal "8;;https://x", t.cell(0, 0).hyperlink
    assert_nil t.cell(0, 1).hyperlink
    assert_nil t.cell(0, 2).hyperlink
  end

  def test_osc_8_with_id_preserves_full_payload
    # An `id=` parameter is the hint terminals use to merge spans across
    # gaps. Round-trip the whole body so Ghostty (and friends) see what the
    # source emitted.
    t = Muxr::Terminal.new(rows: 1, cols: 1)
    t.feed("\e]8;id=42;https://x\e\\a")
    assert_equal "8;id=42;https://x", t.cell(0, 0).hyperlink
  end

  # ---------- plain-text URL detection ----------

  def test_detects_plain_url_and_stamps_cells
    t = Muxr::Terminal.new(rows: 1, cols: 30)
    t.feed("see https://example.com here")
    link = t.cell(0, 4).hyperlink
    refute_nil link
    assert_includes link, "https://example.com"
    assert_includes link, "id=muxr-url-"
    assert_equal link, t.cell(0, 22).hyperlink
    assert_nil t.cell(0, 0).hyperlink
    assert_nil t.cell(0, 24).hyperlink
  end

  def test_wrapped_url_shares_one_id_across_rows
    # The whole point: a URL that wraps across rows must share one OSC 8
    # `id=` so the outer terminal recognises both halves as one click target.
    t = Muxr::Terminal.new(rows: 2, cols: 20)
    t.feed("https://example.com/some-very-long-path")
    link = t.cell(0, 0).hyperlink
    refute_nil link
    assert_includes link, "id=muxr-url-"
    assert_equal link, t.cell(1, 0).hyperlink
    assert_equal link, t.cell(1, 18).hyperlink
  end

  def test_trims_trailing_sentence_punctuation
    t = Muxr::Terminal.new(rows: 1, cols: 30)
    t.feed("see https://example.com.")
    link = t.cell(0, 4).hyperlink
    refute_nil link
    assert_includes link, "https://example.com"
    refute_includes link, "https://example.com."
    # The trailing period itself is not part of the link.
    assert_nil t.cell(0, 23).hyperlink
  end

  def test_does_not_clobber_program_emitted_hyperlink
    # If an inner program already wrapped the URL in OSC 8, leave its
    # payload alone — the program knows best.
    t = Muxr::Terminal.new(rows: 1, cols: 30)
    t.feed("\e]8;;https://other.com\e\\https://example.com\e]8;;\e\\")
    assert_equal "8;;https://other.com", t.cell(0, 0).hyperlink
  end

  def test_same_url_produces_stable_payload_across_feeds
    # Idempotent scanning: re-feeding the same screen content must yield the
    # exact same hyperlink object, so the renderer's diff doesn't churn.
    t = Muxr::Terminal.new(rows: 1, cols: 30)
    t.feed("https://example.com")
    first = t.cell(0, 0).hyperlink
    t.feed("")
    assert_equal first, t.cell(0, 0).hyperlink
  end

  # ---------- search ----------

  def test_search_finds_matches_across_timeline
    t = Muxr::Terminal.new(rows: 2, cols: 8)
    # First two lines roll into scrollback, last two stay on the grid.
    t.feed("hello\r\nworld\r\nhello\r\nfoo")
    count = t.search("hello")
    assert_equal 2, count
    # Match rows: scrollback row 0 and live buffer row 0 (timeline index 2).
    rows = t.search_matches.map { |m| m[0] }
    assert_equal [0, 2], rows
  end

  def test_search_smart_case_is_insensitive_when_query_is_lowercase
    t = Muxr::Terminal.new(rows: 1, cols: 10)
    t.feed("Hello")
    assert_equal 1, t.search("hello")
  end

  def test_search_smart_case_is_sensitive_when_query_has_uppercase
    t = Muxr::Terminal.new(rows: 1, cols: 10)
    t.feed("hello")
    assert_equal 0, t.search("Hello")
  end

  def test_search_empty_query_clears_state
    t = Muxr::Terminal.new(rows: 1, cols: 5)
    t.feed("hi")
    t.search("hi")
    assert t.search_active?
    t.search("")
    refute t.search_active?
    assert_nil t.search_query
  end

  def test_search_forward_jumps_to_first_match_at_or_after_top
    t = Muxr::Terminal.new(rows: 2, cols: 5)
    t.feed("aaa\r\nbbb\r\naaa\r\nccc") # scrollback: [aaa, bbb], grid: [aaa, ccc]
    t.scroll_to_top
    t.search("aaa", direction: :forward)
    # First forward match from top of viewport is the scrollback "aaa" at tr 0.
    assert_equal 0, t.search_matches[t.search_current][0]
  end

  def test_search_backward_jumps_to_match_at_or_before_top
    t = Muxr::Terminal.new(rows: 2, cols: 5)
    t.feed("aaa\r\nbbb\r\naaa\r\nccc")
    # User has scrolled back so top of viewport == timeline row 1 (bbb).
    t.scroll_back(1)
    t.search("aaa", direction: :backward)
    assert_equal 0, t.search_matches[t.search_current][0]
  end

  def test_find_in_direction_advances_and_wraps
    t = Muxr::Terminal.new(rows: 2, cols: 5)
    t.feed("aaa\r\nbbb\r\naaa\r\nccc")
    t.scroll_to_top
    t.search("aaa", direction: :forward) # lands on tr 0
    t.find_in_direction(:forward)        # advances to tr 2
    assert_equal 2, t.search_matches[t.search_current][0]
    t.find_in_direction(:forward)        # wraps back to tr 0
    assert_equal 0, t.search_matches[t.search_current][0]
  end

  def test_cell_in_match_highlights_visible_match_cells
    t = Muxr::Terminal.new(rows: 1, cols: 5)
    t.feed("hi yo")
    t.search("yo")
    refute t.cell_in_match?(0, 2) # space before match
    assert t.cell_in_match?(0, 3) # 'y'
    assert t.cell_in_match?(0, 4) # 'o'
  end

  def test_clear_search_removes_state
    t = Muxr::Terminal.new(rows: 1, cols: 3)
    t.feed("foo")
    t.search("foo")
    t.clear_search
    refute t.search_active?
    assert_empty t.search_matches
  end

  # ---------- wide / combining characters ----------

  def test_char_width_classifies_codepoints
    assert_equal 1, Muxr::Terminal.char_width("a".ord)
    assert_equal 1, Muxr::Terminal.char_width("é".ord)        # precomposed
    assert_equal 0, Muxr::Terminal.char_width("́".ord)   # combining acute
    assert_equal 2, Muxr::Terminal.char_width("中".ord)        # CJK
    assert_equal 2, Muxr::Terminal.char_width("🐛".ord)        # emoji
    assert_equal 2, Muxr::Terminal.char_width("가".ord)        # Hangul syllable
  end

  def test_wide_char_advances_cursor_two_columns
    t = Muxr::Terminal.new(rows: 2, cols: 10)
    t.feed("中x")
    assert_equal "中", t.cell(0, 0).char
    assert_equal "",  t.cell(0, 1).char   # continuation half
    assert_equal "x", t.cell(0, 2).char   # next glyph lands one column past
    assert_equal 3, t.cursor_col
  end

  def test_wide_char_continuation_inherits_style
    t = Muxr::Terminal.new(rows: 1, cols: 6)
    t.feed("\e[31m中")                       # red foreground (SGR 31 → fg 1)
    assert_equal 1, t.cell(0, 0).fg          # lead half colored
    assert_equal 1, t.cell(0, 1).fg          # continuation half colored too
  end

  def test_combining_mark_folds_onto_previous_cell
    t = Muxr::Terminal.new(rows: 1, cols: 5)
    t.feed("é")                       # e + combining acute
    assert_equal "é", t.cell(0, 0).char
    assert_equal 1, t.cursor_col            # no extra column consumed
    assert_equal " ", t.cell(0, 1).char
  end

  def test_combining_mark_at_line_start_is_dropped
    t = Muxr::Terminal.new(rows: 1, cols: 5)
    t.feed("́a")                       # nothing to attach to
    assert_equal "a", t.cell(0, 0).char
    assert_equal 1, t.cursor_col
  end

  def test_wide_char_defers_past_last_column
    # A wide glyph that can't fit in the final column wraps to the next line
    # rather than being split across the edge.
    t = Muxr::Terminal.new(rows: 2, cols: 3)
    t.feed("ab中")                          # 'a','b' fill cols 0,1; col 2 free
    assert_equal " ", t.cell(0, 2).char     # last column left blank
    assert_equal "中", t.cell(1, 0).char    # wide glyph on next row
    assert_equal "",  t.cell(1, 1).char
  end

  def test_dump_text_preserves_wide_chars
    t = Muxr::Terminal.new(rows: 1, cols: 8)
    t.feed("中文x")
    assert_equal "中文x", t.dump_text
  end

  def test_search_highlights_wide_line_in_column_coordinates
    t = Muxr::Terminal.new(rows: 1, cols: 8)
    t.feed("中x")                            # 中 at cols 0-1, x at col 2
    t.search("x")
    assert t.cell_in_match?(0, 2)           # highlight lands on the real column
    refute t.cell_in_match?(0, 1)
  end

  def test_absolute_positioning_after_wide_char_stays_aligned
    # TUI redraw pattern: a wide glyph followed by an absolute cursor move.
    # The wide glyph must occupy two columns so the later CUP lands where the
    # program expects.
    t = Muxr::Terminal.new(rows: 2, cols: 10)
    t.feed("\e[1;1H中\e[1;5HX")              # 中 at 0-1, then jump to column 5
    assert_equal "中", t.cell(0, 0).char
    assert_equal "",  t.cell(0, 1).char
    assert_equal "X", t.cell(0, 4).char
  end

  def test_url_detection_after_wide_char_targets_correct_cells
    t = Muxr::Terminal.new(rows: 1, cols: 30)
    t.feed("中 http://example.com")          # 中 occupies cols 0-1
    # The URL starts at column 3 (中=0-1, space=2). The synthetic hyperlink
    # must land on the URL's actual cells, not be shifted by the wide glyph.
    link = t.cell(0, 3).hyperlink
    refute_nil link
    assert link.start_with?("8;id=muxr-url-")
    assert_includes link, "http://example.com"
    assert_nil t.cell(0, 0).hyperlink         # the 中 cell is not part of the URL
  end

  # The width probe flips Terminal.ambiguous_wide to match the outer terminal.
  # When narrow (default), an ambiguous glyph is one column; when wide it claims
  # two. Restore the default afterwards so the process-global toggle doesn't
  # leak into other tests.
  def test_ambiguous_width_follows_toggle
    refute Muxr::Terminal.ambiguous_wide, "expected narrow default"
    assert_equal 1, Muxr::Terminal.char_width("●".ord)
    # CJK and ASCII are unaffected by the ambiguous setting.
    assert_equal 2, Muxr::Terminal.char_width("中".ord)
    assert_equal 1, Muxr::Terminal.char_width("a".ord)

    Muxr::Terminal.ambiguous_wide = true
    assert_equal 2, Muxr::Terminal.char_width("●".ord)
    assert_equal 1, Muxr::Terminal.char_width("a".ord)
    # Box-drawing band stays narrow even when ambiguous is wide.
    assert_equal 1, Muxr::Terminal.char_width("─".ord)
  ensure
    Muxr::Terminal.ambiguous_wide = false
  end

  # Per-glyph overrides are ground truth: they win over every heuristic and
  # cover glyphs (Claude Code's ⏺) that no width class predicts. They apply
  # regardless of the ambiguous toggle.
  def test_width_overrides_take_precedence
    assert_equal 1, Muxr::Terminal.char_width(0x23FA)   # ⏺ default narrow
    Muxr::Terminal.width_overrides = { 0x23FA => 2 }
    assert_equal 2, Muxr::Terminal.char_width(0x23FA)
    # An override can also demote a glyph muxr would otherwise call wide.
    Muxr::Terminal.width_overrides = { "中".ord => 1 }
    assert_equal 1, Muxr::Terminal.char_width("中".ord)
  ensure
    Muxr::Terminal.width_overrides = {}
  end

  def test_overridden_wide_glyph_gets_continuation_cell
    Muxr::Terminal.width_overrides = { 0x23FA => 2 }   # ⏺
    t = Muxr::Terminal.new(rows: 1, cols: 10)
    t.feed("⏺x")
    assert_equal "⏺", t.cell(0, 0).char
    assert_equal "",  t.cell(0, 1).char       # reserved continuation half
    assert_equal "x", t.cell(0, 2).char       # pushed one column right
  ensure
    Muxr::Terminal.width_overrides = {}
  end

  def test_cursor_visibility_tracks_dectcem
    t = Muxr::Terminal.new(rows: 5, cols: 5)
    assert t.cursor_visible?, "starts visible"
    t.feed("\e[?25l")
    refute t.cursor_visible?, "hidden by \\e[?25l"
    t.feed("\e[?25h")
    assert t.cursor_visible?, "shown by \\e[?25h"
  end

  def test_cursor_visibility_independent_of_sync_and_paste
    # A combined DECSET must not bleed mode 25 into 2026/2004 or vice versa.
    t = Muxr::Terminal.new(rows: 5, cols: 5)
    t.feed("\e[?25l")
    refute t.cursor_visible?
    refute t.sync_pending?
    refute t.bracketed_paste?
    t.feed("\e[?2026h\e[?2004h")
    refute t.cursor_visible?, "still hidden after unrelated DECSETs"
    assert t.sync_pending?
    assert t.bracketed_paste?
  end

  def test_full_reset_restores_cursor_visibility
    t = Muxr::Terminal.new(rows: 5, cols: 5)
    t.feed("\e[?25l")
    refute t.cursor_visible?
    t.feed("\ec") # RIS
    assert t.cursor_visible?, "\\ec restores the cursor"
  end

  def test_bell_is_queued_as_a_notification
    t = Muxr::Terminal.new(rows: 5, cols: 5)
    assert_nil t.take_pending_notifications!, "nothing queued initially"
    t.feed("x\ay")
    assert_equal "\a", t.take_pending_notifications!
    assert_nil t.take_pending_notifications!, "drained"
    # The bell is out-of-band: it does not disturb the grid.
    assert_equal "x", t.cell(0, 0).char
    assert_equal "y", t.cell(0, 1).char
  end

  def test_osc_9_desktop_notification_is_forwarded_verbatim
    t = Muxr::Terminal.new(rows: 5, cols: 5)
    t.feed("\e]9;build done\a")
    assert_equal "\e]9;build done\a", t.take_pending_notifications!
  end

  def test_osc_777_notification_is_forwarded
    t = Muxr::Terminal.new(rows: 5, cols: 5)
    t.feed("\e]777;notify;Claude;needs input\e\\")
    # ST terminator is normalized to BEL; the payload is preserved.
    assert_equal "\e]777;notify;Claude;needs input\a", t.take_pending_notifications!
  end

  def test_osc_8_hyperlink_is_not_treated_as_a_notification
    t = Muxr::Terminal.new(rows: 1, cols: 10)
    t.feed("\e]8;;http://x\e\\A\e]8;;\e\\")
    assert_nil t.take_pending_notifications!, "OSC 8 stays on the grid, not the bell queue"
  end

  def test_osc_52_clipboard_write_is_decoded_and_queued
    t = Muxr::Terminal.new(rows: 5, cols: 5)
    assert_nil t.take_pending_clipboard!, "nothing queued initially"
    b64 = ["hello world"].pack("m0")
    t.feed("\e]52;c;#{b64}\a")
    assert_equal "hello world", t.take_pending_clipboard!
    assert_nil t.take_pending_clipboard!, "drained"
  end

  def test_osc_52_is_out_of_band_and_does_not_touch_the_grid
    t = Muxr::Terminal.new(rows: 5, cols: 5)
    t.feed("x")
    t.feed("\e]52;c;#{["yo"].pack("m0")}\e\\")
    t.feed("y")
    assert_equal "x", t.cell(0, 0).char
    assert_equal "y", t.cell(0, 1).char
    assert_equal "yo", t.take_pending_clipboard!
  end

  def test_osc_52_query_is_ignored
    t = Muxr::Terminal.new(rows: 5, cols: 5)
    t.feed("\e]52;c;?\a")
    assert_nil t.take_pending_clipboard!, "a clipboard query must not be treated as a write"
  end

  def test_osc_52_empty_payload_does_not_clear_clipboard
    t = Muxr::Terminal.new(rows: 5, cols: 5)
    t.feed("\e]52;c;#{["keep"].pack("m0")}\a")
    t.feed("\e]52;c;\a")
    assert_equal "keep", t.take_pending_clipboard!, "empty OSC 52 is a no-op, not a wipe"
  end

  def test_osc_52_last_write_wins
    t = Muxr::Terminal.new(rows: 5, cols: 5)
    t.feed("\e]52;c;#{["first"].pack("m0")}\a")
    t.feed("\e]52;c;#{["second"].pack("m0")}\a")
    assert_equal "second", t.take_pending_clipboard!
  end

  def test_osc_52_default_target_is_accepted
    t = Muxr::Terminal.new(rows: 5, cols: 5)
    # Empty target field (just `52;;<base64>`) — defaults to the clipboard.
    t.feed("\e]52;;#{["nt"].pack("m0")}\a")
    assert_equal "nt", t.take_pending_clipboard!
  end

  def test_notification_queue_is_capped
    t = Muxr::Terminal.new(rows: 1, cols: 1)
    # Far more bells than NOTIFY_MAX bytes; the queue must not grow past the cap.
    (Muxr::Terminal::NOTIFY_MAX + 1000).times { t.feed("\a") }
    assert_operator t.take_pending_notifications!.bytesize, :<=, Muxr::Terminal::NOTIFY_MAX
  end

  class FakeImageStore
    attr_reader :written

    def initialize(path)
      @path = path
      @written = []
    end

    def write(bytes)
      @written << bytes
      @path
    end
  end

  SAVED_PATH = "/tmp/muxr-test/pic.png".freeze

  def graphics_terminal(rows: 5, cols: 60)
    store = FakeImageStore.new(SAVED_PATH)
    [Muxr::Terminal.new(rows: rows, cols: cols, image_store: store), store]
  end

  def sample_png
    Muxr::ImageStore.encode_png(([0, 0, 255].pack("C3") * 8), 4, 2, 3)
  end

  def row_text(t, row)
    (0...t.cols).map { |c| t.cell(row, c).char }.join.rstrip
  end

  def test_kitty_graphics_image_is_saved_and_announced_as_a_path
    t, store = graphics_terminal
    png = sample_png
    t.feed("\e_Ga=T,f=100;#{[png].pack('m0')}\e\\")
    assert_equal [png], store.written
    assert_equal "[image 4×2 → #{SAVED_PATH}]", row_text(t, 0)
  end

  def test_saved_image_line_carries_an_osc_8_file_link
    t, = graphics_terminal
    t.feed("\e_Ga=T,f=100;#{[sample_png].pack('m0')}\e\\")
    link = t.cell(0, 0).hyperlink
    assert link.start_with?(Muxr::Terminal::IMAGE_LINK_PREFIX), "expected an image link, got #{link.inspect}"
    assert link.end_with?(";file://#{SAVED_PATH}")
  end

  def test_chunked_kitty_transmission_is_reassembled
    t, store = graphics_terminal
    png = sample_png
    b64 = [png].pack("m0")
    t.feed("\e_Ga=T,f=100,m=1;#{b64[0, 8]}\e\\")
    assert_empty store.written, "nothing saved until the final chunk"
    t.feed("\e_Gm=0;#{b64[8..]}\e\\")
    assert_equal [png], store.written
  end

  def test_kitty_query_is_answered_and_stores_nothing
    t, store = graphics_terminal(cols: 20)
    t.feed("\e_Gi=31,s=1,v=1,a=q,t=d,f=24;#{['aaa'].pack('m0')}\e\\")
    assert_equal "\e_Gi=31;OK\e\\", t.take_pending_replies!
    assert_empty store.written
    assert_equal "", row_text(t, 0)
  end

  def test_raw_rgb_transmission_is_wrapped_in_a_png
    t, store = graphics_terminal
    t.feed("\e_Ga=T,f=24,s=3,v=2;#{[[255, 0, 0].pack('C3') * 6].pack('m0')}\e\\")
    saved = store.written.first
    assert Muxr::ImageStore.png?(saved)
    assert_equal [3, 2], Muxr::ImageStore.png_dimensions(saved)
  end

  def test_graphics_payload_never_lands_on_the_grid
    t, = graphics_terminal
    t.feed("\e_Gf=100,a=T;iVBORw0KGgoAAAANSUhEUg\e\\AFTER")
    refute_includes row_text(t, 0), "iVBOR"
    assert_equal "AFTER", row_text(t, 1)
  end

  def test_sixel_payload_is_discarded_without_corrupting_the_grid
    t, = graphics_terminal
    t.feed("\eP0;0;0q\"1;1;2;2#0;2;0;0;0#0@@\e\\AFTER")
    assert_equal "AFTER", row_text(t, 0)
  end

  def test_image_announcement_starts_on_its_own_line
    t, = graphics_terminal
    t.feed("prompt> ")
    t.feed("\e_Ga=T,f=100;#{[sample_png].pack('m0')}\e\\")
    assert_equal "prompt>", row_text(t, 0)
    assert_equal "[image 4×2 → #{SAVED_PATH}]", row_text(t, 1)
  end

  def test_graphics_action_without_payload_stores_nothing
    t, store = graphics_terminal(cols: 20)
    t.feed("\e_Ga=d,d=A\e\\")
    assert_empty store.written
    assert_equal "", row_text(t, 0)
  end

  def test_graphics_buffer_is_capped
    t, store = graphics_terminal
    oversized = "A" * (Muxr::Terminal::GRAPHICS_MAX_LEN + 4096)
    t.feed("\e_Ga=T,f=100;#{oversized}\e\\")
    assert_operator store.written.first.bytesize, :<=, Muxr::Terminal::GRAPHICS_MAX_LEN
  end

  def test_stray_invalid_utf8_byte_does_not_stall_the_stream
    t = Muxr::Terminal.new(rows: 4, cols: 30)
    t.feed("hello")
    t.feed("\xFF".b)
    t.feed(" world")
    assert_equal "hello\uFFFD world", row_text(t, 0)
    assert_empty t.instance_variable_get(:@feed_remainder)
  end

  def test_invalid_byte_does_not_grow_the_feed_remainder
    t = Muxr::Terminal.new(rows: 4, cols: 30)
    5.times { t.feed("\xFF".b) }
    assert_operator t.instance_variable_get(:@feed_remainder).bytesize, :<=, 3
  end

  def test_multibyte_character_split_across_feeds_still_joins
    bytes = "\u{1F680}".b
    (1..3).each do |split|
      t = Muxr::Terminal.new(rows: 4, cols: 30)
      t.feed("x" + bytes.byteslice(0, split))
      t.feed(bytes.byteslice(split, bytes.bytesize - split) + "y")
      assert_equal "x\u{1F680}y", row_text(t, 0), "split after #{split} byte(s)"
    end
  end

  def test_restore_cursor_after_shrink_stays_in_bounds
    t = Muxr::Terminal.new(rows: 20, cols: 40)
    t.feed("\e[18;30H\e7")
    t.resize(6, 20)
    t.feed("\e8")
    t.feed("X")
    assert_equal 5, t.cursor_row
    assert_includes row_text(t, 5), "X"
  end

  def test_csi_restore_cursor_after_shrink_stays_in_bounds
    t = Muxr::Terminal.new(rows: 20, cols: 40)
    t.feed("\e[18;30H\e[s")
    t.resize(6, 20)
    t.feed("\e[u")
    t.feed("Y")
    assert_includes row_text(t, 5), "Y"
  end

  def test_shrinking_moves_the_lost_top_rows_into_scrollback
    t = Muxr::Terminal.new(rows: 6, cols: 20)
    t.feed("line0\r\nline1\r\nline2\r\nline3\r\nline4\r\nline5")
    t.resize(3, 20)
    scrollback = t.instance_variable_get(:@scrollback).map { |r| r.map(&:char).join.rstrip }
    assert_equal %w[line0 line1 line2], scrollback
    assert_equal "line3", row_text(t, 0)
  end

  def test_box_drawing_width_follows_the_probed_verdict
    Muxr::Terminal.box_wide = false
    assert_equal 1, Muxr::Terminal.char_width("\u2500".ord)
    Muxr::Terminal.box_wide = true
    assert_equal 2, Muxr::Terminal.char_width("\u2500".ord)
    assert_equal 2, Muxr::Terminal.char_width("\u2588".ord)
  ensure
    Muxr::Terminal.box_wide = false
  end

  # The reason the alternate screen exists here at all: a pager's frames used
  # to land in scrollback and evict real history one screenful per page-down.
  def test_alternate_screen_scrolling_does_not_reach_scrollback
    t = Muxr::Terminal.new(rows: 4, cols: 8)
    1.upto(20) { |i| t.feed("hist #{i}\r\n") }
    before = t.scrollback_size

    t.feed("\e[?1049h")
    1.upto(50) { |i| t.feed("page #{i}\r\n") }

    assert t.alt_screen?
    assert_equal before, t.scrollback_size
  end

  def test_leaving_the_alternate_screen_uncovers_the_primary_screen
    t = Muxr::Terminal.new(rows: 3, cols: 8)
    t.feed("a\r\nb\r\nc")
    t.feed("\e[?1049h\e[Hpager")
    assert_equal "pager", t.dump_text.lines.first.strip

    t.feed("\e[?1049l")
    refute t.alt_screen?
    assert_equal %w[a b c], t.dump_text.lines.map(&:strip)
  end

  def test_1049_restores_the_cursor_it_saved
    t = Muxr::Terminal.new(rows: 4, cols: 8)
    t.feed("\e[3;5H\e[?1049h")
    t.feed("\e[1;1Hx\e[?1049l")
    assert_equal [2, 4], [t.cursor_row, t.cursor_col]
  end

  def test_the_alternate_screen_has_its_own_cursor_save_slot
    t = Muxr::Terminal.new(rows: 4, cols: 8)
    t.feed("\e[3;5H\e[?1049h")
    # A DECSC/DECRC pair inside the pager must not clobber what 1049h saved.
    t.feed("\e[1;2H\e7\e[4;8H\e8")
    t.feed("\e[?1049l")
    assert_equal [2, 4], [t.cursor_row, t.cursor_col]
  end

  def test_scrollback_view_is_pinned_while_on_the_alternate_screen
    t = Muxr::Terminal.new(rows: 3, cols: 8)
    1.upto(20) { |i| t.feed("hist #{i}\r\n") }
    t.feed("\e[?1049h")

    t.scroll_back(10)
    assert_equal 0, t.view_offset
    refute t.scrolled_back?
  end

  def test_entering_the_alternate_screen_drops_a_scrolled_back_view
    t = Muxr::Terminal.new(rows: 3, cols: 8)
    1.upto(20) { |i| t.feed("hist #{i}\r\n") }
    t.scroll_back(5)
    assert_equal 5, t.view_offset

    t.feed("\e[?1049h")
    assert_equal 0, t.view_offset
  end

  def test_resizing_on_the_alternate_screen_reshapes_the_covered_screen
    t = Muxr::Terminal.new(rows: 4, cols: 8)
    t.feed("one\r\ntwo\r\nthree\r\nfour")
    t.feed("\e[?1049h")
    t.resize(2, 8)
    t.feed("\e[?1049l")

    assert_equal 2, t.rows
    # Shrinking keeps the bottom rows; the ones falling off go to history.
    assert_equal %w[three four], t.dump_text.lines.map(&:strip)
    t.scroll_back(2)
    assert_equal %w[one two], t.dump_text.lines.map(&:strip)
  end

  # A shrink still pushes the rows it drops off the primary screen into
  # history — but never the pager's, which were never history to begin with.
  def test_a_shrink_only_takes_history_from_the_covered_screen
    t = Muxr::Terminal.new(rows: 4, cols: 8)
    t.feed("one\r\ntwo\r\nthree\r\nfour")
    t.feed("\e[?1049h\e[Hp1\r\np2\r\np3\r\np4")
    t.resize(2, 8)
    t.feed("\e[?1049l")

    assert_equal 2, t.scrollback_size
    t.scroll_to_top
    assert_equal %w[one two], t.dump_text.lines.map(&:strip)
  end

  def test_reset_drops_the_alternate_screen
    t = Muxr::Terminal.new(rows: 3, cols: 8)
    t.feed("\e[?1049hpager\ec")
    refute t.alt_screen?
  end

  def test_1048_saves_and_restores_the_cursor_without_switching_screens
    t = Muxr::Terminal.new(rows: 4, cols: 8)
    t.feed("\e[2;3H\e[?1048h\e[4;7H\e[?1048l")
    refute t.alt_screen?
    assert_equal [1, 2], [t.cursor_row, t.cursor_col]
  end

  def test_scrollback_max_falls_back_to_the_default_on_junk
    original = Muxr::Terminal.scrollback_max
    Muxr::Terminal.scrollback_max = "not-a-number"
    assert_equal Muxr::Terminal::SCROLLBACK_DEFAULT, Muxr::Terminal.scrollback_max
    Muxr::Terminal.scrollback_max = 250
    assert_equal 250, Muxr::Terminal.scrollback_max
  ensure
    Muxr::Terminal.scrollback_max = original
  end

  def test_history_rows_are_trimmed_to_their_content
    t = Muxr::Terminal.new(rows: 2, cols: 80)
    t.feed("hi\r\n\r\n\r\n")
    sb = t.instance_variable_get(:@scrollback)
    assert_equal 2, sb[0].length
    assert_empty sb[1]
  end

  # A space carrying a background colour is content, not padding, so trimming
  # must not eat a coloured run that reaches the end of the line.
  def test_trimming_keeps_a_trailing_coloured_run
    t = Muxr::Terminal.new(rows: 2, cols: 10)
    t.feed("\e[41m" + (" " * 10) + "\e[0m\r\n\r\n")
    sb = t.instance_variable_get(:@scrollback)
    assert_equal 10, sb[0].length
    assert_equal 1, sb[0][9].bg
  end

  def test_a_trimmed_row_reads_as_blank_past_its_content
    t = Muxr::Terminal.new(rows: 2, cols: 20)
    t.feed("ab\r\nlive")
    t.scroll_back(1)
    assert_equal "ab", (0...20).map { |c| t.visible_cell(0, c).char }.join.rstrip
    assert_equal " ", t.visible_cell(0, 19).char
  end

  def test_trimmed_history_still_searches_and_selects
    t = Muxr::Terminal.new(rows: 2, cols: 40)
    t.feed("needle here\r\nsecond line\r\nlive")
    assert_equal 1, t.search("needle")

    t.scroll_back(2)
    t.start_selection_at_visible(0, 0)
    t.move_selection_cursor_by(0, 10)
    assert_equal "needle here", t.extract_selection_text
  end

  def test_ascii_cells_share_one_interned_string
    t = Muxr::Terminal.new(rows: 2, cols: 8)
    t.feed("aa")
    assert_same t.cell(0, 0).char, t.cell(0, 1).char
    assert t.cell(0, 0).char.frozen?
  end

  def test_wide_glyphs_survive_interning_and_trimming
    t = Muxr::Terminal.new(rows: 2, cols: 10)
    t.feed("\u4f60\u597d\r\nlive\r\n")
    sb = t.instance_variable_get(:@scrollback)
    assert_equal ["\u4f60", "", "\u597d", ""], sb[0].map(&:char)
  end

  def test_a_shrink_drops_blank_rows_below_the_cursor_before_any_history
    t = Muxr::Terminal.new(rows: 10, cols: 20)
    t.feed("one\r\ntwo\r\n$ ")
    t.resize(4, 20)
    assert_equal 0, t.scrollback_size
    assert_equal %w[one two $], (0..2).map { |r| row_text(t, r) }
    assert_equal 2, t.cursor_row
  end

  def test_a_shrink_keeps_the_cursor_on_its_line_when_history_is_needed
    t = Muxr::Terminal.new(rows: 10, cols: 20)
    t.feed((0..5).map { |i| "line#{i}" }.join("\r\n"))
    t.resize(3, 20)
    assert_equal 3, t.scrollback_size
    assert_equal %w[line3 line4 line5], (0..2).map { |r| row_text(t, r) }
    assert_equal 2, t.cursor_row
  end

  def test_growing_back_restores_what_a_shrink_pushed_into_history
    t = Muxr::Terminal.new(rows: 6, cols: 20)
    t.feed((0..5).map { |i| "line#{i}" }.join("\r\n"))
    t.resize(2, 20)
    t.resize(6, 20)
    assert_equal 0, t.scrollback_size
    assert_equal (0..5).map { |i| "line#{i}" }, (0..5).map { |r| row_text(t, r) }
    assert_equal 5, t.cursor_row
    t.feed("!")
    assert_equal "line5!", row_text(t, 5)
  end

  def test_a_shrink_and_grow_round_trip_leaves_the_screen_where_it_was
    t = Muxr::Terminal.new(rows: 6, cols: 20)
    t.feed((0..7).map { |i| "line#{i}" }.join("\r\n") + "\r\n$ \r\n\r\n")
    t.feed("\e[5;3H")
    screen = (0..5).map { |r| row_text(t, r) }
    history = t.scrollback_size
    3.times do
      t.resize(1, 20)
      t.resize(6, 20)
    end
    assert_equal history, t.scrollback_size
    assert_equal screen, (0..5).map { |r| row_text(t, r) }
    assert_equal [4, 2], [t.cursor_row, t.cursor_col]
  end

  def test_output_after_a_shrink_lets_a_grow_pull_history_again
    t = Muxr::Terminal.new(rows: 6, cols: 20)
    t.feed("a\r\nb\r\n$ ")
    t.resize(3, 20)
    t.feed("\r\nc\r\nd\r\ne")
    t.resize(6, 20)
    assert_equal %w[a b $ c d e], (0..5).map { |r| row_text(t, r) }
  end

  def test_growing_pulls_back_only_as_much_history_as_there_is
    t = Muxr::Terminal.new(rows: 3, cols: 20)
    t.feed("a\r\nb\r\nc\r\nd")
    t.resize(6, 20)
    assert_equal 0, t.scrollback_size
    assert_equal %w[a b c d], (0..3).map { |r| row_text(t, r) }
    assert_equal 3, t.cursor_row
  end

  def test_the_saved_cursor_moves_with_the_content
    t = Muxr::Terminal.new(rows: 6, cols: 20)
    t.feed((0..5).map { |i| "line#{i}" }.join("\r\n"))
    t.feed("\e[5;1H\e7")
    t.resize(3, 20)
    t.resize(6, 20)
    t.feed("\e8X")
    assert_equal "Xine4", row_text(t, 4)
  end

  def test_the_shell_under_a_pager_survives_a_shrink_and_grow
    t = Muxr::Terminal.new(rows: 6, cols: 20)
    t.feed((0..5).map { |i| "line#{i}" }.join("\r\n"))
    t.feed("\e[?1049h\e[Hpager")
    t.resize(2, 20)
    t.resize(6, 20)
    t.feed("\e[?1049l")
    assert_equal (0..5).map { |i| "line#{i}" }, (0..5).map { |r| row_text(t, r) }
  end
end
