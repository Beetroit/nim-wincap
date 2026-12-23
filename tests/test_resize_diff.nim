import std/[options, unittest]
import ../src/nim_wincap/[types, resize, diff]

proc makeSolidFrame(w, h: int, b, g, r: uint8, origin = Rect(left: 0, top: 0, right: int32(w), bottom: int32(h))): Frame =
  var buf = newSeq[uint8](w * h * 4)
  for i in 0 ..< w * h:
    buf[i * 4] = b
    buf[i * 4 + 1] = g
    buf[i * 4 + 2] = r
    buf[i * 4 + 3] = 255'u8
  Frame(width: w, height: h, bgra: move(buf), origin: origin, backend: cbGdi)

proc paintRect(f: var Frame, x0, y0, x1, y1: int, b, g, r: uint8) =
  for y in max(0, y0) ..< min(f.height, y1):
    for x in max(0, x0) ..< min(f.width, x1):
      let off = (y * f.width + x) * 4
      f.bgra[off] = b
      f.bgra[off + 1] = g
      f.bgra[off + 2] = r
      f.bgra[off + 3] = 255'u8

suite "resize and diff":
  test "cropFrame extracts requested subrect":
    var f = makeSolidFrame(200, 100, 10, 20, 30)
    f.paintRect(50, 20, 90, 60, 200, 150, 100)
    let c = cropFrame(f, Rect(left: 50, top: 20, right: 90, bottom: 60))
    check c.width == 40
    check c.height == 40
    check c.origin == Rect(left: 50, top: 20, right: 90, bottom: 60)
    check c.bgra[0] == 200'u8
    check c.bgra[1] == 150'u8
    check c.bgra[2] == 100'u8

  test "downscaleFrame shrinks proportionally and preserves color":
    let f = makeSolidFrame(1920, 1080, 40, 80, 120)
    let d = downscaleFrame(f, 960)
    check d.width == 960
    check d.height == 540
    check d.bgra[0] == 40'u8
    check d.bgra[1] == 80'u8
    check d.bgra[2] == 120'u8
    check d.bgra[3] == 255'u8

    # Smaller than maxWidth stays unchanged
    let unchanged = downscaleFrame(d, 1280)
    check unchanged.width == 960

  test "diffFrames detects tiny checkbox toggle inside large frame":
    let before = makeSolidFrame(1280, 720, 250, 250, 250)
    var after = before
    # Paint a tiny 20x20 blue checkbox (0.04% of frame area!)
    after.paintRect(540, 500, 560, 520, 220, 90, 60)

    let res = diffFrames(before, after, roi = some(Rect(left: 520, top: 480, right: 580, bottom: 540)))
    check res.changed
    check res.roiDiff > 10.0
    check res.changedBbox.isSome
    check res.changedBbox.get().contains(550, 510)

  test "diffFrames reports unchanged for identical frames":
    let f = makeSolidFrame(320, 180, 100, 100, 100)
    let res = diffFrames(f, f)
    check not res.changed
    check res.changedPct == 0.0
    check res.changedBbox.isNone

  test "summarizeDirtyRects computes bbox and percentage":
    let target = Rect(left: 0, top: 0, right: 1000, bottom: 1000)
    let res = summarizeDirtyRects([Rect(left: 100, top: 100, right: 200, bottom: 200)], target)
    check res.changed
    check res.changedPct == 1.0
    check res.changedBbox.get() == Rect(left: 100, top: 100, right: 200, bottom: 200)

  test "frameHash64 and computeDeltaCrop detect unchanged, delta, and full":
    let base = makeSolidFrame(1280, 720, 240, 240, 240)
    var small = base
    small.paintRect(200, 150, 280, 220, 10, 80, 200)
    check frameHash64(base) == frameHash64(base)
    check frameHash64(base) != frameHash64(small)

    let pUnch = computeDeltaCrop(base, base)
    check pUnch.kind == dckUnchanged

    let pDelta = computeDeltaCrop(base, small, padPx = 16, maxAreaRatio = 0.35)
    check pDelta.kind == dckDelta
    check pDelta.crop.contains(240, 180)
    check pDelta.areaRatio < 0.25

    var big = base
    big.paintRect(0, 0, 1280, 720, 10, 20, 30)
    let pFull = computeDeltaCrop(base, big, maxAreaRatio = 0.35)
    check pFull.kind == dckFull
