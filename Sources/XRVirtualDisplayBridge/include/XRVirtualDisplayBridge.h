#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT BOOL XRVirtualDisplayBridgeIsAvailable(void);

FOUNDATION_EXPORT uint32_t XRVirtualDisplayBridgeCreate(
    uint32_t width,
    uint32_t height,
    uint32_t pixelsPerInch,
    double refreshRate,
    BOOL hiDPI,
    BOOL normalizeConfiguration,
    NSString *name,
    NSError * _Nullable * _Nullable error
);

FOUNDATION_EXPORT BOOL XRVirtualDisplayBridgeDestroy(uint32_t displayID);

FOUNDATION_EXPORT void XRVirtualDisplayBridgeNormalizeAll(uint32_t preferredMainDisplayID);

FOUNDATION_EXPORT void XRVirtualDisplayBridgeDestroyAll(void);

NS_ASSUME_NONNULL_END
