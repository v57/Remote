// The Linux host's X11 desktop: pixels through XGetImage (MIT-SHM for the whole screen), input through XTest and the
// window list from the window manager's EWMH properties. A compositing window manager (GNOME's mutter, KWin, xfwm4
// with compositing on) keeps each window's pixels in its own pixmap, so covered windows capture whole.
#ifdef __linux__
#include "CRemoteLinux.h"
#include <X11/XKBlib.h>
#include <X11/Xatom.h>
#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <X11/extensions/XShm.h>
#include <X11/extensions/XTest.h>
#include <X11/keysym.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ipc.h>
#include <sys/shm.h>
#include <time.h>
#include <unistd.h>

struct RLDisplay {
  Display *display;
  Window root;
  int screen;
  // MIT-SHM image of the whole screen, reused while its size holds.
  XImage *shmImage;
  XShmSegmentInfo shm;
  int hasShm;
  // A keycode without symbols, remapped to type characters the layout lacks.
  KeyCode scratch;
};

/// Windows vanish between listing and capture; Xlib's default handler would exit the process on the BadWindow.
static int IgnoreErrors(Display *display, XErrorEvent *event) {
  (void)display;
  (void)event;
  return 0;
}

RLDisplay *rl_display_open(const char *name) {
  static int handlerSet = 0;
  if (!handlerSet) {
    XInitThreads();
    XSetErrorHandler(IgnoreErrors);
    handlerSet = 1;
  }
  Display *display = XOpenDisplay(name);
  if (!display) return NULL;
  RLDisplay *d = calloc(1, sizeof(RLDisplay));
  d->display = display;
  d->screen = DefaultScreen(display);
  d->root = RootWindow(display, d->screen);
  d->hasShm = XShmQueryExtension(display);
  return d;
}

static void DropShm(RLDisplay *d) {
  if (!d->shmImage) return;
  XShmDetach(d->display, &d->shm);
  XDestroyImage(d->shmImage);
  shmdt(d->shm.shmaddr);
  shmctl(d->shm.shmid, IPC_RMID, NULL);
  d->shmImage = NULL;
}

void rl_display_close(RLDisplay *d) {
  if (!d) return;
  DropShm(d);
  XCloseDisplay(d->display);
  free(d);
}

void rl_display_size(RLDisplay *d, int32_t *width, int32_t *height) {
  XWindowAttributes attributes;
  XGetWindowAttributes(d->display, d->root, &attributes);
  *width = attributes.width;
  *height = attributes.height;
}

void rl_flush(RLDisplay *d) { XFlush(d->display); }

// MARK: Properties

static Atom AtomNamed(RLDisplay *d, const char *name) { return XInternAtom(d->display, name, False); }

/// A property's items (32-bit formats come back as longs); NULL if it's missing. Free with XFree.
static unsigned char *Property(RLDisplay *d, Window window, const char *name, Atom type, unsigned long *count) {
  Atom actualType;
  int format;
  unsigned long items, after;
  unsigned char *data = NULL;
  if (XGetWindowProperty(d->display, window, AtomNamed(d, name), 0, 4096, False, type, &actualType, &format, &items,
                         &after, &data) != Success || !data) {
    *count = 0;
    return NULL;
  }
  *count = items;
  return data;
}

/// The invisible shadow a GTK client-side-decorated window draws around itself: left, right, top, bottom.
static void FrameExtents(RLDisplay *d, Window window, long extents[4]) {
  memset(extents, 0, sizeof(long) * 4);
  unsigned long count = 0;
  long *values = (long *)Property(d, window, "_GTK_FRAME_EXTENTS", XA_CARDINAL, &count);
  if (values && count == 4) memcpy(extents, values, sizeof(long) * 4);
  if (values) XFree(values);
}

int32_t rl_window_bounds(RLDisplay *d, uint64_t window, int32_t *x, int32_t *y, int32_t *width, int32_t *height) {
  XWindowAttributes attributes;
  if (!XGetWindowAttributes(d->display, (Window)window, &attributes) || attributes.map_state != IsViewable) return 0;
  int rootX = 0, rootY = 0;
  Window child;
  XTranslateCoordinates(d->display, (Window)window, d->root, 0, 0, &rootX, &rootY, &child);
  long extents[4];
  FrameExtents(d, (Window)window, extents);
  *x = rootX + (int32_t)extents[0];
  *y = rootY + (int32_t)extents[2];
  *width = attributes.width - (int32_t)(extents[0] + extents[1]);
  *height = attributes.height - (int32_t)(extents[2] + extents[3]);
  if (*width <= 0 || *height <= 0) {
    *x = rootX;
    *y = rootY;
    *width = attributes.width;
    *height = attributes.height;
  }
  return 1;
}

