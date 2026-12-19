# nim-wincap

Fast, zero-DLL Windows screen capture library for Nim:

- **DXGI Desktop Duplication** (`d3d11.h` + `dxgi1_2.h` via an embedded C shim) with hardware dirty/move rects and automatic `DXGI_ERROR_ACCESS_LOST` recovery
- **GDI `BitBlt` fallback** with reusable memory DC / DIB section
- **Per-monitor DPI awareness** (`PER_MONITOR_AWARE_V2`) and multi-adapter virtual desktop enumeration
- **Zero-DLL encoding:** native Windows **WIC** JPEG/PNG plus pure-Nim **WebP** (lossless VP8L & lossy VP8 via `nimbase/image`, opt-out with `-d:noWebp`)
- **Action-aware diffing:** DXGI dirty-rect aggregation + tile-max RGB & action-ROI diffing (catches small UI changes like checkboxes that global grayscale averages miss)
- **Non-occluding annotations:** hollow corner brackets around click targets, separate cursor markers, and optional dashed `0..1000` grid with built-in 5×7 bitmap font

## License

MIT
