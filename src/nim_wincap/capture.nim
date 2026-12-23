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
  timeoutMs: uint32 = 50,
  maxWidth: int = 0
): Frame =
  ## Capture `region` using DXGI when active (with optional GPU VideoProcessor downscale),
  ## automatically recovering on access loss or falling back to GDI.
  if s.dxgiEnabled and s.dxgiCap.isOpen:
    let acq = s.dxgiCap.acquireScaled(region, maxWidth = maxWidth, timeoutMs = timeoutMs)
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
        if reused.origin == region and (maxWidth <= 0 or reused.width <= maxWidth):
          return reused
        # Region or scale changed since last DXGI frame; fall through to GDI for exact crop.
    of dsAccessLost:
      # Attempt one clean re-init; fall back to GDI for this frame if unavailable.
      try:
        s.tryInitDxgi()
      except WincapError:
        s.dxgiEnabled = false
        s.dxgiSeeded = false

  if s.preferBackend == cbDxgi:
    raise newException(WincapError, "DXGI capture unavailable after access loss or timeout.")
  let gdiFrame = s.gdiCap.captureRegion(region)
  if maxWidth > 0 and gdiFrame.width > maxWidth:
    return downscaleFrame(gdiFrame, maxWidth)
  gdiFrame

proc encodeFrame*(
  frame: Frame,
  format: ImageFormat = ifJpeg,
  quality: int = 78
): EncodedImage =
  ## Encode a Frame using native WIC (JPEG/PNG default) or opt-in pure-Nim WebP (-d:withWebp).
  case format
  of ifJpeg, ifPng:
    encodeWic(frame, format, quality = quality)
  of ifWebpLossless:
    encodeWebpFrame(frame, lossless = true, quality = quality)
  of ifWebpLossy:
    encodeWebpFrame(frame, lossless = false, quality = quality)

proc encodeExistingFrame*(
  raw: Frame,
  maxWidth: int = 1280,
  format: ImageFormat = ifJpeg,
  quality: int = 78,
  annotate: AnnotateOptions = defaultAnnotateOptions(),
  startTime: MonoTime = getMonoTime()
): CaptureResult =
  ## Downscale (if needed), annotate, and encode an already-captured Frame (zero duplicate grab).
  let scaled = if maxWidth > 0 and raw.width > maxWidth: downscaleFrame(raw, maxWidth) else: raw
  let marked =
    if annotate.drawGrid or annotate.clickPos.isSome or annotate.cursorPos.isSome:
      annotateFrame(scaled, annotate)
    else:
      scaled
  let enc = encodeFrame(marked, format = format, quality = quality)
  let ms = int(inMilliseconds(getMonoTime() - startTime))
  CaptureResult(
    frame: marked,
    encoded: enc,
    elapsedMs: ms,
    dirtyRectCount: raw.dirtyRects.len
  )

proc captureAndEncode*(
  s: var CaptureSession,
  region: Rect = s.targetRect,
  maxWidth: int = 1280,
  format: ImageFormat = ifJpeg,
  quality: int = 78,
  annotate: AnnotateOptions = defaultAnnotateOptions(),
  timeoutMs: uint32 = 50
): CaptureResult =
  ## Full pipeline: grab (with GPU downscale when supported) -> annotate -> encode.
  let t0 = getMonoTime()
  let raw = s.grabFrame(region, timeoutMs = timeoutMs, maxWidth = maxWidth)
  encodeExistingFrame(raw, maxWidth = maxWidth, format = format, quality = quality, annotate = annotate, startTime = t0)

proc waitForSettle*(
  s: var CaptureSession,
  region: Rect = s.targetRect,
  baseline: Option[Frame] = none(Frame),
  minWaitMs: int = 40,
  pollMs: int = 45,
  maxWaitMs: int = 700,
  maxWidth: int = 0,
  roi: Option[Rect] = none(Rect)
): SettleResult =
  ## Wait minWaitMs, then poll until the region stabilizes using DXGI AcquireNextFrame
  ## timeout waits (zero redundant sleep!) or tile-max RGB + optional action-ROI diffing.
  let t0 = getMonoTime()
  if minWaitMs > 0:
    sleep(minWaitMs)

  let deadline = t0 + initDuration(milliseconds = max(0, maxWaitMs))
  let waitSlice = max(15, pollMs)
  var prev = s.grabFrame(region, timeoutMs = uint32(waitSlice), maxWidth = maxWidth)
  var settled = false
  var changedAny = prev.dirtyRects.len > 0

  while getMonoTime() < deadline:
    if prev.backend != cbDxgi:
      sleep(waitSlice)
    let curr = s.grabFrame(region, timeoutMs = uint32(waitSlice), maxWidth = maxWidth)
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
