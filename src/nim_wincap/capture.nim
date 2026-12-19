## Unified CaptureSession: DXGI-first with automatic access-lost recovery and GDI fallback,
## end-to-end resize/annotate/encode pipeline, and dirty-rect / tile-max settle loop.

import std/[monotimes, options, os, times]
import ./[annotate, diff, dpi, dxgi, encode_webp, encode_wic, gdi, resize, types]

type
  SettleResult* = object
    settled*: bool
    elapsedMs*: int
    diff*: DiffResult
    frame*: Frame

  CaptureSession* = object
    targetRect*: Rect
    preferBackend*: CaptureBackend
    dxgiCap: DxgiCapturer
    gdiCap: GdiCapturer
    dxgiEnabled: bool
    dxgiSeeded: bool

proc close*(s: var CaptureSession) =
  s.dxgiCap.close()
  s.gdiCap.close()
  s.dxgiEnabled = false
  s.dxgiSeeded = false

proc tryInitDxgi(s: var CaptureSession) =
  s.dxgiSeeded = false
  if s.preferBackend == cbGdi:
    s.dxgiEnabled = false
    return
  try:
    s.dxgiCap = initDxgiCapturer(s.targetRect)
    s.dxgiEnabled = true
  except WincapError:
    s.dxgiEnabled = false
    if s.preferBackend == cbDxgi:
      raise

proc shouldSeedFromGdi*(
  dxgiSeeded: bool,
  totalChanges: int,
  preferBackend: CaptureBackend
): bool {.inline.} =
  ## Return true when a fresh DXGI session has not yet observed a real desktop update
  ## (dirty/move rects == 0) and should seed from GDI instead of returning a stale surface.
  (not dxgiSeeded) and totalChanges <= 0 and preferBackend != cbDxgi

proc isDxgiSeeded*(s: CaptureSession): bool {.inline.} =
  s.dxgiSeeded

proc initCaptureSession*(
  targetRect: Rect = primaryMonitor().rect,
  preferBackend: CaptureBackend = cbAuto
): CaptureSession =
  ## Create a reusable capture session for `targetRect`.
  enableDpiAwareness()
  result = CaptureSession(
    targetRect: targetRect,
    preferBackend: preferBackend,
    dxgiEnabled: false
  )
  result.tryInitDxgi()

proc activeBackend*(s: CaptureSession): CaptureBackend {.inline.} =
  if s.dxgiEnabled and s.dxgiCap.isOpen: cbDxgi else: cbGdi

proc grabFrame*(
  s: var CaptureSession,
  region: Rect = s.targetRect,
  timeoutMs: uint32 = 50
): Frame =
  ## Capture `region` using DXGI when active, automatically recovering on access loss or falling back to GDI.
  if s.dxgiEnabled and s.dxgiCap.isOpen:
    let acq = s.dxgiCap.acquire(region, timeoutMs = timeoutMs)
    case acq.status
    of dsOk:
      if acq.frame.isSome:
        if acq.totalChanges > 0:
          s.dxgiSeeded = true
          return acq.frame.get()
        if not shouldSeedFromGdi(s.dxgiSeeded, acq.totalChanges, s.preferBackend):
          return acq.frame.get()
        # First frame on a fresh DuplicateOutput had zero dirty/move rects:
        # fall through to GDI so we never return a blank/stale initial buffer.
    of dsTimeout:
      if s.dxgiSeeded and acq.frame.isSome:
        var reused = acq.frame.get()
        reused.dirtyRects = @[]
        if reused.origin == region:
          return reused
        # Region changed since last DXGI frame; fall through to GDI for exact crop.
    of dsAccessLost:
      # Attempt one clean re-init; fall back to GDI for this frame if unavailable.
      try:
        s.tryInitDxgi()
      except WincapError:
        s.dxgiEnabled = false
        s.dxgiSeeded = false

  if s.preferBackend == cbDxgi:
    raise newException(WincapError, "DXGI capture unavailable after access loss or timeout.")
  s.gdiCap.captureRegion(region)

proc encodeFrame*(
  frame: Frame,
  format: ImageFormat = ifWebpLossless,
  quality: int = 78
): EncodedImage =
  ## Encode a Frame using native WIC (JPEG/PNG) or pure-Nim WebP (lossless/lossy).
  case format
  of ifJpeg, ifPng:
    encodeWic(frame, format, quality = quality)
  of ifWebpLossless:
    encodeWebpFrame(frame, lossless = true, quality = quality)
  of ifWebpLossy:
    encodeWebpFrame(frame, lossless = false, quality = quality)

proc captureAndEncode*(
  s: var CaptureSession,
  region: Rect = s.targetRect,
  maxWidth: int = 1280,
  format: ImageFormat = ifWebpLossless,
  quality: int = 78,
  annotate: AnnotateOptions = defaultAnnotateOptions(),
  timeoutMs: uint32 = 50
): CaptureResult =
  ## Full pipeline: grab -> downscale -> annotate -> encode.
  let t0 = getMonoTime()
  let raw = s.grabFrame(region, timeoutMs = timeoutMs)
  let scaled = downscaleFrame(raw, maxWidth)
  let marked =
    if annotate.drawGrid or annotate.clickPos.isSome or annotate.cursorPos.isSome:
      annotateFrame(scaled, annotate)
    else:
      scaled
  let enc = encodeFrame(marked, format = format, quality = quality)
  let ms = int(inMilliseconds(getMonoTime() - t0))
  CaptureResult(
    frame: marked,
    encoded: enc,
    elapsedMs: ms,
    dirtyRectCount: raw.dirtyRects.len
  )

proc waitForSettle*(
  s: var CaptureSession,
  region: Rect = s.targetRect,
  baseline: Option[Frame] = none(Frame),
  minWaitMs: int = 180,
  pollMs: int = 80,
  maxWaitMs: int = 1200,
  roi: Option[Rect] = none(Rect)
): SettleResult =
  ## Wait minWaitMs, then poll until the region stabilizes using DXGI dirty rects
  ## or tile-max RGB + optional action-ROI diffing.
  let t0 = getMonoTime()
  if minWaitMs > 0:
    sleep(minWaitMs)

  let deadline = t0 + initDuration(milliseconds = max(0, maxWaitMs))
  var prev = s.grabFrame(region, timeoutMs = uint32(max(20, pollMs)))
  var settled = false
  var changedAny = prev.dirtyRects.len > 0

  while getMonoTime() < deadline:
    sleep(max(20, pollMs))
    let curr = s.grabFrame(region, timeoutMs = uint32(max(20, pollMs)))
    let stepDiff =
      if curr.backend == cbDxgi and curr.dirtyRects.len == 0:
        summarizeDirtyRects(curr.dirtyRects, region)
      else:
        diffFrames(prev, curr, roi = roi)
    if stepDiff.changed:
      changedAny = true
      prev = curr
    else:
      prev = curr
      settled = true
      break

  let finalDiff =
    if baseline.isSome:
      diffFrames(baseline.get(), prev, roi = roi)
    elif changedAny:
      DiffResult(changed: true, changedPct: 0.0, maxTileDiff: 0.0, meanDiff: 0.0, roiDiff: 0.0, changedBbox: none(Rect))
    else:
      DiffResult(changed: false, changedPct: 0.0, maxTileDiff: 0.0, meanDiff: 0.0, roiDiff: 0.0, changedBbox: none(Rect))

  SettleResult(
    settled: settled,
    elapsedMs: int(inMilliseconds(getMonoTime() - t0)),
    diff: finalDiff,
    frame: prev
  )
