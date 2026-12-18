#!/usr/bin/env ruby
require "json"
$LOAD_PATH.unshift File.expand_path("../../lib", __dir__)
require "muxr/terminal"

FPS = 30
IDLE_LIMIT = 1.5

BACKGROUND = "#1e1e2e"
FOREGROUND = "#cdd6f4"
ANSI = %w[
  #45475a #f38ba8 #a6e3a1 #f9e2af #89b4fa #f5c2e7 #94e2d5 #bac2de
  #585b70 #f38ba8 #a6e3a1 #f9e2af #89b4fa #f5c2e7 #94e2d5 #a6adc8
].freeze
CUBE = [0, 95, 135, 175, 215, 255].freeze

def hex(r, g, b) = format("#%02x%02x%02x", r, g, b)

def color(value)
  case value
  when nil then nil
  when Integer then ANSI[value]
  when Array
    case value[0]
    when :rgb then hex(*value[1, 3])
    when :c256
      n = value[1]
      if n < 16 then ANSI[n]
      elsif n < 232
        n -= 16
        hex(CUBE[n / 36], CUBE[(n / 6) % 6], CUBE[n % 6])
      else
        level = 8 + (n - 232) * 10
        hex(level, level, level)
      end
    end
  end
end

def style(cell)
  fg = color(cell.fg)
  bg = color(cell.bg)
  attrs = cell.attrs.to_i
  if (attrs & Muxr::Terminal::REVERSE) != 0
    fg, bg = bg || BACKGROUND, fg || FOREGROUND
  end
  flags = attrs & (Muxr::Terminal::BOLD | Muxr::Terminal::DIM | Muxr::Terminal::UNDERLINE)
  [fg, bg, flags]
end

BOX_DRAWING = 0x2500..0x259F

def grid_safe?(char)
  return true if char.empty?
  cp = char.ord
  char.length == 1 && (cp < 0x2500 || BOX_DRAWING.cover?(cp))
end

def cell_span(term, r, col)
  term.visible_cell(r, col + 1)&.char == "" ? 2 : 1
end

def encode_row(term, r)
  runs = []
  col = 0
  while col < term.cols
    cell = term.visible_cell(r, col)
    key = style(cell)
    start = col
    text = +""
    if grid_safe?(cell.char)
      while col < term.cols
        cell = term.visible_cell(r, col)
        break unless style(cell) == key && grid_safe?(cell.char)
        text << cell.char
        col += 1
      end
    else
      text << cell.char
      col += cell_span(term, r, col)
    end
    next if text.strip.empty? && key[1].nil? && (key[2] & Muxr::Terminal::UNDERLINE).zero?
    runs << [start, col - start, text, *key]
  end
  runs
end

source, target = ARGV
abort "usage: cast-frames.rb <in.cast> <out.json>" unless source && target

lines = File.readlines(source)
header = JSON.parse(lines.shift)
term = Muxr::Terminal.new(rows: header["height"], cols: header["width"])

events = []
clock = 0.0
last = 0.0
lines.each do |line|
  time, kind, data = JSON.parse(line)
  clock += [time - last, IDLE_LIMIT].min
  last = time
  events << [clock, kind, data]
end

row_table = {}
rows_out = []
keyframes = []
previous = nil
cursor = 0
total_frames = (clock * FPS).ceil + 1

total_frames.times do |frame|
  now = frame.to_f / FPS
  while cursor < events.size && events[cursor][0] <= now
    _, kind, data = events[cursor]
    if kind == "o"
      term.feed(data)
    elsif kind == "r"
      cols, rows = data.split("x").map(&:to_i)
      term.resize(rows, cols)
    end
    cursor += 1
  end

  ids = (0...term.rows).map do |r|
    encoded = encode_row(term, r)
    row_table[encoded] ||= begin
      rows_out << encoded
      rows_out.size - 1
    end
  end
  state = [ids, term.cursor_row, term.cursor_col, term.cursor_visible?]
  next if state == previous
  previous = state
  keyframes << { f: frame, rows: ids, cursor: [term.cursor_row, term.cursor_col, term.cursor_visible?] }
end

File.write(target, JSON.generate(
  cols: header["width"], rows: header["height"], fps: FPS, frames: total_frames,
  background: BACKGROUND, foreground: FOREGROUND, rowTable: rows_out, keyframes: keyframes
))
warn "#{target}: #{total_frames} frames (#{(total_frames / FPS.to_f).round(1)}s), #{keyframes.size} keyframes, #{rows_out.size} unique rows"
