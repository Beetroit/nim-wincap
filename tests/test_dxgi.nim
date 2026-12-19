import std/[options, unittest]
import ../src/nim_wincap/[types, dpi, dxgi]

suite "dxgi capture":
  test "rejects empty target rect":
    expect WincapError:
      discard initDxgiCapturer(Rect(left: 0, top: 0, right: 0, bottom: 10))

  test "initializes output duplication and handles acquire or timeout cleanly":
    enableDpiAwareness()
    let prim = primaryMonitor().rect
    var cap: DxgiCapturer
    var available = true
    try:
      cap = initDxgiCapturer(prim)
    except WincapError:
      available = false

    if not available:
      skip()
    else:
      defer: cap.close()
      check cap.isOpen
      check not cap.outputRect.isEmpty
      let region = Rect(
        left: cap.outputRect.left,
        top: cap.outputRect.top,
        right: min(cap.outputRect.right, cap.outputRect.left + 640'i32),
        bottom: min(cap.outputRect.bottom, cap.outputRect.top + 360'i32)
      )
      let res = cap.acquire(region, timeoutMs = 200)
      check res.status in {dsOk, dsTimeout, dsAccessLost}
      if res.status == dsOk:
        check res.frame.isSome
        let f = res.frame.get()
        check f.isValid
        check f.backend == cbDxgi
        check f.bgra[3] == 255'u8

      # Second rapid acquire either returns updated frame or clean dsTimeout
      if cap.isOpen:
        let res2 = cap.acquire(region, timeoutMs = 20)
        check res2.status in {dsOk, dsTimeout, dsAccessLost}
