#import <UIKit/UIKit.h>

typedef NS_ENUM(NSInteger, PSPStickMode) {
    PSPStickModeSteer = 0,
    PSPStickModeAnalog = 1,
    PSPStickModeDPad = 2,
};

@interface PSPStickView : UIView

@property(nonatomic) PSPStickMode controlMode;
@property(nonatomic) BOOL digitalMode;
@property(nonatomic) float deadzone;
@property(nonatomic) float sensitivity;
@property(nonatomic) BOOL mirrorAnalog;

@property(nonatomic, readonly) uint32_t buttons;
@property(nonatomic, readonly) uint8_t lx;
@property(nonatomic, readonly) uint8_t ly;

- (void)resetInput;

@end
