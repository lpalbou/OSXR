#import "XRVirtualDisplayBridge.h"

#import <Foundation/Foundation.h>

@interface CGVirtualDisplay : NSObject
@property(readonly, nonatomic) unsigned int vendorID;
@property(readonly, nonatomic) unsigned int productID;
@property(readonly, nonatomic) unsigned int serialNum;
@property(readonly, nonatomic) NSString *name;
@property(readonly, nonatomic) CGSize sizeInMillimeters;
@property(readonly, nonatomic) unsigned int maxPixelsWide;
@property(readonly, nonatomic) unsigned int maxPixelsHigh;
@property(readonly, nonatomic) CGPoint redPrimary;
@property(readonly, nonatomic) CGPoint greenPrimary;
@property(readonly, nonatomic) CGPoint bluePrimary;
@property(readonly, nonatomic) CGPoint whitePoint;
@property(readonly, nonatomic) id queue;
@property(readonly, nonatomic) id terminationHandler;
@property(readonly, nonatomic) unsigned int displayID;
@property(readonly, nonatomic) unsigned int hiDPI;
@property(readonly, nonatomic) NSArray *modes;
@property(readonly, nonatomic) unsigned int serialNumber;
@property(readonly, nonatomic) unsigned int rotation;
- (BOOL)applySettings:(id)arg1;
- (id)initWithDescriptor:(id)arg1;
@end

@interface CGVirtualDisplayDescriptor : NSObject
@property(nonatomic) unsigned int vendorID;
@property(nonatomic) unsigned int productID;
@property(nonatomic) unsigned int serialNum;
@property(strong, nonatomic) NSString *name;
@property(nonatomic) CGSize sizeInMillimeters;
@property(nonatomic) unsigned int maxPixelsWide;
@property(nonatomic) unsigned int maxPixelsHigh;
@property(nonatomic) CGPoint redPrimary;
@property(nonatomic) CGPoint greenPrimary;
@property(nonatomic) CGPoint bluePrimary;
@property(nonatomic) CGPoint whitePoint;
@property(strong, nonatomic) id queue;
@property(copy, nonatomic) id terminationHandler;
@property(nonatomic) unsigned int serialNumber;
@end

@interface CGVirtualDisplayMode : NSObject
@property(readonly, nonatomic) unsigned int width;
@property(readonly, nonatomic) unsigned int height;
@property(readonly, nonatomic) double refreshRate;
- (id)initWithWidth:(unsigned int)arg1
             height:(unsigned int)arg2
        refreshRate:(double)arg3;
@end

@interface CGVirtualDisplaySettings : NSObject
@property(strong, nonatomic) NSArray *modes;
@property(nonatomic) unsigned int hiDPI;
@property(nonatomic) unsigned int rotation;
@end

static NSMutableDictionary<NSNumber *, CGVirtualDisplay *> *XRVirtualDisplayRegistry(void) {
    static NSMutableDictionary<NSNumber *, CGVirtualDisplay *> *registry = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        registry = [[NSMutableDictionary alloc] init];
    });
    return registry;
}

static NSError *XRVirtualDisplayError(NSString *description) {
    return [NSError errorWithDomain:@"osxr.virtual-display"
                               code:1
                           userInfo:@{
                               NSLocalizedDescriptionKey: description,
                           }];
}

static BOOL XRVirtualDisplayRegistryContains(CGDirectDisplayID displayID) {
    return XRVirtualDisplayRegistry()[@(displayID)] != nil;
}

static void XRVirtualDisplayNormalizeConfiguration(CGDirectDisplayID preferredMainDisplayID) {
    CGDisplayConfigRef config = NULL;
    if (CGBeginDisplayConfiguration(&config) != kCGErrorSuccess) {
        return;
    }

    BOOL needsCommit = NO;

    CGDirectDisplayID mainDisplayID = CGMainDisplayID();
    if (XRVirtualDisplayRegistryContains(mainDisplayID) &&
        preferredMainDisplayID != 0 &&
        preferredMainDisplayID != mainDisplayID) {
        CGConfigureDisplayOrigin(config, preferredMainDisplayID, 0, 0);
        needsCommit = YES;
    }

    UInt32 displayCount = 0;
    CGGetOnlineDisplayList(0, NULL, &displayCount);
    CGDirectDisplayID onlineDisplays[32] = {0};
    displayCount = MIN(displayCount, 32);
    CGGetOnlineDisplayList(displayCount, onlineDisplays, &displayCount);

    for (UInt32 targetIndex = 0; targetIndex < displayCount; targetIndex++) {
        CGDirectDisplayID createdDisplayID = onlineDisplays[targetIndex];
        if (!XRVirtualDisplayRegistryContains(createdDisplayID)) {
            continue;
        }

        BOOL createdDisplayParticipatesInMirrorSet = CGDisplayIsInMirrorSet(createdDisplayID);
        if (!createdDisplayParticipatesInMirrorSet) {
            for (UInt32 index = 0; index < displayCount; index++) {
                CGDirectDisplayID displayID = onlineDisplays[index];
                if (displayID == createdDisplayID) {
                    continue;
                }
                if (CGDisplayMirrorsDisplay(displayID) == createdDisplayID ||
                    CGDisplayMirrorsDisplay(createdDisplayID) == displayID) {
                    createdDisplayParticipatesInMirrorSet = YES;
                    break;
                }
            }
        }

        if (createdDisplayParticipatesInMirrorSet) {
            CGConfigureDisplayMirrorOfDisplay(config, createdDisplayID, kCGNullDirectDisplay);
            needsCommit = YES;
        }
    }

    if (needsCommit) {
        CGCompleteDisplayConfiguration(config, kCGConfigureForAppOnly);
    } else {
        CGCancelDisplayConfiguration(config);
    }
}

