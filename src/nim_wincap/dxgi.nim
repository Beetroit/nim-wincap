## Safe Nim wrapper around DXGI Desktop Duplication (via embedded dxgi_shim.c).

import std/[math, options, os, strutils]
import ./types

const dxgiIncludeDir = currentSourcePath().parentDir()
{.passC: "-I" & dxgiIncludeDir.}
{.compile: "dxgi_shim.c".}
{.passL: "-ld3d11 -ldxgi -ldxguid".}

const
  WincapDxgiOk = 0'i32
  WincapDxgiTimeout = 1'i32
  WincapDxgiAccessLost = 2'i32
  MaxDirtyRects = 256'i32

type
  CWincapRect {.importc: "WincapRect", header: "dxgi_shim.h".} = object
    left: int32
    top: int32
    right: int32
    bottom: int32

  CWincapDxgiCtxObj {.importc: "WincapDxgiCtx", header: "dxgi_shim.h", incompleteStruct.} = object
  CWincapDxgiCtx = ptr CWincapDxgiCtxObj

proc wincap_dxgi_create(
  targetLeft, targetTop, targetRight, targetBottom: int32,
  outHr: ptr int32
): CWincapDxgiCtx {.importc, cdecl, header: "dxgi_shim.h".}

proc wincap_dxgi_destroy(ctx: CWincapDxgiCtx) {.importc, cdecl, header: "dxgi_shim.h".}

proc wincap_dxgi_get_output_rect(
  ctx: CWincapDxgiCtx,
  outRect: ptr CWincapRect
): int32 {.importc, cdecl, header: "dxgi_shim.h".}

proc wincap_dxgi_acquire_scaled(
  ctx: CWincapDxgiCtx,
  timeoutMs: uint32,
  crop: CWincapRect,
  dstW, dstH: int32,
  dst: ptr uint8,
  dstByteLen: int32,
  outActualW, outActualH, outUsedGpuScale: ptr int32,
  outDirtyRects: ptr CWincapRect,
  maxDirty: int32,
  outDirtyCount: ptr int32,
  outTotalChanges: ptr int32,
  outHr: ptr int32
): int32 {.importc, cdecl, header: "dxgi_shim.h".}

type
  DxgiStatus* = enum
    dsOk
    dsTimeout
    dsAccessLost

  DxgiAcquireResult* = object
    status*: DxgiStatus
    frame*: Option[Frame]
    totalChanges*: int

  DxgiCapturer* = object
    ctx: CWincapDxgiCtx
    targetRect*: Rect
    outputRect*: Rect
    lastFrame*: Option[Frame]

proc close*(c: var DxgiCapturer) =
  if c.ctx != nil:
    wincap_dxgi_destroy(c.ctx)
    c.ctx = nil

proc `=destroy`*(c: DxgiCapturer) =
  if c.ctx != nil:
    wincap_dxgi_destroy(c.ctx)

proc initDxgiCapturer*(target: Rect): DxgiCapturer =
  ## Initialize DXGI Desktop Duplication for the monitor output with the largest overlap with `target`.
  if target.isEmpty:
    raise newException(WincapError, "DXGI target rect must have positive dimensions.")
  var hr: int32 = 0
  let ctx = wincap_dxgi_create(target.left, target.top, target.right, target.bottom, addr hr)
  if ctx == nil:
    raise newException(WincapError, "DXGI DuplicateOutput failed (HRESULT=0x" & toHex(cast[uint32](hr)) & ").")
  var orect: CWincapRect
  discard wincap_dxgi_get_output_rect(ctx, addr orect)
  DxgiCapturer(
    ctx: ctx,
    targetRect: target,
    outputRect: Rect(left: orect.left, top: orect.top, right: orect.right, bottom: orect.bottom),
    lastFrame: none(Frame)
  )

proc isOpen*(c: DxgiCapturer): bool {.inline.} =
  c.ctx != nil

proc acquireScaled*(
  c: var DxgiCapturer,
  region: Rect,
  maxWidth: int = 0,
  timeoutMs: uint32 = 50
): DxgiAcquireResult =
  ## Acquire the next frame within `timeoutMs`, optionally hardware-downscaling on GPU
  ## via D3D11 VideoProcessor directly into `maxWidth` before CPU readback.
  if c.ctx == nil:
    raise newException(WincapError, "DXGI capturer is closed.")
  let w = int(region.width)
  let h = int(region.height)
  if w <= 0 or h <= 0:
    raise newException(WincapError, "Invalid DXGI capture region: " & $w & "x" & $h)

  let dstW = if maxWidth > 0 and w > maxWidth: maxWidth else: 0
  let dstH = if dstW > 0: max(1, int(round(float(h) * float(dstW) / float(w)))) else: 0

  var buf = newSeqUninitialized[uint8](w * h * 4)
  var dirtyRaw = newSeq[CWincapRect](MaxDirtyRects)
  var actualW: int32 = 0
  var actualH: int32 = 0
  var usedGpu: int32 = 0
  var dirtyCount: int32 = 0
  var totalChanges: int32 = 0
  var hr: int32 = 0
  let crop = CWincapRect(left: region.left, top: region.top, right: region.right, bottom: region.bottom)

  let rc = wincap_dxgi_acquire_scaled(
    c.ctx,
    timeoutMs,
    crop,
    int32(dstW),
    int32(dstH),
    addr buf[0],
    int32(buf.len),
    addr actualW,
    addr actualH,
    addr usedGpu,
    addr dirtyRaw[0],
    MaxDirtyRects,
    addr dirtyCount,
    addr totalChanges,
    addr hr
  )

  case rc
  of WincapDxgiTimeout:
    return DxgiAcquireResult(status: dsTimeout, frame: c.lastFrame, totalChanges: 0)
  of WincapDxgiAccessLost:
    c.close()
    return DxgiAcquireResult(status: dsAccessLost, frame: none(Frame), totalChanges: 0)
  of WincapDxgiOk:
    let fw = if actualW > 0: int(actualW) else: w
    let fh = if actualH > 0: int(actualH) else: h
    let needed = fw * fh * 4
    if buf.len != needed:
      buf.setLen(needed)
    var dirty: seq[Rect] = @[]
    for i in 0 ..< dirtyCount:
      dirty.add(Rect(
        left: dirtyRaw[i].left,
        top: dirtyRaw[i].top,
        right: dirtyRaw[i].right,
        bottom: dirtyRaw[i].bottom
      ))
    let f = Frame(
      width: fw,
      height: fh,
      bgra: move(buf),
      origin: region,
      backend: cbDxgi,
      dirtyRects: dirty
    )
    c.lastFrame = some(f)
    return DxgiAcquireResult(status: dsOk, frame: some(f), totalChanges: int(totalChanges))
  else:
    raise newException(WincapError, "DXGI AcquireNextFrame failed (HRESULT=0x" & toHex(cast[uint32](hr)) & ").")

proc acquire*(
  c: var DxgiCapturer,
  region: Rect,
  timeoutMs: uint32 = 50
): DxgiAcquireResult =
  ## Acquire the next frame at native 1:1 resolution within `timeoutMs`.
  c.acquireScaled(region, maxWidth = 0, timeoutMs = timeoutMs)
