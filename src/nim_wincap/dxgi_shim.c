#define COBJMACROS
#include "dxgi_shim.h"

#include <d3d11.h>
#include <dxgi1_2.h>
#include <stdlib.h>
#include <string.h>

/* Older MinGW-w64 libdxguid.a omits IID_IDXGIOutput1. */
static const GUID WINCAP_IID_IDXGIOutput1 = {
  0x00cddea8, 0x939b, 0x4b83,
  { 0xa3, 0x40, 0xa6, 0x85, 0x22, 0x66, 0x66, 0xcc }
};

struct WincapDxgiCtx {
  ID3D11Device* device;
  ID3D11DeviceContext* d3d_ctx;
  IDXGIOutputDuplication* dup;
  ID3D11Texture2D* staging;
  int32_t staging_w;
  int32_t staging_h;
  DXGI_FORMAT format;
  WincapRect output_rect;
  int32_t has_full_frame;
  uint8_t* meta_buf;
  UINT meta_cap;
};

static int64_t rect_overlap_area(WincapRect a, WincapRect b) {
  int32_t l = a.left > b.left ? a.left : b.left;
  int32_t t = a.top > b.top ? a.top : b.top;
  int32_t r = a.right < b.right ? a.right : b.right;
  int32_t bm = a.bottom < b.bottom ? a.bottom : b.bottom;
  if (r <= l || bm <= t) return 0;
  return (int64_t)(r - l) * (int64_t)(bm - t);
}

static void release_staging(WincapDxgiCtx* ctx) {
  if (ctx->staging) {
    ID3D11Texture2D_Release(ctx->staging);
    ctx->staging = NULL;
  }
  ctx->staging_w = 0;
  ctx->staging_h = 0;
}

void wincap_dxgi_destroy(WincapDxgiCtx* ctx) {
  if (!ctx) return;
  release_staging(ctx);
  if (ctx->meta_buf) {
    free(ctx->meta_buf);
    ctx->meta_buf = NULL;
    ctx->meta_cap = 0;
  }
  if (ctx->dup) {
    IDXGIOutputDuplication_Release(ctx->dup);
    ctx->dup = NULL;
  }
  if (ctx->d3d_ctx) {
    ID3D11DeviceContext_Release(ctx->d3d_ctx);
    ctx->d3d_ctx = NULL;
  }
  if (ctx->device) {
    ID3D11Device_Release(ctx->device);
    ctx->device = NULL;
  }
  free(ctx);
}

