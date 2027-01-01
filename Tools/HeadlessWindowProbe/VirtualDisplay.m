#import "VirtualDisplay.h"

// Private CoreGraphics interfaces; compare Chromium's virtual_display_util_mac.mm.
// Kept out of every shipping target. Resolve classes at runtime on the probe host.
@interface ProbeDisplayDescriptor : NSObject
@property uint32_t vendorID, productID, serialNum, serialNumber, maxPixelsWide, maxPixelsHigh;
@property (strong) NSString *name;
@property (strong) dispatch_queue_t queue;
@property CGSize sizeInMillimeters;
@property CGPoint whitePoint, redPrimary, greenPrimary, bluePrimary;
@end

@interface ProbeDisplayMode : NSObject
- (instancetype)initWithWidth:(uint32_t)width height:(uint32_t)height refreshRate:(double)rate;
@end

@interface ProbeDisplaySettings : NSObject
@property (strong) NSArray *modes;
@end

@interface ProbeDisplay : NSObject
- (instancetype)initWithDescriptor:(ProbeDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(ProbeDisplaySettings *)settings;
@property (readonly) CGDirectDisplayID displayID;
@end

NSObject *UniSpaceCreateProbeDisplay(CGDirectDisplayID *displayID) {
    @autoreleasepool {
        Class descriptorClass = NSClassFromString(@"CGVirtualDisplayDescriptor");
        Class modeClass = NSClassFromString(@"CGVirtualDisplayMode");
        Class settingsClass = NSClassFromString(@"CGVirtualDisplaySettings");
        Class displayClass = NSClassFromString(@"CGVirtualDisplay");
        if (!descriptorClass || !modeClass || !settingsClass || !displayClass) return nil;
        ProbeDisplayDescriptor *descriptor = [descriptorClass new];
        for (NSString *key in @[@"vendorID", @"productID", @"serialNum", @"serialNumber", @"maxPixelsWide",
                               @"maxPixelsHigh", @"name", @"queue", @"sizeInMillimeters", @"whitePoint",
                               @"redPrimary", @"greenPrimary", @"bluePrimary"]) {
            NSString *setter = [NSString stringWithFormat:@"set%@%@:", [[key substringToIndex:1] uppercaseString],
                                [key substringFromIndex:1]];
            if (![descriptor respondsToSelector:NSSelectorFromString(setter)]) return nil;
        }
        if (![displayClass instancesRespondToSelector:@selector(initWithDescriptor:)] ||
            ![displayClass instancesRespondToSelector:@selector(applySettings:)] ||
            ![displayClass instancesRespondToSelector:@selector(displayID)] ||
            ![settingsClass instancesRespondToSelector:@selector(setModes:)] ||
            ![modeClass instancesRespondToSelector:@selector(initWithWidth:height:refreshRate:)]) return nil;

        const uint32_t width = 2560, height = 1440;
        descriptor.name = @"UniSpace Parking Probe";
        descriptor.vendorID = 0x554e;
        descriptor.productID = 1;
        descriptor.serialNum = descriptor.serialNumber = arc4random_uniform(UINT32_MAX - 1) + 1;
        descriptor.maxPixelsWide = width;
        descriptor.maxPixelsHigh = height;
        descriptor.sizeInMillimeters = CGSizeMake(600, 337.5);
        descriptor.whitePoint = CGPointMake(0.3127, 0.3290);
        descriptor.redPrimary = CGPointMake(0.64, 0.33);
        descriptor.greenPrimary = CGPointMake(0.30, 0.60);
        descriptor.bluePrimary = CGPointMake(0.15, 0.06);
        descriptor.queue = dispatch_get_main_queue();

        ProbeDisplayMode *mode = [[modeClass alloc] initWithWidth:width height:height refreshRate:60];
        ProbeDisplaySettings *settings = [settingsClass new];
        if (!mode || !settings) return nil;
        settings.modes = @[mode];
        ProbeDisplay *display = [[displayClass alloc] initWithDescriptor:descriptor];
        if (![display applySettings:settings] || display.displayID == kCGNullDirectDisplay) return nil;
        *displayID = display.displayID;
        return display;
    }
}