/// Resizes a window so its visible part (without a GTK shadow) is `width`×`height`, and waits until it has (up to a
/// second; the window manager or the app may refuse).
int32_t rl_window_resize(RLDisplay *d, uint64_t window, int32_t width, int32_t height) {
  XWindowAttributes attributes;
  if (!XGetWindowAttributes(d->display, (Window)window, &attributes)) return 0;
  long extents[4];
  FrameExtents(d, (Window)window, extents);
  XResizeWindow(d->display, (Window)window, (unsigned)(width + extents[0] + extents[1]),
                (unsigned)(height + extents[2] + extents[3]));
  XFlush(d->display);
  for (int i = 0; i < 50; i++) {
    int32_t x, y, w, h;
    if (rl_window_bounds(d, window, &x, &y, &w, &h) && w == width && h == height) return 1;
    struct timespec pause = {0, 20 * 1000 * 1000};
    nanosleep(&pause, NULL);
  }
  return 0;
}

// MARK: Capture

static uint8_t *CopyImage(XImage *image, int32_t x, int32_t y, int32_t width, int32_t height) {
  if (image->bits_per_pixel != 32) return NULL;
  uint8_t *copy = malloc((size_t)width * height * 4);
  for (int32_t row = 0; row < height; row++) {
    memcpy(copy + (size_t)row * width * 4, image->data + (size_t)(row + y) * image->bytes_per_line + (size_t)x * 4,
           (size_t)width * 4);
  }
  return copy;
}

uint8_t *rl_capture(RLDisplay *d, uint64_t window, int32_t *x, int32_t *y, int32_t *width, int32_t *height,
                    int32_t *stride) {
  if (window == 0) {
    int32_t w, h;
    rl_display_size(d, &w, &h);
    if (d->hasShm && (!d->shmImage || d->shmImage->width != w || d->shmImage->height != h)) {
      DropShm(d);
      Visual *visual = DefaultVisual(d->display, d->screen);
      int depth = DefaultDepth(d->display, d->screen);
      d->shmImage = XShmCreateImage(d->display, visual, (unsigned)depth, ZPixmap, NULL, &d->shm, (unsigned)w, (unsigned)h);
      if (d->shmImage) {
        d->shm.shmid = shmget(IPC_PRIVATE, (size_t)d->shmImage->bytes_per_line * h, IPC_CREAT | 0600);
        d->shm.shmaddr = d->shmImage->data = shmat(d->shm.shmid, NULL, 0);
        d->shm.readOnly = False;
        if (d->shm.shmid < 0 || !XShmAttach(d->display, &d->shm)) {
          XDestroyImage(d->shmImage);
          d->shmImage = NULL;
          d->hasShm = 0;
        }
        XSync(d->display, False);
      } else {
        d->hasShm = 0;
      }
    }
    uint8_t *copy = NULL;
    if (d->shmImage && XShmGetImage(d->display, d->root, d->shmImage, 0, 0, AllPlanes)) {
      copy = CopyImage(d->shmImage, 0, 0, w, h);
    } else {
      XImage *image = XGetImage(d->display, d->root, 0, 0, (unsigned)w, (unsigned)h, AllPlanes, ZPixmap);
      if (!image) return NULL;
      copy = CopyImage(image, 0, 0, w, h);
      XDestroyImage(image);
    }
    *x = 0;
    *y = 0;
    *width = w;
    *height = h;
    *stride = w * 4;
    return copy;
  }

  XWindowAttributes attributes;
  if (!XGetWindowAttributes(d->display, (Window)window, &attributes) || attributes.map_state != IsViewable) return NULL;
  XImage *image = XGetImage(d->display, (Window)window, 0, 0, (unsigned)attributes.width, (unsigned)attributes.height,
                            AllPlanes, ZPixmap);
  if (!image) return NULL;
  long extents[4];
  FrameExtents(d, (Window)window, extents);
  int32_t cropX = (int32_t)extents[0], cropY = (int32_t)extents[2];
  int32_t cropW = attributes.width - (int32_t)(extents[0] + extents[1]);
  int32_t cropH = attributes.height - (int32_t)(extents[2] + extents[3]);
  if (cropW <= 0 || cropH <= 0) {
    cropX = cropY = 0;
    cropW = attributes.width;
    cropH = attributes.height;
  }
  uint8_t *copy = CopyImage(image, cropX, cropY, cropW, cropH);
  XDestroyImage(image);
  if (!copy) return NULL;
  // A 32-bit (ARGB) window leaves its corners transparent; opaque, they read as black like the shadow does.
  int rootX = 0, rootY = 0;
  Window child;
  XTranslateCoordinates(d->display, (Window)window, d->root, 0, 0, &rootX, &rootY, &child);
  *x = rootX + cropX;
  *y = rootY + cropY;
  *width = cropW;
  *height = cropH;
  *stride = cropW * 4;
  return copy;
}

