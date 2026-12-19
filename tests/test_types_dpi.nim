import std/[unittest]
import ../src/nim_wincap/[types, dpi]

suite "types and dpi":
  test "rect geometry operations":
    let a = Rect(left: 10, top: 20, right: 110, bottom: 220)
    let b = Rect(left: 50, top: 100, right: 200, bottom: 300)
    check a.width == 100
    check a.height == 200
    check a.area == 20000
    check not a.isEmpty
    check a.contains(10, 20)
    check not a.contains(110, 20)

    let ix = intersect(a, b)
    check ix == Rect(left: 50, top: 100, right: 110, bottom: 220)

    let disjoint = intersect(a, Rect(left: 500, top: 500, right: 600, bottom: 600))
    check disjoint.isEmpty

    let un = unionRect(a, b)
    check un == Rect(left: 10, top: 20, right: 200, bottom: 300)

    check a.translate(-10, -20) == Rect(left: 0, top: 0, right: 100, bottom: 200)

  test "DPI awareness and monitor enumeration":
    enableDpiAwareness()
    let vd = virtualDesktopRect()
    check not vd.isEmpty
    check vd.width >= 640
    check vd.height >= 480

    let monitors = listMonitors()
    check monitors.len >= 1
    let prim = primaryMonitor()
    check not prim.rect.isEmpty
    check prim.rect.width >= 640
