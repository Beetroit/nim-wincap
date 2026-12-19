import std/[unittest]
import ../src/nim_wincap/[types, dpi, gdi]

suite "gdi capture":
  test "rejects invalid zero or negative dimensions":
    var cap = GdiCapturer()
    defer: cap.close()
    expect WincapError:
      discard cap.captureRegion(Rect(left: 0, top: 0, right: 0, bottom: 100))
    expect WincapError:
      discard cap.captureRegion(Rect(left: 10, top: 10, right: 5, bottom: 50))

  test "captures region with reusable DC and opaque alpha":
    enableDpiAwareness()
    let prim = primaryMonitor().rect
    let region = Rect(
      left: prim.left,
      top: prim.top,
      right: min(prim.right, prim.left + 320'i32),
      bottom: min(prim.bottom, prim.top + 200'i32)
    )
    var cap = GdiCapturer()
    defer: cap.close()

    let f1 = cap.captureRegion(region)
    check f1.isValid
    check f1.width == int(region.width)
    check f1.height == int(region.height)
    check f1.backend == cbGdi
    check f1.bgra[3] == 255'u8

    # Second capture reuses DIB section cleanly
    let f2 = cap.captureRegion(region)
    check f2.isValid
    check f2.bgra.len == f1.bgra.len

  test "captures resized region cleanly":
    enableDpiAwareness()
    let prim = primaryMonitor().rect
    var cap = GdiCapturer()
    defer: cap.close()
    let f = cap.captureRegion(Rect(left: prim.left, top: prim.top, right: prim.left + 128'i32, bottom: prim.top + 96'i32))
    check f.isValid
    let f2 = cap.captureRegion(Rect(left: prim.left, top: prim.top, right: prim.left + 256'i32, bottom: prim.top + 144'i32))
    check f2.isValid
    check f2.width == 256
    check f2.height == 144
