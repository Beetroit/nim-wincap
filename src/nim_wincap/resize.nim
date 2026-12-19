## Fast BGRA crop and area-averaging downscale helpers.

import std/math
import ./types

proc cropFrame*(frame: Frame, subRect: Rect): Frame =
  ## Crop `frame` to `subRect` (in desktop coordinates matching `frame.origin`).
  if not frame.isValid:
    raise newException(WincapError, "Cannot crop invalid frame.")
  let clipped = intersect(frame.origin, subRect)
  if clipped.isEmpty:
    raise newException(WincapError, "Crop rect does not intersect frame origin.")

  let ox = int(clipped.left - frame.origin.left)
  let oy = int(clipped.top - frame.origin.top)
  let cw = int(clipped.width)
  let ch = int(clipped.height)
  var dst = newSeq[uint8](cw * ch * 4)
  let srcStride = frame.width * 4
  let dstStride = cw * 4

  for y in 0 ..< ch:
    let sOff = (oy + y) * srcStride + ox * 4
    let dOff = y * dstStride
    copyMem(addr dst[dOff], unsafeAddr frame.bgra[sOff], dstStride)

  Frame(
    width: cw,
    height: ch,
    bgra: move(dst),
    origin: clipped,
    backend: frame.backend,
    dirtyRects: frame.dirtyRects
  )

proc downscaleFrame*(frame: Frame, maxWidth: int): Frame =
  ## Downscale `frame` so width <= maxWidth using fast box/area averaging (preserves crisp UI text).
  ## Returns a copy unchanged if maxWidth <= 0 or frame.width <= maxWidth.
  if not frame.isValid:
    raise newException(WincapError, "Cannot downscale invalid frame.")
  if maxWidth <= 0 or frame.width <= maxWidth:
    return frame

  let dstW = maxWidth
  let dstH = max(1, int(round(float(frame.height) * float(dstW) / float(frame.width))))
  let sx = float(frame.width) / float(dstW)
  let sy = float(frame.height) / float(dstH)
  var dst = newSeq[uint8](dstW * dstH * 4)
  let srcW = frame.width
  let srcH = frame.height

  for dy in 0 ..< dstH:
    let y0 = int(floor(float(dy) * sy))
    let y1 = min(srcH, max(y0 + 1, int(ceil(float(dy + 1) * sy))))
    for dx in 0 ..< dstW:
      let x0 = int(floor(float(dx) * sx))
      let x1 = min(srcW, max(x0 + 1, int(ceil(float(dx + 1) * sx))))
      var sb = 0
      var sg = 0
      var sr = 0
      var count = 0
      for y in y0 ..< y1:
        let rowOff = y * srcW * 4
        for x in x0 ..< x1:
          let off = rowOff + x * 4
          sb += int(frame.bgra[off])
          sg += int(frame.bgra[off + 1])
          sr += int(frame.bgra[off + 2])
          inc count
      let dOff = (dy * dstW + dx) * 4
      dst[dOff] = uint8(sb div count)
      dst[dOff + 1] = uint8(sg div count)
      dst[dOff + 2] = uint8(sr div count)
      dst[dOff + 3] = 255'u8

  Frame(
    width: dstW,
    height: dstH,
    bgra: move(dst),
    origin: frame.origin,
    backend: frame.backend,
    dirtyRects: frame.dirtyRects
  )
