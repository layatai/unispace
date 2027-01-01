#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

// The returned object's lifetime owns the display. No private symbols are linked.
NSObject * _Nullable UniSpaceCreateProbeDisplay(CGDirectDisplayID * _Nonnull displayID);
