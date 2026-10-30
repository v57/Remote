// Pixels for the Windows host: a window or the whole virtual screen through GDI, and BGRA → NV12 for the encoder.
// GDI keeps it simple and works in a VM without a GPU; Windows.Graphics.Capture can replace it later.
#ifdef _WIN32
#include <windows.h>
#include "CRemoteWindows.h"
#include <stdlib.h>
#include <string.h>
#include <dwmapi.h>

#ifndef PW_RENDERFULLCONTENT
#define PW_RENDERFULLCONTENT 0x00000002
#endif

int32_t rw_window_bounds(void *windowHandle, int32_t *x, int32_t *y, int32_t *width, int32_t *height) {
  HWND window = (HWND)windowHandle;
  RECT r;
  // Windows 10 and 11 frames have invisible resize borders around what shows; DWM knows the visible part.
  if (FAILED(DwmGetWindowAttribute(window, DWMWA_EXTENDED_FRAME_BOUNDS, &r, sizeof(r))) && !GetWindowRect(window, &r))
    return 0;
  *x = r.left;
  *y = r.top;
  *width = r.right - r.left;
  *height = r.bottom - r.top;
  return 1;
}

int32_t rw_window_resize(void *windowHandle, int32_t width, int32_t height) {
  HWND window = (HWND)windowHandle;
  RECT outer;
  int32_t x, y, w, h;
  if (!GetWindowRect(window, &outer) || !rw_window_bounds(window, &x, &y, &w, &h)) return 0;
  // The invisible resize borders count in SetWindowPos's size but not in what shows.
  int32_t extraW = (outer.right - outer.left) - w;
  int32_t extraH = (outer.bottom - outer.top) - h;
  if (IsZoomed(window)) ShowWindow(window, SW_RESTORE);
  if (!SetWindowPos(window, NULL, 0, 0, width + extraW, height + extraH, SWP_NOMOVE | SWP_NOZORDER | SWP_NOACTIVATE))
    return 0;
  return rw_window_bounds(window, &x, &y, &w, &h) && w == width && h == height;
}

uint8_t *rw_capture(void *windowHandle, int32_t *width, int32_t *height, int32_t *stride) {
  HWND window = (HWND)windowHandle;
  int x = 0, y = 0, w, h;
  int cropX = 0, cropY = 0, cropW = 0, cropH = 0;
  if (window) {
    RECT r;
    if (!GetWindowRect(window, &r)) return NULL;
    w = r.right - r.left;
    h = r.bottom - r.top;
    int32_t vx, vy, vw, vh;
    if (rw_window_bounds(window, &vx, &vy, &vw, &vh)) {
      cropX = vx - r.left;
      cropY = vy - r.top;
      cropW = vw;
      cropH = vh;
    }
    if (cropW <= 0 || cropH <= 0 || cropX < 0 || cropY < 0 || cropX + cropW > w || cropY + cropH > h) {
      cropX = cropY = 0;
      cropW = w;
      cropH = h;
    }
  } else {
    x = GetSystemMetrics(SM_XVIRTUALSCREEN);
    y = GetSystemMetrics(SM_YVIRTUALSCREEN);
    w = GetSystemMetrics(SM_CXVIRTUALSCREEN);
    h = GetSystemMetrics(SM_CYVIRTUALSCREEN);
  }
  if (w <= 0 || h <= 0) return NULL;
  HDC screen = GetDC(NULL);
  HDC memory = CreateCompatibleDC(screen);
  BITMAPINFO info = {0};
  info.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
  info.bmiHeader.biWidth = w;
  info.bmiHeader.biHeight = -h;  // top-down
  info.bmiHeader.biPlanes = 1;
  info.bmiHeader.biBitCount = 32;
  info.bmiHeader.biCompression = BI_RGB;
  void *bits = NULL;
  HBITMAP bitmap = CreateDIBSection(screen, &info, DIB_RGB_COLORS, &bits, NULL, 0);
  uint8_t *copy = NULL;
  if (bitmap) {
    HGDIOBJ previous = SelectObject(memory, bitmap);
    BOOL ok = window ? PrintWindow(window, memory, PW_RENDERFULLCONTENT)
                     : BitBlt(memory, 0, 0, w, h, screen, x, y, SRCCOPY | CAPTUREBLT);
    GdiFlush();
    if (!window) {
      cropW = w;
      cropH = h;
    }
    if (ok) {
      copy = malloc((size_t)cropW * cropH * 4);
      for (int row = 0; row < cropH; row++) {
        memcpy(copy + (size_t)row * cropW * 4, (uint8_t *)bits + ((size_t)(row + cropY) * w + cropX) * 4, (size_t)cropW * 4);
      }
    }
    SelectObject(memory, previous);
    DeleteObject(bitmap);
  }
  DeleteDC(memory);
  ReleaseDC(NULL, screen);
  *width = cropW;
  *height = cropH;
  *stride = cropW * 4;
  return copy;
}

static inline uint8_t Clamp(int v) { return (uint8_t)(v < 0 ? 0 : v > 255 ? 255 : v); }

void rw_bgra_to_nv12(const uint8_t *bgra, int32_t stride, int32_t sourceWidth, int32_t sourceHeight, uint8_t *nv12,
                     int32_t width, int32_t height) {
  uint8_t *luma = nv12;
  uint8_t *chroma = nv12 + (size_t)width * height;
  for (int32_t y = 0; y < height; y++) {
    const uint8_t *row = bgra + (size_t)((int64_t)y * sourceHeight / height) * stride;
    for (int32_t x = 0; x < width; x++) {
      const uint8_t *p = row + (size_t)((int64_t)x * sourceWidth / width) * 4;
      luma[(size_t)y * width + x] = Clamp(((66 * p[2] + 129 * p[1] + 25 * p[0] + 128) >> 8) + 16);
    }
  }
  for (int32_t y = 0; y < height / 2; y++) {
    for (int32_t x = 0; x < width / 2; x++) {
      int r = 0, g = 0, b = 0;
      for (int dy = 0; dy < 2; dy++) {
        const uint8_t *row = bgra + (size_t)((int64_t)(y * 2 + dy) * sourceHeight / height) * stride;
        for (int dx = 0; dx < 2; dx++) {
          const uint8_t *p = row + (size_t)((int64_t)(x * 2 + dx) * sourceWidth / width) * 4;
          b += p[0];
          g += p[1];
          r += p[2];
        }
      }
      r /= 4;
      g /= 4;
      b /= 4;
      chroma[(size_t)y * width + x * 2] = Clamp(((-38 * r - 74 * g + 112 * b + 128) >> 8) + 128);
      chroma[(size_t)y * width + x * 2 + 1] = Clamp(((112 * r - 94 * g - 18 * b + 128) >> 8) + 128);
    }
  }
}
#endif
