#!/usr/bin/ruby
# Draws the README art into docs/assets/: the hero, the feature tiles, the
# budget bars and the badge row, each in a dark and a light version, plus
# source/social.svg for the 1280 x 640 link preview card.
#
# The room, its colors and the walkers come from sample_game/web/js/sample_game.js,
# the QR code is the kit's own encoder (tooling/qr_code.rb) run on a sample
# invite link, and the budget numbers are the sample game's 3-minute playtest
# on the reference runner. Words are vector outlines from the AgentC fonts,
# because GitHub's image proxy blocks fonts inside SVGs.
#
#   /usr/bin/ruby docs/assets/source/art.rb TEXTPATH_BINARY FONTS_DIR
require_relative "../../../tooling/qr_code"

TEXTPATH, FONTS = ARGV
abort("usage: art.rb TEXTPATH FONTS_DIR") unless TEXTPATH && FONTS
ASSETS = File.expand_path("..", __dir__)

PALETTES = {
  "dark" => { ground: "#23293A", panel: "#2B3245", accent: "#DAB56E", text: "#ECE7DD", muted: "#A79B86", line: "#D2744A",
              good: "#6FA58C", grid: "#3A4258", phone: "#151A26", bezel: "#4A5370", track: "#353D52" },
  "light" => { ground: "#F1ECE3", panel: "#FBF8F2", accent: "#8A6A1F", text: "#23293A", muted: "#6F6553", line: "#B4532A",
               good: "#3F7A5F", grid: "#DDD3C2", phone: "#23293A", bezel: "#8C8374", track: "#E6DDCD" },
}.freeze

# sample_game/web/js/sample_game.js: ROOM_ROWS and the colors draw() uses.
ROOM_ROWS = ["############", "#..........#", "#..........#", "#...####...#", "#..........#",
             "#.....S....#", "#..........#", "#..........#", "#..........#", "############"].freeze
GAME = { background: "#1d2433", wall: "#3b4256", floor: "#56607a", floor_lit: "#f2dc9b", switch_off: "#c95a5a",
         switch_on: "#7ccf6a", own: "#f3b33d", other: "#6fb3e6", panel: "#2a3347", text: "#f2f4f8" }.freeze
INVITE_LINK = "https://games.example.com/sample_game/?join=GTLZ".freeze

def shape(font, size, words, tracking = 0)
  output = IO.popen([TEXTPATH, File.join(FONTS, "#{font}.ttf"), size.to_s, tracking.to_s, words], &:read)
  width, path_data = output.strip.split("\t", 2)
  [width.to_f, path_data]
end

