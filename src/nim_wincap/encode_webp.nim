## Pure-Nim WebP encoder (VP8L lossless + VP8 lossy) via nimbase/image codecs.
## Imports only vp8l/vp8enc/buffer/color modules to avoid compiling unrelated codecs.
## Compile with `-d:withWebp` to opt into pure-Nim WebP encoding (disabled by default to keep binaries lean and fast).

import ./types

when defined(withWebp):
  import image/[buffer, color]
  import image/codecs/[vp8l, vp8enc]

  proc frameToRgbaImage(frame: Frame): RgbaImage =
    let count = frame.width * frame.height
    var px = newSeq[Rgba[uint8]](count)
    var off = 0
    for i in 0 ..< count:
      # Swap BGRA -> RGBA
      px[i] = Rgba[uint8](data: [frame.bgra[off + 2], frame.bgra[off + 1], frame.bgra[off], 255'u8])
      off += 4
    RgbaImage(width: uint32(frame.width), height: uint32(frame.height), pixels: move(px))

  proc encodeWebpFrame*(frame: Frame, lossless: bool = true, quality: int = 78): EncodedImage =
    ## Encode a BGRA Frame to WebP using pure-Nim VP8L (lossless) or VP8 (lossy).
    if not frame.isValid:
      raise newException(WincapError, "Cannot encode invalid frame.")
    let rgba = frameToRgbaImage(frame)
    let fmt = if lossless: ifWebpLossless else: ifWebpLossy
    var bytes: seq[uint8]
    if lossless:
      let payload = encodeVp8l(rgba)
      # Wrap VP8L payload in minimal RIFF/WEBP container.
      let padded = payload.len + (payload.len and 1)
      let riffSize = uint32(4 + 8 + padded)
      let vp8lSize = uint32(payload.len)
      bytes = newSeq[uint8](8 + int(riffSize))
      bytes[0] = uint8('R'); bytes[1] = uint8('I'); bytes[2] = uint8('F'); bytes[3] = uint8('F')
      copyMem(addr bytes[4], unsafeAddr riffSize, 4)
      bytes[8] = uint8('W'); bytes[9] = uint8('E'); bytes[10] = uint8('B'); bytes[11] = uint8('P')
      bytes[12] = uint8('V'); bytes[13] = uint8('P'); bytes[14] = uint8('8'); bytes[15] = uint8('L')
      copyMem(addr bytes[16], unsafeAddr vp8lSize, 4)
      if payload.len > 0:
        copyMem(addr bytes[20], unsafeAddr payload[0], payload.len)
    else:
      let q = max(1, min(100, quality))
      let res = encodeWebpLossy(rgba, q)
      if not res.ok:
        raise newException(WincapError, "Pure-Nim WebP lossy encode failed: " & $res.err)
      bytes = res.value

    EncodedImage(
      data: move(bytes),
      format: fmt,
      mimeType: "image/webp",
      width: frame.width,
      height: frame.height
    )

  proc webpSupported*(): bool {.inline.} = true
else:
  proc encodeWebpFrame*(frame: Frame, lossless: bool = true, quality: int = 78): EncodedImage =
    raise newException(WincapError, "WebP encoding is disabled by default; rebuild with -d:withWebp to enable it.")

  proc webpSupported*(): bool {.inline.} = false
