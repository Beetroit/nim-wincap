import std/[options, unittest]
import ../src/nim_wincap/[types, annotate]

proc makeWhiteFrame(w, h: int): Frame =
  var buf = newSeq[uint8](w * h * 4)
  for i in 0 ..< buf.len:
    buf[i] = 255'u8
  Frame(width: w, height: h, bgra: move(buf), origin: Rect(left: 0, top: 0, right: int32(w), bottom: int32(h)), backend: cbGdi)

proc pixelAt(f: Frame, x, y: int): array[3, uint8] =
  let off = (y * f.width + x) * 4
  [f.bgra[off], f.bgra[off + 1], f.bgra[off + 2]]

suite "annotate":
  test "hollow bracket marker leaves center target pixels completely untouched":
    let base = makeWhiteFrame(200, 200)
    var opts = defaultAnnotateOptions()
    opts.clickPos = some(Point(x: 100, y: 100))
    opts.cursorPos = some(Point(x: 100, y: 100)) # overlaps click, must not stack
    opts.markerStyle = msBracket
    opts.markerRadius = 15

    let outFrame = annotateFrame(base, opts)
    # Entire interior 20x20 checkbox area remains pure white
    for y in 90 .. 110:
      for x in 90 .. 110:
        check pixelAt(outFrame, x, y) == [255'u8, 255'u8, 255'u8]

    # Top-left corner bracket pixel is drawn (orange)
    check pixelAt(outFrame, 85, 85) == [40'u8, 110'u8, 255'u8]

  test "grid drawing modifies grid coordinates without out-of-bounds crash":
    let base = makeWhiteFrame(400, 300)
    var opts = defaultAnnotateOptions()
    opts.drawGrid = true
    opts.markerStyle = msRing
    opts.clickPos = some(Point(x: 2, y: 2)) # near edge bounds test
    opts.cursorPos = some(Point(x: 398, y: 298))
    let outFrame = annotateFrame(base, opts)
    check outFrame.isValid

  test "physical grid draws exact desktop coordinates including negative monitors":
    check choosePhysicalGridStep(3840) == 500
    check choosePhysicalGridStep(400) == 50
    var base = makeWhiteFrame(400, 300)
    base.origin = Rect(left: -200, top: -100, right: 200, bottom: 200)
    var opts = defaultAnnotateOptions()
    opts.drawGrid = true
    opts.gridMode = gmPhysical
    opts.gridStep = 100
    let outFrame = annotateFrame(base, opts)
    check outFrame.isValid
    # Physical x = -100 maps to px = 100, x = 0 maps to px = 200, x = 100 maps to px = 300
    check pixelAt(outFrame, 100, 0) == [255'u8, 210'u8, 0'u8]
    check pixelAt(outFrame, 200, 0) == [255'u8, 210'u8, 0'u8]
    check pixelAt(outFrame, 300, 0) == [255'u8, 210'u8, 0'u8]
    # Physical y = 0 maps to py = 100, y = 100 maps to py = 200
    check pixelAt(outFrame, 0, 100) == [255'u8, 210'u8, 0'u8]
    check pixelAt(outFrame, 0, 200) == [255'u8, 210'u8, 0'u8]
    # Off-grid interior point stays untouched white
    check pixelAt(outFrame, 150, 150) == [255'u8, 255'u8, 255'u8]
