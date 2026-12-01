-- Log_Export.lua
-- Companion to MidiLog.jsfx's "Export" button. JSFX can't write an
-- arbitrary file to disk on its own (file_open() is read-only, and
-- file_var/file_mem/file_string only work inside @serialize against
-- the plugin's own state blob), and it has no way to invoke a
-- ReaScript action either -- there's no call from JSFX into REAPER's
-- own API at all. The actual bridge is gmem[]: MidiLog.jsfx declares
-- options:gmem=MidiLogExport and writes its exported text there
-- byte-by-byte (gmem[0] = generation counter, bumped on every export;
-- gmem[1] = length; gmem[2..length+1] = each character's byte value).
--
-- Since the JSFX side can't call back into this script either, this
-- runs as a background watcher instead of a one-shot: launch it once
-- (Actions list, or a toolbar button) and leave it running -- every
-- click of "Export" in the Log window is picked up automatically from
-- then on and written out as a new .txt file, no need to re-run this
-- script each time. It stays running until you stop it from the
-- Actions list (or close the REAPER project/session).

reaper.gmem_attach("MidiLogExport")

local last_gen = -1

local function read_export_text(len)
  local chars = {}
  for i = 1, len do
    chars[i] = string.char(math.floor(reaper.gmem_read(i + 1)) & 0xFF)
  end
  return table.concat(chars)
end

-- ======================================================================
-- ASCII diagrams, added 8 Aug 2026 ("an oscilloscope for MIDI data").
-- Everything below reads the plain tab-separated text MidiLog.jsfx
-- already writes (Seq/TimePos/Elapsed/Bus/Chan/Type/Ident/Value, plus a
-- "Duration: X.XXX seconds" line -- see MidiLog.jsfx's export_log()) and
-- appends character-grid plots to the same .txt file. Lives here, not in
-- the JSFX, because scanning a buffer for whatever data types happen to
-- be present and assembling variable-length strings is a poor fit for
-- EEL2 compared to Lua's tables and string library.
--
-- Grouping rule for CC/pitch-bend/pressure, agreed with tjingboem: split
-- by MIDI channel always, and by identity within a channel where one
-- exists (a CC number). This isn't just tidiness -- MPE deliberately
-- spreads one gesture across several channels at once (see MidiCloud's
-- own broadcast design), so merging channels together would smear
-- multiple independent streams into one misleading trace. Splitting
-- means more diagrams (tjingboem: "we may well end up with 20... but
-- this is an analyzing tool, so why not"), not fewer, wrong ones.
--
-- Notes are handled differently, revised 8 Aug 2026: all channels
-- *merged* into one keyboard/piano-roll diagram instead of one bar graph
-- per channel, specifically so the shape of what's actually in
-- MidiCloud's captured buffer is visible as one pattern, the way it
-- would look on a real keyboard -- fragmenting it into separate
-- per-channel diagrams was hiding exactly the cross-channel pattern
-- tjingboem needs to see to check whether notes are firing correctly.
-- Each channel still stays distinguishable within the merged view via a
-- digit fill character (see channel_digit_glyphs() below) instead of a
-- plain block, chosen over real ANSI color/bold specifically because
-- this file has to render correctly in any plain-text editor, on any
-- platform, with no escape-code dependency (see that function's own
-- comment for the three earlier attempts this replaced and why).
-- ======================================================================

-- Diagram width, made adaptive 29 Aug 2026. It was a flat 100 columns --
-- bounded on purpose, so a long recording could never produce an
-- unreadably wide file. The bound held, but on any dense capture it put
-- several notes into a single column, and the keyboard diagram has no
-- way to show that: bars are drawn in onset order straight into a shared
-- row, and "[" goes down at the onset column unconditionally, so each
-- new note's opening bracket lands on the previous note's channel digit.
-- A busy row collapsed into a run of "[" with only the occasional digit
-- surviving in a gap. (Measured on a 232-note, 6.8 s capture: 110 writes
-- into already-drawn cells on one pitch row, 45 brackets left against 19
-- digits.) See "When the row fills up with [" in CLAUDE.md.
--
-- Widening the grid is the direct fix -- give a note enough columns and
-- its own brackets and digits have somewhere to live -- so the width is
-- now chosen per export from the capture's own duration, targeting
-- DIAGRAM_TARGET_MS per column. Rounded to a multiple of 10 to keep the
-- time ruler's every-10-columns marks evenly spaced, and still clamped
-- at both ends: the upper bound is what keeps tjingboem's original
-- "never unreadably wide" guarantee.
--
-- 25 ms/column was chosen against that same capture, where the median
-- gap between successive onsets on one pitch was 85 ms and the median
-- note lasted 149 ms -- roughly 6 columns of note against 3 of gap,
-- which reads cleanly as "[nnnn] [nnnn]". A capture long enough to hit
-- DIAGRAM_MAX_WIDTH goes back to degrading the same way; that is what
-- Clear is for.
local DIAGRAM_MIN_WIDTH = 100
local DIAGRAM_MAX_WIDTH = 400
local DIAGRAM_TARGET_MS = 25

-- Widening the grid fixed the collisions and immediately created the
-- opposite problem: at 270 columns a diagram line is 275 characters, so
-- it soft-wraps in any normal editor window. That is worse than the
-- collisions were. Every pitch row is the same length, so they all wrap
-- at the same point and the halves interleave -- row B1's tail printing
-- between row A#1's head and tail -- which destroys the vertical
-- alignment the whole diagram exists for.
--
-- So the timeline is cut into panels of at most PANEL_WIDTH columns,
-- stacked down the page like systems on a musical score, each one a
-- complete keyboard followed by the value lanes for that same span of
-- time (tjingboem's design, 29 Aug 2026). Resolution and window width
-- stop competing: pick ms-per-column for legibility, and let the number
-- of panels absorb the length. 100 columns matches the width that read
-- comfortably before any of this, and keeps a line inside 105
-- characters.
--
-- Raised to 200 on 29 Aug 2026 (tjingboem). Note this is a *maximum*,
-- not the width panels actually get: panel_bounds() divides the grid
-- into equal panels no wider than this, so a 270-column grid becomes
-- two panels of 135 (a 140-character line), not one of 200 plus a stub.
local PANEL_WIDTH = 200
local DIAGRAM_WIDTH = DIAGRAM_MIN_WIDTH -- set per export in build_diagrams()

local function choose_diagram_width(duration)
  local w = math.floor((duration * 1000 / DIAGRAM_TARGET_MS) / 10 + 0.5) * 10
  if w < DIAGRAM_MIN_WIDTH then w = DIAGRAM_MIN_WIDTH end
  if w > DIAGRAM_MAX_WIDTH then w = DIAGRAM_MAX_WIDTH end
  return w
end

-- Every diagram's grid starts after this same left margin (matches the
-- keyboard diagram's own "%-4s " note-name label width), added 8 Aug
-- 2026 so every diagram's column 1 -- elapsed = 0.0 -- lines up
-- vertically across the whole file, letting every data stream's start
-- point be read at a glance instead of diagram by diagram.
local LABEL_MARGIN = string.rep(" ", 5)

-- Dropped to plain ASCII throughout, 8 Aug 2026 -- three rounds of
-- non-ASCII glyphs (circled digits, shape markers, then Mathematical
-- Bold digits, plus a UTF-8 BOM) all mojibake'd in whatever text editor
-- tjingboem actually opens these exports in ("ï»¿" for the BOM itself,
-- "Â·" for the middle dot, "ð" for the start of a bold-digit glyph --
-- all textbook "UTF-8 read as Latin-1" signatures). That editor doesn't
-- do encoding auto-detection at all, so no Unicode choice can be made
-- safe from here -- only bytes 0-127 are guaranteed to look the same
-- under every encoding there is. Channel identity in the keyboard
-- diagram is back to a plain digit (no more "bold").

-- Shades black-key rows in the keyboard diagram, the same way a real DAW
-- piano roll shades them, so the vertical axis reads like a keyboard at
-- a glance even before any notes are drawn on top of it. Changed from
-- "." to "-" 8 Aug 2026 (tjingboem's request): a repeated "." read as
-- busy (each dot a distinct small mark), and a plain "_" sat too low
-- (baseline) to read as a calm shelf line -- "-" gives the same
-- continuous-line effect while sitting at roughly the row's middle in
-- most monospace fonts.
local BLACK_KEY_BG = "-"

-- Value diagrams became an 8-row area chart, 8 Aug 2026, replacing the
-- single-row density-coded sparkline above: normalizing against the
-- fixed theoretical MIDI range (0..127, or -8192..8191 for pitch bend)
-- made a real sweep -- checked against an actual capture that moved
-- between -81 and -194, real pitch-bend motion -- render completely flat,
-- since that's a tiny sliver of the full range. Auto-scaling each group
-- to its own actual min/max (see collect_value_groups below) instead
-- fixes that, matching how the keyboard diagram already scales itself to
-- the pitch range actually captured rather than the full 0-127 note
-- range. tjingboem's own framing: "the real numbers show the exact
-- numbers, the diagrams show evolution" -- so the auto-scaled range
-- itself still isn't shown in the label (see build_value_chart), same
-- as before.
local AREA_ROWS = 8

-- Two-level fill, added 8 Aug 2026 (tjingboem's request): a plain
-- single-character fill only has AREA_ROWS (8) real steps of resolution,
-- so a fast, fine movement smaller than one row's worth of the
-- auto-scaled range rounds away to nothing -- invisible, same failure
-- mode a coarse quantizer always has. AREA_FILL_HALF marks a row that's
-- only half-reached (worth half of AREA_FILL_FULL), doubling the real
-- resolution to 16 steps without adding any more rows -- confirmed this
-- actually recovers a fine excursion that the single-level version
-- genuinely lost, via a prototype tjingboem reviewed before this was
-- built for real. tjingboem's own framing: "It is not intended for the
-- pleasure of the eye only" -- this is a real precision increase, not a
-- decoration.
local AREA_FILL_FULL = ":"
local AREA_FILL_HALF = "."

-- Plottable numeric-value message types. Note On/Off/On(Off) are handled
-- separately (bar graph, not a value trace); Prog Change and SysEx are
-- skipped -- neither is a plottable numeric stream over time. Used only
-- as a membership check now -- each group's own actual min/max (not a
-- fixed range) drives the area chart's vertical scale.
local VALUE_TYPES = {
  ["CC"] = true,
  ["Chan Press"] = true,
  ["Poly After"] = true,
  ["Pitch Wheel"] = true,
}

local NOTE_TYPES = {
  ["Note On"] = true,
  ["Note On (Off)"] = true, -- MidiLog.jsfx's own label for a Note On with velocity 0 (a de facto Note Off)
  ["Note Off"] = true,
}

-- Splits the exported text into rows and pulls out the Duration line.
-- Skips the column header and any SysEx row (different field layout --
-- a hex byte dump, not Seq/TimePos/.../Value -- so it naturally falls
-- short of the 8-field count checked below and gets dropped).
local function parse_export(text)
  local rows = {}
  local duration = nil
  for line in text:gmatch("[^\n]+") do
    local d = line:match("^Duration:%s*([%-%d%.]+)")
    if d then
      duration = tonumber(d)
    elseif line:sub(1, 4) ~= "Seq\t" then
      local fields = {}
      for f in (line .. "\t"):gmatch("(.-)\t") do
        fields[#fields + 1] = f
      end
      if #fields >= 8 then
        rows[#rows + 1] = {
          seq = tonumber(fields[1]),
          timepos = tonumber(fields[2]),
          elapsed = tonumber(fields[3]),
          bus = fields[4],
          chan = fields[5],
          mtype = fields[6],
          ident = fields[7],
          value = fields[8],
        }
      end
    end
  end
  return rows, duration
end

-- Value streams only now (notes are handled separately below) -- grouped
-- by type+identity+channel so e.g. CC74 on channel 9 and CC74 on channel
-- 10 never collapse into one misleading trace.
local function collect_value_groups(rows)
  local value_groups = {}
  local group_order = {}

  for _, r in ipairs(rows) do
    if not NOTE_TYPES[r.mtype] then
      if VALUE_TYPES[r.mtype] then
        local key = r.mtype .. "|" .. r.ident .. "|" .. r.chan
        if not value_groups[key] then
          -- Label trimmed 8 Aug 2026, tjingboem's request: CC's ident
          -- carries the CC name too ("74 Sound Brightness"), but only the
          -- number is needed to identify it -- the full name isn't
          -- dropped from the raw log rows above, just from this label.
          local label = r.mtype
          if r.mtype == "CC" then
            local cc_num = r.ident:match("^(%d+)")
            if cc_num then label = label .. " " .. cc_num end
          elseif r.ident ~= "" then
            label = label .. " " .. r.ident
          end
          -- Kept separately from the channel suffix so a group that never
          -- moves can be collapsed with its siblings into one line
          -- (29 Aug 2026) -- "CC 74 (Ch 1-8) = 64" instead of eight
          -- identical empty charts.
          local stem = label
          label = label .. " (Ch " .. r.chan .. ")"
          -- lo/hi start at the extremes and narrow to this group's own
          -- actual min/max as points come in (see the auto-scaling note
          -- near AREA_ROWS above) -- not a fixed MIDI range.
          value_groups[key] = { label = label, stem = stem, chan = r.chan,
                               lo = math.huge, hi = -math.huge, points = {} }
          group_order[#group_order + 1] = key
        end
        local v = tonumber(r.value)
        if v then
          local g = value_groups[key]
          table.insert(g.points, { elapsed = r.elapsed, value = v })
          if v < g.lo then g.lo = v end
          if v > g.hi then g.hi = v end
        end
      end
    end
  end

  return value_groups, group_order
end

-- Inverts MidiLog.jsfx's own note_name_text() convention exactly
-- (FIRST_C = -1, so MIDI note 0 = "C-1" -- confirmed by reading that
-- function directly, not assumed) back into a MIDI note number, so
-- rows can be laid out by real pitch instead of first-seen order.
local PITCH_CLASS = { C = 0, D = 2, E = 4, F = 5, G = 7, A = 9, B = 11 }

local function note_name_to_midi(name)
  local letter, sharp, octave_str = name:match("^([A-G])(#?)(%-?%d+)$")
  if not letter then return nil end
  local pc = PITCH_CLASS[letter]
  if sharp == "#" then pc = pc + 1 end
  return pc + (tonumber(octave_str) + 1) * 12
end

-- Forward direction of the same convention, for row labels.
local NOTE_LETTERS = {"C","C","D","D","E","F","F","G","G","A","A","B"}
local NOTE_SHARPS  = {false,true,false,true,false,false,true,false,true,false,true,false}

local function midi_to_note_name(midi)
  local pc = midi % 12
  local octave = math.floor(midi / 12) - 1
  local label = NOTE_LETTERS[pc + 1]
  if NOTE_SHARPS[pc + 1] then label = label .. "#" end
  return label .. octave
end

local function is_black_key(midi)
  return NOTE_SHARPS[(midi % 12) + 1]
end

-- Revised four times, 8 Aug 2026 -- see the ASCII-fallback note near
-- BLACK_KEY_BG above for why this ended up at plain digits: circled
-- digits (too small to read), shape markers (readable but needed a
-- legend), and Mathematical Bold digits (genuinely readable, but
-- mojibake'd in tjingboem's actual text editor) all didn't survive
-- contact with real use. The next version repeated a channel's raw
-- decimal digits across a bar (e.g. "1212..." for channel 12) -- but
-- tjingboem spotted a real ambiguity: two adjacent single-digit-channel
-- notes (channel 1 next to channel 3) render identically to one
-- two-digit-channel note (channel 13), no way to tell which from the
-- bar alone. Fixed with a reserved marker: channels 1-9 stay a plain
-- repeated digit; channels 10-16 repeat "/" + the ones digit (channel 13
-- -> "/3/3/3..."). "/" is never itself a valid channel digit, so it
-- can't collide with a same-digit single-channel neighbor -- and "."
-- was deliberately avoided for this marker at the time (tjingboem's own
-- catch) since "." was then BLACK_KEY_BG as well as AREA_FILL_HALF in
-- the value diagrams, and a channel-13 note sitting on a black key would
-- have had its own marker blend into the row's background. BLACK_KEY_BG
-- later moved to "-" (see that constant's own comment), so that specific
-- collision no longer applies to the keyboard diagram, but "/" was kept
-- rather than revisited -- no reason to reopen a settled choice. Known
-- remaining edge case, accepted as a tradeoff rather than solved: a very
-- short bar for a 10-16 channel can still truncate down to just "/" or
-- just the ones digit, which does look like a single-channel note in
-- that narrow case.
local function channel_digit_glyphs(chan_str)
  local n = tonumber(chan_str)
  if n and n >= 10 then
    return { "/", tostring(n - 10) }
  end
  return { chan_str }
end

-- Pairs every Note On in the whole export with the next Note Off/On(Off)
-- of the same pitch *on the same channel* -- a simple oldest-open-first
-- queue per (channel, pitch), adequate since real note pairing is
-- normally well-nested. A note still sounding at export time (no
-- matching off found) gets end_elapsed = nil, drawn out to the right
-- edge of the diagram by build_keyboard_rows below. Notes whose name
-- doesn't parse (shouldn't happen given MidiLog.jsfx's own fixed naming,
-- but checked rather than assumed) are silently skipped.
local function pair_notes_all(rows)
  local open = {}
  local bars = {}
  for _, r in ipairs(rows) do
    if NOTE_TYPES[r.mtype] then
      local key = r.chan .. "|" .. r.ident
      if r.mtype == "Note On" then
        local midi = note_name_to_midi(r.ident)
        if midi then
          -- vel is carried for the HTML view's tooltip; the ASCII
          -- diagrams have no room for it.
          local bar = { chan = r.chan, midi = midi, vel = r.value,
                        start_elapsed = r.elapsed, end_elapsed = nil }
          bars[#bars + 1] = bar
          open[key] = open[key] or {}
          table.insert(open[key], bar)
        end
      else
        local stack = open[key]
        if stack and #stack > 0 then
          local bar = table.remove(stack, 1)
          bar.end_elapsed = r.elapsed
        end
      end
    end
  end
  return bars
end

local function elapsed_to_col(elapsed, duration)
  local c = math.floor((elapsed / duration) * (DIAGRAM_WIDTH - 1)) + 1
  if c < 1 then c = 1 elseif c > DIAGRAM_WIDTH then c = DIAGRAM_WIDTH end
  return c
end

-- A row of time labels (seconds since the first note, matching every
-- other number in this export) spaced every 10 columns, shared by every
-- diagram so they all read against the same ruler.
-- Column bounds of each panel. Panels are made equal width rather than
-- "full ones then a short remainder", so every panel covers the same
-- span of time and they can be compared against each other by eye.
local function panel_bounds()
  local n = math.ceil(DIAGRAM_WIDTH / PANEL_WIDTH)
  if n < 1 then n = 1 end
  local per = math.ceil(DIAGRAM_WIDTH / n)
  local bounds, c = {}, 1
  while c <= DIAGRAM_WIDTH do
    local e = c + per - 1
    if e > DIAGRAM_WIDTH then e = DIAGRAM_WIDTH end
    bounds[#bounds + 1] = { c, e }
    c = e + 1
  end
  return bounds
end

local function col_to_time(c, duration)
  return (c - 1) / (DIAGRAM_WIDTH - 1) * duration
end

-- A row of time labels for one panel's column range. Times are absolute
-- (seconds since the first message), so panel 2 picks up reading where
-- panel 1 left off rather than restarting at zero.
local function build_time_ruler(duration, c0, c1)
  local w = c1 - c0 + 1
  local ruler = {}
  for i = 1, w do ruler[i] = " " end

  -- Aim for ~10 labels across the panel, rounded to a multiple of 10 so
  -- the marks sit on tidy column boundaries. Every 10 columns was right
  -- when the grid was a fixed 100 wide; at any other width it is noise.
  local step = math.floor(w / 100 + 0.5) * 10
  if step < 10 then step = 10 end

  local c = c0
  while c <= c1 do
    local label = string.format("%.1f", col_to_time(c, duration))
    for i = 1, #label do
      local idx = c - c0 + i
      if idx <= w then ruler[idx] = label:sub(i, i) end
    end
    c = c + step
  end
  return table.concat(ruler)
end

-- Fills `width` columns starting at `col_start` with a channel's own fill
-- pattern -- a repeated single digit for channels 1-9, or complete "/N"
-- units (left-aligned, no trailing fragment) for channels 10-16. Shared
-- between the bracket layer below and any bar too narrow to fit a
-- bracket at all, so the two callers can't drift out of sync on what
-- "the channel's own fill" actually looks like.
local function fill_channel_span(cells, col_start, width, glyphs)
  if width <= 0 then return end
  if #glyphs == 1 then
    for c = col_start, col_start + width - 1 do cells[c] = glyphs[1] end
  elseif width < #glyphs then
    -- Too narrow to show even one complete "/N" unit -- show just the
    -- marker, honestly incomplete, rather than a bare digit that could
    -- be misread as a different, single-digit channel.
    cells[col_start] = glyphs[1]
  else
    -- Fill only complete "/N" units, left-aligned from the note's own
    -- onset -- never end a bar on a bare fragment of the pattern
    -- (tjingboem, after seeing it in real output: "truncated trailing /
    -- is weird"). Any leftover column at the tail stays background, a
    -- cleaner signal than a dangling half-symbol would be.
    local complete_units = math.floor(width / #glyphs)
    local gi = 0
    for i = 1, complete_units * #glyphs do
      gi = gi % #glyphs + 1
      cells[col_start + i - 1] = glyphs[gi]
    end
  end
end

-- The keyboard/piano-roll diagram: one row per semitone from the highest
-- to the lowest pitch actually captured, *including* semitones with no
-- note at all -- a real keyboard has no gaps, and showing the true
-- chromatic spacing is what makes the buffer's actual pattern (or a
-- wrong note sitting where it shouldn't) visible at a glance, which was
-- the whole point of merging channels into one diagram instead of many.
-- Each note bar is filled with its own channel's bold digit(s), so
-- channel identity survives the merge without needing separate rows.
--
-- Bracket boundaries, added 8 Aug 2026 (tjingboem's design): "[" marks a
-- note's own onset and "]" its own release, reserved from the bar's own
-- width rather than drawn on top of it -- e.g. a 4-column note on
-- channel 8 is "[88]", not "8888". This is what actually answers "is
-- this one long note or several short ones back to back": two adjacent
-- short notes on the same pitch+channel now read as e.g. "[8][8]", with
-- each note's own bracket pair staying visible, instead of merging into
-- one indistinguishable run of digits -- which happened before even for
-- genuinely back-to-back (zero-gap, fully legato) notes, since there was
-- no rest for the old background-gap approach to render. A bar too
-- narrow for both brackets keeps only the one tjingboem judged more
-- useful to preserve (onset over release): 1 column shows just the
-- digit (no room for any bracket), 2 columns shows "[" + the digit (open
-- bracket kept, close bracket dropped), 3+ columns shows both brackets
-- with the channel's own fill pattern -- via fill_channel_span above --
-- in whatever's left between them.
local function build_keyboard_rows(bars, duration)
  if #bars == 0 then return nil end

  local min_midi, max_midi = math.huge, -math.huge
  for _, bar in ipairs(bars) do
    if bar.midi < min_midi then min_midi = bar.midi end
    if bar.midi > max_midi then max_midi = bar.midi end
  end
  if min_midi > max_midi then return nil end

  local row_cells = {}
  for midi = min_midi, max_midi do
    local bg = is_black_key(midi) and BLACK_KEY_BG or " "
    local cells = {}
    for c = 1, DIAGRAM_WIDTH do cells[c] = bg end
    row_cells[midi] = cells
  end

  for _, bar in ipairs(bars) do
    local start_c = elapsed_to_col(bar.start_elapsed, duration)
    local end_c = elapsed_to_col(bar.end_elapsed or duration, duration)
    if end_c < start_c then end_c = start_c end
    local glyphs = channel_digit_glyphs(bar.chan)
    local cells = row_cells[bar.midi]
    local width = end_c - start_c + 1

    if width == 1 then
      fill_channel_span(cells, start_c, 1, glyphs)
    elseif width == 2 then
      cells[start_c] = "["
      fill_channel_span(cells, start_c + 1, 1, glyphs)
    else
      cells[start_c] = "["
      cells[end_c] = "]"
      fill_channel_span(cells, start_c + 1, width - 2, glyphs)
    end
  end

  -- Returns full-width rows rather than finished text: the renderer
  -- slices them into panels, and it can only do that while the cells are
  -- still addressable by column. The "%-4s " note label is 5 characters,
  -- matching LABEL_MARGIN, so every row lines up with every value lane.
  local rows = {}
  for midi = max_midi, min_midi, -1 do
    rows[#rows + 1] = { name = midi_to_note_name(midi), cells = row_cells[midi] }
  end
  return rows
end

-- 8-row area chart, replacing the old single-row sparkline 8 Aug 2026
-- (see the note near AREA_ROWS above for why). Sample-and-hold: MIDI CC/
-- pitch-bend/pressure values are stateful (a receiver holds the last
-- value until a new one arrives), so each column's height reflects
-- whichever point was most recently in effect at that column's time, not
-- an interpolation between points. points[] is already time-ordered
-- (capture order), so a single forward-moving pointer does this in one
-- pass without rescanning per column. Filled from the bottom up to each
-- column's height, same shape convention as a typical area chart.
--
-- Resolution doubled to 16 real steps via AREA_FILL_HALF/FULL (see that
-- constant's own comment) -- heights[] is computed in half-row units
-- (0..AREA_ROWS*2) instead of whole rows, so a fine movement that would
-- round to the same whole row still shows up as a half-step.
local function build_value_chart(group, duration)
  local pts = group.points
  if #pts == 0 then return nil end
  local range = group.hi - group.lo
  if range == 0 then range = 1 end

  local heights = {}
  local pi = 1
  local current = pts[1].value
  for c = 1, DIAGRAM_WIDTH do
    local t_c = (c - 1) / (DIAGRAM_WIDTH - 1) * duration
    while pts[pi] and pts[pi].elapsed <= t_c do
      current = pts[pi].value
      pi = pi + 1
    end
    local norm = (current - group.lo) / range
    if norm < 0 then norm = 0 elseif norm > 1 then norm = 1 end
    heights[c] = math.floor(norm * AREA_ROWS * 2 + 0.5)
  end

  -- Label moved below the diagram, 8 Aug 2026 (tjingboem's request) --
  -- was sitting above the chart, pushing its "0.0" ruler mark out of
  -- alignment with every other diagram's. LABEL_MARGIN keeps the actual
  -- data flush with the keyboard diagram's own left margin instead.
  -- Plain label, no "-- ... --" border or range suffix, 8 Aug 2026
  -- (tjingboem's request).
  --
  -- Hi/lo values added at the right edge, 8 Aug 2026 (tjingboem's
  -- request, superseding the "diagrams show evolution, not numbers"
  -- framing this used to follow): with the vertical scale auto-fit to
  -- each group's own actual range, a reader has no way to tell what the
  -- top and bottom of the chart actually correspond to just by looking
  -- at it -- unlike the fixed 0-127 range this replaced, where the
  -- extremes were always implicit. group.hi labels the top row, group.lo
  -- the bottom, so the two numbers that matter most for reading the
  -- shape are right there without cross-referencing the raw log rows.
  local rows = {}
  for r = 1, AREA_ROWS do
    local row = {}
    local row_from_bottom = AREA_ROWS - r + 1
    local full_threshold = row_from_bottom * 2
    local half_threshold = full_threshold - 1
    for c = 1, DIAGRAM_WIDTH do
      row[c] = (heights[c] >= full_threshold) and AREA_FILL_FULL
        or (heights[c] >= half_threshold) and AREA_FILL_HALF
        or " "
    end
    rows[#rows + 1] = row
  end

  -- heights is carried alongside the rendered rows so render_panels can
  -- ask whether this stream actually moved inside a given panel without
  -- re-deriving it from the glyphs.
  return { label = group.label, hi = group.hi, lo = group.lo,
           rows = rows, heights = heights }
end

-- Assembles the panels. Each one is the presentation that worked before
-- any of this -- a keyboard diagram, its ruler, then one lane per moving
-- value stream, each with its own ruler and label -- covering one slice
-- of the timeline. The series then continues from where the previous
-- panel stopped (tjingboem, 29 Aug 2026: "the old presentation was
-- okay, just produce a series of these diagrams").
--
-- Keeping the value lanes inside their own panel, rather than gathering
-- them all at the end, is the point: a note in the keyboard diagram and
-- the expression that shaped it are then in the same column of the same
-- block, close enough to read together.
--
-- Every pitch row is drawn in every panel, including pitches silent in
-- that slice, for the same reason the diagram never skipped empty
-- semitones: the keyboard has to stay the same shape from panel to
-- panel or they cannot be compared by eye.
-- Did this stream actually move within one panel's columns? A stream
-- that is flat here contributes a straight line and nothing else, and
-- with a real MPE capture -- pitch bend, CC74 and pressure on every
-- channel -- drawing all of them in every panel would run to hundreds
-- of lines of mostly nothing. So a lane appears in a panel only where
-- something happened in it (29 Aug 2026). Globally-constant streams are
-- already handled separately, by build_constant_block.
local function chart_moves_in(ch, c0, c1)
  local first = ch.heights[c0]
  for c = c0 + 1, c1 do
    if ch.heights[c] ~= first then return true end
  end
  return false
end

local function render_panels(kb_rows, charts, duration)
  local bounds = panel_bounds()
  local blocks = {}

  for pi, b in ipairs(bounds) do
    local c0, c1 = b[1], b[2]
    local lines = {}

    if #bounds > 1 then
      lines[#lines + 1] = string.format("%s-- %.1f - %.1f s   (panel %d of %d) --",
        LABEL_MARGIN, col_to_time(c0, duration), col_to_time(c1, duration), pi, #bounds)
      lines[#lines + 1] = ""
    end

    if kb_rows then
      for _, r in ipairs(kb_rows) do
        lines[#lines + 1] = string.format("%-4s ", r.name) .. table.concat(r.cells, "", c0, c1)
      end
      lines[#lines + 1] = LABEL_MARGIN .. build_time_ruler(duration, c0, c1) .. "seconds"
    end

    for _, ch in ipairs(charts) do
      if chart_moves_in(ch, c0, c1) then
        lines[#lines + 1] = ""
        for ri, row in ipairs(ch.rows) do
          local line = LABEL_MARGIN .. table.concat(row, "", c0, c1)
          if ri == 1 then
            line = line .. "--" .. string.format("%d", ch.hi)
          elseif ri == #ch.rows then
            line = line .. "--" .. string.format("%d", ch.lo)
          end
          lines[#lines + 1] = line
        end
        lines[#lines + 1] = LABEL_MARGIN .. build_time_ruler(duration, c0, c1) .. "seconds"
        lines[#lines + 1] = ch.label
      end
    end

    blocks[#blocks + 1] = table.concat(lines, "\n")
  end

  return blocks
end

-- A value stream that never moved has nothing to plot: eight blank rows
-- and two identical hi/lo labels, repeated once per channel. A real
-- capture produced 24 of them in a row -- roughly 260 lines of nothing
-- between the reader and the one diagram that mattered. So a flat group
-- is reported as a single line instead of a chart, and flat groups that
-- share a stem and a value are collapsed across channels: "CC 74
-- (Ch 1-8) = 64" rather than eight separate lines. The information is
-- preserved -- that the stream was present, and what it sat at -- which
-- is why these are summarised rather than dropped. (29 Aug 2026)
local function collapse_channels(chans)
  table.sort(chans, function(a, b) return (tonumber(a) or 0) < (tonumber(b) or 0) end)
  local parts, i = {}, 1
  while i <= #chans do
    local j = i
    while j < #chans and (tonumber(chans[j + 1]) or 0) == (tonumber(chans[j]) or 0) + 1 do
      j = j + 1
    end
    if j > i + 1 then
      parts[#parts + 1] = chans[i] .. "-" .. chans[j]
    elseif j == i + 1 then
      parts[#parts + 1] = chans[i] .. ", " .. chans[j]
    else
      parts[#parts + 1] = chans[i]
    end
    i = j + 1
  end
  return table.concat(parts, ", ")
end

local function build_constant_block(flat)
  if #flat == 0 then return nil end

  local seen, order = {}, {}
  for _, g in ipairs(flat) do
    local key = (g.stem or g.label) .. "|" .. tostring(g.lo)
    if not seen[key] then
      seen[key] = { stem = g.stem or g.label, value = g.lo, chans = {} }
      order[#order + 1] = key
    end
    local c = seen[key].chans
    c[#c + 1] = g.chan
  end

  local lines = { LABEL_MARGIN .. "Constant through this capture, so not plotted:" }
  for _, key in ipairs(order) do
    local e = seen[key]
    lines[#lines + 1] = string.format("%s  %s (Ch %s) = %d",
      LABEL_MARGIN, e.stem, collapse_channels(e.chans), e.value)
  end
  return table.concat(lines, "\n")
end

-- A legend printed with the diagrams themselves, 29 Aug 2026
-- (tjingboem's request): the glyphs should be readable in the export
-- without going to the manual for them, since the export is what
-- actually gets read -- often somewhere the repo isn't. Only the lines
-- that apply to this particular export are printed; a legend naming
-- symbols that aren't on the page below it is noise. Indented by
-- LABEL_MARGIN like every diagram, so it sits in the same left column
-- as the data it describes. The grid line is worth printing now that
-- the width is adaptive: ms-per-column is exactly what tells a reader
-- how much to trust a dense row.
local function build_legend(bars, has_values, duration)
  local wide_chan = false
  for _, bar in ipairs(bars) do
    local n = tonumber(bar.chan)
    if n and n >= 10 then wide_chan = true end
  end

  local lines = {}
  local function add(s) lines[#lines + 1] = LABEL_MARGIN .. s end

  if #bars > 0 then
    add("Notes   [ note onset    ] note release    1-9 channel fill")
    if wide_chan then
      add("        /N channels 10-16 (/0 = ch 10, /3 = ch 13, /6 = ch 16)")
    end
    add("        [8] is one note, [8][8] two;  a 2-column note keeps only \"[8\",")
    add("        a 1-column note only \"8\".  \"-\" is a black-key row.")
  end

  if has_values then
    add("Values  : value reaches this row    . half-reaches it")
    add("        --N at top and bottom right is this diagram's own hi / lo")
  end

  add(string.format(
    "Grid    %d columns, %.1f ms each;  ruler = seconds since the first message",
    DIAGRAM_WIDTH, duration * 1000 / (DIAGRAM_WIDTH - 1)))

  local panels = #panel_bounds()
  if panels > 1 then
    add(string.format(
      "        the timeline runs across %d panels down the page, in order", panels))
  end

  return table.concat(lines, "\n")
end

-- Top-level entry point: scans the export text tjingboem is about to get
-- written to disk anyway, and returns the diagram block to append after
-- it. Returns "" (nothing appended) if there's no Duration line (an
-- export from before this feature existed, or something malformed) or
-- no rows at all -- an empty capture has nothing to plot.
-- ======================================================================
-- HTML + inline SVG view, 29 Aug 2026.
--
-- The ASCII diagrams above are bounded by the shape of a text file:
-- fixed-width cells, one glyph per column, panels to stop lines wrapping.
-- Every legibility problem this file has solved -- collisions, bracket
-- widths, "/N" units, the panel split -- exists only because of that.
-- A drawing has none of those limits, so this view is written alongside
-- (never instead of) the .txt: the text stays greppable and pasteable,
-- the page is for looking at.
--
-- Emitted as .html with the SVG inlined rather than a bare .svg on
-- purpose. On a normal Linux desktop image/svg+xml is associated with an
-- image viewer, not a browser -- it would render, but a viewer does not
-- run SVG's interactive layer, so tooltips and channel toggles would be
-- dead. text/html always opens a browser. It also stays one
-- self-contained file with no assets beside it.
--
-- Colour carries channel identity here, which is what the digit and "/N"
-- glyphs were straining to do in ASCII, and one SVG holds the roll and
-- every value lane stacked -- so they share an x axis structurally and
-- scroll together with no code to keep them in sync.

local HTML_PX_PER_SEC = 140   -- horizontal zoom; the page scrolls
local HTML_ROW_H      = 12    -- height of one semitone row
local HTML_RULER_H    = 22
local HTML_LANE_H     = 64    -- height of one value lane
local HTML_LANE_GAP   = 30    -- room for the lane's label above it
local HTML_NOTE_GAP   = 1.5   -- px given back by each note so neighbours separate
local HTML_GUTTER_W   = 52    -- fixed left column of row labels
local HTML_AUTO_OPEN  = false -- open the page when an export finishes

local CHAN_COLOUR = {
  "#1f77b4", "#ff7f0e", "#2ca02c", "#d62728", "#9467bd", "#8c564b",
  "#e377c2", "#17becf", "#bcbd22", "#7f7f7f", "#393b79", "#637939",
  "#8c6d31", "#843c39", "#7b4173", "#3182bd",
}

local function chan_colour(chan)
  local n = tonumber(chan) or 1
  return CHAN_COLOUR[((n - 1) % 16) + 1]
end

local function esc(str)
  return (tostring(str):gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;"))
end

local function build_html(bars, groups, duration)
  local min_midi, max_midi = math.huge, -math.huge
  for _, bar in ipairs(bars) do
    if bar.midi < min_midi then min_midi = bar.midi end
    if bar.midi > max_midi then max_midi = bar.midi end
  end
  if min_midi > max_midi then min_midi, max_midi = 60, 72 end

  local moving, flat = {}, {}
  for _, g in ipairs(groups) do
    if #g.points > 0 then
      if g.hi == g.lo then flat[#flat + 1] = g else moving[#moving + 1] = g end
    end
  end

  local roll_h = (max_midi - min_midi + 1) * HTML_ROW_H
  local total_h = HTML_RULER_H + roll_h
  for _ = 1, #moving do total_h = total_h + HTML_LANE_GAP + HTML_LANE_H end
  local width = math.floor(duration * HTML_PX_PER_SEC) + 2

  local function x_of(t) return t * HTML_PX_PER_SEC end
  local function y_of(midi) return HTML_RULER_H + (max_midi - midi) * HTML_ROW_H end

  local o = {}
  local function w(...) o[#o + 1] = table.concat({ ... }) end

  w('<!doctype html>\n<html lang="en"><head><meta charset="utf-8">')
  w('<title>MidiLog</title>\n<style>\n',
    'body{margin:0;font:13px/1.4 system-ui,sans-serif;background:#fbfbfc;color:#222}\n',
    'header{padding:10px 14px;border-bottom:1px solid #ddd;background:#fff}\n',
    'h1{margin:0 0 6px;font-size:15px;font-weight:600}\n',
    '.meta{color:#666;font-size:12px}\n',
    '#legend{display:flex;flex-wrap:wrap;gap:4px 10px;margin-top:8px}\n',
    '#legend label{display:flex;align-items:center;gap:4px;cursor:pointer;',
    'font-variant-numeric:tabular-nums}\n',
    '#legend .sw{width:11px;height:11px;border-radius:2px;display:inline-block}\n',
    '#pane{display:flex;align-items:flex-start}\n',
    '#gutter{flex:0 0 auto;background:#fff;border-right:1px solid #ddd}\n',
    '#track{overflow-x:auto;flex:1 1 auto}\n',
    'text{font:10px system-ui,sans-serif;fill:#555}\n',
    '.note .body{stroke:rgba(0,0,0,.3);stroke-width:.5}\n',
    '.note:hover .body{stroke:#000;stroke-width:1.2}\n',
    '.note{cursor:default}\n',
    'footer{padding:10px 14px;color:#666;border-top:1px solid #ddd;background:#fff}\n',
    'footer code{background:#f0f0f2;padding:1px 4px;border-radius:3px}\n')
  for c = 1, 16 do
    w('body.h', c, ' .c', c, '{display:none}\n')
  end
  w('</style></head><body>\n')

  w('<header><h1>MidiLog</h1><div class="meta">',
    string.format("%.3f s &middot; %d notes", duration, #bars),
    ' &middot; hover a note for its channel, velocity and timing',
    '</div><div id="legend">')
  local seen_chan = {}
  for _, bar in ipairs(bars) do seen_chan[tonumber(bar.chan) or 1] = true end
  for c = 1, 16 do
    if seen_chan[c] then
      w('<label><input type="checkbox" checked data-ch="', c, '">',
        '<span class="sw" style="background:', chan_colour(c), '"></span>Ch ', c, '</label>')
    end
  end
  w('</div></header>\n<div id="pane">')

  -- fixed label column: same height and row pitch as the track beside it
  w('<div id="gutter"><svg width="', HTML_GUTTER_W, '" height="', total_h, '">')
  for midi = min_midi, max_midi do
    local y = y_of(midi)
    if is_black_key(midi) then
      w('<rect x="0" y="', y, '" width="', HTML_GUTTER_W, '" height="', HTML_ROW_H,
        '" fill="#f2f2f4"/>')
    end
    w('<text x="', HTML_GUTTER_W - 5, '" y="', y + HTML_ROW_H - 3, '" text-anchor="end">',
      esc(midi_to_note_name(midi)), '</text>')
  end
  local lane_y = HTML_RULER_H + roll_h
  for _, g in ipairs(moving) do
    w('<text x="4" y="', lane_y + HTML_LANE_GAP - 8, '">', esc(g.label), '</text>')
    w('<text x="', HTML_GUTTER_W - 5, '" y="', lane_y + HTML_LANE_GAP + 9,
      '" text-anchor="end">', string.format("%d", g.hi), '</text>')
    w('<text x="', HTML_GUTTER_W - 5, '" y="', lane_y + HTML_LANE_GAP + HTML_LANE_H,
      '" text-anchor="end">', string.format("%d", g.lo), '</text>')
    lane_y = lane_y + HTML_LANE_GAP + HTML_LANE_H
  end
  w('</svg></div>')

  w('<div id="track"><svg width="', width, '" height="', total_h, '">')

  -- black-key row shading, matching the ASCII diagram's own convention
  for midi = min_midi, max_midi do
    if is_black_key(midi) then
      w('<rect x="0" y="', y_of(midi), '" width="', width, '" height="', HTML_ROW_H,
        '" fill="#f2f2f4"/>')
    end
  end

  -- one-second gridlines, labelled along the top
  local sec = 0
  while sec <= duration do
    local x = string.format("%.1f", x_of(sec))
    w('<line x1="', x, '" y1="', HTML_RULER_H - 6, '" x2="', x, '" y2="', total_h,
      '" stroke="#e2e2e6"/>')
    w('<text x="', string.format("%.1f", x_of(sec) + 3), '" y="', HTML_RULER_H - 8,
      '">', string.format("%.0fs", sec), '</text>')
    sec = sec + 1
  end

  -- Consecutive notes on one pitch and channel are the same colour, so
  -- with the bars simply butting together five notes read as one long
  -- one -- exactly what the "[" and "]" brackets exist to prevent in the
  -- ASCII diagram (tjingboem spotted it in the first real page, 29 Aug
  -- 2026). Two things fix it, and both are needed:
  --
  --   * a gap: each bar gives back a sliver of its width, so there is
  --     always background visible between one note and the next;
  --   * an onset marker: a darker tick down the left edge of every note,
  --     the direct equivalent of "[". The gap alone is ambiguous -- it
  --     could be a real rest -- whereas a tick states "a note begins
  --     here", and it stays true for a retrigger that overlaps its own
  --     predecessor, where there is no gap to see.
  --
  -- Black at low opacity rather than a darkened channel colour: it reads
  -- as an attack marker against all 16 hues without a second palette.
  for _, bar in ipairs(bars) do
    local x0 = x_of(bar.start_elapsed)
    local x1 = x_of(bar.end_elapsed or duration)
    local bw = x1 - x0 - HTML_NOTE_GAP
    if bw < 1.5 then bw = 1.5 end
    local tick = bw * 0.4
    if tick > 2 then tick = 2 elseif tick < 0.75 then tick = 0.75 end
    local ch = tonumber(bar.chan) or 1
    local y = y_of(bar.midi) + 1
    local h = HTML_ROW_H - 2

    w('<g class="note c', ch, '">',
      '<title>', esc(midi_to_note_name(bar.midi)), '  Ch ', ch,
      string.format("  vel %s  %.3f s", tostring(bar.vel or "?"), bar.start_elapsed),
      bar.end_elapsed and string.format("  (%.0f ms)",
        (bar.end_elapsed - bar.start_elapsed) * 1000) or "  (still sounding)",
      '</title>',
      '<rect class="body" x="', string.format("%.2f", x0),
      '" y="', y, '" width="', string.format("%.2f", bw),
      '" height="', h, '" rx="1.5" fill="', chan_colour(ch), '"/>',
      '<rect class="onset" x="', string.format("%.2f", x0),
      '" y="', y, '" width="', string.format("%.2f", tick),
      '" height="', h, '" fill="#000" opacity="0.5"/>',
      '</g>')
  end

  -- value lanes, stacked under the roll inside the same svg so they share
  -- the x axis by construction and scroll with it
  lane_y = HTML_RULER_H + roll_h
  for _, g in ipairs(moving) do
    local top = lane_y + HTML_LANE_GAP
    local range = g.hi - g.lo
    if range == 0 then range = 1 end
    w('<rect x="0" y="', top, '" width="', width, '" height="', HTML_LANE_H,
      '" fill="#fff" stroke="#e2e2e6"/>')
    local pts, prev_y = {}, nil
    for _, pt in ipairs(g.points) do
      local px = x_of(pt.elapsed)
      local py = top + HTML_LANE_H - ((pt.value - g.lo) / range) * HTML_LANE_H
      if prev_y then pts[#pts + 1] = string.format("%.2f,%.2f", px, prev_y) end
      pts[#pts + 1] = string.format("%.2f,%.2f", px, py)
      prev_y = py
    end
    if prev_y then pts[#pts + 1] = string.format("%.2f,%.2f", width, prev_y) end
    w('<polyline points="', table.concat(pts, " "),
      '" fill="none" stroke="#444" stroke-width="1.2"/>')
    lane_y = top + HTML_LANE_H
  end

  w('</svg></div></div>\n')

  if #flat > 0 then
    w('<footer>Constant through this capture, not plotted: ')
    local bits = {}
    for _, g in ipairs(flat) do
      bits[#bits + 1] = "<code>" .. esc(g.label) .. " = "
        .. string.format("%d", g.lo) .. "</code>"
    end
    w(table.concat(bits, ", "), '</footer>\n')
  end

  w('<script>\n',
    'document.querySelectorAll("#legend input").forEach(function(b){\n',
    '  b.addEventListener("change",function(){\n',
    '    document.body.classList.toggle("h"+b.dataset.ch,!b.checked);\n',
    '  });\n});\n</script>\n</body></html>\n')

  return table.concat(o)
end

-- Same parse as build_diagrams, rendered as a page instead. Kept as its
-- own entry point so the text export is unaffected if this ever fails.
local function build_html_view(text)
  local rows, duration = parse_export(text)
  if not duration or duration <= 0 or #rows == 0 then return nil end

  local value_groups, group_order = collect_value_groups(rows)
  local groups = {}
  for _, key in ipairs(group_order) do groups[#groups + 1] = value_groups[key] end

  local bars = pair_notes_all(rows)
  if #bars == 0 and #groups == 0 then return nil end

  return build_html(bars, groups, duration)
end

local function build_diagrams(text)
  local rows, duration = parse_export(text)
  if not duration or duration <= 0 or #rows == 0 then
    return ""
  end

  -- Set before anything is laid out: every builder below reads
  -- DIAGRAM_WIDTH as an upvalue, so they all share this one width and
  -- stay column-aligned with each other.
  DIAGRAM_WIDTH = choose_diagram_width(duration)

  local value_groups, group_order = collect_value_groups(rows)
  local note_bars = pair_notes_all(rows)

  -- Split before anything is drawn, so the legend below can describe
  -- what the file will actually contain rather than what it might.
  local moving, flat = {}, {}
  for _, key in ipairs(group_order) do
    local g = value_groups[key]
    if #g.points > 0 then
      if g.hi == g.lo then
        flat[#flat + 1] = g
      else
        moving[#moving + 1] = g
      end
    end
  end

  local charts = {}
  for _, g in ipairs(moving) do
    local chart = build_value_chart(g, duration)
    if chart then charts[#charts + 1] = chart end
  end

  local kb_rows = build_keyboard_rows(note_bars, duration)

  -- 3 blank lines of separation before the header, tjingboem's request --
  -- text (the raw log) already ends with its own trailing newline, so 3
  -- more newlines here is 3 full blank lines, not 4.
  local out = { string.rep("\n", 3) .. "--- Diagrams ---" }

  out[#out + 1] = build_legend(note_bars, #charts > 0, duration)

  for _, block in ipairs(render_panels(kb_rows, charts, duration)) do
    out[#out + 1] = block
  end

  local constant_block = build_constant_block(flat)
  if constant_block then out[#out + 1] = constant_block end

  return table.concat(out, "\n\n") .. "\n"
end

local function watch()
  local gen = math.floor(reaper.gmem_read(0))
  if gen ~= last_gen then
    last_gen = gen
    local len = math.floor(reaper.gmem_read(1))
    if len > 0 then
      local text = read_export_text(len)
      text = text .. build_diagrams(text)

      -- The exports go into the folder MidiLogExports INSIDE THE PROJECT'S FOLDER (1 Dec 2026, tjingboem: the project should hold
      -- everything it made, so it can be taken on a USB stick). A project that has no folder yet falls back to REAPER's resource folder.
      local proj = (reaper.GetProjectPath("") or ""):gsub("[/\\]+$", "")
      local dir = (proj ~= "" and proj or reaper.GetResourcePath()) .. "/MidiLogExports"
      reaper.RecursiveCreateDirectory(dir, 0)
      local fname = dir .. "/midilog_" .. os.date("%Y%m%d_%H%M%S") .. ".txt"

      local f = io.open(fname, "w")
      if f then
        -- No UTF-8 BOM (tried, then dropped, 8 Aug 2026): tjingboem's
        -- text editor doesn't honor it either -- the BOM bytes themselves
        -- mojibake'd into "ï»¿" right at the top of a real export. Every
        -- diagram glyph is plain ASCII now (see the note near
        -- BLACK_KEY_BG above), so there's nothing left in this file that needs a
        -- BOM's help, and adding one back would just reintroduce visible
        -- garbage for no benefit.
        f:write(text)
        f:close()

        -- The page is written beside the .txt, never instead of it, and
        -- a failure here must not cost the export that already
        -- succeeded -- hence pcall and the silent skip.
        local html_name = fname:gsub("%.txt$", ".html")
        local ok, html = pcall(build_html_view, text)
        if ok and html then
          local hf = io.open(html_name, "w")
          if hf then
            hf:write(html)
            hf:close()
            -- CF_ShellExecute comes from SWS. Checked rather than
            -- assumed, so a REAPER without it still exports normally.
            if HTML_AUTO_OPEN and reaper.CF_ShellExecute then
              reaper.CF_ShellExecute(html_name)
            end
          else
            html_name = nil
          end
        else
          html_name = nil
        end

        reaper.ShowMessageBox("Exported to:\n" .. fname
          .. (html_name and ("\n" .. html_name) or ""), "MIDI Log Export", 0)
      else
        reaper.ShowMessageBox("Could not write file:\n" .. fname, "MIDI Log Export", 0)
      end
    end
  end
  reaper.defer(watch)
end

watch()