WincapDxgiCtx* wincap_dxgi_create(
  int32_t target_left,
  int32_t target_top,
  int32_t target_right,
  int32_t target_bottom,
  int32_t* out_hr
) {
  if (out_hr) *out_hr = S_OK;
  WincapRect target = { target_left, target_top, target_right, target_bottom };

  IDXGIFactory1* factory = NULL;
  HRESULT hr = CreateDXGIFactory1(&IID_IDXGIFactory1, (void**)&factory);
  if (FAILED(hr) || !factory) {
    if (out_hr) *out_hr = (int32_t)hr;
    return NULL;
  }

  IDXGIAdapter1* best_adapter = NULL;
  IDXGIOutput1* best_output1 = NULL;
  WincapRect best_rect = {0, 0, 0, 0};
  int64_t best_area = -1;

  for (UINT ai = 0; ; ai++) {
    IDXGIAdapter1* adapter = NULL;
    hr = IDXGIFactory1_EnumAdapters1(factory, ai, &adapter);
    if (hr == DXGI_ERROR_NOT_FOUND) break;
    if (FAILED(hr) || !adapter) continue;

    for (UINT oi = 0; ; oi++) {
      IDXGIOutput* output = NULL;
      hr = IDXGIAdapter1_EnumOutputs(adapter, oi, &output);
      if (hr == DXGI_ERROR_NOT_FOUND) break;
      if (FAILED(hr) || !output) continue;

      DXGI_OUTPUT_DESC desc;
      memset(&desc, 0, sizeof(desc));
      if (SUCCEEDED(IDXGIOutput_GetDesc(output, &desc)) && desc.AttachedToDesktop) {
        WincapRect orect = {
          desc.DesktopCoordinates.left,
          desc.DesktopCoordinates.top,
          desc.DesktopCoordinates.right,
          desc.DesktopCoordinates.bottom
        };
        int64_t area = rect_overlap_area(target, orect);
        if (area > best_area) {
          IDXGIOutput1* output1 = NULL;
          if (SUCCEEDED(IDXGIOutput_QueryInterface(output, &WINCAP_IID_IDXGIOutput1, (void**)&output1)) && output1) {
            if (best_output1) IDXGIOutput1_Release(best_output1);
            if (best_adapter) IDXGIAdapter1_Release(best_adapter);
            IDXGIAdapter1_AddRef(adapter);
            best_adapter = adapter;
            best_output1 = output1;
            best_rect = orect;
            best_area = area;
          }
        }
      }
      IDXGIOutput_Release(output);
    }
    IDXGIAdapter1_Release(adapter);
  }
  IDXGIFactory1_Release(factory);

  if (!best_adapter || !best_output1 || best_area <= 0) {
    if (best_output1) IDXGIOutput1_Release(best_output1);
    if (best_adapter) IDXGIAdapter1_Release(best_adapter);
    if (out_hr) *out_hr = (int32_t)DXGI_ERROR_NOT_FOUND;
    return NULL;
  }

  ID3D11Device* device = NULL;
  ID3D11DeviceContext* d3d_ctx = NULL;
  D3D_FEATURE_LEVEL fl;
  hr = D3D11CreateDevice(
    (IDXGIAdapter*)best_adapter,
    D3D_DRIVER_TYPE_UNKNOWN,
    NULL,
    0,
    NULL,
    0,
    D3D11_SDK_VERSION,
    &device,
    &fl,
    &d3d_ctx
  );
  if (FAILED(hr) || !device || !d3d_ctx) {
    IDXGIOutput1_Release(best_output1);
    IDXGIAdapter1_Release(best_adapter);
    if (out_hr) *out_hr = (int32_t)hr;
    return NULL;
  }

  IDXGIOutputDuplication* dup = NULL;
  hr = IDXGIOutput1_DuplicateOutput(best_output1, (IUnknown*)device, &dup);
  IDXGIOutput1_Release(best_output1);
  IDXGIAdapter1_Release(best_adapter);

  if (FAILED(hr) || !dup) {
    ID3D11DeviceContext_Release(d3d_ctx);
    ID3D11Device_Release(device);
    if (out_hr) *out_hr = (int32_t)hr;
    return NULL;
  }

  WincapDxgiCtx* ctx = (WincapDxgiCtx*)calloc(1, sizeof(WincapDxgiCtx));
  if (!ctx) {
    IDXGIOutputDuplication_Release(dup);
    ID3D11DeviceContext_Release(d3d_ctx);
    ID3D11Device_Release(device);
    if (out_hr) *out_hr = (int32_t)E_OUTOFMEMORY;
    return NULL;
  }
  ctx->device = device;
  ctx->d3d_ctx = d3d_ctx;
  ctx->dup = dup;
  ctx->output_rect = best_rect;
  ctx->format = DXGI_FORMAT_B8G8R8A8_UNORM;
  ctx->has_full_frame = 0;
  return ctx;
}

int32_t wincap_dxgi_get_output_rect(const WincapDxgiCtx* ctx, WincapRect* out_rect) {
  if (!ctx || !out_rect) return WINCAP_DXGI_ERROR;
  *out_rect = ctx->output_rect;
  return WINCAP_DXGI_OK;
}

static int ensure_meta_buf(WincapDxgiCtx* ctx, UINT needed) {
  if (ctx->meta_cap >= needed) return 1;
  UINT new_cap = needed < 4096 ? 4096 : needed * 2;
  uint8_t* p = (uint8_t*)realloc(ctx->meta_buf, new_cap);
  if (!p) return 0;
  ctx->meta_buf = p;
  ctx->meta_cap = new_cap;
  return 1;
}

