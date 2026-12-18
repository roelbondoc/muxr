require "test_helper"
require "stringio"
require "muxr"

class TestRenderer < Minitest::Test
  # Renderer duck-types panes on rect/terminal/resize, so a small struct
  # backed by a real Terminal is enough to exercise compose_panes without
  # spawning PTYs.
  class FakePane
    attr_accessor :rect
    attr_reader :terminal, :label

    def initialize(label:, rows: 9, cols: 38)
      @label = label
      @terminal = Muxr::Terminal.new(rows: rows, cols: cols)
      @terminal.feed(label)
      @rect = nil
    end

    def resize(rows, cols)
      @terminal.resize(rows, cols)
    end
  end

  def build_session(layout:, focused_index:, pane_labels: %w[AAA BBB CCC], width: 40, height: 12)
    session = Muxr::Session.new(name: "spec", width: width, height: height)
    pane_labels.each { |l| session.window.add_pane(FakePane.new(label: l)) }
    session.window.set_layout(layout)
    session.window.focused_index = focused_index
    session
  end

  def test_status_bar_names_the_layout_auto_resolved_to
    small = build_session(layout: :auto, focused_index: 0, width: 100, height: 20)
    assert_includes render(small), "layout:auto:monocle"

    roomy = build_session(layout: :auto, focused_index: 0, width: 200, height: 40)
    assert_includes render(roomy), "layout:auto:spiral"
  end

  def render(session, **opts)
    out = StringIO.new
    renderer = Muxr::Renderer.new(out: out)
    renderer.render(session, **opts)
    out.string
  end

  def test_alert_chips_sit_before_the_help_hint_and_link_to_their_url
    session = build_session(layout: :tall, focused_index: 0, width: 160, height: 20)
    alert = Muxr::AlertBoard::Alert.new(key: "github", text: "gh 3 unread 9 read", url: "https://github.com/notifications", urgent: true)
    painted = render(session, alerts: [alert])
    assert_includes painted, "\e]8;;https://github.com/notifications\e\\"
    assert_operator painted.index("gh"), :<, painted.index("muxr ^a")
  end

  def test_alert_chips_that_do_not_fit_are_dropped
    session = build_session(layout: :tall, focused_index: 0, width: 80, height: 20)
    alert = Muxr::AlertBoard::Alert.new(key: "wide", text: "x" * 40, urgent: false)
    refute_includes render(session, alerts: [alert]), "x" * 40
  end

  def test_a_flash_is_visible_over_every_full_row_overlay
    session = build_session(layout: :tall, focused_index: 0, width: 120, height: 20)
    [:normal, :scrollback, :selection, :search, :command].each do |state|
      painted = render(session, input_state: state, message: "no scroll of its own")
      assert_includes painted, "no scroll of its own", "flash swallowed in #{state} mode"
    end
  end

  def test_scrollback_overlay_names_the_scroller_in_play
    session = build_session(layout: :tall, focused_index: 0, width: 160, height: 20)
    assert_includes render(session, input_state: :scrollback, scroll_source: :app), "APP SCROLL"
    assert_includes render(session, input_state: :scrollback, scroll_source: :ring), "SCROLLBACK"
  end

  # A borrowed pane's grid is sized by the session that owns it, so it can be
  # a row or column out of step with the box drawn for it here. Painting past
  # the box would eat the border, which is how a mirrored pane first showed up
  # as a frame with two sides missing.
  class OversizedPane < FakePane
    def resize(_rows, _cols); end
  end

  def test_a_pane_bigger_than_its_box_is_clipped_not_allowed_to_eat_the_border
    session = Muxr::Session.new(name: "spec", width: 40, height: 12)
    session.window.add_pane(OversizedPane.new(label: "X" * 200, rows: 40, cols: 200))
    session.window.set_layout(:monocle)
    lines = strip_ansi_grid(render(session))
    top = lines.find { |l| l.include?("┌") }
    body = lines.find { |l| l.start_with?("│") && l.include?("X") }
    assert_equal top.length, body.length
    assert body.end_with?("│"), "right border was overwritten: #{body.inspect}"
    assert lines.any? { |l| l.include?("└") }, "bottom border was pushed off the frame"
  end

  def strip_ansi_grid(output)
    out = Muxr::Terminal.new(rows: 12, cols: 40)
    out.feed(output)
    out.dump_text.lines.map(&:chomp)
  end

  def test_monocle_renders_focused_pane_not_last_pane
    session = build_session(layout: :monocle, focused_index: 0)
    output = render(session)
    assert_includes output, "AAA"
    refute_includes output, "BBB"
    refute_includes output, "CCC"
  end

  def test_monocle_switches_visible_pane_when_focus_changes
    session = build_session(layout: :monocle, focused_index: 0)
    render(session)
    session.window.focused_index = 2
    output = render(session)
    assert_includes output, "CCC"
    refute_includes output, "AAA"
    refute_includes output, "BBB"
  end

  def test_monocle_title_shows_position_and_mode_chip
    session = build_session(layout: :monocle, focused_index: 1)
    output = render(session)
    assert_includes output, "#2/3"
    # The mode chip lives in the top-right corner of the focused pane,
    # not in the title. After stripping ANSI escapes, the visual layout
    # of the top border should put #2/3 on the left and [NORMAL] on the
    # right (with the mode chip closer to the closing corner).
    plain = output.gsub(/\e\[[?0-9;]*[a-zA-Z]/, "")
    top = plain.lines.first
    pane_idx = top.index("#2/3")
    chip_idx = top.index("[NORMAL]")
    refute_nil pane_idx
    refute_nil chip_idx
    assert chip_idx > pane_idx, "mode chip should be to the right of the pane label"
  end

  # The Renderer treats foreground_command as optional (FakePane doesn't
  # define it); when it IS present, the value should appear after the mode
  # chip, separated by " · ".
  class FakePaneWithCommand < FakePane
    attr_accessor :foreground_command
    def initialize(label:, command: nil)
      super(label: label)
      @foreground_command = command
    end
  end

  def test_title_shows_foreground_command_after_mode
    session = Muxr::Session.new(name: "spec", width: 60, height: 12)
    session.window.add_pane(FakePaneWithCommand.new(label: "X", command: "npm test"))
    session.window.set_layout(:monocle)
    session.window.focused_index = 0
    output = render(session)
    # The "·" separator is East Asian Ambiguous width, so the renderer now
    # forces an absolute cursor move after it rather than emitting the next
    # glyph contiguously (see Renderer#contiguous_after?). Both the separator
    # and the command still render; they're just no longer adjacent bytes.
    assert_includes output, "·"
    assert_includes output, "npm test"
  end

  def test_title_omits_separator_when_no_foreground_command
    session = Muxr::Session.new(name: "spec", width: 60, height: 12)
    session.window.add_pane(FakePaneWithCommand.new(label: "X", command: nil))
    session.window.set_layout(:monocle)
    session.window.focused_index = 0
    output = render(session)
    refute_includes output, " · "
  end

  def test_non_focused_panes_still_get_resized_in_monocle
    # Important: even though we skip drawing, the off-screen panes need to be
    # sized to the full area so their PTYs are ready when focus moves.
    session = build_session(layout: :monocle, focused_index: 0)
    render(session)
    other = session.window.panes[2]
    # Full area minus the surrounding border: 40 cols - 2, 11 rows - 2
    # (height is session.height - 1 for the status bar).
    assert_equal 38, other.terminal.cols
    assert_equal 9, other.terminal.rows
  end

  # Tiny pane that feeds a wrapping OSC 8 link into its terminal — the
  # canonical "long URL spans multiple rows" case the passthrough exists for.
  class WrappedLinkPane < FakePane
    def initialize
      super(label: "")
      @terminal.feed("\e]8;;https://example.com/longpath\e\\AAAAAAAAA\e]8;;\e\\")
    end
  end

  def test_osc_8_hyperlink_passthrough_wraps_run_with_one_open_and_close
    session = Muxr::Session.new(name: "spec", width: 40, height: 12)
    session.window.add_pane(WrappedLinkPane.new)
    session.window.set_layout(:monocle)
    session.window.focused_index = 0
    output = render(session)
    # One open with the original payload, exactly one close. Both Ghostty and
    # kitty merge a wrapped run into a single clickable URL when the
    # hyperlink stays open across the cursor-positioning emits between cells.
    assert_includes output, "\e]8;;https://example.com/longpath\e\\"
    assert_equal 1, output.scan("\e]8;;https://example.com/longpath\e\\").length
    assert_equal 1, output.scan("\e]8;;\e\\").length
  end

  def test_wide_char_emitted_once_then_repositions_following_glyph
    session = Muxr::Session.new(name: "spec", width: 40, height: 12)
    session.window.add_pane(FakePane.new(label: "中x"))
    session.window.set_layout(:monocle)
    session.window.focused_index = 0
    output = render(session)
    # The wide glyph is emitted exactly once — its continuation half is never
    # written, so we don't double-draw it or shove the trailing 'x' over.
    assert_equal 1, output.scan("中").length
    # Because the outer terminal might disagree about a wide glyph's column
    # count, the renderer forces an absolute cursor move before the next cell
    # instead of relying on contiguity — so a width disagreement clips one
    # glyph rather than shifting the rest of the line. The pane content starts
    # at frame col 1 (inside the left border at col 0), so 中 occupies cols
    # 1-2 and x is repositioned to col 3 (1-based: column 4).
    refute_includes output, "中x"
    assert_includes output, "中"
    assert_includes output, "\e[2;4Hx"
  end

  def test_ambiguous_width_symbol_forces_reposition_but_ascii_stays_contiguous
    session = Muxr::Session.new(name: "spec", width: 40, height: 12)
    # "ab" is plain ASCII (contiguous), then "●" (U+25CF, East Asian
    # Ambiguous), then "c". A terminal that draws ● two columns wide must not
    # be allowed to shift "c"; the renderer repositions after ●.
    session.window.add_pane(FakePane.new(label: "ab●c"))
    session.window.set_layout(:monocle)
    session.window.focused_index = 0
    output = render(session)
    assert_includes output, "ab●"        # ASCII run stays contiguous up to ●
    refute_includes output, "●c"          # but c is repositioned after ●
    assert_includes output, "c"
  end

  # The real-world Claude Code symptom: an ambiguous-width glyph (here ●, U+25CF)
  # animates in place while the neighbouring text stays put. A terminal that
  # draws ● two columns wide steals the column to its right; if the diff skips
  # that unchanged neighbour, the phantom second half lingers until a manual
  # refresh. The renderer must force-repaint the cell after a model-1/draw-2
  # glyph on every frame so the steal is reclaimed.
  def test_ambiguous_glyph_forces_neighbour_repaint_on_later_frame
    session = Muxr::Session.new(name: "spec", width: 40, height: 12)
    pane = FakePane.new(label: "")
    session.window.add_pane(pane)
    session.window.set_layout(:monocle)
    session.window.focused_index = 0

    out = StringIO.new
    renderer = Muxr::Renderer.new(out: out)

    # Frame 1: spinner glyph + a space + steady text.
    pane.terminal.feed("\e[H\e[2J● done")
    renderer.render(session)
    out.truncate(0)
    out.rewind

    # Frame 2: only the spinner glyph changes; " done" is untouched.
    pane.terminal.feed("\e[H◐")
    renderer.render(session)
    frame2 = out.string

    assert_includes frame2, "◐"
    # The column immediately right of the glyph (the space) must be repainted
    # even though our model says it is unchanged, so a 2-wide draw can't leave
    # a phantom there.
    assert_includes frame2, "\e[2;3H "
  end

  def test_visible_inner_cursor_is_shown
    session = build_session(layout: :monocle, focused_index: 0)
    # FakePane's terminal starts with the cursor visible (DECTCEM default).
    output = render(session)
    assert_includes output, "\e[?25h", "focused pane's cursor should be shown"
  end

  def test_hidden_inner_cursor_is_suppressed
    session = build_session(layout: :monocle, focused_index: 0)
    # Mirror Claude Code mid-render: the focused pane hid its cursor.
    session.window.focused_pane.terminal.feed("\e[?25l")
    output = render(session)
    # Never re-show the cursor — the frame's own leading \e[?25l (hide during
    # the diff) is the only visibility escape that should appear.
    refute_includes output, "\e[?25h",
      "a pane that hid its cursor must not get one painted back"
  end

  def test_box_drawing_stays_contiguous_only_while_the_band_is_narrow
    renderer = Muxr::Renderer.new(out: StringIO.new)
    Muxr::Terminal.box_wide = false
    assert renderer.send(:contiguous_after?, "\u2500")
    Muxr::Terminal.box_wide = true
    refute renderer.send(:contiguous_after?, "\u2500")
    assert renderer.send(:contiguous_after?, "a")
  ensure
    Muxr::Terminal.box_wide = false
  end

  def test_an_unchanged_pane_emits_nothing_on_the_next_frame
    session = build_session(layout: :tall, focused_index: 0, width: 80, height: 20)
    out = StringIO.new
    renderer = Muxr::Renderer.new(out: out)
    renderer.render(session)
    out.truncate(0)
    out.rewind

    session.window.panes[1].terminal.feed("\r\nfresh output")
    renderer.render(session)

    assert_includes out.string, "fresh"
    refute_includes out.string, "AAA"
    refute_includes out.string, "CCC"
  end

  def test_reused_panes_leave_the_outer_screen_identical_to_a_full_repaint
    session = build_session(layout: :tall, focused_index: 0, width: 80, height: 20)
    busy = session.window.panes[1].terminal
    steps = [
      -> {},
      -> { busy.feed("\r\ntick 1") },
      -> { busy.feed("\r\ntick 2") },
      -> { :help },
      -> { busy.feed("\r\ntick 3") },
      -> { session.window.panes[2].terminal.start_selection_at_visible(0, 0) },
      -> { session.window.panes[2].terminal.move_selection_cursor_by(0, 2) },
      -> { session.window.panes[2].terminal.clear_selection },
      -> { session.window.set_layout(:grid) },
      -> { busy.feed("\r\ntick 4") },
      -> { session.window.set_layout(:monocle) },
      -> { session.window.focused_index = 1 },
      -> { session.window.focused_index = 2 },
      -> { session.window.set_layout(:tall) }
    ]
    stream = StringIO.new
    renderer = Muxr::Renderer.new(out: stream)
    steps.each_with_index do |step, i|
      help = step.call == :help
      renderer.render(session, help: help)
      assert_equal full_repaint_screen(session, help: help), outer_screen(stream.string, session),
        "outer screen diverged from a full repaint after step #{i}"
    end
  end

  def outer_screen(bytes, session)
    outer = Muxr::Terminal.new(rows: session.height, cols: session.width)
    outer.feed(bytes)
    outer.dump_ansi
  end

  def full_repaint_screen(session, help:)
    fresh = StringIO.new
    Muxr::Renderer.new(out: fresh).render(session, help: help)
    outer_screen(fresh.string, session)
  end

  KEY_LABELS = { "\t" => "Tab", "\r" => "Enter", " " => "Space", "\e" => "Esc" }.freeze

  def help_section(title)
    lines = Muxr::Renderer::HELP_LINES
    start = lines.index { |line| line.start_with?(title) }
    lines[(start + 1)..].take_while { |line| !line.empty? }
  end

  def help_tokens(title)
    help_section(title).flat_map { |line| line.split(/[\s\/]+/) }
  end

  def key_label(key)
    KEY_LABELS.fetch(key) { key.match?(/\A[1-9]\z/) ? "1..9" : key }
  end

  def test_help_lists_every_normal_mode_key
    tokens = help_tokens("NORMAL")
    keys = Muxr::InputHandler::NORMAL_BINDINGS.keys - ["\n"] + Muxr::Config::RESERVED_NORMAL_KEYS
    missing = keys.map { |key| key_label(key) }.uniq.reject { |label| tokens.include?(label) }
    assert_empty missing
  end

  def test_help_lists_every_passthrough_key
    tokens = help_tokens("PASSTHROUGH")
    keys = Muxr::InputHandler::PREFIX_BINDINGS.keys - ["\n"] + Muxr::Config::RESERVED_PREFIX_KEYS
    missing = keys.map { |key| key_label(key) }.uniq.reject { |label| tokens.include?(label) }
    assert_empty missing
  end

  def test_help_lists_every_command
    text = help_section("COMMAND").join(" ")
    missing = Muxr::CommandDispatcher::COMPLETIONS.reject { |command| text.match?(/(?<![\w-])#{command}(?![\w-])/) }
    assert_empty missing
  end
end