// MARK: Windows

uint64_t *rl_windows(RLDisplay *d, int32_t *count) {
  unsigned long items = 0;
  long *clients = (long *)Property(d, d->root, "_NET_CLIENT_LIST_STACKING", XA_WINDOW, &items);
  if (!clients) clients = (long *)Property(d, d->root, "_NET_CLIENT_LIST", XA_WINDOW, &items);
  uint64_t *list = calloc(items + 1, sizeof(uint64_t));
  int32_t n = 0;
  Atom normal = AtomNamed(d, "_NET_WM_WINDOW_TYPE_NORMAL");
  Atom dialog = AtomNamed(d, "_NET_WM_WINDOW_TYPE_DIALOG");
  Atom hidden = AtomNamed(d, "_NET_WM_STATE_HIDDEN");
  for (unsigned long i = 0; i < items; i++) {
    Window window = (Window)clients[i];
    unsigned long typeCount = 0;
    long *types = (long *)Property(d, window, "_NET_WM_WINDOW_TYPE", XA_ATOM, &typeCount);
    int keep = typeCount == 0;
    for (unsigned long t = 0; t < typeCount; t++) {
      if ((Atom)types[t] == normal || (Atom)types[t] == dialog) keep = 1;
    }
    if (types) XFree(types);
    unsigned long stateCount = 0;
    long *states = (long *)Property(d, window, "_NET_WM_STATE", XA_ATOM, &stateCount);
    for (unsigned long s = 0; s < stateCount; s++) {
      if ((Atom)states[s] == hidden) keep = 0;
    }
    if (states) XFree(states);
    if (keep) list[n++] = window;
  }
  if (clients) XFree(clients);
  *count = n;
  return list;
}

int32_t rl_window_info(RLDisplay *d, uint64_t window, char *title, size_t titleSize) {
  title[0] = 0;
  unsigned long count = 0;
  unsigned char *name = Property(d, (Window)window, "_NET_WM_NAME", AtomNamed(d, "UTF8_STRING"), &count);
  if (!name) name = Property(d, (Window)window, "WM_NAME", AnyPropertyType, &count);
  if (name) {
    size_t length = count < titleSize - 1 ? count : titleSize - 1;
    memcpy(title, name, length);
    title[length] = 0;
    XFree(name);
  }
  long *pid = (long *)Property(d, (Window)window, "_NET_WM_PID", XA_CARDINAL, &count);
  int32_t result = pid && count > 0 ? (int32_t)pid[0] : 0;
  if (pid) XFree(pid);
  return result;
}

static void SleepMilliseconds(int milliseconds) {
  struct timespec request = {milliseconds / 1000, (long)(milliseconds % 1000) * 1000000};
  nanosleep(&request, NULL);
}

void rl_window_activate(RLDisplay *d, uint64_t window) {
  unsigned long count = 0;
  long *active = (long *)Property(d, d->root, "_NET_ACTIVE_WINDOW", XA_WINDOW, &count);
  int already = active && count > 0 && (uint64_t)active[0] == window;
  if (active) XFree(active);
  if (already) return;
  XEvent event = {0};
  event.xclient.type = ClientMessage;
  event.xclient.window = (Window)window;
  event.xclient.message_type = AtomNamed(d, "_NET_ACTIVE_WINDOW");
  event.xclient.format = 32;
  event.xclient.data.l[0] = 2;  // from a pager: window managers honour it without focus-stealing checks
  event.xclient.data.l[1] = CurrentTime;
  XSendEvent(d->display, d->root, False, SubstructureRedirectMask | SubstructureNotifyMask, &event);
  XFlush(d->display);
  for (int i = 0; i < 20; i++) {
    SleepMilliseconds(15);
    active = (long *)Property(d, d->root, "_NET_ACTIVE_WINDOW", XA_WINDOW, &count);
    int done = active && count > 0 && (uint64_t)active[0] == window;
    if (active) XFree(active);
    if (done) break;
  }
  // Give the switch a moment, so the click that follows lands in the window now on top.
  SleepMilliseconds(30);
}

