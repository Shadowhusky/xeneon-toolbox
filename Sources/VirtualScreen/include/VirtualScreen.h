#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN

/// A virtual display backed by CoreGraphics' private CGVirtualDisplay API (the
/// one BetterDisplay and DeskPad use). It exists for as long as this object
/// lives; releasing it removes the display. Every private class is looked up at
/// runtime, so a macOS that drops the API makes `init` return nil instead of
/// failing to launch.
@interface XTVirtualScreen : NSObject

@property (nonatomic, readonly) CGDirectDisplayID displayID;

/// One HiDPI mode of `width`×`height` points (rendered at 2× that in pixels).
- (nullable instancetype)initWithName:(NSString *)name
                                width:(unsigned int)width
                               height:(unsigned int)height
                    sizeInMillimeters:(CGSize)size
                             vendorID:(unsigned int)vendorID
                            productID:(unsigned int)productID;

- (instancetype)init NS_UNAVAILABLE;

@end

NS_ASSUME_NONNULL_END