BOOL XRVirtualDisplayBridgeIsAvailable(void) {
    return NSClassFromString(@"CGVirtualDisplay") != nil &&
        NSClassFromString(@"CGVirtualDisplayDescriptor") != nil &&
        NSClassFromString(@"CGVirtualDisplayMode") != nil &&
        NSClassFromString(@"CGVirtualDisplaySettings") != nil;
}

uint32_t XRVirtualDisplayBridgeCreate(uint32_t width,
                                      uint32_t height,
                                      uint32_t pixelsPerInch,
                                      double refreshRate,
                                      BOOL hiDPI,
                                      BOOL normalizeConfiguration,
                                      NSString *name,
                                      NSError **error) {
    static uint32_t serialNumber = 1;
    CGDirectDisplayID preferredMainDisplayID = CGMainDisplayID();

    if (!XRVirtualDisplayBridgeIsAvailable()) {
        if (error != NULL) {
            *error = XRVirtualDisplayError(@"The CGVirtualDisplay private API is unavailable on this macOS build.");
        }
        return 0;
    }

    if (pixelsPerInch == 0) {
        if (error != NULL) {
            *error = XRVirtualDisplayError(@"Pixels-per-inch must be non-zero.");
        }
        return 0;
    }

    CGVirtualDisplayDescriptor *descriptor = [[CGVirtualDisplayDescriptor alloc] init];
    descriptor.queue = dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0);
    descriptor.name = name;
    descriptor.whitePoint = CGPointMake(0.3125, 0.3291);
    descriptor.bluePrimary = CGPointMake(0.1494, 0.0557);
    descriptor.greenPrimary = CGPointMake(0.2559, 0.6983);
    descriptor.redPrimary = CGPointMake(0.6797, 0.3203);
    descriptor.maxPixelsWide = width;
    descriptor.maxPixelsHigh = height;
    descriptor.sizeInMillimeters = CGSizeMake(25.4 * width / pixelsPerInch,
                                              25.4 * height / pixelsPerInch);
    descriptor.vendorID = 505;
    descriptor.productID = serialNumber;
    descriptor.serialNum = serialNumber;
    descriptor.serialNumber = serialNumber;

    CGVirtualDisplay *display = [[CGVirtualDisplay alloc] initWithDescriptor:descriptor];
    if (display == nil) {
        if (error != NULL) {
            *error = XRVirtualDisplayError(@"CGVirtualDisplay initialization failed.");
        }
        return 0;
    }

    CGVirtualDisplaySettings *settings = [[CGVirtualDisplaySettings alloc] init];
    settings.hiDPI = hiDPI ? 1 : 0;
    settings.rotation = 0;

    CGVirtualDisplayMode *fullResolutionMode = [[CGVirtualDisplayMode alloc] initWithWidth:(hiDPI ? width / 2 : width)
                                                                                    height:(hiDPI ? height / 2 : height)
                                                                               refreshRate:refreshRate];
    if (hiDPI) {
        CGVirtualDisplayMode *backingMode = [[CGVirtualDisplayMode alloc] initWithWidth:width
                                                                                  height:height
                                                                             refreshRate:refreshRate];
        settings.modes = @[backingMode, fullResolutionMode];
    } else {
        settings.modes = @[fullResolutionMode];
    }

    if (![display applySettings:settings]) {
        if (error != NULL) {
            *error = XRVirtualDisplayError(@"CGVirtualDisplay.applySettings failed.");
        }
        return 0;
    }

    XRVirtualDisplayRegistry()[@(display.displayID)] = display;
    if (normalizeConfiguration) {
        XRVirtualDisplayNormalizeConfiguration(preferredMainDisplayID);
    }
    serialNumber += 1;
    return display.displayID;
}

BOOL XRVirtualDisplayBridgeDestroy(uint32_t displayID) {
    NSNumber *key = @(displayID);
    if (XRVirtualDisplayRegistry()[key] == nil) {
        return NO;
    }

    [XRVirtualDisplayRegistry() removeObjectForKey:key];
    return YES;
}

void XRVirtualDisplayBridgeNormalizeAll(uint32_t preferredMainDisplayID) {
    XRVirtualDisplayNormalizeConfiguration(preferredMainDisplayID);
}

void XRVirtualDisplayBridgeDestroyAll(void) {
    [XRVirtualDisplayRegistry() removeAllObjects];
}
