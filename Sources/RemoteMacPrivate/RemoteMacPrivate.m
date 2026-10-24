#import "RemoteMacPrivate.h"
#if TARGET_OS_OSX
#import <dlfcn.h>
#import <unistd.h>

typedef void (*SLEventPostToPidFn)(pid_t, CGEventRef);
typedef CGError (*SLPSPostEventRecordToFn)(const ProcessSerialNumber *, const uint8_t *);
typedef OSStatus (*GetProcessForPIDFn)(pid_t, ProcessSerialNumber *);
typedef AXError (*AXUIElementGetWindowFn)(AXUIElementRef, uint32_t *);

static void *Resolve(const char *name) {
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY);
  });
  return dlsym(RTLD_DEFAULT, name);
}

BOOL RMPVirtualDisplaysAvailable(void) {
  return NSClassFromString(@"CGVirtualDisplay") != nil && NSClassFromString(@"CGVirtualDisplayDescriptor") != nil;
}

void RMPPostEventToPid(pid_t pid, CGEventRef event) {
  static SLEventPostToPidFn post;
  static dispatch_once_t once;
  dispatch_once(&once, ^{ post = (SLEventPostToPidFn)Resolve("SLEventPostToPid"); });
  if (post) {
    post(pid, event);
  } else {
    CGEventPostToPid(pid, event);
  }
}

typedef void (*SetWindowLocationFn)(CGEventRef, double, double);
typedef void (*SLEventSetIntegerValueFieldFn)(CGEventRef, uint32_t, int64_t);

static void SetField(CGEventRef event, uint32_t field, int64_t value) {
  static SLEventSetIntegerValueFieldFn set;
  static dispatch_once_t once;
  dispatch_once(&once, ^{ set = (SLEventSetIntegerValueFieldFn)Resolve("SLEventSetIntegerValueField"); });
  if (set) {
    set(event, field, value);
  } else {
    CGEventSetIntegerValueField(event, (CGEventField)field, value);
  }
}

void RMPStampMouseEvent(CGEventRef event, pid_t pid, uint32_t windowID, CGPoint windowLocalPoint, int64_t clickGroup,
                        int64_t subtype) {
  static SetWindowLocationFn setLocation;
  static dispatch_once_t once;
  dispatch_once(&once, ^{ setLocation = (SetWindowLocationFn)Resolve("CGEventSetWindowLocation"); });
  if (setLocation) setLocation(event, windowLocalPoint.x, windowLocalPoint.y);
  SetField(event, 7, subtype);
  if (windowID != 0) {
    SetField(event, 51, windowID);
    SetField(event, 91, windowID);
    SetField(event, 92, windowID);
  }
  SetField(event, 58, clickGroup);
  SetField(event, 40, pid);
}

void RMPPostMouseEventToPid(pid_t pid, CGEventRef event) {
  static SLEventPostToPidFn post;
  static dispatch_once_t once;
  dispatch_once(&once, ^{ post = (SLEventPostToPidFn)Resolve("SLEventPostToPid"); });
  // One route only: posting through both delivered every event twice (seen with an AppKit view).
  if (post) {
    post(pid, event);
  } else {
    CGEventPostToPid(pid, event);
  }
}

static void FillRecord(uint8_t *record, uint8_t kind, uint32_t windowID) {
  memset(record, 0, 0xF8);
  record[0x04] = 0xF8;
  record[0x08] = kind;
  memcpy(record + 0x3C, &windowID, sizeof(uint32_t));
}

BOOL RMPMakeKeyWindowWithoutActivating(pid_t pid, uint32_t windowID, uint32_t currentKeyWindow) {
  static SLPSPostEventRecordToFn postRecord;
  static GetProcessForPIDFn processForPID;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    postRecord = (SLPSPostEventRecordToFn)Resolve("SLPSPostEventRecordTo");
    processForPID = (GetProcessForPIDFn)Resolve("GetProcessForPID");
  });
  if (!postRecord || !processForPID) return NO;
  ProcessSerialNumber psn = {0, 0};
  if (processForPID(pid, &psn) != noErr) return NO;
  uint8_t record[0xF8];
  BOOL ok = YES;
  if (currentKeyWindow != 0 && currentKeyWindow != windowID) {
    FillRecord(record, 0x0D, currentKeyWindow);
    record[0x8A] = 0x02;
    ok &= postRecord(&psn, record) == kCGErrorSuccess;
    usleep(120000);
  }
  FillRecord(record, 0x0D, windowID);
  record[0x8A] = 0x01;
  ok &= postRecord(&psn, record) == kCGErrorSuccess;
  usleep(120000);
  for (uint8_t kind = 0x01; kind <= 0x02; kind++) {
    FillRecord(record, kind, windowID);
    record[0x3A] = 0x10;
    memset(record + 0x20, 0xFF, 0x10);
    ok &= postRecord(&psn, record) == kCGErrorSuccess;
  }
  return ok;
}

typedef CGError (*SLPSSetFrontProcessWithOptionsFn)(const ProcessSerialNumber *, uint32_t, uint32_t);

BOOL RMPActivateWithoutRaising(pid_t pid, uint32_t windowID) {
  static SLPSSetFrontProcessWithOptionsFn setFront;
  static SLPSPostEventRecordToFn postRecord;
  static GetProcessForPIDFn processForPID;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    setFront = (SLPSSetFrontProcessWithOptionsFn)Resolve("_SLPSSetFrontProcessWithOptions");
    postRecord = (SLPSPostEventRecordToFn)Resolve("SLPSPostEventRecordTo");
    processForPID = (GetProcessForPIDFn)Resolve("GetProcessForPID");
  });
  if (!setFront || !postRecord || !processForPID) return NO;
  ProcessSerialNumber psn = {0, 0};
  if (processForPID(pid, &psn) != noErr) return NO;
  const uint32_t kCPSUserGenerated = 0x200;
  BOOL ok = setFront(&psn, windowID, kCPSUserGenerated) == kCGErrorSuccess;
  uint8_t record[0xF8];
  for (uint8_t kind = 0x01; kind <= 0x02; kind++) {
    FillRecord(record, kind, windowID);
    record[0x3A] = 0x10;
    memset(record + 0x20, 0xFF, 0x10);
    ok &= postRecord(&psn, record) == kCGErrorSuccess;
  }
  return ok;
}

uint32_t RMPWindowIDOfElement(AXUIElementRef element) {
  static AXUIElementGetWindowFn getWindow;
  static dispatch_once_t once;
  dispatch_once(&once, ^{ getWindow = (AXUIElementGetWindowFn)Resolve("_AXUIElementGetWindow"); });
  uint32_t windowID = 0;
  if (getWindow && getWindow(element, &windowID) == kAXErrorSuccess) return windowID;
  return 0;
}
#endif
