#ifndef NIM_WINCAP_DXGI_SHIM_H
#define NIM_WINCAP_DXGI_SHIM_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct WincapRect {
  int32_t left;
  int32_t top;
  int32_t right;
  int32_t bottom;
} WincapRect;

typedef struct WincapDxgiCtx WincapDxgiCtx;

enum {
  WINCAP_DXGI_OK = 0,
  WINCAP_DXGI_TIMEOUT = 1,
  WINCAP_DXGI_ACCESS_LOST = 2,
  WINCAP_DXGI_ERROR = -1
};

WincapDxgiCtx* wincap_dxgi_create(
  int32_t target_left,
  int32_t target_top,
  int32_t target_right,
  int32_t target_bottom,
  int32_t* out_hr
);

void wincap_dxgi_destroy(WincapDxgiCtx* ctx);

int32_t wincap_dxgi_get_output_rect(const WincapDxgiCtx* ctx, WincapRect* out_rect);

/*
 * Acquire the next desktop frame within timeout_ms and copy `crop` (desktop coords)
 * into tightly packed top-down BGRA `dst` buffer of size crop_w * crop_h * 4.
 * If out_dirty_rects != NULL, writes up to max_dirty rects (in desktop coords)
 * and stores the total copied count in *out_dirty_count.
 * *out_total_changes reports the raw dirty+move count from DXGI.
 */
int32_t wincap_dxgi_acquire(
  WincapDxgiCtx* ctx,
  uint32_t timeout_ms,
  WincapRect crop,
  uint8_t* dst,
  int32_t dst_byte_len,
  WincapRect* out_dirty_rects,
  int32_t max_dirty,
  int32_t* out_dirty_count,
  int32_t* out_total_changes,
  int32_t* out_hr
);

/*
 * Acquire the next desktop frame within timeout_ms, crop to `crop`, and
 * optionally hardware-downscale on GPU (D3D11 VideoProcessor) directly into
 * dst_w x dst_h before staging readback. Sets *out_used_gpu_scale = 1 if GPU
 * scaling ran, 0 if full-size crop was read back instead.
 */
int32_t wincap_dxgi_acquire_scaled(
  WincapDxgiCtx* ctx,
  uint32_t timeout_ms,
  WincapRect crop,
  int32_t dst_w,
  int32_t dst_h,
  uint8_t* dst,
  int32_t dst_byte_len,
  int32_t* out_actual_w,
  int32_t* out_actual_h,
  int32_t* out_used_gpu_scale,
  WincapRect* out_dirty_rects,
  int32_t max_dirty,
  int32_t* out_dirty_count,
  int32_t* out_total_changes,
  int32_t* out_hr
);

#ifdef __cplusplus
}
#endif

#endif /* NIM_WINCAP_DXGI_SHIM_H */
