#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// A display that exists only in software, backed by the private
/// CGVirtualDisplay API in CoreGraphics (macOS 11+). The private classes are
/// looked up at runtime, so if a macOS update removes them `isSupported`
/// turns false and the host mirrors the main display instead of crashing.
/// The display disappears when this object is deallocated.
@interface PMVirtualDisplay : NSObject

@property (class, readonly) BOOL isSupported;
@property (readonly) CGDirectDisplayID displayID;
@property (readonly) NSUInteger maxPixelWidth;
@property (readonly) NSUInteger maxPixelHeight;

/// The mode is `pointWidth`×`pointHeight`; with `hiDPI` its backing store is
/// twice that in pixels. `maxPixelWidth`×`maxPixelHeight` bounds later modes.
/// `terminationHandler` runs on the main queue if macOS removes the display.
- (nullable instancetype)initWithName:(NSString *)name
                           pointWidth:(NSUInteger)pointWidth
                          pointHeight:(NSUInteger)pointHeight
                        maxPixelWidth:(NSUInteger)maxPixelWidth
                       maxPixelHeight:(NSUInteger)maxPixelHeight
                                hiDPI:(BOOL)hiDPI
                          refreshRate:(double)refreshRate
                    sizeInMillimeters:(CGSize)sizeInMillimeters
                   terminationHandler:(nullable void (^)(void))terminationHandler NS_DESIGNATED_INITIALIZER;

- (instancetype)init NS_UNAVAILABLE;

/// Switches the display to a new mode in place. Returns NO when the mode does
/// not fit the max pixel size or macOS rejects it.
- (BOOL)applyPointWidth:(NSUInteger)pointWidth
            pointHeight:(NSUInteger)pointHeight
                  hiDPI:(BOOL)hiDPI
            refreshRate:(double)refreshRate
    NS_SWIFT_NAME(apply(pointWidth:pointHeight:hiDPI:refreshRate:));

@end

NS_ASSUME_NONNULL_END
