import std/[unittest]
import ../src/nim_wincap/[types, encode_wic, encode_webp]
when defined(withWebp):
  import image/codecs/vp8l

proc makeTestUiFrame(w, h: int): Frame =
  var buf = newSeq[uint8](w * h * 4)
  for y in 0 ..< h:
    for x in 0 ..< w:
      var b = 250'u8; var g = 247'u8; var r = 245'u8
      if y < 32:
        b = 44; g = 36; r = 32
      elif x < 80:
        b = 240; g = 232; r = 228
      elif y > 60 and y < 120 and x > 120 and x < 240:
        b = 220; g = 100; r = 50
      let off = (y * w + x) * 4
      buf[off] = b; buf[off + 1] = g; buf[off + 2] = r; buf[off + 3] = 255'u8
  Frame(width: w, height: h, bgra: move(buf), origin: Rect(left: 0, top: 0, right: int32(w), bottom: int32(h)), backend: cbGdi)

suite "encoders":
  test "WIC encodes valid JPEG and PNG in memory":
    let f = makeTestUiFrame(320, 180)
    let jpg = encodeWic(f, ifJpeg, quality = 80)
    check jpg.format == ifJpeg
    check jpg.mimeType == "image/jpeg"
    check jpg.data.len > 100
    # JPEG SOI magic: FF D8 FF
    check jpg.data[0] == 0xFF'u8 and jpg.data[1] == 0xD8'u8 and jpg.data[2] == 0xFF'u8

    let png = encodeWic(f, ifPng)
    check png.format == ifPng
    check png.mimeType == "image/png"
    check png.data.len > 100
    # PNG magic: 89 50 4E 47
    check png.data[0] == 0x89'u8 and png.data[1] == 0x50'u8 and png.data[2] == 0x4E'u8 and png.data[3] == 0x47'u8

  when defined(withWebp):
    test "pure-Nim WebP encodes lossless VP8L and lossy VP8 with valid roundtrip":
      let f = makeTestUiFrame(320, 180)
      let wl = encodeWebpFrame(f, lossless = true)
      check wl.mimeType == "image/webp"
      check wl.data.len > 20
      check char(wl.data[0]) == 'R' and char(wl.data[8]) == 'W' and char(wl.data[15]) == 'L'
      check decodeWebp(wl.data).ok

      let wy = encodeWebpFrame(f, lossless = false, quality = 78)
      check wy.mimeType == "image/webp"
      check wy.data.len > 20
      check char(wy.data[0]) == 'R' and char(wy.data[8]) == 'W'
      check decodeWebp(wy.data).ok
  else:
    test "WebP is disabled by default without -d:withWebp":
      check not webpSupported()
