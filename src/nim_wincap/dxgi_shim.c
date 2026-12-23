#define COBJMACROS
#include "dxgi_shim.h"

#include <d3d11.h>
#include <dxgi1_2.h>
#include <stdlib.h>
#include <string.h>

/* Older MinGW-w64 libdxguid.a omits some DXGI/D3D11 video GUIDs. */
static const GUID WINCAP_IID_IDXGIOutput1 = {
  0x00cddea8, 0x939b, 0x4b83,
  { 0xa3, 0x40, 0xa6, 0x85, 0x22, 0x66, 0x66, 0xcc }
};
static const GUID WINCAP_IID_ID3D11VideoDevice = {
  0x10EC4D5B, 0x975A, 0x4689,
  { 0xB9, 0xE4, 0xD0, 0xAA, 0xC3, 0x0F, 0xE3, 0x33 }
};
static const GUID WINCAP_IID_ID3D11VideoContext = {
  0x61F21C45, 0x3C0E, 0x4a74,
  { 0x9C, 0xEA, 0x67, 0x10, 0x0D, 0x9A, 0xD5, 0xE4 }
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
  /* Lazy D3D11 VideoProcessor resources for GPU crop+downscale */
  ID3D11VideoDevice* vid_dev;
  ID3D11VideoContext* vid_ctx;
  ID3D11VideoProcessorEnumerator* vp_enum;
  ID3D11VideoProcessor* vp;
  ID3D11Texture2D* vp_out_tex;
  ID3D11VideoProcessorOutputView* vp_out_view;
  int32_t vp_src_w, vp_src_h;
  int32_t vp_dst_w, vp_dst_h;
  DXGI_FORMAT vp_fmt;
  int32_t vp_unavailable;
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

static void release_vp(WincapDxgiCtx* ctx) {
  if (ctx->vp_out_view) {
    ID3D11VideoProcessorOutputView_Release(ctx->vp_out_view);
    ctx->vp_out_view = NULL;
  }
  if (ctx->vp_out_tex) {
    ID3D11Texture2D_Release(ctx->vp_out_tex);
    ctx->vp_out_tex = NULL;
  }
  if (ctx->vp) {
    ID3D11VideoProcessor_Release(ctx->vp);
    ctx->vp = NULL;
  }
  if (ctx->vp_enum) {
    ID3D11VideoProcessorEnumerator_Release(ctx->vp_enum);
    ctx->vp_enum = NULL;
  }
  ctx->vp_src_w = ctx->vp_src_h = 0;
  ctx->vp_dst_w = ctx->vp_dst_h = 0;
}

void wincap_dxgi_destroy(WincapDxgiCtx* ctx) {
  if (!ctx) return;
  release_vp(ctx);
  if (ctx->vid_ctx) {
    ID3D11VideoContext_Release(ctx->vid_ctx);
    ctx->vid_ctx = NULL;
  }
  if (ctx->vid_dev) {
    ID3D11VideoDevice_Release(ctx->vid_dev);
    ctx->vid_dev = NULL;
  }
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

static void force_opaque_row(uint8_t* drow, int32_t copy_w) {
  int32_t qwords = copy_w / 2;
  uint64_t* p64 = (uint64_t*)drow;
  for (int32_t k = 0; k < qwords; k++) {
    p64[k] |= 0xFF000000FF000000ULL;
  }
  if (copy_w & 1) {
    drow[(copy_w - 1) * 4 + 3] = 255;
  }
}

static int ensure_vp(WincapDxgiCtx* ctx, int32_t src_w, int32_t src_h, int32_t dst_w, int32_t dst_h, DXGI_FORMAT fmt) {
  if (ctx->vp_unavailable) return 0;
  if (!ctx->vid_dev) {
    HRESULT hr = ID3D11Device_QueryInterface(ctx->device, &WINCAP_IID_ID3D11VideoDevice, (void**)&ctx->vid_dev);
    if (FAILED(hr) || !ctx->vid_dev) { ctx->vp_unavailable = 1; return 0; }
  }
  if (!ctx->vid_ctx) {
    HRESULT hr = ID3D11DeviceContext_QueryInterface(ctx->d3d_ctx, &WINCAP_IID_ID3D11VideoContext, (void**)&ctx->vid_ctx);
    if (FAILED(hr) || !ctx->vid_ctx) { ctx->vp_unavailable = 1; return 0; }
  }
  if (ctx->vp && ctx->vp_enum && ctx->vp_out_tex && ctx->vp_out_view &&
      ctx->vp_src_w == src_w && ctx->vp_src_h == src_h &&
      ctx->vp_dst_w == dst_w && ctx->vp_dst_h == dst_h && ctx->vp_fmt == fmt) {
    return 1;
  }
  release_vp(ctx);

  D3D11_VIDEO_PROCESSOR_CONTENT_DESC cd;
  memset(&cd, 0, sizeof(cd));
  cd.InputFrameFormat = D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE;
  cd.InputWidth = (UINT)src_w;
  cd.InputHeight = (UINT)src_h;
  cd.OutputWidth = (UINT)dst_w;
  cd.OutputHeight = (UINT)dst_h;
  cd.Usage = D3D11_VIDEO_USAGE_OPTIMAL_SPEED;

  HRESULT hr = ID3D11VideoDevice_CreateVideoProcessorEnumerator(ctx->vid_dev, &cd, &ctx->vp_enum);
  if (FAILED(hr) || !ctx->vp_enum) { release_vp(ctx); return 0; }

  hr = ID3D11VideoDevice_CreateVideoProcessor(ctx->vid_dev, ctx->vp_enum, 0, &ctx->vp);
  if (FAILED(hr) || !ctx->vp) { release_vp(ctx); return 0; }

  D3D11_TEXTURE2D_DESC td;
  memset(&td, 0, sizeof(td));
  td.Width = (UINT)dst_w;
  td.Height = (UINT)dst_h;
  td.MipLevels = 1;
  td.ArraySize = 1;
  td.Format = fmt;
  td.SampleDesc.Count = 1;
  td.Usage = D3D11_USAGE_DEFAULT;
  td.BindFlags = D3D11_BIND_RENDER_TARGET;
  hr = ID3D11Device_CreateTexture2D(ctx->device, &td, NULL, &ctx->vp_out_tex);
  if (FAILED(hr) || !ctx->vp_out_tex) { release_vp(ctx); return 0; }

  D3D11_VIDEO_PROCESSOR_OUTPUT_VIEW_DESC ovd;
  memset(&ovd, 0, sizeof(ovd));
  ovd.ViewDimension = D3D11_VPOV_DIMENSION_TEXTURE2D;
  ovd.Texture2D.MipSlice = 0;
  hr = ID3D11VideoDevice_CreateVideoProcessorOutputView(
    ctx->vid_dev, (ID3D11Resource*)ctx->vp_out_tex, ctx->vp_enum, &ovd, &ctx->vp_out_view
  );
  if (FAILED(hr) || !ctx->vp_out_view) { release_vp(ctx); return 0; }

  ctx->vp_src_w = src_w;
  ctx->vp_src_h = src_h;
  ctx->vp_dst_w = dst_w;
  ctx->vp_dst_h = dst_h;
  ctx->vp_fmt = fmt;
  return 1;
}

static int copy_texture_to_buf(
  WincapDxgiCtx* ctx,
  ID3D11Texture2D* src_tex,
  int32_t copy_w,
  int32_t copy_h,
  int32_t buf_w,
  int32_t buf_h,
  int32_t dst_off_x,
  int32_t dst_off_y,
  const D3D11_BOX* box,
  uint8_t* dst,
  int32_t* out_hr
) {
  D3D11_MAPPED_SUBRESOURCE mapped;
  memset(&mapped, 0, sizeof(mapped));
  if (box) {
    ID3D11DeviceContext_CopySubresourceRegion(
      ctx->d3d_ctx, (ID3D11Resource*)ctx->staging, 0, 0, 0, 0, (ID3D11Resource*)src_tex, 0, box
    );
  } else {
    ID3D11DeviceContext_CopyResource(ctx->d3d_ctx, (ID3D11Resource*)ctx->staging, (ID3D11Resource*)src_tex);
  }
  HRESULT hr = ID3D11DeviceContext_Map(ctx->d3d_ctx, (ID3D11Resource*)ctx->staging, 0, D3D11_MAP_READ, 0, &mapped);
  if (FAILED(hr) || !mapped.pData) {
    if (out_hr) *out_hr = (int32_t)hr;
    return 0;
  }
  if (!(copy_w == buf_w && copy_h == buf_h && dst_off_x == 0 && dst_off_y == 0)) {
    memset(dst, 0, (size_t)buf_w * (size_t)buf_h * 4);
  }
  for (int32_t y = 0; y < copy_h; y++) {
    const uint8_t* srow = (const uint8_t*)mapped.pData + (size_t)y * mapped.RowPitch;
    uint8_t* drow = dst + ((size_t)(y + dst_off_y) * (size_t)buf_w + (size_t)dst_off_x) * 4;
    memcpy(drow, srow, (size_t)copy_w * 4);
    force_opaque_row(drow, copy_w);
  }
  ID3D11DeviceContext_Unmap(ctx->d3d_ctx, (ID3D11Resource*)ctx->staging, 0);
  return 1;
}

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
) {
  if (out_dirty_count) *out_dirty_count = 0;
  if (out_total_changes) *out_total_changes = 0;
  if (out_used_gpu_scale) *out_used_gpu_scale = 0;
  if (out_actual_w) *out_actual_w = 0;
  if (out_actual_h) *out_actual_h = 0;
  if (out_hr) *out_hr = S_OK;
  if (!ctx || !ctx->dup || !dst) return WINCAP_DXGI_ERROR;

  int32_t cw = crop.right - crop.left;
  int32_t ch = crop.bottom - crop.top;
  if (cw <= 0 || ch <= 0) return WINCAP_DXGI_ERROR;

  int want_scale = (dst_w > 0 && dst_h > 0 && (dst_w < cw || dst_h < ch));
  int32_t min_bytes = want_scale ? (dst_w * dst_h * 4) : (cw * ch * 4);
  if (dst_byte_len < min_bytes) return WINCAP_DXGI_ERROR;

  DXGI_OUTDUPL_FRAME_INFO frame_info;
  memset(&frame_info, 0, sizeof(frame_info));
  IDXGIResource* desktop_res = NULL;
  HRESULT hr = IDXGIOutputDuplication_AcquireNextFrame(ctx->dup, timeout_ms, &frame_info, &desktop_res);
  if (hr == DXGI_ERROR_WAIT_TIMEOUT) return WINCAP_DXGI_TIMEOUT;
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
    hr = IDXGIOutputDuplication_GetFrameMoveRects(ctx->dup, ctx->meta_cap, (DXGI_OUTDUPL_MOVE_RECT*)ctx->meta_buf, &move_size);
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
          if (rect_overlap_area(dr, crop) > 0) out_dirty_rects[dirty_written++] = dr;
        }
      }
    }
    UINT dirty_size = 0;
    hr = IDXGIOutputDuplication_GetFrameDirtyRects(ctx->dup, ctx->meta_cap, (RECT*)ctx->meta_buf, &dirty_size);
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
          if (rect_overlap_area(dr, crop) > 0) out_dirty_rects[dirty_written++] = dr;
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

  int used_gpu = 0;
  if (want_scale && copy_w == cw && copy_h == ch &&
      ensure_vp(ctx, (int32_t)tdesc.Width, (int32_t)tdesc.Height, dst_w, dst_h, tdesc.Format) &&
      ensure_staging(ctx, dst_w, dst_h, tdesc.Format)) {
    D3D11_VIDEO_PROCESSOR_INPUT_VIEW_DESC ivd;
    memset(&ivd, 0, sizeof(ivd));
    ivd.ViewDimension = D3D11_VPIV_DIMENSION_TEXTURE2D;
    ivd.Texture2D.MipSlice = 0;
    ID3D11VideoProcessorInputView* in_view = NULL;
    hr = ID3D11VideoDevice_CreateVideoProcessorInputView(
      ctx->vid_dev, (ID3D11Resource*)tex, ctx->vp_enum, &ivd, &in_view
    );
    if (SUCCEEDED(hr) && in_view) {
      RECT srect = { src_left, src_top, src_right, src_bottom };
      RECT drect = { 0, 0, dst_w, dst_h };
      ID3D11VideoContext_VideoProcessorSetStreamSourceRect(ctx->vid_ctx, ctx->vp, 0, TRUE, &srect);
      ID3D11VideoContext_VideoProcessorSetStreamDestRect(ctx->vid_ctx, ctx->vp, 0, TRUE, &drect);
      ID3D11VideoContext_VideoProcessorSetOutputTargetRect(ctx->vid_ctx, ctx->vp, TRUE, &drect);
      D3D11_VIDEO_PROCESSOR_STREAM stream;
      memset(&stream, 0, sizeof(stream));
      stream.Enable = TRUE;
      stream.pInputSurface = in_view;
      hr = ID3D11VideoContext_VideoProcessorBlt(ctx->vid_ctx, ctx->vp, ctx->vp_out_view, 0, 1, &stream);
      ID3D11VideoProcessorInputView_Release(in_view);
      if (SUCCEEDED(hr) && copy_texture_to_buf(ctx, ctx->vp_out_tex, dst_w, dst_h, dst_w, dst_h, 0, 0, NULL, dst, out_hr)) {
        used_gpu = 1;
        if (out_actual_w) *out_actual_w = dst_w;
        if (out_actual_h) *out_actual_h = dst_h;
        ctx->has_full_frame = 1;
      }
    }
  }

  if (!used_gpu) {
    if (dst_byte_len < cw * ch * 4 || copy_w <= 0 || copy_h <= 0 || !ensure_staging(ctx, copy_w, copy_h, tdesc.Format)) {
      status = WINCAP_DXGI_ERROR;
    } else {
      D3D11_BOX box = { (UINT)src_left, (UINT)src_top, 0, (UINT)src_right, (UINT)src_bottom, 1 };
      int32_t dst_off_x = (ctx->output_rect.left + src_left) - crop.left;
      int32_t dst_off_y = (ctx->output_rect.top + src_top) - crop.top;
      if (copy_texture_to_buf(ctx, tex, copy_w, copy_h, cw, ch, dst_off_x, dst_off_y, &box, dst, out_hr)) {
        if (out_actual_w) *out_actual_w = cw;
        if (out_actual_h) *out_actual_h = ch;
        ctx->has_full_frame = 1;
      } else {
        status = WINCAP_DXGI_ERROR;
      }
    }
  }

  ID3D11Texture2D_Release(tex);
  IDXGIResource_Release(desktop_res);
  IDXGIOutputDuplication_ReleaseFrame(ctx->dup);

  if (out_used_gpu_scale) *out_used_gpu_scale = used_gpu;
  if (out_dirty_count) *out_dirty_count = dirty_written;
  if (out_total_changes) *out_total_changes = total_changes;
  return status;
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
  return wincap_dxgi_acquire_scaled(
    ctx, timeout_ms, crop, 0, 0, dst, dst_byte_len,
    NULL, NULL, NULL, out_dirty_rects, max_dirty,
    out_dirty_count, out_total_changes, out_hr
  );
}