// MARK: Input

void rl_pointer_move(RLDisplay *d, int32_t x, int32_t y) {
  XTestFakeMotionEvent(d->display, -1, x, y, CurrentTime);
  XFlush(d->display);
}

void rl_pointer_button(RLDisplay *d, int32_t button, int32_t down) {
  XTestFakeButtonEvent(d->display, (unsigned)button, down ? True : False, CurrentTime);
  XFlush(d->display);
}

static KeyCode Scratch(RLDisplay *d) {
  if (d->scratch) return d->scratch;
  int minimum, maximum, perCode;
  XDisplayKeycodes(d->display, &minimum, &maximum);
  KeySym *map = XGetKeyboardMapping(d->display, (KeyCode)minimum, maximum - minimum + 1, &perCode);
  for (int code = maximum; code >= minimum && map; code--) {
    int empty = 1;
    for (int i = 0; i < perCode; i++) {
      if (map[(code - minimum) * perCode + i] != NoSymbol) empty = 0;
    }
    if (empty) {
      d->scratch = (KeyCode)code;
      break;
    }
  }
  if (map) XFree(map);
  return d->scratch;
}

/// Presses `code` with its modifiers (Shift for level 1, AltGr for level 2, both for 3).
static void Tap(RLDisplay *d, KeyCode code, int level) {
  KeyCode shift = XKeysymToKeycode(d->display, XK_Shift_L);
  KeyCode altGr = XKeysymToKeycode(d->display, XK_ISO_Level3_Shift);
  if (level & 1) XTestFakeKeyEvent(d->display, shift, True, CurrentTime);
  if (level & 2 && altGr) XTestFakeKeyEvent(d->display, altGr, True, CurrentTime);
  XTestFakeKeyEvent(d->display, code, True, CurrentTime);
  XTestFakeKeyEvent(d->display, code, False, CurrentTime);
  if (level & 2 && altGr) XTestFakeKeyEvent(d->display, altGr, False, CurrentTime);
  if (level & 1) XTestFakeKeyEvent(d->display, shift, False, CurrentTime);
  XFlush(d->display);
}

/// Points `scratch` at `keysym` for a moment; apps re-read the keyboard map on the MappingNotify.
static KeyCode Remap(RLDisplay *d, KeySym keysym) {
  KeyCode code = Scratch(d);
  if (!code) return 0;
  KeySym symbols[2] = {keysym, keysym};
  XChangeKeyboardMapping(d->display, code, 2, symbols, 1);
  XSync(d->display, False);
  SleepMilliseconds(20);
  return code;
}

static void Unmap(RLDisplay *d, KeyCode code) {
  SleepMilliseconds(20);
  KeySym none[2] = {NoSymbol, NoSymbol};
  XChangeKeyboardMapping(d->display, code, 2, none, 1);
  XSync(d->display, False);
}

void rl_key(RLDisplay *d, uint32_t keysym, int32_t down) {
  KeyCode code = XKeysymToKeycode(d->display, keysym);
  if (!code) return;
  XTestFakeKeyEvent(d->display, code, down ? True : False, CurrentTime);
  XFlush(d->display);
}

void rl_type_character(RLDisplay *d, uint32_t codepoint) {
  KeySym keysym;
  if (codepoint == '\n' || codepoint == '\r') keysym = XK_Return;
  else if (codepoint == '\t') keysym = XK_Tab;
  else if ((codepoint >= 0x20 && codepoint <= 0x7E) || (codepoint >= 0xA0 && codepoint <= 0xFF)) keysym = codepoint;
  else keysym = 0x01000000 | codepoint;
  KeyCode code = XKeysymToKeycode(d->display, keysym);
  if (code) {
    for (int level = 0; level < 4; level++) {
      if (XkbKeycodeToKeysym(d->display, code, 0, level) == keysym) {
        Tap(d, code, level);
        return;
      }
    }
  }
  code = Remap(d, keysym);
  if (!code) return;
  Tap(d, code, 0);
  Unmap(d, code);
}
#endif
