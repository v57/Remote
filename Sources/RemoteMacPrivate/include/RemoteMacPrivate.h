// Private macOS interfaces Remote needs and Apple doesn't publish: CoreGraphics' virtual displays (linkable from the
// public SDK's CoreGraphics.tbd, as DeskPad and Chromium's tests use them) and SkyLight calls for input into a
// background window (resolved at run time; every call reports whether it worked). Not allowed in the App Store.
// Research: Ideas/Remote Capture.md and Ideas/Remote Input.md.
#pragma once
#include <TargetConditionals.h>
#if TARGET_OS_OSX
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ApplicationServices/ApplicationServices.h>

NS_ASSUME_NONNULL_BEGIN

@class CGVirtualDisplay;

@interface CGVirtualDisplayDescriptor : NSObject
@property (retain, nonatomic, nullable) dispatch_queue_t queue;
@property (retain, nonatomic) NSString *name;
@property (nonatomic) unsigned int maxPixelsHigh;
@property (nonatomic) unsigned int maxPixelsWide;
@property (nonatomic) CGSize sizeInMillimeters;
@property (nonatomic) unsigned int serialNum;
@property (nonatomic) unsigned int productID;
@property (nonatomic) unsigned int vendorID;
@property (copy, nonatomic, nullable) void (^terminationHandler)(id _Nullable, CGVirtualDisplay *_Nullable);
@end

@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(unsigned int)width height:(unsigned int)height refreshRate:(double)refreshRate;
@property (readonly, nonatomic) unsigned int width;
@property (readonly, nonatomic) unsigned int height;
@property (readonly, nonatomic) double refreshRate;
@end

@interface CGVirtualDisplaySettings : NSObject
@property (retain, nonatomic) NSArray<CGVirtualDisplayMode *> *modes;
@property (nonatomic) unsigned int hiDPI;
@end

@interface CGVirtualDisplay : NSObject
- (nullable instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@property (readonly, nonatomic) unsigned int displayID;
@end

/// Whether the CGVirtualDisplay classes exist on this system.
BOOL RMPVirtualDisplaysAvailable(void);

/// Posts `event` to one process without moving the cursor or activating the app. Uses SkyLight's
/// `SLEventPostToPid` (which Chromium and Catalyst accept as live input) when it resolves, else `CGEventPostToPid`.
void RMPPostEventToPid(pid_t pid, CGEventRef event);

/// Stamps a mouse event for a background window the way AppKit and Chromium route it (cua-driver's recipe): the
/// window-local point (private `CGEventSetWindowLocation`), the target pid (field 40), the window (fields 51, 91,
/// 92), a click-group id shared by one gesture (58) and the event subtype (7).
void RMPStampMouseEvent(CGEventRef event, pid_t pid, uint32_t windowID, CGPoint windowLocalPoint, int64_t clickGroup,
                        int64_t subtype);

/// Posts a stamped mouse event to one process: SkyLight when it resolves, else the public per-process path.
void RMPPostMouseEventToPid(pid_t pid, CGEventRef event);

/// Makes `windowID` the key window of its process without activating the app or raising the window: a defocus
/// record for `currentKeyWindow` (0 for none), a focus record and the make-key pair, sent to that process only
/// (yabai and cua-driver's sequence). Blocks about a quarter of a second. Returns NO when the SPIs don't resolve.
BOOL RMPMakeKeyWindowWithoutActivating(pid_t pid, uint32_t windowID, uint32_t currentKeyWindow);

/// Makes `pid` the active app with `windowID` as its key window, without raising or reordering its windows
/// (`SLPSSetFrontProcessWithOptions` with kCPSUserGenerated, then the make-key pair: yabai's focus without raise).
/// An inactive app treats every click as a first click (web content ignores it) and runs no hover tracking, so a
/// viewer clicking in a background Safari did nothing. Takes keyboard focus from the app the local user had in front.
/// Returns NO when the SPIs don't resolve.
BOOL RMPActivateWithoutRaising(pid_t pid, uint32_t windowID);

/// The CGWindowID of an Accessibility window element (private `_AXUIElementGetWindow`); 0 when unknown.
uint32_t RMPWindowIDOfElement(AXUIElementRef element);

NS_ASSUME_NONNULL_END
#endif
