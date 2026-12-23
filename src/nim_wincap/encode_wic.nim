## Zero-DLL native Windows Imaging Component (WIC) JPEG and PNG encoder.
## Encodes directly in memory via IStream (no temporary files).

import std/strutils
import winim/lean
import winim/com
import winim/inc/wincodec
import ./types

{.passL: "-lole32 -loleaut32 -lwindowscodecs".}

proc ensureComInitialized(): bool =
  let hr = CoInitializeEx(nil, COINIT_MULTITHREADED)
  # S_OK / S_FALSE mean we own a matching CoUninitialize call.
  # RPC_E_CHANGED_MODE (0x80010106) means caller already initialized STA — safe to proceed.
  return hr == S_OK or hr == S_FALSE

proc checkHr(hr: HRESULT, label: string) =
  if FAILED(hr):
    raise newException(WincapError, label & " failed (HRESULT=0x" & toHex(cast[uint32](hr)) & ").")

proc readHGlobalStream(stream: ptr IStream): seq[uint8] =
  var hmem: HGLOBAL = 0
  checkHr(GetHGlobalFromStream(stream, addr hmem), "GetHGlobalFromStream")
  let sz = int(GlobalSize(hmem))
  if sz <= 0:
    raise newException(WincapError, "WIC output stream is empty.")
  let p = GlobalLock(hmem)
  if p == nil:
    raise newException(WincapError, "GlobalLock failed on WIC output stream.")
  try:
    result = newSeq[uint8](sz)
    copyMem(addr result[0], p, sz)
  finally:
    discard GlobalUnlock(hmem)

var
  gWicFactory {.threadvar.}: ptr IWICImagingFactory
  gWicComOwned {.threadvar.}: bool

proc getThreadWicFactory(): ptr IWICImagingFactory =
  if gWicFactory != nil:
    return gWicFactory
  gWicComOwned = ensureComInitialized()
  var factory: ptr IWICImagingFactory = nil
  checkHr(
    CoCreateInstance(
      unsafeAddr CLSID_WICImagingFactory,
      nil,
      CLSCTX_INPROC_SERVER,
      unsafeAddr IID_IWICImagingFactory,
      cast[ptr pointer](addr factory)
    ),
    "CoCreateInstance(WICImagingFactory)"
  )
  gWicFactory = factory
  gWicFactory

proc bgraToBgr24(bgra: openArray[uint8], width, height: int): seq[uint8] =
  let count = width * height
  result = newSeqUninitialized[uint8](count * 3)
  var si = 0
  var di = 0
  for _ in 0 ..< count:
    result[di] = bgra[si]
    result[di + 1] = bgra[si + 1]
    result[di + 2] = bgra[si + 2]
    si += 4
    di += 3

proc encodeWic*(frame: Frame, format: ImageFormat, quality: int = 80): EncodedImage =
  ## Encode a BGRA Frame to JPEG or PNG using native Windows WIC with cached thread-local factory.
  if not frame.isValid:
    raise newException(WincapError, "Cannot encode invalid frame.")
  if format notin {ifJpeg, ifPng}:
    raise newException(WincapError, "encodeWic only supports ifJpeg and ifPng, got " & $format)

  let factory = getThreadWicFactory()

  var stream: ptr IStream = nil
  checkHr(CreateStreamOnHGlobal(0, TRUE, addr stream), "CreateStreamOnHGlobal")
  defer:
    if stream != nil: discard stream.Release()

  var containerGuid =
    if format == ifJpeg: GUID_ContainerFormatJpeg
    else: GUID_ContainerFormatPng

  var encoder: ptr IWICBitmapEncoder = nil
  checkHr(factory.CreateEncoder(addr containerGuid, nil, addr encoder), "WIC CreateEncoder")
  defer:
    if encoder != nil: discard encoder.Release()

  checkHr(encoder.Initialize(stream, wICBitmapEncoderNoCache), "WIC Encoder.Initialize")

  var frameEnc: ptr IWICBitmapFrameEncode = nil
  var propBag: ptr IPropertyBag2 = nil
  checkHr(encoder.CreateNewFrame(addr frameEnc, addr propBag), "WIC CreateNewFrame")
  defer:
    if propBag != nil: discard propBag.Release()
    if frameEnc != nil: discard frameEnc.Release()

  if format == ifJpeg and propBag != nil:
    var opt: PROPBAG2
    opt.pstrName = cast[LPOLESTR](newWideCString("ImageQuality").toWideCString)
    var val: VARIANT
    val.vt = VT_R4
    val.fltVal = float32(max(1, min(100, quality))) / 100.0'f32
    discard propBag.Write(1, addr opt, addr val)

  checkHr(frameEnc.Initialize(propBag), "WIC Frame.Initialize")
  checkHr(frameEnc.SetSize(UINT(frame.width), UINT(frame.height)), "WIC Frame.SetSize")

  if format == ifJpeg:
    # Fast zero-copy path: try 32bppBGR directly (WIC JPEG ignores padding byte).
    var pixFmt32 = GUID_WICPixelFormat32bppBGR
    if SUCCEEDED(frameEnc.SetPixelFormat(addr pixFmt32)) and pixFmt32 == GUID_WICPixelFormat32bppBGR:
      let stride = frame.width * 4
      checkHr(
        frameEnc.WritePixels(UINT(frame.height), UINT(stride), UINT(frame.bgra.len), cast[ptr BYTE](unsafeAddr frame.bgra[0])),
        "WIC Frame.WritePixels(JPEG32)"
      )
    else:
      var pixFmt24 = GUID_WICPixelFormat24bppBGR
      checkHr(frameEnc.SetPixelFormat(addr pixFmt24), "WIC Frame.SetPixelFormat")
      var bgr = bgraToBgr24(frame.bgra, frame.width, frame.height)
      let stride = frame.width * 3
      checkHr(
        frameEnc.WritePixels(UINT(frame.height), UINT(stride), UINT(bgr.len), cast[ptr BYTE](addr bgr[0])),
        "WIC Frame.WritePixels(JPEG24)"
      )
  else:
    var pixFmt = GUID_WICPixelFormat32bppBGRA
    checkHr(frameEnc.SetPixelFormat(addr pixFmt), "WIC Frame.SetPixelFormat")
    let stride = frame.width * 4
    checkHr(
      frameEnc.WritePixels(UINT(frame.height), UINT(stride), UINT(frame.bgra.len), cast[ptr BYTE](unsafeAddr frame.bgra[0])),
      "WIC Frame.WritePixels(PNG)"
    )

  checkHr(frameEnc.Commit(), "WIC Frame.Commit")
  checkHr(encoder.Commit(), "WIC Encoder.Commit")

  var bytes = readHGlobalStream(stream)
  EncodedImage(
    data: move(bytes),
    format: format,
    mimeType: mimeTypeFor(format),
    width: frame.width,
    height: frame.height
  )
