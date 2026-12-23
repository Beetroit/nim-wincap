## Core types for nim-wincap.

import std/options

type
  WincapError* = object of CatchableError

  Rect* = object
    left*: int32
    top*: int32
    right*: int32
    bottom*: int32

  Point* = object
    x*: int32
    y*: int32

  MonitorInfo* = object
    index*: int
    rect*: Rect
    isPrimary*: bool
    deviceName*: string

  CaptureBackend* = enum
    cbAuto = "auto"
    cbDxgi = "dxgi"
    cbGdi = "gdi"

  ImageFormat* = enum
    ifWebpLossless = "webp_lossless"
    ifWebpLossy = "webp_lossy"
    ifJpeg = "jpeg"
    ifPng = "png"

  Frame* = object
    width*: int
    height*: int
    ## Top-down tightly packed BGRA (4 bytes per pixel, stride = width * 4).
    bgra*: seq[uint8]
    origin*: Rect
    backend*: CaptureBackend
    dirtyRects*: seq[Rect]

  DiffResult* = object
    changed*: bool
    changedPct*: float
    maxTileDiff*: float
    meanDiff*: float
    roiDiff*: float
    changedBbox*: Option[Rect]

  DeltaCropKind* = enum
    dckFull = "full"
    dckDelta = "delta"
    dckUnchanged = "unchanged"

  DeltaCropPlan* = object
    kind*: DeltaCropKind
    crop*: Rect
    areaRatio*: float
    changedPct*: float

  MarkerStyle* = enum
    msNone
    msBracket   ## Hollow corner brackets around target (never covers small controls)
    msRing      ## Thin hollow ring around target

  GridMode* = enum
    gmNormalized = "normalized"  ## 0..1000 labels (legacy)
    gmPhysical = "physical"      ## Physical desktop pixel coordinates from frame.origin

  AnnotateOptions* = object
    drawGrid*: bool
    gridMode*: GridMode         ## Coordinate system for grid labels (default normalized)
    gridStep*: int              ## Step size (0..1000 for normalized; physical px for physical, <=0 auto)
    clickPos*: Option[Point]    ## Physical desktop coordinate
    cursorPos*: Option[Point]   ## Physical desktop coordinate
    markerStyle*: MarkerStyle
    markerRadius*: int          ## Default 15 px on output image

  EncodedImage* = object
    data*: seq[uint8]
    format*: ImageFormat
    mimeType*: string
    width*: int
    height*: int

  CaptureResult* = object
    frame*: Frame
    encoded*: EncodedImage
    elapsedMs*: int
    dirtyRectCount*: int

proc width*(r: Rect): int32 {.inline.} =
  max(0'i32, r.right - r.left)

proc height*(r: Rect): int32 {.inline.} =
  max(0'i32, r.bottom - r.top)

proc isEmpty*(r: Rect): bool {.inline.} =
  r.width <= 0 or r.height <= 0

proc contains*(r: Rect, x, y: int32): bool {.inline.} =
  x >= r.left and x < r.right and y >= r.top and y < r.bottom

proc intersect*(a, b: Rect): Rect {.inline.} =
  let l = max(a.left, b.left)
  let t = max(a.top, b.top)
  let r = min(a.right, b.right)
  let bm = min(a.bottom, b.bottom)
  if r <= l or bm <= t:
    return Rect(left: 0, top: 0, right: 0, bottom: 0)
  Rect(left: l, top: t, right: r, bottom: bm)

proc unionRect*(a, b: Rect): Rect {.inline.} =
  if a.isEmpty: return b
  if b.isEmpty: return a
  Rect(
    left: min(a.left, b.left),
    top: min(a.top, b.top),
    right: max(a.right, b.right),
    bottom: max(a.bottom, b.bottom)
  )

proc translate*(r: Rect, dx, dy: int32): Rect {.inline.} =
  Rect(
    left: r.left + dx,
    top: r.top + dy,
    right: r.right + dx,
    bottom: r.bottom + dy
  )

proc area*(r: Rect): int64 {.inline.} =
  int64(r.width) * int64(r.height)

proc isValid*(f: Frame): bool {.inline.} =
  f.width > 0 and f.height > 0 and f.bgra.len == f.width * f.height * 4

proc mimeTypeFor*(fmt: ImageFormat): string {.inline.} =
  case fmt
  of ifWebpLossless, ifWebpLossy: "image/webp"
  of ifJpeg: "image/jpeg"
  of ifPng: "image/png"

proc defaultAnnotateOptions*(): AnnotateOptions =
  AnnotateOptions(
    drawGrid: false,
    gridMode: gmNormalized,
    gridStep: 100,
    clickPos: none(Point),
    cursorPos: none(Point),
    markerStyle: msBracket,
    markerRadius: 15
  )
