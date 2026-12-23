## Live desktop capture & encoder benchmark comparing GDI vs DXGI,
## resize latency, WIC JPEG/PNG, and pure-Nim WebP lossless/lossy.

import std/[monotimes, strformat, times]
import ../src/nim_wincap

proc main() =
  enableDpiAwareness()
  let prim = primaryMonitor()
  echo fmt"Primary monitor: {prim.deviceName} ({prim.rect.width}x{prim.rect.height}) at ({prim.rect.left},{prim.rect.top})"

  # GDI capture timing
  var gdiCap = GdiCapturer()
  defer: gdiCap.close()
  discard gdiCap.captureRegion(prim.rect) # warmup
  let tGdi = getMonoTime()
  let gdiFrame = gdiCap.captureRegion(prim.rect)
  let msGdi = inMilliseconds(getMonoTime() - tGdi)
  var gdiSum = 0'i64
  var gdiSamples = 0'i64
  var gIdx = 0
  while gIdx < gdiFrame.bgra.len:
    gdiSum += int64(gdiFrame.bgra[gIdx]) + int64(gdiFrame.bgra[gIdx + 1]) + int64(gdiFrame.bgra[gIdx + 2])
    inc gdiSamples
    gIdx += 400
  let gdiMean = float(gdiSum) / float(max(1'i64, gdiSamples) * 3)
  echo fmt"GDI grab full frame: {gdiFrame.width}x{gdiFrame.height}, meanRgb={gdiMean:.1f} in {msGdi} ms"

  # DXGI capture timing
  var sess = initCaptureSession(prim.rect, preferBackend = cbAuto)
  defer: sess.close()
  echo fmt"Active CaptureSession backend: {sess.activeBackend()}"
  let tDxgi = getMonoTime()
  let dxgiFrame = sess.grabFrame(prim.rect, timeoutMs = 100)
  let msDxgi = inMilliseconds(getMonoTime() - tDxgi)
  var sumLuma = 0'i64
  var samples = 0'i64
  var idx = 0
  while idx < dxgiFrame.bgra.len:
    sumLuma += int64(dxgiFrame.bgra[idx]) + int64(dxgiFrame.bgra[idx + 1]) + int64(dxgiFrame.bgra[idx + 2])
    inc samples
    idx += 400
  let meanLuma = float(sumLuma) / float(max(1'i64, samples) * 3)
  echo fmt"Session grab ({dxgiFrame.backend}): {dxgiFrame.width}x{dxgiFrame.height}, dirtyRects={dxgiFrame.dirtyRects.len}, meanRgb={meanLuma:.1f} in {msDxgi} ms"

  # Encode comparisons on GDI frame (guaranteed non-empty initial surface) and downscale
  let tResize = getMonoTime()
  let scaled = downscaleFrame(gdiFrame, 1280)
  let msResize = inMilliseconds(getMonoTime() - tResize)
  echo fmt"Downscale to {scaled.width}x{scaled.height}: {msResize} ms"

  # GPU-scaled grab + WIC JPEG end-to-end
  let tCap = getMonoTime()
  let capRes = sess.captureAndEncode(prim.rect, maxWidth = 1280, format = ifJpeg, quality = 78, timeoutMs = 100)
  let msCap = inMilliseconds(getMonoTime() - tCap)
  echo fmt"captureAndEncode (1280 JPEG): {capRes.encoded.width}x{capRes.encoded.height}, {capRes.encoded.data.len} bytes in {msCap} ms"

  # Encode comparisons
  for (fmtKind, q) in [(ifJpeg, 78), (ifPng, 100), (ifWebpLossless, 100), (ifWebpLossy, 78)]:
    when not defined(withWebp):
      if fmtKind in {ifWebpLossless, ifWebpLossy}:
        continue
    let tEnc = getMonoTime()
    let enc = encodeFrame(scaled, format = fmtKind, quality = q)
    let msEnc = inMilliseconds(getMonoTime() - tEnc)
    echo fmt"Encode {fmtKind:<14} (q={q:>3}): {enc.data.len:>8} bytes in {msEnc:>4} ms"

when isMainModule:
  main()
