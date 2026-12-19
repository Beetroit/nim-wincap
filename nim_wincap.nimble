# Package
version       = "0.1.0"
author        = "Daniel Obiorah"
description   = "Fast Windows screen capture library for Nim: DXGI Desktop Duplication (dirty rects), GDI fallback, WIC JPEG/PNG, optional pure-Nim WebP, tile-max diffing, and non-occluding annotations."
license       = "MIT"
srcDir        = "src"

# Dependencies
requires "nim >= 2.2.0"
requires "winim >= 4.0.0"
when not defined(noWebp):
  requires "image >= 0.1.1"
