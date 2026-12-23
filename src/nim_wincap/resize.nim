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
  var dst = newSeqUninitialized[uint8](cw * ch * 4)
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
  var dst = newSeqUninitialized[uint8](dstW * dstH * 4)
  let srcW = frame.width
  let srcH = frame.height

  # Fast integer exact-ratio path (e.g. 3840->1920 = 2x, 3840->1280 = 3x)
  if (srcW mod dstW) == 0 and (srcH mod dstH) == 0:
    let fx = srcW div dstW
    let fy = srcH div dstH
    let count = uint32(fx * fy)
    let srcRowStride = srcW * 4
    if fx == 3 and fy == 3:
      for dy in 0 ..< dstH:
        let r0 = (dy * 3) * srcRowStride
        let r1 = r0 + srcRowStride
        let r2 = r1 + srcRowStride
        let dstRow = dy * dstW * 4
        for dx in 0 ..< dstW:
          let sx = dx * 12
          let sb = uint32(frame.bgra[r0+sx]) + frame.bgra[r0+sx+4] + frame.bgra[r0+sx+8] +
                   frame.bgra[r1+sx] + frame.bgra[r1+sx+4] + frame.bgra[r1+sx+8] +
                   frame.bgra[r2+sx] + frame.bgra[r2+sx+4] + frame.bgra[r2+sx+8]
          let sg = uint32(frame.bgra[r0+sx+1]) + frame.bgra[r0+sx+5] + frame.bgra[r0+sx+9] +
                   frame.bgra[r1+sx+1] + frame.bgra[r1+sx+5] + frame.bgra[r1+sx+9] +
                   frame.bgra[r2+sx+1] + frame.bgra[r2+sx+5] + frame.bgra[r2+sx+9]
          let sr = uint32(frame.bgra[r0+sx+2]) + frame.bgra[r0+sx+6] + frame.bgra[r0+sx+10] +
                   frame.bgra[r1+sx+2] + frame.bgra[r1+sx+6] + frame.bgra[r1+sx+10] +
                   frame.bgra[r2+sx+2] + frame.bgra[r2+sx+6] + frame.bgra[r2+sx+10]
          let dOff = dstRow + dx * 4
          dst[dOff] = uint8(sb div 9'u32)
          dst[dOff + 1] = uint8(sg div 9'u32)
          dst[dOff + 2] = uint8(sr div 9'u32)
          dst[dOff + 3] = 255'u8
    elif fx == 2 and fy == 2:
      for dy in 0 ..< dstH:
        let r0 = (dy * 2) * srcRowStride
        let r1 = r0 + srcRowStride
        let dstRow = dy * dstW * 4
        for dx in 0 ..< dstW:
          let sx = dx * 8
          let sb = uint32(frame.bgra[r0+sx]) + frame.bgra[r0+sx+4] + frame.bgra[r1+sx] + frame.bgra[r1+sx+4]
          let sg = uint32(frame.bgra[r0+sx+1]) + frame.bgra[r0+sx+5] + frame.bgra[r1+sx+1] + frame.bgra[r1+sx+5]
          let sr = uint32(frame.bgra[r0+sx+2]) + frame.bgra[r0+sx+6] + frame.bgra[r1+sx+2] + frame.bgra[r1+sx+6]
          let dOff = dstRow + dx * 4
          dst[dOff] = uint8(sb shr 2)
          dst[dOff + 1] = uint8(sg shr 2)
          dst[dOff + 2] = uint8(sr shr 2)
          dst[dOff + 3] = 255'u8
    else:
      for dy in 0 ..< dstH:
        let sy0 = dy * fy
        let dstRow = dy * dstW * 4
        for dx in 0 ..< dstW:
          let sx0 = dx * fx
          var sb, sg, sr: uint32 = 0
          for y in sy0 ..< (sy0 + fy):
            let rowOff = y * srcRowStride
            for x in sx0 ..< (sx0 + fx):
              let off = rowOff + x * 4
              sb += uint32(frame.bgra[off])
              sg += uint32(frame.bgra[off + 1])
              sr += uint32(frame.bgra[off + 2])
          let dOff = dstRow + dx * 4
          dst[dOff] = uint8(sb div count)
          dst[dOff + 1] = uint8(sg div count)
          dst[dOff + 2] = uint8(sr div count)
          dst[dOff + 3] = 255'u8
  else:
    # Precompute integer X span bounds once (eliminates floor/ceil float math inside inner loop).
    let sx = float(srcW) / float(dstW)
    let sy = float(srcH) / float(dstH)
    var x0Arr = newSeqUninitialized[int](dstW)
    var x1Arr = newSeqUninitialized[int](dstW)
    for dx in 0 ..< dstW:
      let x0 = int(floor(float(dx) * sx))
      x0Arr[dx] = x0
      x1Arr[dx] = min(srcW, max(x0 + 1, int(ceil(float(dx + 1) * sx))))

    for dy in 0 ..< dstH:
      let y0 = int(floor(float(dy) * sy))
      let y1 = min(srcH, max(y0 + 1, int(ceil(float(dy + 1) * sy))))
      let dyOff = dy * dstW * 4
      for dx in 0 ..< dstW:
        let x0 = x0Arr[dx]
        let x1 = x1Arr[dx]
        var sb, sg, sr: uint32 = 0
        var count: uint32 = 0
        for y in y0 ..< y1:
          let rowOff = y * srcW * 4
          for x in x0 ..< x1:
            let off = rowOff + x * 4
            sb += uint32(frame.bgra[off])
            sg += uint32(frame.bgra[off + 1])
            sr += uint32(frame.bgra[off + 2])
            inc count
        let dOff = dyOff + dx * 4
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
