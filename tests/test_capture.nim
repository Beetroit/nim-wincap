import std/[options, unittest]
import ../src/nim_wincap

suite "capture session":
  test "first-frame GDI seed decision matrix":
    check shouldSeedFromGdi(dxgiSeeded = false, totalChanges = 0, preferBackend = cbAuto)
    check not shouldSeedFromGdi(dxgiSeeded = false, totalChanges = 1, preferBackend = cbAuto)
    check not shouldSeedFromGdi(dxgiSeeded = true, totalChanges = 0, preferBackend = cbAuto)
    check not shouldSeedFromGdi(dxgiSeeded = false, totalChanges = 0, preferBackend = cbDxgi)

  test "auto session captures and encodes end-to-end":
    enableDpiAwareness()
    let prim = primaryMonitor().rect
    let region = Rect(
      left: prim.left,
      top: prim.top,
      right: min(prim.right, prim.left + 640'i32),
      bottom: min(prim.bottom, prim.top + 360'i32)
    )
    var sess = initCaptureSession(prim, preferBackend = cbAuto)
    defer: sess.close()

    var ann = defaultAnnotateOptions()
    ann.drawGrid = true
    ann.clickPos = some(Point(x: region.left + 120'i32, y: region.top + 120'i32))
    let res = sess.captureAndEncode(
      region = region,
      maxWidth = 320,
      format = ifJpeg,
      quality = 80,
      annotate = ann
    )
    check res.encoded.width == 320
    check res.encoded.data.len > 100
    check res.encoded.mimeType == "image/jpeg"

  test "waitForSettle returns valid frame within time budget":
    enableDpiAwareness()
    let prim = primaryMonitor().rect
    let region = Rect(
      left: prim.left,
      top: prim.top,
      right: min(prim.right, prim.left + 320'i32),
      bottom: min(prim.bottom, prim.top + 180'i32)
    )
    var sess = initCaptureSession(prim, preferBackend = cbGdi)
    defer: sess.close()

    let base = sess.grabFrame(region)
    let st = sess.waitForSettle(region = region, baseline = some(base), minWaitMs = 50, pollMs = 30, maxWaitMs = 300)
    check st.frame.isValid
    check st.elapsedMs >= 40
