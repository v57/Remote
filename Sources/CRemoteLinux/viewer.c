// The Linux viewer's window: a plain X11 window that draws the latest picture scaled to fit (letterboxed, libswscale)
// and hands mouse, wheel and keyboard events to Swift one at a time. Pictures arrive on any thread; a pipe wakes the
// event loop to draw them.
#ifdef __linux__
#include "CRemoteLinux.h"
#include <X11/Xatom.h>
#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <X11/keysym.h>
#include <fcntl.h>
#include <libswscale/swscale.h>
#include <poll.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

struct RLViewer {
  Display *display;
  Window window;
  GC gc;
  Atom deleteWindow;
  XIC inputContext;
  int wake[2];
  int width, height;
  // The latest picture (BGRA), replaced under the lock.
  pthread_mutex_t lock;
  uint8_t *picture;
  int pictureWidth, pictureHeight;
  int dirty;
  // What's on screen: the picture's rectangle in the window.
  int rectX, rectY, rectW, rectH;
  XImage *image;
  uint8_t *canvas;
  struct SwsContext *scaler;
  int scalerSource[2], scalerTarget[2];
};

RLViewer *rl_viewer_open(const char *title, int32_t width, int32_t height) {
  XInitThreads();
  Display *display = XOpenDisplay(NULL);
  if (!display) return NULL;
  RLViewer *v = calloc(1, sizeof(RLViewer));
  v->display = display;
  int screen = DefaultScreen(display);
  v->width = width;
  v->height = height;
  v->window = XCreateSimpleWindow(display, RootWindow(display, screen), 0, 0, (unsigned)width, (unsigned)height, 0,
                                  BlackPixel(display, screen), BlackPixel(display, screen));
  XSelectInput(display, v->window,
               ExposureMask | StructureNotifyMask | KeyPressMask | KeyReleaseMask | ButtonPressMask |
                   ButtonReleaseMask | PointerMotionMask | FocusChangeMask);
  v->deleteWindow = XInternAtom(display, "WM_DELETE_WINDOW", False);
  XSetWMProtocols(display, v->window, &v->deleteWindow, 1);
  XClassHint hint = {"remote-viewer", "RemoteViewer"};
  XSetClassHint(display, v->window, &hint);
  v->gc = XCreateGC(display, v->window, 0, NULL);
  XIM method = XOpenIM(display, NULL, NULL, NULL);
  if (method) {
    v->inputContext = XCreateIC(method, XNInputStyle, XIMPreeditNothing | XIMStatusNothing, XNClientWindow, v->window,
                                XNFocusWindow, v->window, NULL);
  }
  pthread_mutex_init(&v->lock, NULL);
  if (pipe(v->wake) == 0) {
    fcntl(v->wake[0], F_SETFL, O_NONBLOCK);
    fcntl(v->wake[1], F_SETFL, O_NONBLOCK);
  }
  rl_viewer_set_title(v, title);
  XMapWindow(display, v->window);
  XFlush(display);
  return v;
}

void rl_viewer_set_title(RLViewer *v, const char *title) {
  XChangeProperty(v->display, v->window, XInternAtom(v->display, "_NET_WM_NAME", False),
                  XInternAtom(v->display, "UTF8_STRING", False), 8, PropModeReplace, (const unsigned char *)title,
                  (int)strlen(title));
  XStoreName(v->display, v->window, title);
  XFlush(v->display);
}

void rl_viewer_present(RLViewer *v, const uint8_t *bgra, int32_t width, int32_t height) {
  pthread_mutex_lock(&v->lock);
  if (v->pictureWidth != width || v->pictureHeight != height) {
    free(v->picture);
    v->picture = malloc((size_t)width * height * 4);
    v->pictureWidth = width;
    v->pictureHeight = height;
  }
  memcpy(v->picture, bgra, (size_t)width * height * 4);
  v->dirty = 1;
  pthread_mutex_unlock(&v->lock);
  char byte = 1;
  if (write(v->wake[1], &byte, 1) < 0) { /* the loop is already awake */ }
}