static int ensure_staging(WincapDxgiCtx* ctx, int32_t w, int32_t h, DXGI_FORMAT fmt) {
  if (ctx->staging && ctx->staging_w == w && ctx->staging_h == h && ctx->format == fmt) {
    return 1;
  }
  release_staging(ctx);
  D3D11_TEXTURE2D_DESC desc;
  memset(&desc, 0, sizeof(desc));
  desc.Width = (UINT)w;
  desc.Height = (UINT)h;
  desc.MipLevels = 1;
  desc.ArraySize = 1;
  desc.Format = fmt;
  desc.SampleDesc.Count = 1;
  desc.Usage = D3D11_USAGE_STAGING;
  desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
  HRESULT hr = ID3D11Device_CreateTexture2D(ctx->device, &desc, NULL, &ctx->staging);
  if (FAILED(hr) || !ctx->staging) {
    return 0;
  }
  ctx->staging_w = w;
  ctx->staging_h = h;
  ctx->format = fmt;
  return 1;
}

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
) {
  if (out_dirty_count) *out_dirty_count = 0;
  if (out_total_changes) *out_total_changes = 0;
  if (out_hr) *out_hr = S_OK;
  if (!ctx || !ctx->dup || !dst) return WINCAP_DXGI_ERROR;

  int32_t cw = crop.right - crop.left;
  int32_t ch = crop.bottom - crop.top;
  if (cw <= 0 || ch <= 0 || dst_byte_len < cw * ch * 4) return WINCAP_DXGI_ERROR;

  DXGI_OUTDUPL_FRAME_INFO frame_info;
  memset(&frame_info, 0, sizeof(frame_info));
  IDXGIResource* desktop_res = NULL;
  HRESULT hr = IDXGIOutputDuplication_AcquireNextFrame(ctx->dup, timeout_ms, &frame_info, &desktop_res);
  if (hr == DXGI_ERROR_WAIT_TIMEOUT) {
    return WINCAP_DXGI_TIMEOUT;
  }
  if (hr == DXGI_ERROR_ACCESS_LOST) {
    if (out_hr) *out_hr = (int32_t)hr;
    return WINCAP_DXGI_ACCESS_LOST;
  }
  if (FAILED(hr) || !desktop_res) {
    if (out_hr) *out_hr = (int32_t)hr;
    return WINCAP_DXGI_ERROR;
  }

  int32_t status = WINCAP_DXGI_OK;
  int32_t dirty_written = 0;
  int32_t total_changes = 0;

  if (frame_info.TotalMetadataBufferSize > 0 && ensure_meta_buf(ctx, frame_info.TotalMetadataBufferSize)) {
    UINT move_size = 0;
    hr = IDXGIOutputDuplication_GetFrameMoveRects(
      ctx->dup,
      ctx->meta_cap,
      (DXGI_OUTDUPL_MOVE_RECT*)ctx->meta_buf,
      &move_size
    );
    if (SUCCEEDED(hr) && move_size > 0) {
      UINT count = move_size / (UINT)sizeof(DXGI_OUTDUPL_MOVE_RECT);
      DXGI_OUTDUPL_MOVE_RECT* moves = (DXGI_OUTDUPL_MOVE_RECT*)ctx->meta_buf;
      total_changes += (int32_t)count;
      if (out_dirty_rects && max_dirty > 0) {
        for (UINT i = 0; i < count && dirty_written < max_dirty; i++) {
          WincapRect dr = {
            moves[i].DestinationRect.left + ctx->output_rect.left,
            moves[i].DestinationRect.top + ctx->output_rect.top,
            moves[i].DestinationRect.right + ctx->output_rect.left,
            moves[i].DestinationRect.bottom + ctx->output_rect.top
          };
          if (rect_overlap_area(dr, crop) > 0) {
            out_dirty_rects[dirty_written++] = dr;
          }
        }
      }
    }

    UINT dirty_size = 0;
    hr = IDXGIOutputDuplication_GetFrameDirtyRects(
      ctx->dup,
      ctx->meta_cap,
      (RECT*)ctx->meta_buf,
      &dirty_size
    );
    if (SUCCEEDED(hr) && dirty_size > 0) {
      UINT count = dirty_size / (UINT)sizeof(RECT);
      RECT* rects = (RECT*)ctx->meta_buf;
      total_changes += (int32_t)count;
      if (out_dirty_rects && max_dirty > 0) {
        for (UINT i = 0; i < count && dirty_written < max_dirty; i++) {
          WincapRect dr = {
            rects[i].left + ctx->output_rect.left,
            rects[i].top + ctx->output_rect.top,
            rects[i].right + ctx->output_rect.left,
            rects[i].bottom + ctx->output_rect.top
          };
          if (rect_overlap_area(dr, crop) > 0) {
            out_dirty_rects[dirty_written++] = dr;
          }
        }
      }
    }
  }

  ID3D11Texture2D* tex = NULL;
  hr = IDXGIResource_QueryInterface(desktop_res, &IID_ID3D11Texture2D, (void**)&tex);
  if (FAILED(hr) || !tex) {
    if (out_hr) *out_hr = (int32_t)hr;
    IDXGIResource_Release(desktop_res);
    IDXGIOutputDuplication_ReleaseFrame(ctx->dup);
    return WINCAP_DXGI_ERROR;
  }

  D3D11_TEXTURE2D_DESC tdesc;
  ID3D11Texture2D_GetDesc(tex, &tdesc);

  int32_t src_left = crop.left - ctx->output_rect.left;
  int32_t src_top = crop.top - ctx->output_rect.top;
  int32_t src_right = crop.right - ctx->output_rect.left;
  int32_t src_bottom = crop.bottom - ctx->output_rect.top;

  if (src_left < 0) src_left = 0;
  if (src_top < 0) src_top = 0;
  if (src_right > (int32_t)tdesc.Width) src_right = (int32_t)tdesc.Width;
  if (src_bottom > (int32_t)tdesc.Height) src_bottom = (int32_t)tdesc.Height;

  int32_t copy_w = src_right - src_left;
  int32_t copy_h = src_bottom - src_top;

  if (copy_w <= 0 || copy_h <= 0 || !ensure_staging(ctx, copy_w, copy_h, tdesc.Format)) {
    status = WINCAP_DXGI_ERROR;
  } else {
    D3D11_BOX box;
    box.left = (UINT)src_left;
    box.top = (UINT)src_top;
    box.front = 0;
    box.right = (UINT)src_right;
    box.bottom = (UINT)src_bottom;
    box.back = 1;

    ID3D11DeviceContext_CopySubresourceRegion(
      ctx->d3d_ctx,
      (ID3D11Resource*)ctx->staging,
      0, 0, 0, 0,
      (ID3D11Resource*)tex,
      0,
      &box
    );

    D3D11_MAPPED_SUBRESOURCE mapped;
    memset(&mapped, 0, sizeof(mapped));
    hr = ID3D11DeviceContext_Map(ctx->d3d_ctx, (ID3D11Resource*)ctx->staging, 0, D3D11_MAP_READ, 0, &mapped);
    if (FAILED(hr) || !mapped.pData) {
      if (out_hr) *out_hr = (int32_t)hr;
      status = WINCAP_DXGI_ERROR;
    } else {
      memset(dst, 0, (size_t)cw * (size_t)ch * 4);
      int32_t dst_off_x = (ctx->output_rect.left + src_left) - crop.left;
      int32_t dst_off_y = (ctx->output_rect.top + src_top) - crop.top;
      for (int32_t y = 0; y < copy_h; y++) {
        const uint8_t* srow = (const uint8_t*)mapped.pData + (size_t)y * mapped.RowPitch;
        uint8_t* drow = dst + ((size_t)(y + dst_off_y) * (size_t)cw + (size_t)dst_off_x) * 4;
        memcpy(drow, srow, (size_t)copy_w * 4);
        for (int32_t x = 0; x < copy_w; x++) {
          drow[x * 4 + 3] = 255;
        }
      }
      ID3D11DeviceContext_Unmap(ctx->d3d_ctx, (ID3D11Resource*)ctx->staging, 0);
      ctx->has_full_frame = 1;
    }
  }

  ID3D11Texture2D_Release(tex);
  IDXGIResource_Release(desktop_res);
  IDXGIOutputDuplication_ReleaseFrame(ctx->dup);

  if (out_dirty_count) *out_dirty_count = dirty_written;
  if (out_total_changes) *out_total_changes = total_changes;
  return status;
}
