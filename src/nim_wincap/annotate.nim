## Non-occluding visual annotations drawn directly on BGRA buffers (zero external deps).
## Uses hollow corner brackets / thin rings so small targets (like checkboxes) stay visible.

import std/[math, options]
import ./types

type ColorBgra = array[4, uint8]

const
  ColGrid: ColorBgra = [255'u8, 210'u8, 0'u8, 255'u8]     # Cyan
  ColLabelBg: ColorBgra = [26'u8, 20'u8, 16'u8, 255'u8]  # Dark slate
  ColClick: ColorBgra = [40'u8, 110'u8, 255'u8, 255'u8]  # Orange
  ColHalo: ColorBgra = [20'u8, 20'u8, 20'u8, 255'u8]     # Dark halo
  ColCursor: ColorBgra = [255'u8, 230'u8, 0'u8, 255'u8]  # Bright cyan

# Minimal 3x5 bitmap font for digits '0'..'9' and '-' (index 10).
const DigitGlyphs: array[11, array[5, uint8]] = [
  [0b111'u8, 0b101, 0b101, 0b101, 0b111], # 0
  [0b010'u8, 0b110, 0b010, 0b010, 0b111], # 1
  [0b111'u8, 0b001, 0b111, 0b100, 0b111], # 2
  [0b111'u8, 0b001, 0b111, 0b001, 0b111], # 3
  [0b101'u8, 0b101, 0b111, 0b001, 0b001], # 4
  [0b111'u8, 0b100, 0b111, 0b001, 0b111], # 5
  [0b111'u8, 0b100, 0b111, 0b101, 0b111], # 6
  [0b111'u8, 0b001, 0b010, 0b010, 0b010], # 7
  [0b111'u8, 0b101, 0b111, 0b101, 0b111], # 8
  [0b111'u8, 0b101, 0b111, 0b001, 0b111], # 9
  [0b000'u8, 0b000, 0b111, 0b000, 0b000], # -
]

proc setPixel(f: var Frame, x, y: int, col: ColorBgra) {.inline.} =
  if x >= 0 and x < f.width and y >= 0 and y < f.height:
    let off = (y * f.width + x) * 4
    f.bgra[off] = col[0]
    f.bgra[off + 1] = col[1]
    f.bgra[off + 2] = col[2]
    f.bgra[off + 3] = col[3]

proc fillRect(f: var Frame, x0, y0, x1, y1: int, col: ColorBgra) =
  let lx = max(0, x0)
  let ty = max(0, y0)
  let rx = min(f.width, x1)
  let by = min(f.height, y1)
  for y in ty ..< by:
    for x in lx ..< rx:
      setPixel(f, x, y, col)

proc drawLineH(f: var Frame, x0, x1, y: int, col: ColorBgra) =
  if y < 0 or y >= f.height: return
  let lx = max(0, min(x0, x1))
  let rx = min(f.width - 1, max(x0, x1))
  for x in lx .. rx:
    setPixel(f, x, y, col)

proc drawLineV(f: var Frame, x, y0, y1: int, col: ColorBgra) =
  if x < 0 or x >= f.width: return
  let ty = max(0, min(y0, y1))
  let by = min(f.height - 1, max(y0, y1))
  for y in ty .. by:
    setPixel(f, x, y, col)

proc drawDigits(f: var Frame, x, y: int, text: string, fg, bg: ColorBgra) =
  let totalW = text.len * 4 + 3
  let lx = max(0, min(f.width - totalW, x))
  let ty = max(0, min(f.height - 7, y))
  fillRect(f, lx, ty, lx + totalW, ty + 7, bg)
  var cx = lx + 2
  for ch in text:
    let idx =
      if ch >= '0' and ch <= '9': ord(ch) - ord('0')
      elif ch == '-': 10
      else: -1
    if idx >= 0:
      let g = DigitGlyphs[idx]
      for row in 0 .. 4:
        for col in 0 .. 2:
          if ((g[row] shr (2 - col)) and 1'u8) != 0:
            setPixel(f, cx + col, ty + 1 + row, fg)
    cx += 4

proc choosePhysicalGridStep*(spanPx: int32, targetLines: int = 8): int =
  ## Pick a clean human-readable physical pixel grid spacing for `spanPx`.
  let span = max(1, int(spanPx))
  let raw = span / max(1, targetLines)
  const Candidates = [10, 20, 25, 50, 100, 200, 250, 400, 500, 800, 1000]
  for c in Candidates:
    if float(c) >= raw:
      return c
  1000

proc drawPhysicalGrid(f: var Frame, step: int) =
  let orig = f.origin
  let ow = max(1'i32, orig.width)
  let oh = max(1'i32, orig.height)
  let st =
    if step <= 0:
      choosePhysicalGridStep(max(ow, oh), targetLines = 9)
    else:
      max(10, step)

  let startX = int32(floor(float(orig.left) / float(st)) * float(st))
  var vx = if startX < orig.left: startX + int32(st) else: startX
  if vx == orig.left:
    vx += int32(st)
  while vx < orig.right:
    let px = max(0, min(f.width - 1, int(round((float(vx - orig.left) / float(ow)) * float(f.width)))))
    var y = 0
    while y < f.height:
      drawLineV(f, px, y, min(f.height - 1, y + 4), ColGrid)
      y += 12
    drawDigits(f, px + 2, 2, $vx, ColGrid, ColLabelBg)
    vx += int32(st)

  let startY = int32(floor(float(orig.top) / float(st)) * float(st))
  var vy = if startY < orig.top: startY + int32(st) else: startY
  if vy == orig.top:
    vy += int32(st)
  while vy < orig.bottom:
    let py = max(0, min(f.height - 1, int(round((float(vy - orig.top) / float(oh)) * float(f.height)))))
    var x = 0
    while x < f.width:
      drawLineH(f, x, min(f.width - 1, x + 4), py, ColGrid)
      x += 12
    drawDigits(f, 2, py + 2, $vy, ColGrid, ColLabelBg)
    vy += int32(st)

proc drawGrid(f: var Frame, step: int) =
  let st = max(50, min(500, step))
  var v = st
  while v < 1000:
    let px = int(round((float(v) / 1000.0) * float(f.width - 1)))
    let py = int(round((float(v) / 1000.0) * float(f.height - 1)))
    var y = 0
    while y < f.height:
      drawLineV(f, px, y, min(f.height - 1, y + 4), ColGrid)
      y += 12
    var x = 0
    while x < f.width:
      drawLineH(f, x, min(f.width - 1, x + 4), py, ColGrid)
      x += 12
    let label = $v
    drawDigits(f, px + 2, 2, label, ColGrid, ColLabelBg)
    drawDigits(f, 2, py + 2, label, ColGrid, ColLabelBg)
    v += st

proc drawCornerBrackets(f: var Frame, cx, cy, radius: int, col: ColorBgra) =
  let r = max(8, radius)
  let arm = max(4, r div 2)
  # Halo outline outside the bracket so interior pixels stay completely untouched
  for (ox, oy) in [(0, -1), (0, 1), (-1, 0), (1, 0)]:
    drawLineH(f, cx - r + ox, cx - r + arm + ox, cy - r + oy, ColHalo)
    drawLineV(f, cx - r + ox, cy - r + oy, cy - r + arm + oy, ColHalo)
    drawLineH(f, cx + r - arm + ox, cx + r + ox, cy - r + oy, ColHalo)
    drawLineV(f, cx + r + ox, cy - r + oy, cy - r + arm + oy, ColHalo)
    drawLineH(f, cx - r + ox, cx - r + arm + ox, cy + r + oy, ColHalo)
    drawLineV(f, cx - r + ox, cy + r - arm + oy, cy + r + oy, ColHalo)
    drawLineH(f, cx + r - arm + ox, cx + r + ox, cy + r + oy, ColHalo)
    drawLineV(f, cx + r + ox, cy + r - arm + oy, cy + r + oy, ColHalo)
  # Foreground corner brackets
  drawLineH(f, cx - r, cx - r + arm, cy - r, col)
  drawLineV(f, cx - r, cy - r, cy - r + arm, col)
  drawLineH(f, cx + r - arm, cx + r, cy - r, col)
  drawLineV(f, cx + r, cy - r, cy - r + arm, col)
  drawLineH(f, cx - r, cx - r + arm, cy + r, col)
  drawLineV(f, cx - r, cy + r - arm, cy + r, col)
  drawLineH(f, cx + r - arm, cx + r, cy + r, col)
  drawLineV(f, cx + r, cy + r - arm, cy + r, col)

proc drawHollowRing(f: var Frame, cx, cy, radius: int, col: ColorBgra) =
  let r = float(max(8, radius))
  let steps = max(48, int(r * 8.0))
  for i in 0 ..< steps:
    let theta = (2.0 * PI * float(i)) / float(steps)
    let x = cx + int(round(r * cos(theta)))
    let y = cy + int(round(r * sin(theta)))
    setPixel(f, x, y, col)

proc mapToFrame(p: Point, origin: Rect, outW, outH: int): Option[tuple[x, y: int]] =
  if not origin.contains(p.x, p.y):
    return none(tuple[x, y: int])
  let rx = float(p.x - origin.left) / float(max(1'i32, origin.width))
  let ry = float(p.y - origin.top) / float(max(1'i32, origin.height))
  let ox = max(0, min(outW - 1, int(round(rx * float(outW)))))
  let oy = max(0, min(outH - 1, int(round(ry * float(outH)))))
  some((ox, oy))

proc annotateFrame*(frame: Frame, opts: AnnotateOptions): Frame =
  ## Return a copy of `frame` with optional grid and non-occluding click/cursor markers.
  if not frame.isValid:
    raise newException(WincapError, "Cannot annotate invalid frame.")
  result = frame
  if opts.drawGrid:
    case opts.gridMode
    of gmNormalized:
      drawGrid(result, opts.gridStep)
    of gmPhysical:
      drawPhysicalGrid(result, opts.gridStep)

  var mappedClick: Option[tuple[x, y: int]] = none(tuple[x, y: int])
  if opts.clickPos.isSome and opts.markerStyle != msNone:
    mappedClick = mapToFrame(opts.clickPos.get(), frame.origin, result.width, result.height)
    if mappedClick.isSome:
      let (cx, cy) = mappedClick.get()
      case opts.markerStyle
      of msBracket: drawCornerBrackets(result, cx, cy, opts.markerRadius, ColClick)
      of msRing: drawHollowRing(result, cx, cy, opts.markerRadius, ColClick)
      of msNone: discard

  if opts.cursorPos.isSome and opts.markerStyle != msNone:
    let mappedCursor = mapToFrame(opts.cursorPos.get(), frame.origin, result.width, result.height)
    if mappedCursor.isSome:
      let (ux, uy) = mappedCursor.get()
      # Avoid stacking a second marker directly on top of the click marker.
      var overlapsClick = false
      if mappedClick.isSome:
        let (cx, cy) = mappedClick.get()
        if abs(ux - cx) <= 4 and abs(uy - cy) <= 4:
          overlapsClick = true
      if not overlapsClick:
        drawCornerBrackets(result, ux, uy, max(10, opts.markerRadius - 3), ColCursor)