/// Scales the latest picture into the window's canvas and puts it on screen.
static void Draw(RLViewer *v) {
  pthread_mutex_lock(&v->lock);
  v->dirty = 0;
  if (!v->picture || v->width <= 0 || v->height <= 0) {
    pthread_mutex_unlock(&v->lock);
    return;
  }
  int pw = v->pictureWidth, ph = v->pictureHeight;
  double scale = (double)v->width / pw < (double)v->height / ph ? (double)v->width / pw : (double)v->height / ph;
  int w = (int)(pw * scale), h = (int)(ph * scale);
  if (w < 1) w = 1;
  if (h < 1) h = 1;
  v->rectX = (v->width - w) / 2;
  v->rectY = (v->height - h) / 2;
  v->rectW = w;
  v->rectH = h;
  if (!v->image || v->image->width != v->width || v->image->height != v->height) {
    if (v->image) XDestroyImage(v->image);  // frees the canvas too
    v->canvas = calloc((size_t)v->width * v->height, 4);
    Visual *visual = DefaultVisual(v->display, DefaultScreen(v->display));
    v->image = XCreateImage(v->display, visual, (unsigned)DefaultDepth(v->display, DefaultScreen(v->display)), ZPixmap,
                            0, (char *)v->canvas, (unsigned)v->width, (unsigned)v->height, 32, v->width * 4);
  }
  memset(v->canvas, 0, (size_t)v->width * v->height * 4);
  if (!v->scaler || v->scalerSource[0] != pw || v->scalerSource[1] != ph || v->scalerTarget[0] != w ||
      v->scalerTarget[1] != h) {
    sws_freeContext(v->scaler);
    v->scaler = sws_getContext(pw, ph, AV_PIX_FMT_BGRA, w, h, AV_PIX_FMT_BGRA, SWS_BILINEAR, NULL, NULL, NULL);
    v->scalerSource[0] = pw;
    v->scalerSource[1] = ph;
    v->scalerTarget[0] = w;
    v->scalerTarget[1] = h;
  }
  const uint8_t *source[1] = {v->picture};
  int sourceStride[1] = {pw * 4};
  uint8_t *target[1] = {v->canvas + ((size_t)v->rectY * v->width + v->rectX) * 4};
  int targetStride[1] = {v->width * 4};
  if (v->scaler) sws_scale(v->scaler, source, sourceStride, 0, ph, target, targetStride);
  pthread_mutex_unlock(&v->lock);
  XPutImage(v->display, v->window, v->gc, v->image, 0, 0, 0, 0, (unsigned)v->width, (unsigned)v->height);
  XFlush(v->display);
}

/// A window point as 0...1 of the picture.
static void Normalize(RLViewer *v, int x, int y, float *nx, float *ny) {
  float fx = v->rectW > 0 ? (float)(x - v->rectX) / v->rectW : 0;
  float fy = v->rectH > 0 ? (float)(y - v->rectY) / v->rectH : 0;
  *nx = fx < 0 ? 0 : fx > 1 ? 1 : fx;
  *ny = fy < 0 ? 0 : fy > 1 ? 1 : fy;
}

static int32_t Modifiers(unsigned int state) {
  int32_t m = 0;
  if (state & ShiftMask) m |= 1;
  if (state & ControlMask) m |= 2;
  if (state & Mod1Mask) m |= 4;
  if (state & Mod4Mask) m |= 8;
  if (state & LockMask) m |= 16;
  return m;
}

int32_t rl_viewer_next_event(RLViewer *v, RLViewerEvent *event) {
  memset(event, 0, sizeof(*event));
  for (;;) {
    while (XPending(v->display)) {
      XEvent e;
      XNextEvent(v->display, &e);
      if (XFilterEvent(&e, None)) continue;
      switch (e.type) {
      case Expose:
        if (e.xexpose.count == 0) Draw(v);
        break;
      case ConfigureNotify:
        if (e.xconfigure.width != v->width || e.xconfigure.height != v->height) {
          v->width = e.xconfigure.width;
          v->height = e.xconfigure.height;
          Draw(v);
        }
        break;
      case MotionNotify:
        event->type = RLViewerEventMove;
        Normalize(v, e.xmotion.x, e.xmotion.y, &event->x, &event->y);
        return 1;
      case ButtonPress:
      case ButtonRelease:
        event->type = RLViewerEventButton;
        event->button = (int32_t)e.xbutton.button;
        event->down = e.type == ButtonPress;
        event->modifiers = Modifiers(e.xbutton.state);
        Normalize(v, e.xbutton.x, e.xbutton.y, &event->x, &event->y);
        return 1;
      case KeyPress:
      case KeyRelease: {
        event->type = RLViewerEventKey;
        event->down = e.type == KeyPress;
        // The key's own symbol (level 0), so Shift+a is still a; the text it types comes along for keys the host
        // can't make from a HID usage.
        event->keysym = (uint32_t)XLookupKeysym(&e.xkey, 0);
        event->modifiers = Modifiers(e.xkey.state);
        if (e.type == KeyPress) {
          KeySym ignored;
          Status status = 0;
          int count = v->inputContext
                          ? Xutf8LookupString(v->inputContext, &e.xkey, event->text, sizeof(event->text) - 1, &ignored,
                                              &status)
                          : XLookupString(&e.xkey, event->text, sizeof(event->text) - 1, &ignored, NULL);
          event->text[count > 0 && count < (int)sizeof(event->text) ? count : 0] = 0;
        }
        return 1;
      }
      case FocusIn:
        if (v->inputContext) XSetICFocus(v->inputContext);
        break;
      case FocusOut:
        if (v->inputContext) XUnsetICFocus(v->inputContext);
        event->type = RLViewerEventFocusLost;
        return 1;
      case ClientMessage:
        if ((Atom)e.xclient.data.l[0] == v->deleteWindow) {
          event->type = RLViewerEventClose;
          return 1;
        }
        break;
      }
    }
    if (v->dirty) Draw(v);
    struct pollfd fds[2] = {{ConnectionNumber(v->display), POLLIN, 0}, {v->wake[0], POLLIN, 0}};
    poll(fds, 2, 250);
    if (fds[1].revents & POLLIN) {
      char buffer[64];
      while (read(v->wake[0], buffer, sizeof(buffer)) > 0) {}
    }
  }
}

void rl_viewer_close(RLViewer *v) {
  if (!v) return;
  XDestroyWindow(v->display, v->window);
  XCloseDisplay(v->display);
}
#endif
