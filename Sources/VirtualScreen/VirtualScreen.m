#import "VirtualScreen.h"

// Private CoreGraphics interfaces (macOS 11+). Declared only so the compiler
// knows the selectors; instances are created through NSClassFromString so no
// link-time reference to the private classes exists.
@class CGVirtualDisplay;

@interface CGVirtualDisplayDescriptor : NSObject
@property (retain, nonatomic) dispatch_queue_t queue;
@property (retain, nonatomic) NSString *name;
@property (nonatomic) unsigned int maxPixelsHigh;
@property (nonatomic) unsigned int maxPixelsWide;
@property (nonatomic) CGSize sizeInMillimeters;
@property (nonatomic) unsigned int serialNum;
@property (nonatomic) unsigned int productID;
@property (nonatomic) unsigned int vendorID;
@property (copy, nonatomic) void (^terminationHandler)(id, CGVirtualDisplay *);
@end

@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(unsigned int)width height:(unsigned int)height refreshRate:(double)refreshRate;
@end

@interface CGVirtualDisplaySettings : NSObject
@property (retain, nonatomic) NSArray<CGVirtualDisplayMode *> *modes;
@property (nonatomic) unsigned int hiDPI;
@end

@interface CGVirtualDisplay : NSObject
@property (readonly, nonatomic) unsigned int displayID;
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@end

@implementation XTVirtualScreen {
    CGVirtualDisplay *_display;
}

- (nullable instancetype)initWithName:(NSString *)name
                                width:(unsigned int)width
                               height:(unsigned int)height
                    sizeInMillimeters:(CGSize)size
                             vendorID:(unsigned int)vendorID
                            productID:(unsigned int)productID {
    Class descriptorClass = NSClassFromString(@"CGVirtualDisplayDescriptor");
    Class displayClass = NSClassFromString(@"CGVirtualDisplay");
    Class settingsClass = NSClassFromString(@"CGVirtualDisplaySettings");
    Class modeClass = NSClassFromString(@"CGVirtualDisplayMode");
    if (!descriptorClass || !displayClass || !settingsClass || !modeClass) return nil;

    // A changed private API must degrade to "no virtual screen", never crash:
    // check every selector used, and catch anything thrown anyway.
    SEL descriptorSelectors[] = {
        @selector(setQueue:), @selector(setName:), @selector(setMaxPixelsWide:), @selector(setMaxPixelsHigh:),
        @selector(setSizeInMillimeters:), @selector(setVendorID:), @selector(setProductID:), @selector(setSerialNum:),
    };
    for (size_t i = 0; i < sizeof(descriptorSelectors) / sizeof(SEL); i++) {
        if (![descriptorClass instancesRespondToSelector:descriptorSelectors[i]]) return nil;
    }
    if (![displayClass instancesRespondToSelector:@selector(initWithDescriptor:)]
        || ![displayClass instancesRespondToSelector:@selector(applySettings:)]
        || ![displayClass instancesRespondToSelector:@selector(displayID)]
        || ![settingsClass instancesRespondToSelector:@selector(setModes:)]
        || ![settingsClass instancesRespondToSelector:@selector(setHiDPI:)]
        || ![modeClass instancesRespondToSelector:@selector(initWithWidth:height:refreshRate:)]) return nil;

    if (!(self = [super init])) return nil;

    @try {
        CGVirtualDisplayDescriptor *descriptor = [[descriptorClass alloc] init];
        if (!descriptor) return nil;
        descriptor.queue = dispatch_get_main_queue();
        descriptor.name = name;
        descriptor.maxPixelsWide = width * 2;
        descriptor.maxPixelsHigh = height * 2;
        descriptor.sizeInMillimeters = size;
        descriptor.vendorID = vendorID;
        descriptor.productID = productID;
        descriptor.serialNum = 1;

        _display = [[displayClass alloc] initWithDescriptor:descriptor];
        if (!_display || _display.displayID == 0) return nil;

        CGVirtualDisplayMode *mode = [[modeClass alloc] initWithWidth:width height:height refreshRate:60];
        CGVirtualDisplaySettings *settings = [[settingsClass alloc] init];
        if (!mode || !settings) return nil;
        settings.hiDPI = 1;
        settings.modes = @[mode];
        if (![_display applySettings:settings]) return nil;
    } @catch (NSException *exception) {
        NSLog(@"XTVirtualScreen: CGVirtualDisplay failed: %@", exception);
        return nil;
    }
    return self;
}

- (CGDirectDisplayID)displayID {
    return _display.displayID;
}

@end