def text_at(font, size, words, left:, baseline:, fill:, tracking: 0, anchor: :start, klass: nil)
  width, path_data = shape(font, size, words, tracking)
  left -= width if anchor == :end
  left -= width / 2 if anchor == :middle
  class_attribute = klass ? %( class="#{klass}") : ""
  %(<path#{class_attribute} transform="translate(#{left.round(2)} #{baseline})" fill="#{fill}" d="#{path_data}"/>)
end

# Words wrapped to max_width, one line per baseline step.
def wrapped(font, size, words, left:, baseline:, fill:, max_width:, step:)
  lines = [[]]
  words.split(" ").each do |word|
    candidate = (lines.last + [word]).join(" ")
    lines << [] if !lines.last.empty? && shape(font, size, candidate).first > max_width
    lines.last << word
  end
  lines.each_with_index.map { |line, index| text_at(font, size, line.join(" "), left: left, baseline: baseline + index * step, fill: fill) }.join
end

def svg_open(width, height, title, desc)
  %(<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 #{width} #{height}" width="#{width}" height="#{height}" role="img" aria-labelledby="t d">\n) +
    %(<title id="t">#{title}</title>\n<desc id="d">#{desc}</desc>\n)
end

# The sample game's room at tile px per tile, from the top-left corner.
def room(left, top, tile, lit_class)
  unlit = []
  lit = []
  ROOM_ROWS.each_with_index do |row, row_index|
    row.chars.each_with_index do |cell, column|
      tile_left = left + column * tile
      tile_top = top + row_index * tile
      color = cell == "#" ? GAME[:wall] : cell == "S" ? GAME[:switch_off] : GAME[:floor]
      unlit << %(<rect x="#{tile_left}" y="#{tile_top}" width="#{tile}" height="#{tile}" fill="#{color}"/>)
      next if cell == "#"
      lit << %(<rect x="#{tile_left}" y="#{tile_top}" width="#{tile}" height="#{tile}" fill="#{cell == "S" ? GAME[:switch_on] : GAME[:floor_lit]}"/>)
    end
  end
  unlit.join + %(<g class="#{lit_class}">#{lit.join}</g>)
end

def qr_modules(left, top, module_px)
  qr = AmberGameKit::Tooling::EncodeLinkAsQrCode.new(INVITE_LINK).perform
  size = qr.list_of_rows.size
  quiet = 2
  outer = (size + quiet * 2) * module_px
  dots = []
  qr.list_of_rows.each_with_index do |row, module_row|
    row.each_with_index do |is_dark, module_column|
      dots << "M#{(left + (module_column + quiet) * module_px).round(2)} #{(top + (module_row + quiet) * module_px).round(2)}h#{module_px}v#{module_px}h-#{module_px}z" if is_dark
    end
  end
  [%(<rect x="#{left}" y="#{top}" width="#{outer.round(2)}" height="#{outer.round(2)}" rx="3" fill="#ffffff"/><path fill="#111111" d="#{dots.join}"/>), outer]
end

def walker(cx, cy, radius, color, klass)
  %(<circle class="#{klass}" cx="#{cx}" cy="#{cy}" r="#{radius}" fill="#{color}"/>)
end

# One phone: body, screen in the game's colors, a status line and the room.
# Answers the SVG and the room's top-left corner and tile size.
def phone(palette, left, top, width, height, status, lit_class)
  screen_left = left + 9
  screen_top = top + 9
  screen_width = width - 18
  tile = (screen_width - 12) / 12.0
  room_left = screen_left + 6
  room_top = screen_top + 44
  body = %(<rect x="#{left}" y="#{top}" width="#{width}" height="#{height}" rx="28" fill="#{palette[:phone]}" stroke="#{palette[:bezel]}" stroke-width="2"/>) +
         %(<rect x="#{screen_left}" y="#{screen_top}" width="#{screen_width}" height="#{height - 18}" rx="20" fill="#{GAME[:background]}"/>) +
         %(<rect x="#{left + width / 2 - 26}" y="#{top + 16}" width="52" height="9" rx="4.5" fill="#{palette[:phone]}"/>) +
         text_at("FiraSans-Regular", 11, status, left: screen_left + 10, baseline: screen_top + 34, fill: "#a9b3c7") +
         room(room_left, room_top, tile, lit_class) + controls(screen_left, screen_top, screen_width, height - 18)
  [body, room_left, room_top, tile]
end

# The page's top bar and footer from sample_game/web/index.html: Invite, the
# thumb stick, the Use button and "Tap to steer by tilting".
def controls(screen_left, screen_top, screen_width, screen_height)
  stick_x = screen_left + 42
  stick_y = screen_top + screen_height - 70
  use_x = screen_left + screen_width - 44
  %(<rect x="#{screen_left + screen_width - 52}" y="#{screen_top + 21}" width="42" height="18" rx="9" fill="#{GAME[:panel]}"/>) +
    text_at("FiraSans-Regular", 9, "Invite", left: screen_left + screen_width - 31, baseline: screen_top + 33, fill: GAME[:text], anchor: :middle) +
    %(<circle cx="#{stick_x}" cy="#{stick_y}" r="30" fill="#{GAME[:panel]}"/><circle cx="#{stick_x}" cy="#{stick_y}" r="13" fill="#a9b3c7"/>) +
    %(<circle cx="#{use_x}" cy="#{stick_y - 8}" r="26" fill="#{GAME[:own]}"/>) +
    text_at("FiraSans-SemiBold", 12, "Use", left: use_x, baseline: stick_y - 4, fill: GAME[:background], anchor: :middle) +
    %(<rect x="#{use_x - 40}" y="#{stick_y + 26}" width="80" height="16" rx="8" fill="#{GAME[:panel]}"/>) +
    text_at("FiraSans-Regular", 7.5, "Tap to steer by tilting", left: use_x, baseline: stick_y + 37, fill: GAME[:text], anchor: :middle)
end

def hero(palette)
  host, host_left, host_top, tile = phone(palette, 776, 34, 196, 380, "Room GTLZ  ·  host", "lit lit-host")
  guest, guest_left, guest_top, = phone(palette, 1040, 70, 196, 344, "Room GTLZ  ·  guest", "lit lit-guest")
  qr_svg, qr_size = qr_modules(0, 0, 3.2)
  qr_left = 776 + 98 - qr_size / 2
  center = ->(left, top, column, row) { [left + (column + 0.5) * tile, top + (row + 0.5) * tile] }
  host_own = center.call(host_left, host_top, 2, 6)
  host_other = center.call(host_left, host_top, 9, 7)
  guest_own = center.call(guest_left, guest_top, 9, 7)
  guest_other = center.call(guest_left, guest_top, 2, 6)
  <<~SVG
    #{svg_open(1280, 440, "Amber Game Kit", "A host phone shows the sample game's room and an Invite panel with a QR code; a second phone scans it, joins the same room, and both walkers appear in both rooms as the lamp switch turns the floor on.")}
    <style>
      .walk-a { animation: walk-a 3.2s ease-in-out .3s both; }
      .walk-b { animation: walk-b 3s ease-in-out 3.4s both; }
      .invite { opacity: 0; animation: show .5s ease-out 1.1s forwards, hide .5s ease-in 3.6s forwards; }
      .scan { stroke-dasharray: 8 7; stroke-dashoffset: 300; opacity: 0; animation: scan 1.2s ease-out 1.8s forwards, hide .4s ease-in 3.6s forwards; }
      .guest { opacity: 0; animation: show .6s ease-out 2.7s forwards; }
      .join { opacity: 0; animation: show .4s ease-out 3.1s forwards; }
      .lit { opacity: 0; animation: show .5s ease-out 4.4s forwards; }
      @keyframes walk-a { from { transform: translate(0, 0); } 60% { transform: translate(#{(tile * 3).round(1)}px, -#{(tile * 2).round(1)}px); } to { transform: translate(#{(tile * 3).round(1)}px, -#{(tile * 1).round(1)}px); } }
      @keyframes walk-b { from { transform: translate(0, 0); } to { transform: translate(-#{(tile * 2).round(1)}px, -#{(tile * 2).round(1)}px); } }
      @keyframes show { to { opacity: 1; } }
      @keyframes hide { to { opacity: 0; } }
      @keyframes scan { 15% { opacity: 1; } to { opacity: 1; stroke-dashoffset: 0; } }
      @media (prefers-reduced-motion: reduce) {
        .walk-a, .walk-b, .invite, .scan, .guest, .join, .lit { animation: none; }
        .guest, .join, .lit { opacity: 1; }
        .invite, .scan { opacity: 0; }
      }
    </style>
    <rect width="1280" height="440" fill="#{palette[:ground]}"/>
    #{text_at("Michroma-Regular", 18, "AMBER GAME KIT", left: 64, baseline: 92, fill: palette[:accent], tracking: 0.12)}
    #{text_at("FiraSans-SemiBold", 42, "Co-op browser games in Crystal.", left: 64, baseline: 166, fill: palette[:text])}
    #{text_at("FiraSans-Regular", 22, "Invite a friend by QR. Saves stay on the player's phone.", left: 64, baseline: 218, fill: palette[:muted])}
    #{text_at("FiraSans-Regular", 22, "Shared rules in WebAssembly, an Amber V2 relay, and a", left: 64, baseline: 250, fill: palette[:muted])}
    #{text_at("FiraSans-Regular", 22, "performance budget your CI checks on every change.", left: 64, baseline: 282, fill: palette[:muted])}
    <rect x="64" y="322" width="176" height="44" rx="22" fill="#{palette[:accent]}"/>
    #{text_at("FiraSans-SemiBold", 18, "Quick start", left: 152, baseline: 350, fill: palette[:ground], anchor: :middle)}
    #{text_at("FiraMono-Regular", 14, "MIT  ·  crystal-alpha 1.22.3  ·  Amber V2", left: 260, baseline: 349, fill: palette[:muted])}
    #{host}
    #{walker(host_own[0], host_own[1], tile * 0.36, GAME[:own], "walk-a")}
    <g class="join">#{walker(host_other[0], host_other[1], tile * 0.36, GAME[:other], "walk-b")}</g>
    <g class="invite">
      <rect x="785" y="#{34 + 44 + 9 + 6}" width="178" height="#{(qr_size + 70).round(1)}" rx="10" fill="#{GAME[:panel]}"/>
      #{text_at("FiraSans-Regular", 11, "Room code", left: 874, baseline: 34 + 44 + 9 + 26, fill: "#a9b3c7", anchor: :middle)}
      #{text_at("FiraSans-SemiBold", 22, "GTLZ", left: 874, baseline: 34 + 44 + 9 + 52, fill: GAME[:text], anchor: :middle, tracking: 0.12)}
      <g transform="translate(#{qr_left.round(2)} #{34 + 44 + 9 + 60})">#{qr_svg}</g>
    </g>
    <path class="scan" d="M968 170 C 1005 120, 1035 128, 1062 160" fill="none" stroke="#{palette[:accent]}" stroke-width="2.5"/>
    <g class="guest">
      #{guest}
      #{walker(guest_other[0], guest_other[1], tile * 0.36, GAME[:other], "walk-a")}
      #{walker(guest_own[0], guest_own[1], tile * 0.36, GAME[:own], "walk-b")}
    </g>
    #{text_at("FiraMono-Regular", 13, "host", left: 874, baseline: 432, fill: palette[:muted], anchor: :middle)}
    #{text_at("FiraMono-Regular", 13, "guest, joined by QR", left: 1138, baseline: 432, fill: palette[:muted], anchor: :middle)}
    </svg>
  SVG
end

FEATURES = [
  [:qr, "Invite by link and QR", "A four-letter room code, the share sheet, and a QR code drawn on the phone."],
  [:save, "Saves on the player's device", "IndexedDB, party copies and save files. The relay keeps nothing."],
  [:input, "One input layer", "Keyboard, touch, thumb stick, gamepad and tilt, merged every frame."],
  [:physics, "Movement and physics", "Shared Crystal rules, compiled to WebAssembly by crystal-alpha."],
  [:relay, "An Amber V2 relay", "Rooms, seats, host handoff, direct links, TURN and visitor limits."],
  [:budget, "A budget checked in CI", "Frame time, input response, memory, first load and resume."],
].freeze

def icon(kind, icon_left, icon_top, palette)
  stroke = %(fill="none" stroke="#{palette[:accent]}" stroke-width="2.5" stroke-linecap="round" stroke-linejoin="round")
  case kind
  when :qr
    %(<g #{stroke}><rect x="#{icon_left}" y="#{icon_top}" width="16" height="16" rx="2"/><rect x="#{icon_left + 24}" y="#{icon_top}" width="16" height="16" rx="2"/><rect x="#{icon_left}" y="#{icon_top + 24}" width="16" height="16" rx="2"/></g>) +
      %(<g fill="#{palette[:accent]}"><rect x="#{icon_left + 5}" y="#{icon_top + 5}" width="6" height="6"/><rect x="#{icon_left + 29}" y="#{icon_top + 5}" width="6" height="6"/><rect x="#{icon_left + 5}" y="#{icon_top + 29}" width="6" height="6"/><rect x="#{icon_left + 25}" y="#{icon_top + 25}" width="6" height="6"/><rect x="#{icon_left + 34}" y="#{icon_top + 34}" width="6" height="6"/><rect x="#{icon_left + 34}" y="#{icon_top + 24}" width="6" height="6"/></g>)
  when :save
    %(<g #{stroke}><rect x="#{icon_left + 8}" y="#{icon_top - 2}" width="24" height="44" rx="5"/><path d="M#{icon_left + 14} #{icon_top + 18} l6 6 l6 -6 M#{icon_left + 20} #{icon_top + 8} v16"/><path d="M#{icon_left + 15} #{icon_top + 34} h10"/></g>)
  when :input
    %(<g #{stroke}><rect x="#{icon_left}" y="#{icon_top + 8}" width="40" height="24" rx="12"/><path d="M#{icon_left + 10} #{icon_top + 20} h8 M#{icon_left + 14} #{icon_top + 16} v8"/><circle cx="#{icon_left + 28}" cy="#{icon_top + 17}" r="1.5"/><circle cx="#{icon_left + 32}" cy="#{icon_top + 23}" r="1.5"/></g>)
  when :physics
    %(<g #{stroke}><circle cx="#{icon_left + 12}" cy="#{icon_top + 26}" r="10"/><circle cx="#{icon_left + 31}" cy="#{icon_top + 12}" r="8"/><path d="M#{icon_left + 2} #{icon_top + 6} l6 6 M#{icon_left + 20} #{icon_top + 36} h18"/></g>)
  when :relay
    %(<g #{stroke}><rect x="#{icon_left + 14}" y="#{icon_top + 12}" width="12" height="16" rx="2"/><rect x="#{icon_left - 2}" y="#{icon_top}" width="10" height="16" rx="2"/><rect x="#{icon_left + 32}" y="#{icon_top + 24}" width="10" height="16" rx="2"/><path d="M#{icon_left + 8} #{icon_top + 10} L#{icon_left + 14} #{icon_top + 16} M#{icon_left + 26} #{icon_top + 24} L#{icon_left + 32} #{icon_top + 30}"/></g>)
  when :budget
    %(<g #{stroke}><path d="M#{icon_left} #{icon_top + 34} A20 20 0 0 1 #{icon_left + 40} #{icon_top + 34}"/><path d="M#{icon_left + 20} #{icon_top + 34} L#{icon_left + 30} #{icon_top + 18}"/><circle cx="#{icon_left + 20}" cy="#{icon_top + 34}" r="2"/></g>)
  end
end

def features(palette)
  tiles = FEATURES.each_with_index.map do |(kind, title, line), index|
    column = index % 3
    row = index / 3
    left = 16 + column * 416
    top = 16 + row * 148
    %(<g class="tile" style="animation-delay:#{(index * 0.15).round(2)}s">) +
      %(<rect x="#{left}" y="#{top}" width="400" height="132" rx="14" fill="#{palette[:panel]}" stroke="#{palette[:grid]}"/>) +
      icon(kind, left + 24, top + 28, palette) +
      text_at("FiraSans-SemiBold", 21, title, left: left + 88, baseline: top + 46, fill: palette[:text]) +
      wrapped("FiraSans-Regular", 16, line, left: left + 88, baseline: top + 76, fill: palette[:muted], max_width: 290, step: 22) +
      "</g>"
  end.join
  <<~SVG
    #{svg_open(1280, 312, "What the kit gives a game", FEATURES.map { |_, title, line| "#{title}: #{line}" }.join(" "))}
    <style>
      .tile { opacity: 0; animation: rise .5s ease-out forwards; }
      @keyframes rise { from { opacity: 0; transform: translateY(8px); } to { opacity: 1; transform: none; } }
      @media (prefers-reduced-motion: reduce) { .tile { animation: none; opacity: 1; } }
    </style>
    #{tiles}
    </svg>
  SVG
end

# The sample game's 3-minute playtest on the reference runner (m4-mini-02), and its budget.
BUDGET_ROWS = [
  ["Frame work, p95", 0.1, 16.7, "0.1 ms", "16.7 ms"],
  ["Input to response, p95", 21.5, 100.0, "21.5 ms", "100 ms"],
  ["First load", 1_513_405, 2_097_152, "1.44 MiB", "2 MiB"],
  ["WebAssembly memory, peak", 13_172_736, 33_554_432, "12.6 MiB", "32 MiB"],
  ["Resume after a reload", 1090.8, 3000.0, "1.09 s", "3 s"],
].freeze

def budget(palette)
  rows = BUDGET_ROWS.each_with_index.map do |(label, value, limit, value_text, limit_text), index|
    top = 40 + index * 56
    fill_width = [(value.to_f / limit * 640).round(1), 4].max
    text_at("FiraSans-Regular", 18, label, left: 32, baseline: top + 20, fill: palette[:text]) +
      %(<rect x="300" y="#{top + 4}" width="640" height="22" rx="11" fill="#{palette[:track]}"/>) +
      %(<rect class="fill" style="animation-delay:#{(index * 0.2).round(1)}s" x="300" y="#{top + 4}" width="#{fill_width}" height="22" rx="11" fill="#{palette[:good]}"/>) +
      text_at("FiraMono-Regular", 16, value_text, left: 964, baseline: top + 21, fill: palette[:text]) +
      text_at("FiraMono-Regular", 16, "of #{limit_text}", left: 1068, baseline: top + 21, fill: palette[:muted])
  end.join
  <<~SVG
    #{svg_open(1240, 330, "The sample game against its budget", BUDGET_ROWS.map { |label, _, _, value_text, limit_text| "#{label}: #{value_text} of #{limit_text}" }.join("; ") + ". Measured on the reference phone profile, 3-minute playtest, on the reference runner.")}
    <style>
      .fill { transform-box: fill-box; transform-origin: left center; animation: grow 1s ease-out both; }
      @keyframes grow { from { transform: scaleX(0); } to { transform: scaleX(1); } }
      @media (prefers-reduced-motion: reduce) { .fill { animation: none; } }
    </style>
    #{text_at("FiraMono-Regular", 14, "SAMPLE GAME  ·  REFERENCE PHONE  ·  3-MINUTE PLAYTEST", left: 32, baseline: 20, fill: palette[:accent], tracking: 0.06)}
    #{rows}
    #{text_at("FiraSans-Regular", 15, "The bar is the budget; the green part is what the sample game used. A miss fails the check and names the measure.", left: 32, baseline: 318, fill: palette[:muted])}
    </svg>
  SVG
end

BADGES = [["crystal-alpha", "1.22.3"], ["target", "wasm32-wasi"], ["relay", "Amber V2"], ["license", "MIT"], ["CI", "budget + 60-min soak"]].freeze

def badges(palette)
  plate_left = 0
  plates = BADGES.map do |key, value|
    key_width = shape("FiraMono-Regular", 13, key).first + 20
    value_width = shape("FiraMono-Regular", 13, value).first + 20
    plate = %(<rect x="#{plate_left.round(1)}" y="0" width="#{(key_width + value_width).round(1)}" height="28" rx="6" fill="#{palette[:panel]}" stroke="#{palette[:grid]}"/>) +
            %(<rect x="#{(plate_left + key_width).round(1)}" y="0" width="#{value_width.round(1)}" height="28" rx="6" fill="#{palette[:accent]}"/>) +
            text_at("FiraMono-Regular", 13, key, left: plate_left + 10, baseline: 19, fill: palette[:muted]) +
            text_at("FiraMono-Regular", 13, value, left: plate_left + key_width + 10, baseline: 19, fill: palette[:ground])
    plate_left += key_width + value_width + 10
    plate
  end.join
  %(#{svg_open(plate_left.ceil, 28, "Badges", BADGES.map { |key, value| "#{key}: #{value}" }.join(", "))}#{plates}</svg>\n)
end

def social(palette)
  host, host_left, host_top, tile = phone(palette, 760, 110, 210, 410, "Room GTLZ  ·  host", "lit")
  guest, guest_left, guest_top, = phone(palette, 1010, 150, 210, 370, "Room GTLZ  ·  guest", "lit")
  center = ->(left, top, column, row) { [left + (column + 0.5) * tile, top + (row + 0.5) * tile] }
  walkers = [[host_left, host_top, 5, 4, GAME[:own]], [host_left, host_top, 6, 5, GAME[:other]],
             [guest_left, guest_top, 5, 4, GAME[:other]], [guest_left, guest_top, 6, 5, GAME[:own]]].map do |left, top, column, row, color|
    point = center.call(left, top, column, row)
    walker(point[0], point[1], tile * 0.36, color, "w")
  end.join
  <<~SVG
    #{svg_open(1280, 640, "Amber Game Kit", "Two phones in the same co-op room of the sample game, beside the kit's name and what it does.")}
    <rect width="1280" height="640" fill="#{palette[:ground]}"/>
    #{text_at("Michroma-Regular", 26, "AMBER GAME KIT", left: 72, baseline: 170, fill: palette[:accent], tracking: 0.12)}
    #{text_at("FiraSans-SemiBold", 60, "Co-op browser games", left: 72, baseline: 262, fill: palette[:text])}
    #{text_at("FiraSans-SemiBold", 60, "in Crystal.", left: 72, baseline: 332, fill: palette[:text])}
    #{text_at("FiraSans-Regular", 26, "Invite by QR. Saves on the phone.", left: 72, baseline: 404, fill: palette[:muted])}
    #{text_at("FiraSans-Regular", 26, "Rules in WebAssembly. Amber V2 relay.", left: 72, baseline: 442, fill: palette[:muted])}
    #{text_at("FiraMono-Regular", 18, "github.com/amberframework/amber_game_kit", left: 72, baseline: 540, fill: palette[:accent])}
    #{host}#{guest}#{walkers}
    </svg>
  SVG
end

PALETTES.each do |name, palette|
  File.write(File.join(ASSETS, "hero-#{name}.svg"), hero(palette))
  File.write(File.join(ASSETS, "features-#{name}.svg"), features(palette))
  File.write(File.join(ASSETS, "budget-#{name}.svg"), budget(palette))
  File.write(File.join(ASSETS, "badges-#{name}.svg"), badges(palette))
end
File.write(File.join(__dir__, "social.svg"), social(PALETTES["dark"]))
puts "wrote #{Dir[File.join(ASSETS, "*.svg")].size} README images and source/social.svg"
