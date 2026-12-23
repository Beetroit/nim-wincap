## Action-aware RGB tile-max frame diffing and DXGI dirty-rect summarization.
## Catches small localized UI changes (like checkboxes or short text input)
## that global grayscale mean diffs miss.

import std/options
import ./types

proc summarizeDirtyRects*(dirtyRects: openArray[Rect], targetRect: Rect): DiffResult =
  ## Build a DiffResult directly from DXGI hardware dirty/move rects.
  if targetRect.isEmpty or dirtyRects.len == 0:
    return DiffResult(
      changed: false,
      changedPct: 0.0,
      maxTileDiff: 0.0,
      meanDiff: 0.0,
      roiDiff: 0.0,
      changedBbox: none(Rect)
    )

  var bbox = Rect(left: 0, top: 0, right: 0, bottom: 0)
  var dirtyArea = 0'i64
  for r in dirtyRects:
    let clipped = intersect(r, targetRect)
    if not clipped.isEmpty:
      bbox = unionRect(bbox, clipped)
      dirtyArea += clipped.area

  if bbox.isEmpty:
    return DiffResult(changed: false, changedBbox: none(Rect))

  let pct = min(100.0, (float(dirtyArea) / float(targetRect.area)) * 100.0)
  DiffResult(
    changed: true,
    changedPct: pct,
    maxTileDiff: 255.0,
    meanDiff: 0.0,
    roiDiff: 0.0,
    changedBbox: some(bbox)
  )

proc regionMeanRgbDiff(a, b: Frame, x0, y0, x1, y1, step: int): float =
  var sum = 0'i64
  var samples = 0'i64
  let stride = a.width * 4
  var y = y0
  while y < y1:
    let row = y * stride
    var x = x0
    while x < x1:
      let off = row + x * 4
      let db = abs(int(a.bgra[off]) - int(b.bgra[off]))
      let dg = abs(int(a.bgra[off + 1]) - int(b.bgra[off + 1]))
      let dr = abs(int(a.bgra[off + 2]) - int(b.bgra[off + 2]))
      sum += int64(max(db, max(dg, dr)))
      inc samples
      x += step
    y += step
  if samples == 0: 0.0 else: float(sum) / float(samples)

proc diffFrames*(
  a, b: Frame,
  tileCols: int = 16,
  tileRows: int = 9,
  tileThreshold: float = 2.0,
  roi: Option[Rect] = none(Rect),
  roiThreshold: float = 1.5,
  sampleStep: int = 2
): DiffResult =
  ## Compare two same-sized BGRA frames using max-channel RGB tile diffs plus optional action-ROI diff.
  if not a.isValid or not b.isValid:
    raise newException(WincapError, "Cannot diff invalid frame.")
  if a.width != b.width or a.height != b.height:
    # Size change always counts as changed.
    return DiffResult(
      changed: true,
      changedPct: 100.0,
      maxTileDiff: 255.0,
      meanDiff: 255.0,
      roiDiff: 0.0,
      changedBbox: some(b.origin)
    )

  let cols = max(1, min(tileCols, a.width))
  let rows = max(1, min(tileRows, a.height))
  let step = max(1, sampleStep)

  var maxTile = 0.0
  var totalTileSum = 0.0
  var changedTiles = 0
  var bbox = Rect(left: 0, top: 0, right: 0, bottom: 0)

  for tr in 0 ..< rows:
    let y0 = (tr * a.height) div rows
    let y1 = ((tr + 1) * a.height) div rows
    for tc in 0 ..< cols:
      let x0 = (tc * a.width) div cols
      let x1 = ((tc + 1) * a.width) div cols
      let d = regionMeanRgbDiff(a, b, x0, y0, x1, y1, step)
      totalTileSum += d
      if d > maxTile:
        maxTile = d
      if d >= tileThreshold:
        inc changedTiles
        let tileRect = Rect(
          left: a.origin.left + int32(x0),
          top: a.origin.top + int32(y0),
          right: a.origin.left + int32(x1),
          bottom: a.origin.top + int32(y1)
        )
        bbox = unionRect(bbox, tileRect)

  var roiDelta = 0.0
  var roiChanged = false
  if roi.isSome:
    let clipped = intersect(a.origin, roi.get())
    if not clipped.isEmpty:
      let rx0 = int(clipped.left - a.origin.left)
      let ry0 = int(clipped.top - a.origin.top)
      let rx1 = int(clipped.right - a.origin.left)
      let ry1 = int(clipped.bottom - a.origin.top)
      roiDelta = regionMeanRgbDiff(a, b, rx0, ry0, rx1, ry1, 1)
      if roiDelta >= roiThreshold:
        roiChanged = true
        bbox = unionRect(bbox, clipped)

  let totalTiles = cols * rows
  let pct = (float(changedTiles) / float(totalTiles)) * 100.0
  let mean = totalTileSum / float(totalTiles)
  DiffResult(
    changed: (changedTiles > 0) or roiChanged,
    changedPct: pct,
    maxTileDiff: maxTile,
    meanDiff: mean,
    roiDiff: roiDelta,
    changedBbox: (if bbox.isEmpty: none(Rect) else: some(bbox))
  )

