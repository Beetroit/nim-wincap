## Fast GDI BitBlt screen capture fallback with reusable DC and DIB section
## to avoid per-frame GDI handle churn.

import winim/lean
import ./types

{.passL: "-lgdi32 -luser32".}

type
  GdiCapturer* = object
    screenDc: HDC
    memDc: HDC
    bitmap: HBITMAP
    oldObj: HGDIOBJ
    dibBits: pointer
    dibWidth: int
    dibHeight: int

proc releaseDib(c: var GdiCapturer) =
  if c.oldObj != 0 and c.memDc != 0:
    discard SelectObject(c.memDc, c.oldObj)
    c.oldObj = 0
  if c.bitmap != 0:
    discard DeleteObject(c.bitmap)
    c.bitmap = 0
  c.dibBits = nil
  c.dibWidth = 0
  c.dibHeight = 0

proc close*(c: var GdiCapturer) =
  ## Release all GDI handles held by this capturer.
  c.releaseDib()
  if c.memDc != 0:
    discard DeleteDC(c.memDc)
    c.memDc = 0
  if c.screenDc != 0:
    discard ReleaseDC(0, c.screenDc)
    c.screenDc = 0

proc `=destroy`*(c: GdiCapturer) =
  if c.bitmap != 0 or c.memDc != 0 or c.screenDc != 0:
    var m = c
    m.close()

proc ensureResources(c: var GdiCapturer, width, height: int) =
  if c.screenDc == 0:
    c.screenDc = GetDC(0)
    if c.screenDc == 0:
      raise newException(WincapError, "GetDC(0) failed.")
  if c.memDc == 0:
    c.memDc = CreateCompatibleDC(c.screenDc)
    if c.memDc == 0:
      raise newException(WincapError, "CreateCompatibleDC failed.")
  if c.bitmap == 0 or c.dibWidth != width or c.dibHeight != height:
    c.releaseDib()
    var bmi: BITMAPINFO
    bmi.bmiHeader.biSize = DWORD(sizeof(BITMAPINFOHEADER))
    bmi.bmiHeader.biWidth = LONG(width)
    bmi.bmiHeader.biHeight = LONG(-height) # top-down DIB
    bmi.bmiHeader.biPlanes = 1
    bmi.bmiHeader.biBitCount = 32
    bmi.bmiHeader.biCompression = BI_RGB
    var bits: pointer = nil
    c.bitmap = CreateDIBSection(c.memDc, addr bmi, DIB_RGB_COLORS, addr bits, 0, 0)
    if c.bitmap == 0 or bits == nil:
      raise newException(WincapError, "CreateDIBSection failed for " & $width & "x" & $height)
    c.oldObj = SelectObject(c.memDc, c.bitmap)
    c.dibBits = bits
    c.dibWidth = width
    c.dibHeight = height

proc captureRegion*(c: var GdiCapturer, region: types.Rect): Frame =
  ## Capture `region` (physical virtual-desktop coordinates) into a top-down BGRA Frame.
  let w = int(region.width)
  let h = int(region.height)
  if w <= 0 or h <= 0:
    raise newException(WincapError, "Invalid GDI capture region: " & $w & "x" & $h)

  c.ensureResources(w, h)
  if BitBlt(c.memDc, 0, 0, int32(w), int32(h), c.screenDc, region.left, region.top, DWORD(SRCCOPY or CAPTUREBLT)) == 0:
    # Retry without CAPTUREBLT (some environments reject layered-window flag).
    if BitBlt(c.memDc, 0, 0, int32(w), int32(h), c.screenDc, region.left, region.top, DWORD(SRCCOPY)) == 0:
      raise newException(WincapError, "BitBlt failed for region " & $region)

  let byteCount = w * h * 4
  var buf = newSeqUninitialized[uint8](byteCount)
  copyMem(addr buf[0], c.dibBits, byteCount)
  # Ensure alpha channel is opaque using 64-bit word OR (2 pixels/iter).
  let qwords = byteCount div 8
  let p64 = cast[ptr UncheckedArray[uint64]](addr buf[0])
  for k in 0 ..< qwords:
    p64[k] = p64[k] or 0xFF000000FF000000'u64
  if (byteCount and 4) != 0:
    buf[byteCount - 1] = 255'u8

  Frame(
    width: w,
    height: h,
    bgra: move(buf),
    origin: region,
    backend: cbGdi,
    dirtyRects: @[region]
  )

proc captureGdi*(region: types.Rect): Frame =
  ## One-shot GDI BitBlt capture helper.
  var cap = GdiCapturer()
  defer: cap.close()
  cap.captureRegion(region)
