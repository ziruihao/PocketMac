#import "PMVirtualDisplay.h"

// Private CoreGraphics interfaces, as reverse-engineered by Chromium
// (ui/display/mac/test/virtual_display_mac_util.mm), DeskPad and others.
// They are only ever messaged through classes looked up with
// NSClassFromString, so the app never links against the private symbols.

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
- (instancetype)initWithWidth:(NSUInteger)width height:(NSUInteger)height refreshRate:(CGFloat)refreshRate;
@end

@interface CGVirtualDisplaySettings : NSObject
@property (retain, nonatomic) NSArray *modes;
@property (nonatomic) unsigned int hiDPI;
@end

@interface CGVirtualDisplay : NSObject
@property (readonly, nonatomic) CGDirectDisplayID displayID;
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@end

// Stable IDs so macOS remembers the display's arrangement between sessions.
static const unsigned int kVendorID = 0x504D; // "PM"
static const unsigned int kProductID = 0x0001;
static const unsigned int kSerialNumber = 0x0001;

@interface PMVirtualDisplay ()
@property (nonatomic, strong) CGVirtualDisplay *display;
@end

@implementation PMVirtualDisplay

+ (BOOL)isSupported {
    return NSClassFromString(@"CGVirtualDisplay") != nil
        && NSClassFromString(@"CGVirtualDisplayDescriptor") != nil
        && NSClassFromString(@"CGVirtualDisplayMode") != nil
        && NSClassFromString(@"CGVirtualDisplaySettings") != nil;
}

- (nullable instancetype)initWithName:(NSString *)name
                           pointWidth:(NSInteger)pointWidth
                          pointHeight:(NSInteger)pointHeight
                        maxPixelWidth:(NSInteger)maxPixelWidth
                       maxPixelHeight:(NSInteger)maxPixelHeight
                                hiDPI:(BOOL)hiDPI
                          refreshRate:(double)refreshRate
                    sizeInMillimeters:(CGSize)sizeInMillimeters
                   terminationHandler:(nullable void (^)(void))terminationHandler {
    self = [super init];
    if (!self || !PMVirtualDisplay.isSupported || maxPixelWidth <= 0 || maxPixelHeight <= 0) {
        return nil;
    }

    CGVirtualDisplayDescriptor *descriptor = [[NSClassFromString(@"CGVirtualDisplayDescriptor") alloc] init];
    descriptor.queue = dispatch_get_main_queue();
    descriptor.name = name;
    descriptor.maxPixelsWide = (unsigned int)maxPixelWidth;
    descriptor.maxPixelsHigh = (unsigned int)maxPixelHeight;
    descriptor.sizeInMillimeters = sizeInMillimeters;
    descriptor.vendorID = kVendorID;
    descriptor.productID = kProductID;
    descriptor.serialNum = kSerialNumber;
    if (terminationHandler) {
        void (^handler)(void) = [terminationHandler copy];
        descriptor.terminationHandler = ^(id sender, CGVirtualDisplay *display) {
            handler();
        };
    }

    _display = [(CGVirtualDisplay *)[NSClassFromString(@"CGVirtualDisplay") alloc] initWithDescriptor:descriptor];
    _maxPixelWidth = maxPixelWidth;
    _maxPixelHeight = maxPixelHeight;
    if (_display == nil || _display.displayID == kCGNullDirectDisplay) {
        return nil;
    }
    if (![self applyPointWidth:pointWidth pointHeight:pointHeight hiDPI:hiDPI refreshRate:refreshRate]) {
        return nil;
    }
    return self;
}

- (CGDirectDisplayID)displayID {
    return self.display.displayID;
}

- (BOOL)applyPointWidth:(NSInteger)pointWidth
            pointHeight:(NSInteger)pointHeight
                  hiDPI:(BOOL)hiDPI
            refreshRate:(double)refreshRate {
    NSInteger backing = hiDPI ? 2 : 1;
    if (pointWidth <= 0 || pointHeight <= 0
        || pointWidth * backing > self.maxPixelWidth
        || pointHeight * backing > self.maxPixelHeight) {
        return NO;
    }
    CGVirtualDisplayMode *mode = [(CGVirtualDisplayMode *)[NSClassFromString(@"CGVirtualDisplayMode") alloc]
        initWithWidth:(NSUInteger)pointWidth height:(NSUInteger)pointHeight refreshRate:refreshRate];
    CGVirtualDisplaySettings *settings = [[NSClassFromString(@"CGVirtualDisplaySettings") alloc] init];
    settings.modes = mode ? @[ mode ] : @[];
    settings.hiDPI = hiDPI ? 1 : 0;
    return mode != nil && [self.display applySettings:settings];
}

@end
