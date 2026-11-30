#import "PSPMetalView.h"

@implementation PSPMetalView

+ (Class)layerClass {
    return [CAMetalLayer class];
}

- (CAMetalLayer *)metalLayer {
    return (CAMetalLayer *)self.layer;
}

- (BOOL)configureWithDevice:(id<MTLDevice>)device {
    if (!device) return NO;

    self.opaque = YES;
    self.backgroundColor = UIColor.blackColor;
    self.userInteractionEnabled = NO;

    CAMetalLayer *layer = self.metalLayer;
    layer.device = device;
    layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
    layer.framebufferOnly = YES;
    layer.opaque = YES;
    layer.presentsWithTransaction = NO;
    layer.maximumDrawableCount = 3;

    [self setNeedsLayout];
    return YES;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat scale = self.window.screen.scale;
    if (scale <= 0) scale = UIScreen.mainScreen.scale;
    self.metalLayer.contentsScale = scale;
    self.metalLayer.drawableSize = CGSizeMake(
        MAX(1.0, self.bounds.size.width * scale),
        MAX(1.0, self.bounds.size.height * scale));
}

@end