proc frameHash64*(frame: Frame, stride: int = 4): uint64 {.gcsafe.} =
  ## Fast strided FNV-1a 64-bit hash over BGR pixels for O(1) unchanged-frame identity checks.
  if not frame.isValid:
    return 0'u64
  var h = 14695981039346656037'u64
  let prime = 1099511628211'u64
  let step = max(1, stride)
  let total = frame.width * frame.height
  var i = 0
  while i < total:
    let off = i * 4
    let v = uint64(frame.bgra[off]) or (uint64(frame.bgra[off + 1]) shl 8) or (uint64(frame.bgra[off + 2]) shl 16)
    h = (h xor v) * prime
    i += step
  h = (h xor uint64(frame.width)) * prime
  h = (h xor uint64(frame.height)) * prime
  h

proc computeDeltaCrop*(prev, curr: Frame, padPx: int32 = 32,
                       maxAreaRatio: float = 0.35,
                       tileCols: int = 16, tileRows: int = 9,
                       tileThreshold: float = 2.0): DeltaCropPlan {.gcsafe.} =
  ## Decide whether to skip (unchanged), crop only the dirty bounding box (delta),
  ## or send the full frame. Uses DXGI dirty rects when available and matching curr.origin.
  if not prev.isValid or not curr.isValid or prev.width != curr.width or prev.height != curr.height or prev.origin != curr.origin:
    return DeltaCropPlan(kind: dckFull, crop: curr.origin, areaRatio: 1.0, changedPct: 100.0)

  var diff = diffFrames(prev, curr, tileCols = tileCols, tileRows = tileRows, tileThreshold = tileThreshold)
  if curr.backend == cbDxgi and curr.dirtyRects.len > 0:
    let dxgiDiff = summarizeDirtyRects(curr.dirtyRects, curr.origin)
    if dxgiDiff.changed and dxgiDiff.changedBbox.isSome:
      # Prefer tighter DXGI dirty bbox only when diffFrames agrees the image actually changed.
      if diff.changed and dxgiDiff.changedBbox.get().area < diff.changedBbox.get().area:
        diff.changedBbox = dxgiDiff.changedBbox
        diff.changedPct = dxgiDiff.changedPct

  if not diff.changed or diff.changedBbox.isNone:
    return DeltaCropPlan(kind: dckUnchanged, crop: Rect(), areaRatio: 0.0, changedPct: 0.0)

  let rawBox = diff.changedBbox.get()
  let padded = Rect(
    left: rawBox.left - padPx,
    top: rawBox.top - padPx,
    right: rawBox.right + padPx,
    bottom: rawBox.bottom + padPx
  )
  let clipped = intersect(curr.origin, padded)
  if clipped.isEmpty:
    return DeltaCropPlan(kind: dckFull, crop: curr.origin, areaRatio: 1.0, changedPct: diff.changedPct)

  let totalArea = max(1'i64, curr.origin.area)
  let ratio = float(clipped.area) / float(totalArea)
  if ratio <= maxAreaRatio:
    DeltaCropPlan(kind: dckDelta, crop: clipped, areaRatio: ratio, changedPct: diff.changedPct)
  else:
    DeltaCropPlan(kind: dckFull, crop: curr.origin, areaRatio: ratio, changedPct: diff.changedPct)
