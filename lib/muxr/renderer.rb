module Muxr
  # The Renderer composites the Session into a single grid of cells and then
  # emits ANSI escape sequences to write that grid to STDOUT. It compares the
  # new frame against the previous one and only repositions/redraws cells
  # whose contents changed, keeping output volume low between ticks.
  class Renderer
    BORDER_FOCUSED      = [:c256, 11].freeze  # yellow (fallback when no mode color)
    BORDER_UNFOCUSED    = [:c256, 8].freeze   # grey
    BORDER_DRAWER_FOCUS = [:c256, 13].freeze  # magenta
    BORDER_DRAWER_IDLE  = [:c256, 5].freeze   # dark magenta
    STATUS_BG           = [:c256, 236].freeze
    STATUS_FG           = [:c256, 252].freeze
    BORDER_SYNCED       = [:c256, 160].freeze
    SYNC_CHIP           = [:c256, 196].freeze
    KEY_CHIP_FG         = [:c256, 232].freeze
    KEY_CHIP_BG         = [:c256, 252].freeze
    ALERT_FG            = [:c256, 252].freeze
    ALERT_BG            = [:c256, 239].freeze
    ALERT_URGENT_FG     = [:c256, 15].freeze
    ALERT_URGENT_BG     = [:c256, 161].freeze

    # Vim-style mode palette. Used in two places: the focused pane border
    # (so the user can see at a glance what mode they're in) and the
    # [MODE] chip in the status bar (same color, smaller real estate).
    # :prefix maps to the same green as :passthrough because :prefix is a
    # transient sub-state under passthrough — sharing the color avoids a
    # one-frame border flicker when pressing Ctrl-a.
    MODE_COLOR = {
      normal:       [:c256, 51].freeze,   # cyan
      passthrough:  [:c256, 42].freeze,   # green
      prefix:       [:c256, 42].freeze,   # green (passthrough sub-state)
      command:      [:c256, 226].freeze,  # yellow
      scrollback:   [:c256, 214].freeze,  # orange
      search:       [:c256, 214].freeze,  # orange (scrollback sub-state)
      selection:    [:c256, 201].freeze,  # magenta
      confirm_quit:  [:c256, 196].freeze, # red
      confirm_close: [:c256, 196].freeze, # red
      help:          [:c256, 39].freeze,  # blue
      pane_picker:   [:c256, 39].freeze,  # blue
      switcher:      [:c256, 39].freeze,  # blue
      directory_prompt: [:c256, 39].freeze
    }.freeze

    # Background applied to cells that match the active scrollback search.
    # Bright enough to stand out over typical foreground SGRs while leaving
    # the original glyph readable.
    SEARCH_MATCH_BG = [:c256, 226].freeze # yellow
    SEARCH_MATCH_FG = [:c256, 16].freeze  # black

    HORIZONTAL = "─".freeze
    VERTICAL   = "│".freeze
    TL         = "┌".freeze
    TR         = "┐".freeze
    BL         = "└".freeze
    BR         = "┘".freeze

    Cell = Struct.new(:char, :fg, :bg, :attrs, :hyperlink) do
      def ==(other)
        other.is_a?(Cell) && char == other.char && fg == other.fg && bg == other.bg && attrs == other.attrs && hyperlink == other.hyperlink
      end
    end

    def initialize(out: $stdout)
      @out = out
      @prev = nil
      @prev_w = 0
      @prev_h = 0
      @scroll_source = :ring
      @pane_regions = {}
      @reused_regions = []
    end

    def enter_alt_screen
      # Close any stale OSC 8 hyperlink the outer terminal might be carrying
      # from before we attached, so the first frame's run-tracker matches
      # reality.
      @out.write("\e[?1049h\e[?25l\e[2J\e[H\e[0m\e]8;;\e\\")
      @out.flush
      reset_frame!
    end

    def exit_alt_screen
      @out.write("\e[0m\e[?25h\e[?1049l")
      @out.flush
    end

    def reset_frame!
      @prev = nil
      @pane_regions = {}
    end

    def self.prefix_letter(prefix)
      (prefix.ord + 0x60).chr
    end

    def render(session, input_state: :normal, scroll_source: :ring, command_buffer: "", command_completions: nil, search_buffer: "", search_direction: :forward, message: nil, help: false, picker: nil, switcher: nil, directory_prompt: nil, prefix: "\x01", keys: nil, alerts: [])
      @prefix_letter = self.class.prefix_letter(prefix)
      w = session.width
      h = session.height
      return if w < 4 || h < 3

      frame = Array.new(h) { Array.new(w) { Cell.new(" ", nil, nil, 0, nil) } }

      @scroll_source = scroll_source
      @reuse_panes = @prev && @prev_w == w && @prev_h == h && !session.drawer&.visible? && !help && !picker && !switcher && !directory_prompt
      @reused_regions = []
      @next_pane_regions = {}
      compose_panes(frame, session, input_state: input_state)
      @pane_regions = @reuse_panes ? @next_pane_regions : {}
      compose_drawer(frame, session, input_state: input_state) if session.drawer&.visible?
      compose_status_bar(
        frame, session,
        input_state: input_state,
        command_buffer: command_buffer,
        command_completions: command_completions,
        search_buffer: search_buffer,
        search_direction: search_direction,
        message: message,
        keys: keys,
        alerts: alerts
      )
      compose_help(frame, session) if help
      compose_pane_picker(frame, session, picker) if picker
      compose_switcher(frame, session, switcher) if switcher
      compose_directory_prompt(frame, session, directory_prompt) if directory_prompt

      emit_frame(frame, session, input_state: input_state, command_buffer: command_buffer, search_buffer: search_buffer)
    end

    private

    def content_area(session)
      LayoutManager::Rect.new(0, 0, session.width, session.height - 1)
    end

    def layout_label(win, session)
      return "zoom:#{win.zoom_return}" if win.respond_to?(:zoomed?) && win.zoomed?
      return win.layout.to_s unless win.layout == :auto
      "auto:#{LayoutManager.resolve(:auto, content_area(session))}"
    end

    def compose_panes(frame, session, input_state: :normal)
      win = session.window
      area = content_area(session)
      layout = LayoutManager.resolve(win.layout, area)
      rects = LayoutManager.compute(
        layout,
        win.panes.length,
        area,
        focused_index: win.focused_index,
        **win.layout_options
      )

      monocle = layout == :monocle

      win.panes.each_with_index do |pane, i|
        rect = rects[i]
        pane.rect = rect
        next unless rect && rect.w >= 3 && rect.h >= 3

        inner_w = rect.w - 2
        inner_h = rect.h - 2
        pane.resize(inner_h, inner_w)

        # In monocle every rect is identical, so drawing all panes would just
        # stack them and let the last-in-array win. Only composite the focused
        # pane; the others stay resized so their PTYs are ready when focus moves.
        next if monocle && i != win.focused_index

        focused = (i == win.focused_index) && !(session.focus_drawer && session.drawer&.visible?)
        title = "##{i + 1}#{attention_marker(pane)}"
        title += "/#{win.panes.length}" if monocle
        # Stable id sits after the slot number so monocle reads "#1/3 a3f9b2".
        # respond_to? guard keeps renderer tests (which use simple struct fakes)
        # from blowing up when a pane stand-in doesn't implement #id.
        title += " #{pane_label(pane)}" if pane.respond_to?(:id) && pane.id.is_a?(String)
        title += " [P]" if pane.respond_to?(:private?) && pane.private?
        # A borrowed pane names the session that actually owns its shell, so
        # "who am I about to type at" is answerable without leaving the layout.
        title += " @#{pane.origin}" if pane.respond_to?(:origin) && pane.origin
        title += " ★" if i == win.master_index
        title += " [silence #{pane.silence_after}s]" if pane.respond_to?(:silence_after) && pane.silence_after
        # Foreground command (e.g. "npm test", "vim"). Set by the poller
        # thread; nil when the shell itself is foreground. Truncate so a
        # long invocation doesn't push the title past what draw_box will
        # render — draw_box silently drops titles that don't fit.
        if pane.respond_to?(:foreground_command) && pane.foreground_command
          cmd = pane.foreground_command.to_s[0, 16]
          title += " · #{cmd}"
        end
        if pane.terminal.scrolled_back?
          title += " [scrollback #{pane.terminal.view_offset}/#{pane.terminal.scrollback_size}]"
        end
        draw_box(frame, rect,
                 border: focused ? mode_color(input_state) : unfocused_border(win),
                 bold_border: focused,
                 title: title,
                 title_focused: focused)
        # Mode chip lives in the top-right corner of the focused container
        # (this pane, or the drawer — see compose_drawer). Showing it on
        # the same edge as the title but on the opposite side keeps both
        # readable without one crowding the other.
        draw_mode_chip(frame, rect, input_state, title) if focused
        paint_pane(frame, pane, rect)
      end
    end

    def paint_pane(frame, pane, rect)
      term = pane.terminal
      region = [rect.x + 1, rect.y + 1, rect.w - 2, rect.h - 2]
      identity = [term.object_id, term.rows, term.cols]
      if @reuse_panes && @pane_regions[region] == identity && reusable?(term)
        @reused_regions << region
      else
        copy_terminal(frame, pane, rect)
      end
      term.clear_dirty! if term.respond_to?(:clear_dirty!)
      @next_pane_regions[region] = identity
    end

    def reusable?(term)
      term.respond_to?(:dirty?) && !term.dirty? && !term.selection_active? && !term.search_active?
    end

    def pane_label(pane)
      pane.respond_to?(:name) && pane.name ? pane.name : pane.id
    end

    def unfocused_border(win)
      synchronized?(win) ? BORDER_SYNCED : BORDER_UNFOCUSED
    end

    def synchronized?(win)
      win.respond_to?(:synchronized) && win.synchronized
    end

    def attention_marker(pane)
      if pane.respond_to?(:bell?) && pane.bell?
        "!"
      elsif pane.respond_to?(:silent?) && pane.silent?
        "~"
      elsif pane.respond_to?(:activity?) && pane.activity?
        "•"
      else
        ""
      end
    end

    def attention_label(win)
      win.panes.each_with_index.filter_map do |pane, i|
        marker = attention_marker(pane)
        "#{i + 1}#{marker}" unless marker.empty?
      end.join(",")
    end

    def compose_drawer(frame, session, input_state: :normal)
      drawer = session.drawer
      return unless drawer&.pane

      w = session.width
      h = session.height
      # Drawer height is the larger of "16 rows" or 35% of the screen — the
      # 35% rule is fine on tall terminals but uselessly small on short ones,
      # so we floor it at 16 to keep the drawer practical. Final clamp keeps
      # room for panes + status bar on very small terminals.
      dh = [16, (h * 0.35).round].max.clamp(5, h - 2)
      dy = h - 1 - dh
      rect = LayoutManager::Rect.new(0, dy, w, dh)
      drawer.pane.rect = rect
      inner_w = rect.w - 2
      inner_h = rect.h - 2
      drawer.pane.resize(inner_h, inner_w)

      # Wipe the area under the drawer so panes don't bleed through.
      (rect.y...(rect.y + rect.h)).each do |y|
        (rect.x...(rect.x + rect.w)).each do |x|
          c = frame[y][x]
          c.char = " "
          c.fg = nil
          c.bg = nil
          c.attrs = 0
        end
      end

      focused = session.focus_drawer
      title = focused ? "Drawer" : "Drawer (hidden focus)"
      term = drawer.pane.terminal
      title += " [scrollback #{term.view_offset}/#{term.scrollback_size}]" if term.scrolled_back?
      draw_box(frame, rect,
               border: focused ? BORDER_DRAWER_FOCUS : BORDER_DRAWER_IDLE,
               bold_border: true,
               title: title,
               title_focused: focused)
      draw_mode_chip(frame, rect, input_state, title) if focused
      copy_terminal(frame, drawer.pane, rect)
    end

    def mode_color(input_state)
      MODE_COLOR[input_state] || BORDER_FOCUSED
    end

    # Paint the " [MODE] " chip on the top border, hugging the right corner.
    # Skipped when there isn't at least one column of breathing room between
    # the title (anchored at the top-left) and the chip — otherwise long
    # titles + a wide chip would overdraw each other and produce garbage.
    def draw_mode_chip(frame, rect, input_state, title)
      chip = " [#{mode_label(input_state)}] "
      chip_start = rect.x + rect.w - 1 - chip.length
      title_text = " #{title} "
      title_end = rect.x + 2 + title_text.length - 1
      return if chip_start <= title_end + 1
      chip_color = mode_color(input_state)
      chip.each_char.with_index do |ch, j|
        set_cell(frame, rect.y, chip_start + j, ch, fg: chip_color, attrs: Terminal::BOLD)
      end
    end

    # Two-letter-ish mode label shown in the leftmost slot of the status bar.
    # Lets the user see at a glance whether single-key bindings are active
    # (NORMAL) or every key passes through to the focused pane (PASS).
    def mode_label(input_state)
      case input_state
      when :normal       then "NORMAL"
      when :passthrough  then "PASS"
      when :prefix       then "^#{@prefix_letter.upcase}"
      when :command      then "CMD"
      when :scrollback   then @scroll_source == :app ? "SCROLL:APP" : "SCROLL"
      when :search       then "SEARCH"
      when :selection    then "SEL"
      when :confirm_quit  then "QUIT?"
      when :confirm_close then "CLOSE?"
      when :help          then "HELP"
      when :pane_picker   then "ATTACH"
      when :switcher      then "PANES"
      when :directory_prompt then "NEW"
      else                    "?"
      end
    end

    def compose_status_bar(frame, session, input_state:, command_buffer:, command_completions: nil, search_buffer: "", search_direction: :forward, message: nil, keys: nil, alerts: [])
      y = session.height - 1
      w = session.width
      win = session.window
      drawer_state =
        if session.drawer.nil?           then "off"
        elsif session.drawer.visible?    then "shown"
        else                                  "hidden"
        end

      left = " [#{mode_label(input_state)}]"
      left << " [#{session.name}]"
      left << " [SYNC]" if synchronized?(win)
      left << " panes:#{win.panes.length}"
      left << " layout:#{layout_label(win, session)}"
      focused_label =
        if session.focus_drawer && session.drawer&.visible?
          "drawer"
        elsif win.panes.empty?
          "-"
        else
          "##{win.focused_index + 1}"
        end
      left << " focused:#{focused_label}"
      attention = attention_label(win)
      left << " alerts:#{attention}" unless attention.empty?
      left << " drawer:#{drawer_state} "

      right = " muxr ^#{@prefix_letter} ? "
      chips = fitting_alert_chips(alerts, w - left.length - right.length)
      right = chips.sum("") { |alert| " #{alert.text} " + " " } + right

      bar = (left + " " * w)[0, w - right.length] + right
      bar = bar[0, w]

      bar.each_char.with_index do |ch, x|
        c = frame[y][x]
        c.char = ch
        c.fg = STATUS_FG
        c.bg = STATUS_BG
        c.attrs = 0
      end

      # Recolor the leading "[MODE]" chip in the mode's accent color. The
      # chip lives at offset 1 (after one leading space) and runs for
      # bracket+label+bracket characters. Full-row overlays below will
      # overwrite this when active (command/scrollback/selection) — that's
      # fine, those modes already convey themselves loudly.
      chip = "[#{mode_label(input_state)}]"
      chip_color = mode_color(input_state)
      chip_start = 1
      chip_end = [chip_start + chip.length, w].min
      (chip_start...chip_end).each do |x|
        c = frame[y][x]
        c.fg = chip_color
        c.attrs |= Terminal::BOLD
      end
      paint_sync_chip(frame, y, bar) if synchronized?(win)
      paint_alert_chips(frame, y, w - right.length, chips)

      if input_state == :command
        prompt = ":#{command_buffer}"
        # Ambiguous Tab-completion candidates trail the prompt in a muted
        # color, e.g. `:layout s      spiral stack`. Cosmetic — the cursor
        # stays at the end of the buffer (see #cursor_position).
        hint = command_completions && !command_completions.empty? ? "    #{command_completions.join(" ")}" : ""
        overlay = (prompt + hint)[0, w]
        overlay.each_char.with_index do |ch, x|
          c = frame[y][x]
          c.char = ch
          c.fg = x < prompt.length ? [:c256, 232] : [:c256, 240]
          c.bg = [:c256, 226]
          c.attrs = x < prompt.length ? Terminal::BOLD : 0
        end
        (overlay.length...w).each do |x|
          c = frame[y][x]
          c.char = " "
          c.fg = nil
          c.bg = [:c256, 226]
          c.attrs = 0
        end
      elsif input_state == :scrollback
        overlay =
          if @scroll_source == :app
            " APP SCROLL  ↑↓/j/k line  d/u half  f/b page  v select  Tab muxr history  q quit "
          else
            " SCROLLBACK  ↑↓/j/k line  d/u half  f/b page  g/G top/bot  / search  n/N next/prev  v select  Tab app scroll  q quit "
          end
        overlay = overlay[0, w]
        overlay.each_char.with_index do |ch, x|
          c = frame[y][x]
          c.char = ch
          c.fg = [:c256, 232]
          c.bg = [:c256, 214]
          c.attrs = Terminal::BOLD
        end
        (overlay.length...w).each do |x|
          c = frame[y][x]
          c.char = " "
          c.fg = nil
          c.bg = [:c256, 214]
          c.attrs = 0
        end
      elsif input_state == :search
        prefix = search_direction == :backward ? "?" : "/"
        overlay = "#{prefix}#{search_buffer}"
        overlay = overlay[0, w]
        overlay.each_char.with_index do |ch, x|
          c = frame[y][x]
          c.char = ch
          c.fg = [:c256, 232]
          c.bg = [:c256, 214]
          c.attrs = Terminal::BOLD
        end
        (overlay.length...w).each do |x|
          c = frame[y][x]
          c.char = " "
          c.fg = nil
          c.bg = [:c256, 214]
          c.attrs = 0
        end
      elsif input_state == :selection
        mode = nil
        focused = session.window.focused_pane
        if focused && focused.terminal.selection_active?
          mode = focused.terminal.selection_mode == :block ? "BLOCK" : "CHAR"
        end
        label = mode ? "SELECTION/#{mode}" : "SELECTION (cursor)"
        overlay = " #{label}  h/j/k/l move  v/space char  C-v block  y/Enter yank  q cancel "
        overlay = overlay[0, w]
        overlay.each_char.with_index do |ch, x|
          c = frame[y][x]
          c.char = ch
          c.fg = [:c256, 232]
          c.bg = [:c256, 156]
          c.attrs = Terminal::BOLD
        end
        (overlay.length...w).each do |x|
          c = frame[y][x]
          c.char = " "
          c.fg = nil
          c.bg = [:c256, 156]
          c.attrs = 0
        end
      end

      draw_key_chip(frame, y, w, keys, message ? " #{message} ".length : right.length) if keys && !keys.empty?
      draw_status_message(frame, y, w, message) if message
    end

    def draw_key_chip(frame, y, w, keys, reserved)
      chip = " #{keys.join("  ")} "
      start = w - reserved - chip.length - 1
      return if start < w / 3
      chip.each_char.with_index do |ch, i|
        c = frame[y][start + i]
        c.char = ch
        c.fg = KEY_CHIP_FG
        c.bg = KEY_CHIP_BG
        c.attrs = Terminal::BOLD
      end
    end

    def fitting_alert_chips(alerts, room)
      alerts.take_while { |alert| (room -= alert.text.length + 3) >= 0 }
    end

    def paint_alert_chips(frame, y, x, chips)
      chips.each do |alert|
        " #{alert.text} ".each_char do |ch|
          c = frame[y][x]
          c.char = ch
          c.fg = alert.urgent ? ALERT_URGENT_FG : ALERT_FG
          c.bg = alert.urgent ? ALERT_URGENT_BG : ALERT_BG
          c.attrs = alert.urgent ? Terminal::BOLD : 0
          c.hyperlink = "8;;#{alert.url}" if alert.url
          x += 1
        end
        x += 1
      end
    end

    def paint_sync_chip(frame, y, bar)
      start = bar.index("[SYNC]")
      return unless start
      (start...start + "[SYNC]".length).each do |x|
        c = frame[y][x]
        c.fg = [:c256, 15]
        c.bg = SYNC_CHIP
        c.attrs = Terminal::BOLD
      end
    end

    def draw_status_message(frame, y, w, message)
      msg = " #{message} "
      start = [w - msg.length, 0].max
      msg.each_char.with_index do |ch, i|
        x = start + i
        next unless x < w
        c = frame[y][x]
        c.char = ch
        c.fg = [:c256, 15]
        c.bg = [:c256, 28]
        c.attrs = Terminal::BOLD
      end
    end

    HELP_LINES = [
      "muxr — keybindings",
      "",
      "NORMAL mode (default; no prefix)",
      "  h / j / k / l   focus pane left / down / up / right",
      "  H / J / K / L   move pane left / down / up / right",
      "  i               drop into passthrough mode",
      "  c / x           new / close pane (close asks y/n)",
      "  t / w / g / m   layout: tall / wide / grid / monocle",
      "  | - f e S       layout: columns / rows / spiral / centered / stack",
      "  F               layout: auto (spiral on a roomy screen, else monocle)",
      "  Tab / Enter     cycle layout / promote to master",
      "  < / >           shrink / grow the master area (tall, wide, centered)",
      "  , / .           one fewer / one more master pane",
      "  z               zoom the focused pane / restore the layout",
      "  a / 1..9        last pane / jump by number",
      "  r               refresh / redraw (fixes a corrupted pane)",
      "  s               enter scrollback",
      "  ~ / C / P       drawer / Claude drawer / toggle private",
      "  o               switch to any pane in any session (type to filter)",
      "  R               resume a Claude session, running or saved",
      "  N               start or switch to the session for a directory",
      "  A               share or move a pane from another muxr session",
      "  : / ?           command prompt / toggle this help",
      "  ] / d / q       paste buffer / detach / kill session",
      "",
      "PASSTHROUGH mode (keys reach the focused pane; prefix is Ctrl-a)",
      "  C-a Esc         return to normal mode",
      "  C-a c / x       new / close pane (close asks y/n)",
      "  C-a Tab Enter   cycle layout / promote master",
      "  C-a < > , .     master size / master count",
      "  C-a z           zoom the focused pane / restore the layout",
      "  C-a n / p / a   next / prev / last pane",
      "  C-a 1..9        jump to pane by number",
      "  C-a r           refresh / redraw (fixes a corrupted pane)",
      "  C-a [ ]         scrollback / paste buffer",
      "  C-a ~ / C / P   drawer / Claude drawer / toggle private",
      "  C-a Space       switch to any pane in any session (type to filter)",
      "  C-a R           resume a Claude session, running or saved",
      "  C-a N           start or switch to the session for a directory",
      "  C-a A           share or move a pane from another muxr session",
      "  C-a : / ?       command prompt / toggle this help",
      "  C-a d / q       detach / kill session",
      "  C-a C-a         send literal Ctrl-a to focused pane",
      "",
      "SCROLLBACK mode (pane-bound: follows you as you switch panes)",
      "  j/k ↑/↓ d/u f/b g/G  scroll  C-b/C-f page  v→cursor",
      "  Tab  switch between the app's own scroll and muxr's history",
      "       (C-a [ starts on the app's scroll when the pane has one)",
      "  / search-fwd  ? search-back  n/N next/prev match",
      "  C-a n/p/a/1-9   switch pane, stay in scrollback (each keeps its pos)",
      "  i   insert here (keeps scroll pos)   q/Esc  exit to live bottom",
      "  cursor: h/j/k/l 0/^/$ w/e/b W/E/B H/M/L g/G",
      "          v select, C-v block, y/Enter yank (stays in scrollback)",
      "          q/Esc cancel   C-a n/p/a/1-9 switch pane",
      "",
      "COMMAND prompt (: to open;  Tab completes,  Esc/C-c cancels)",
      "Commands: layout {tall|wide|columns|rows|grid|spiral|centered|stack|monocle|auto},",
      "          drawer {toggle|show|hide|reset},",
      "          claude, private, save, restore, sessions, attach, new_pane, close,",
      "          next, prev, master, detach, help, quit,",
      "          new [dir] (start or switch to the session for a directory),",
      "          switch [filter] (e.g. cmd:claude -is:busy),",
      "          resume [filter] (Claude sessions, running or saved),",
      "          silence {<secs>|<n>m|off} (alert when the pane goes quiet),",
      "          ratio <percent>, masters <n>, zoom,",
      "          sync {on|off} (type into every pane at once),",
      "          showkeys {on|off} (show the keys you press, for recordings),",
      "          rename [name] (label the focused pane; bare clears it),",
      "          reload (re-read ~/.muxr/config.json),",
      "          capture [path] (save the pane's history as text)",
      "",
      "press any key to dismiss"
    ].freeze

    def help_lines
      return HELP_LINES if @prefix_letter == "a"
      HELP_LINES.map { |line| line.gsub("C-a", "C-#{@prefix_letter}").gsub("Ctrl-a", "Ctrl-#{@prefix_letter}") }
    end

    def compose_help(frame, session)
      w = session.width
      h = session.height
      lines = help_lines
      max_len = lines.map(&:length).max
      box_w = [max_len + 4, w - 4].min
      box_h = [HELP_LINES.length + 2, h - 4].min
      x = (w - box_w) / 2
      y = (h - box_h) / 2
      rect = LayoutManager::Rect.new(x, y, box_w, box_h)

      (rect.y...(rect.y + rect.h)).each do |yy|
        (rect.x...(rect.x + rect.w)).each do |xx|
          c = frame[yy][xx]
          c.char = " "
          c.fg = [:c256, 252]
          c.bg = [:c256, 236]
          c.attrs = 0
        end
      end
      draw_box(frame, rect, border: [:c256, 51], bold_border: true, title: "Help", title_focused: true)

      lines.first(box_h - 2).each_with_index do |line, i|
        line[0, box_w - 4].chars.each_with_index do |ch, j|
          c = frame[rect.y + 1 + i][rect.x + 2 + j]
          c.char = ch
          c.fg = [:c256, 252]
          c.bg = [:c256, 236]
          c.attrs = i == 0 ? Terminal::BOLD : 0
        end
      end
    end

    PICKER_BG          = [:c256, 236].freeze
    PICKER_FG          = [:c256, 252].freeze
    PICKER_SESSION_FG  = [:c256, 45].freeze
    PICKER_DIM_FG      = [:c256, 245].freeze
    PICKER_SELECTED_BG = [:c256, 24].freeze
    PICKER_BORDER      = [:c256, 39].freeze
    PICKER_HINT        = "j/k select · Enter share · m move here · Esc cancel".freeze

    def compose_pane_picker(frame, session, picker)
      lines = picker_lines(picker)
      w = session.width
      h = session.height
      box_w = [lines.map { |l| l[0].length }.max + 4, PICKER_HINT.length + 4, 30].max
      box_w = [box_w, w - 4].min
      box_h = [lines.length + 4, h - 4].min
      rect = LayoutManager::Rect.new((w - box_w) / 2, (h - box_h) / 2, box_w, box_h)

      (rect.y...(rect.y + rect.h)).each do |yy|
        (rect.x...(rect.x + rect.w)).each do |xx|
          set_cell(frame, yy, xx, " ", fg: PICKER_FG, bg: PICKER_BG)
        end
      end
      draw_box(frame, rect, border: PICKER_BORDER, bold_border: true,
               title: "Attach pane", title_focused: true)

      inner_w = box_w - 4
      visible = picker_window(lines, picker.index, box_h - 4)
      visible.each_with_index do |(text, fg, selected), i|
        bg = selected ? PICKER_SELECTED_BG : PICKER_BG
        row = text[0, inner_w].ljust(inner_w)
        row.chars.each_with_index do |ch, j|
          set_cell(frame, rect.y + 1 + i, rect.x + 2 + j, ch,
                   fg: fg, bg: bg, attrs: selected ? Terminal::BOLD : 0)
        end
      end

      hint_y = rect.y + rect.h - 2
      PICKER_HINT[0, inner_w].chars.each_with_index do |ch, j|
        set_cell(frame, hint_y, rect.x + 2 + j, ch, fg: PICKER_DIM_FG, bg: PICKER_BG)
      end
    end

    SWITCHER_HINT = "cmd: s: n: is:busy|idle|bell · -term excludes · ↑↓ select · Enter go · C-r refresh · Esc".freeze
    SWITCHER_STATE_FG = {
      "busy"   => [:c256, 214].freeze,
      "error"  => [:c256, 196].freeze,
      "active" => [:c256, 42].freeze,
      "idle"   => [:c256, 245].freeze,
      "saved"  => [:c256, 240].freeze
    }.freeze
    SWITCHER_ATTENTION_FG = [:c256, 226].freeze
    SWITCHER_SESSION_MAX = 28
    SWITCHER_SESSION_MAX_WIDE = 40
    SWITCHER_CWD_WIDTH = 32
    SWITCHER_WITH_CWD = 130
    SWITCHER_WIDE = 170

    def compose_switcher(frame, session, switcher)
      w = session.width
      h = session.height
      return if w < 20 || h < 8
      rect = switcher_rect(w, h)
      (rect.y...(rect.y + rect.h)).each do |yy|
        (rect.x...(rect.x + rect.w)).each do |xx|
          set_cell(frame, yy, xx, " ", fg: PICKER_FG, bg: PICKER_BG)
        end
      end
      claude = switcher.kind == :claude
      draw_box(frame, rect, border: PICKER_BORDER, bold_border: true, title: claude ? "Claude sessions" : "Panes", title_focused: true)

      left = rect.x + 2
      inner_w = rect.w - 4
      count = "#{switcher.rows.length}/#{switcher.entries.length}"
      prompt_w = inner_w - count.length - 1
      put_text(frame, rect.y + 1, left, "> #{switcher.query}", prompt_w, fg: PICKER_FG, bg: PICKER_BG, attrs: Terminal::BOLD)
      cursor_x = left + [2 + switcher.query.length, prompt_w - 1].min
      set_cell(frame, rect.y + 1, cursor_x, " ", fg: PICKER_BG, bg: PICKER_FG)
      put_text(frame, rect.y + 1, left + inner_w - count.length, count, count.length, fg: PICKER_DIM_FG, bg: PICKER_BG)

      columns = claude ? claude_columns(inner_w) : switcher_columns(switcher.entries, inner_w)
      put_text(frame, rect.y + 2, left, switcher_header(columns), inner_w, fg: PICKER_DIM_FG, bg: PICKER_BG)

      list_h = rect.h - 5
      visible = picker_window(switcher.rows.each_with_index.to_a, switcher.index, list_h)
      visible.each_with_index do |(entry, i), row|
        draw_switcher_row(frame, rect.y + 3 + row, left, inner_w, entry, columns, selected: i == switcher.index)
      end
      if switcher.empty?
        put_text(frame, rect.y + 3, left, claude ? "no sessions match" : "no panes match", inner_w, fg: PICKER_DIM_FG, bg: PICKER_BG)
      end

      put_text(frame, rect.y + rect.h - 2, left, claude ? CLAUDE_SWITCHER_HINT : SWITCHER_HINT, inner_w, fg: PICKER_DIM_FG, bg: PICKER_BG)
    end

    DIRECTORY_PROMPT_HINT = "Tab complete · C-w up a dir · C-u clear · Enter open · Esc cancel".freeze
    DIRECTORY_PROMPT_WIDTH = 100
    DIRECTORY_PROMPT_CANDIDATE_ROWS = 8
    DIRECTORY_PROMPT_OK_FG = [:c256, 42].freeze
    DIRECTORY_PROMPT_BAD_FG = [:c256, 203].freeze

    def compose_directory_prompt(frame, session, prompt)
      w = session.width
      h = session.height
      return if w < 20 || h < 8
      candidate_lines = directory_candidate_lines(prompt.candidates, [w - 4, DIRECTORY_PROMPT_WIDTH].min - 4)
      box_w = [w - 4, DIRECTORY_PROMPT_WIDTH].min
      box_h = [6 + candidate_lines.length, h - 1].min
      rect = LayoutManager::Rect.new((w - box_w) / 2, [(h - 1 - box_h) / 3, 0].max, box_w, box_h)
      (rect.y...(rect.y + rect.h)).each do |yy|
        (rect.x...(rect.x + rect.w)).each do |xx|
          set_cell(frame, yy, xx, " ", fg: PICKER_FG, bg: PICKER_BG)
        end
      end
      draw_box(frame, rect, border: PICKER_BORDER, bold_border: true, title: "New session", title_focused: true)

      left = rect.x + 2
      inner_w = rect.w - 4
      input = "> #{prompt.buffer}"
      shown = input.length > inner_w - 1 ? "> ..#{input[-(inner_w - 5)..]}" : input
      put_text(frame, rect.y + 1, left, shown, inner_w, fg: PICKER_FG, bg: PICKER_BG, attrs: Terminal::BOLD)
      set_cell(frame, rect.y + 1, left + [shown.length, inner_w - 1].min, " ", fg: PICKER_BG, bg: PICKER_FG)

      status, fg = directory_prompt_status(prompt)
      put_text(frame, rect.y + 2, left, status, inner_w, fg: fg, bg: PICKER_BG)

      candidate_lines.each_with_index do |line, i|
        break if rect.y + 3 + i >= rect.y + rect.h - 2
        put_text(frame, rect.y + 3 + i, left, line, inner_w, fg: PICKER_DIM_FG, bg: PICKER_BG)
      end
      put_text(frame, rect.y + rect.h - 2, left, DIRECTORY_PROMPT_HINT, inner_w, fg: PICKER_DIM_FG, bg: PICKER_BG)
    end

    def directory_prompt_status(prompt)
      return ["relative to #{shorten_path(prompt.base)}", PICKER_DIM_FG] if prompt.buffer.strip.empty?
      preview = prompt.preview
      return ["not a directory", DIRECTORY_PROMPT_BAD_FG] unless preview
      verb = preview.running ? "switch to running session" : "start session"
      ["#{verb} #{preview.session}  (#{shorten_path(preview.dir)})", DIRECTORY_PROMPT_OK_FG]
    end

    def directory_candidate_lines(names, width)
      return [] if names.empty? || width <= 0
      cell = [names.map(&:length).max + 2, width].min
      per_line = [width / cell, 1].max
      lines = names.each_slice(per_line).map { |row| row.map { |name| "#{name}/".ljust(cell) }.join.rstrip }
      return lines if lines.length <= DIRECTORY_PROMPT_CANDIDATE_ROWS
      lines.first(DIRECTORY_PROMPT_CANDIDATE_ROWS - 1) + ["… #{names.length} matches"]
    end

    def switcher_rect(w, h)
      area_h = h - 1
      box_w = [w - 4, [w, 60].min].max
      box_h = (area_h * 0.8).round.clamp([area_h, 12].min, area_h)
      LayoutManager::Rect.new((w - box_w) / 2, (area_h - box_h) / 2, box_w, box_h)
    end

    def switcher_columns(entries, inner_w)
      session_max = inner_w >= SWITCHER_WIDE ? SWITCHER_SESSION_MAX_WIDE : SWITCHER_SESSION_MAX
      session_w = [entries.map { |e| e.session.length }.max.to_i, 7].max.clamp(7, session_max)
      columns = [[:mark, 1], [:state, 6], [:session, session_w], [:pane, 16], [:command, 10], [:idle, 7]]
      columns << [:cwd, SWITCHER_CWD_WIDTH] if inner_w >= SWITCHER_WITH_CWD
      columns << [:detail, nil]
    end

    CLAUDE_SWITCHER_HINT = "s: cwd: t: is:busy|idle · -term excludes · ↑↓ select · Enter go or resume · C-r refresh · Esc".freeze
    CLAUDE_PANE_WIDTH = 22
    CLAUDE_WITH_CWD = 100

    def claude_columns(inner_w)
      columns = [[:state, 6], [:idle, 7], [:claude_pane, CLAUDE_PANE_WIDTH]]
      columns << [:cwd, SWITCHER_CWD_WIDTH] if inner_w >= CLAUDE_WITH_CWD
      columns << [:claude_title, nil]
    end

    def switcher_header(columns)
      labels = { mark: "", state: "STATE", session: "SESSION", pane: "PANE", command: "CMD", idle: "UPDATED", cwd: "CWD", detail: "DESCRIPTION", claude_pane: "WHERE", claude_title: "TITLE" }
      columns.map { |key, width| width ? labels[key].ljust(width) : labels[key] }.join(" ")
    end

    def draw_switcher_row(frame, y, left, inner_w, entry, columns, selected:)
      bg = selected ? PICKER_SELECTED_BG : PICKER_BG
      attrs = selected ? Terminal::BOLD : 0
      (left...(left + inner_w)).each { |x| set_cell(frame, y, x, " ", fg: PICKER_FG, bg: bg) }
      cwd_shown = columns.any? { |key, _| key == :cwd }
      x = left
      columns.each do |key, width|
        room = width || (left + inner_w - x)
        break if room <= 0
        text, fg = switcher_cell(entry, key, width, cwd_shown)
        put_text(frame, y, x, text, room, fg: fg, bg: bg, attrs: attrs)
        x += room + 1
      end
    end

    def switcher_cell(entry, key, width, cwd_shown)
      case key
      when :mark
        [switcher_attention(entry), SWITCHER_ATTENTION_FG]
      when :state
        state = entry.private ? "priv" : (entry.state || "-")
        [state, SWITCHER_STATE_FG[state] || PICKER_DIM_FG]
      when :session
        [tail_truncate(entry.session, width), entry.here ? PICKER_SESSION_FG : PICKER_FG]
      when :pane
        ["##{entry.slot} #{entry.name || entry.pane_id}", entry.current? ? PICKER_SESSION_FG : PICKER_FG]
      when :command
        [entry.command.to_s, PICKER_FG]
      when :idle
        [entry.idle ? format_age(entry.idle) : "", PICKER_DIM_FG]
      when :cwd
        [tail_truncate(shorten_path(entry.cwd), width), PICKER_DIM_FG]
      when :claude_pane
        [claude_location(entry, width), entry.here ? PICKER_SESSION_FG : PICKER_DIM_FG]
      when :claude_title
        title = entry.title || (cwd_shown ? "" : shorten_path(entry.cwd))
        [entry.current? ? [CURRENT_PANE_LABEL, title].reject(&:empty?).join(" · ") : title, entry.current? ? PICKER_SESSION_FG : PICKER_FG]
      when :detail
        detail = entry.description || entry.title || entry.notice || (cwd_shown ? "" : shorten_path(entry.cwd))
        return [detail, PICKER_DIM_FG] unless entry.current?
        [[CURRENT_PANE_LABEL, detail].reject(&:empty?).join(" · "), PICKER_SESSION_FG]
      end
    end

    CURRENT_PANE_LABEL = "this pane".freeze

    def claude_location(entry, width)
      return tail_truncate("#{entry.session} ##{entry.slot}", width) if entry.in_muxr?
      entry.running? ? "outside muxr" : "new pane here"
    end

    def switcher_attention(entry)
      if entry.bell then "!"
      elsif entry.silent then "~"
      elsif entry.activity then "*"
      else ""
      end
    end

    def tail_truncate(text, width)
      return text if text.length <= width
      ".." + text[-(width - 2)..]
    end

    def format_age(seconds)
      s = seconds.to_i
      if s < 60 then "#{s}s"
      elsif s < 3600 then "#{s / 60}m"
      elsif s < 86_400 then "#{s / 3600}h"
      else "#{s / 86_400}d"
      end
    end

    def put_text(frame, y, x, text, max_w, fg:, bg:, attrs: 0)
      col = 0
      text.to_s.each_char do |ch|
        width = Terminal.char_width(ch.ord)
        next if width.zero?
        break if col + width > max_w
        set_cell(frame, y, x + col, ch, fg: fg, bg: bg, attrs: attrs)
        set_cell(frame, y, x + col + 1, "", fg: fg, bg: bg, attrs: attrs) if width == 2
        col += width
      end
      col
    end

    def picker_lines(picker)
      picker.rows.each_with_index.map do |row, i|
        selected = i == picker.index
        if row.selectable?
          entry = row.entry
          text = "  ##{entry.slot} #{entry.name || entry.pane_id}"
          text += "  #{shorten_path(entry.cwd)}" if entry.cwd
          [text, PICKER_FG, selected]
        else
          ["#{row.session}", PICKER_SESSION_FG, false]
        end
      end
    end

    # Scroll the list so the selected row stays on screen without moving more
    # than it has to — the cursor sits still until it reaches an edge.
    def picker_window(lines, index, height)
      return lines if height <= 0 || lines.length <= height
      start = (index - height / 2).clamp(0, lines.length - height)
      lines[start, height]
    end

    def shorten_path(path)
      home = Dir.home
      path.to_s.start_with?(home) ? path.to_s.sub(home, "~") : path.to_s
    end

    def draw_box(frame, rect, border:, bold_border:, title: nil, title_focused: false)
      attrs = bold_border ? Terminal::BOLD : 0
      x2 = rect.x + rect.w - 1
      y2 = rect.y + rect.h - 1
      (rect.x..x2).each do |x|
        set_cell(frame, rect.y, x, HORIZONTAL, fg: border, attrs: attrs)
        set_cell(frame, y2, x, HORIZONTAL, fg: border, attrs: attrs)
      end
      (rect.y..y2).each do |y|
        set_cell(frame, y, rect.x, VERTICAL, fg: border, attrs: attrs)
        set_cell(frame, y, x2, VERTICAL, fg: border, attrs: attrs)
      end
      set_cell(frame, rect.y, rect.x, TL, fg: border, attrs: attrs)
      set_cell(frame, rect.y, x2, TR, fg: border, attrs: attrs)
      set_cell(frame, y2, rect.x, BL, fg: border, attrs: attrs)
      set_cell(frame, y2, x2, BR, fg: border, attrs: attrs)

      if title && rect.w >= title.length + 4
        text = " #{title} "
        title_attrs = title_focused ? Terminal::BOLD : 0
        text.each_char.with_index do |ch, i|
          set_cell(frame, rect.y, rect.x + 2 + i, ch, fg: border, attrs: title_attrs)
        end
      end
    end

    # Paint a pane's grid into the inside of its box. Clipped to the box, not
    # just to the frame: a mirrored pane's grid is sized by the session that
    # owns it, so it can be a row or column out of step with the box we drew
    # for it here, and overrunning would eat the border.
    def copy_terminal(frame, pane, rect)
      term = pane.terminal
      dst_x = rect.x + 1
      dst_y = rect.y + 1
      rows = [term.rows, rect.h - 2].min
      cols = [term.cols, rect.w - 2].min
      selection = term.selection_active?
      search = term.search_active?
      rows.times do |r|
        fy = dst_y + r
        next if fy < 0 || fy >= frame.length
        cols.times do |c|
          fx = dst_x + c
          next if fx < 0 || fx >= frame[0].length
          src = term.visible_cell(r, c)
          dst = frame[fy][fx]
          dst.char = src.char
          dst.fg = src.fg
          dst.bg = src.bg
          dst.attrs = src.attrs
          if search && term.cell_in_match?(r, c)
            # Highlight wins over the cell's own bg so matches stay visible
            # across whatever SGR the underlying program was using. Selection
            # still applies on top via REVERSE below.
            dst.fg = SEARCH_MATCH_FG
            dst.bg = SEARCH_MATCH_BG
          end
          dst.attrs |= Terminal::REVERSE if selection && term.selected_at_visible?(r, c)
          dst.hyperlink = src.hyperlink
        end
      end
    end

    def set_cell(frame, y, x, char, fg: nil, bg: nil, attrs: 0)
      return if y < 0 || y >= frame.length
      return if x < 0 || x >= frame[0].length
      c = frame[y][x]
      c.char = char
      c.fg = fg
      c.bg = bg
      c.attrs = attrs
    end

    def emit_frame(frame, session, input_state:, command_buffer:, search_buffer: "")
      # \e[?2026h enters synchronized-output mode so terminals that support it
      # (Ghostty, kitty, iTerm2 ≥3.5, WezTerm, Alacritty ≥0.13, foot) present
      # the whole frame atomically instead of repainting incrementally as bytes
      # arrive. \e[?25l hides the cursor for the duration of the diff so it
      # doesn't smear across every \e[y;xH position; cursor_position turns it
      # back on at the final spot.
      out = String.new("\e[?2026h\e[?25l\e[0m")
      same_size = @prev && @prev_w == frame[0].length && @prev_h == frame.length
      cur_fg = :unset
      cur_bg = :unset
      cur_attrs = :unset
      # We close any open hyperlink at end-of-frame, so the outer terminal
      # always starts a new frame in the "no hyperlink" state.
      cur_hyperlink = nil
      last_y = nil
      last_x = nil
      reused = same_size ? reused_spans(frame) : {}

      frame.each_with_index do |row, y|
        spans = reused[y]
        # When the previous glyph on this row had an uncertain display width
        # (set below), the outer terminal may have drawn it two columns wide and
        # stolen the column to its right. Force that next cell to repaint even
        # if our model says it's unchanged, so a phantom second half can't
        # linger until a full repaint. Reset per row — a steal can't cross a
        # line boundary.
        force_next = false
        x = -1
        width = row.length
        span_index = 0
        while (x += 1) < width
          if spans && (span = spans[span_index]) && span[0] == x
            x = span[1]
            span_index += 1
            force_next = false
            next
          end
          cell = row[x]
          if same_size && @prev[y][x] == cell && !force_next
            next
          end
          force_next = false
          # The right half of a wide glyph (char "") is painted by its lead
          # cell to the left, which spans both columns in the outer terminal.
          # Emitting anything here would clobber that glyph, so skip it — and
          # leave last_x untouched, since we didn't move the outer cursor.
          next if cell.char.empty?
          if last_y != y || last_x != x
            out << "\e[#{y + 1};#{x + 1}H"
          end
          unless cell.fg == cur_fg && cell.bg == cur_bg && cell.attrs == cur_attrs
            out << sgr(cell)
            cur_fg = cell.fg
            cur_bg = cell.bg
            cur_attrs = cell.attrs
          end
          if cell.hyperlink != cur_hyperlink
            out << "\e]8;;\e\\" if cur_hyperlink
            out << "\e]#{cell.hyperlink}\e\\" if cell.hyperlink
            cur_hyperlink = cell.hyperlink
          end
          out << cell.char
          last_y = y
          if contiguous_after?(cell.char)
            # Advance by the glyph's display width, not its codepoint count: a
            # wide char ("中") moves the outer cursor two columns though it's
            # one codepoint, and a base+combining cell ("é") moves one though
            # it's two. Keeping last_x in sync with the real cursor lets the
            # next cell skip a redundant CUP.
            last_x = x + Terminal.char_width(cell.char.ord)
          else
            # The outer terminal might advance its cursor by a different number
            # of columns than we think for this glyph — force an absolute
            # reposition for the next cell so the disagreement can't cascade.
            last_x = nil
            # For a glyph WE model as a single column but whose real width the
            # outer terminal may stretch to two (East Asian Ambiguous symbols
            # like ·, …, ●, and the ⏺/✻/❯ glyphs Claude Code animates in place),
            # also force the next cell to repaint. Otherwise an in-place spinner
            # leaves its unchanged neighbour skipped by the diff, and the glyph's
            # phantom second half sits on that column until a manual refresh.
            # Width-2 glyphs (CJK/emoji) own their continuation cell already, so
            # they don't need this — only the model-1/draw-2 mismatch does.
            force_next = true if Terminal.char_width(cell.char.ord) == 1
          end
        end
      end
      out << "\e]8;;\e\\" if cur_hyperlink
      out << "\e[0m"
      out << cursor_position(session, input_state: input_state, command_buffer: command_buffer, search_buffer: search_buffer)
      out << "\e[?2026l"
      @out.write(out)
      @out.flush
      reused.each do |y, row_spans|
        row_spans.each { |x0, x1| frame[y][x0..x1] = @prev[y][x0..x1] }
      end
      @prev = frame
      @prev_w = frame[0].length
      @prev_h = frame.length
    end

    def reused_spans(frame)
      h = frame.length
      w = frame[0].length
      spans = {}
      @reused_regions.each do |x, y, rw, rh|
        x0 = x.clamp(0, w)
        x1 = (x + rw - 1).clamp(-1, w - 1)
        next if x1 < x0
        (y...(y + rh)).each { |ry| (spans[ry] ||= []) << [x0, x1] if ry >= 0 && ry < h }
      end
      spans.each_value(&:sort!)
      spans
    end

    # Whether we can trust the outer terminal's cursor to be exactly one
    # display-width past this glyph, so the next contiguous cell needs no
    # cursor-position escape. Safe for ASCII (always one column), and for the
    # box-drawing / block-element band 0x2500–0x259F unless the width probe
    # measured this terminal drawing that band wide — we emit a lot of those for
    # borders, so keeping them contiguous matters when it's sound. Everything
    # else non-ASCII —
    # CJK, emoji, and East Asian Ambiguous symbols like ·, …, ●, arrows, and
    # the ⏺/✻/❯ glyphs Claude Code's UI is full of — can be drawn two columns
    # wide by some terminals. We can't know which, so we force an absolute
    # reposition after them: a width disagreement then clips a single glyph
    # instead of shifting the whole rest of the line. A base+combining cell
    # (multi-codepoint) is treated the same way out of caution.
    def contiguous_after?(char)
      return false if char.length > 1
      cp = char.ord
      return true if cp < 0x80
      !Terminal.box_wide && Terminal::BOX_RANGES.any? { |r| r.cover?(cp) }
    end

    OVERLAY_STATES = %i[pane_picker switcher directory_prompt help].freeze

    def cursor_position(session, input_state:, command_buffer:, search_buffer: "")
      return "\e[?25l" if OVERLAY_STATES.include?(input_state)
      if input_state == :command
        col = 1 + command_buffer.length + 1 # ':' + buffer
        return "\e[#{session.height};#{col}H\e[?25h"
      end
      if input_state == :search
        col = 1 + search_buffer.length + 1 # '/' or '?' + buffer
        return "\e[#{session.height};#{col}H\e[?25h"
      end

      target =
        if session.focus_drawer && session.drawer&.visible? && session.drawer.pane
          session.drawer.pane
        else
          session.window.focused_pane
        end
      return "\e[?25l" unless target&.rect

      term = target.terminal
      rect = target.rect
      if input_state == :selection
        pos = term.selection_cursor_visible
        return "\e[?25l" unless pos
        row = rect.y + 1 + pos[0] + 1
        col = rect.x + 1 + pos[1] + 1
        return "\e[#{row};#{col}H\e[?25h"
      end
      return "\e[?25l" if term.scrolled_back?
      # Honor the inner program's own cursor visibility (DECTCEM): Claude Code
      # and other Ink UIs hide the cursor while rendering and only show it at a
      # text prompt. Painting our block at its last write position otherwise
      # leaves a phantom cursor smeared across the animating UI.
      return "\e[?25l" unless term.cursor_visible?
      row = rect.y + 1 + term.cursor_row + 1
      col = rect.x + 1 + term.cursor_col + 1
      "\e[#{row};#{col}H\e[?25h"
    end

    def sgr(cell)
      Terminal.sgr(cell)
    end
  end
end
