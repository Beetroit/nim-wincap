## Per-monitor DPI awareness and multi-monitor enumeration using Win32 APIs.

import winim/lean
import ./types

var dpiInitialized = false

proc enableDpiAwareness*() =
  ## Enable PER_MONITOR_AWARE_V2 DPI awareness so all capture coordinates
  ## use physical pixels across mixed-DPI monitors.
  if dpiInitialized:
    return
  dpiInitialized = true

  type SetDpiCtxFn = proc(value: pointer): WINBOOL {.stdcall.}
  let user32 = GetModuleHandleW("user32.dll")
  if user32 != 0:
    let rawFn = GetProcAddress(user32, "SetProcessDpiAwarenessContext")
    if rawFn != nil:
      let fn = cast[SetDpiCtxFn](rawFn)
      let perMonitorV2 = cast[pointer](-4'i64)
      if fn(perMonitorV2) != 0:
        return

  type SetShcoreDpiFn = proc(value: int32): HRESULT {.stdcall.}
  let shcore = LoadLibraryW("shcore.dll")
  if shcore != 0:
    let rawFn = GetProcAddress(shcore, "SetProcessDpiAwareness")
    if rawFn != nil:
      let fn = cast[SetShcoreDpiFn](rawFn)
      if fn(2) == S_OK:
        return

  discard SetProcessDPIAware()

proc virtualDesktopRect*(): types.Rect =
  ## Return the bounding rectangle of the entire virtual desktop in physical pixels.
  let vx = GetSystemMetrics(SM_XVIRTUALSCREEN)
  let vy = GetSystemMetrics(SM_YVIRTUALSCREEN)
  let vw = GetSystemMetrics(SM_CXVIRTUALSCREEN)
  let vh = GetSystemMetrics(SM_CYVIRTUALSCREEN)
  types.Rect(left: vx, top: vy, right: vx + vw, bottom: vy + vh)

type EnumState = object
  items: seq[types.MonitorInfo]

proc monitorEnumCallback(
  hMon: HMONITOR,
  hdc: HDC,
  lprcMonitor: LPRECT,
  dwData: LPARAM
): WINBOOL {.stdcall.} =
  let state = cast[ptr EnumState](dwData)
  var mi: MONITORINFOEXW
  mi.cbSize = DWORD(sizeof(MONITORINFOEXW))
  if GetMonitorInfoW(hMon, cast[LPMONITORINFO](addr mi)) != 0:
    let r = types.Rect(
      left: mi.rcMonitor.left,
      top: mi.rcMonitor.top,
      right: mi.rcMonitor.right,
      bottom: mi.rcMonitor.bottom
    )
    let isPrimary = (mi.dwFlags and MONITORINFOF_PRIMARY) != 0
    var devName = newStringOfCap(32)
    for ch in mi.szDevice:
      if ch == WCHAR(0): break
      if ch < WCHAR(128): devName.add(char(ch))
    state.items.add(types.MonitorInfo(
      index: state.items.len + 1,
      rect: r,
      isPrimary: isPrimary,
      deviceName: devName
    ))
  return TRUE

proc listMonitors*(): seq[types.MonitorInfo] =
  ## Return all physical display monitors in physical pixels (call enableDpiAwareness first).
  var state = EnumState(items: @[])
  discard EnumDisplayMonitors(0, nil, monitorEnumCallback, cast[LPARAM](addr state))
  return state.items

proc primaryMonitor*(): types.MonitorInfo =
  ## Return the primary display monitor (falls back to first monitor or virtual desktop).
  let monitors = listMonitors()
  for m in monitors:
    if m.isPrimary:
      return m
  if monitors.len > 0:
    return monitors[0]
  types.MonitorInfo(index: 1, rect: virtualDesktopRect(), isPrimary: true, deviceName: "VIRTUAL")
