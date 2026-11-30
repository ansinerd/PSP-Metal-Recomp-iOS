#pragma once

#include <math.h>
#ifndef INFINITY
#define INFINITY (__builtin_inff())
#endif

#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>

@interface PSPMetalView : UIView

@property(nonatomic, readonly) CAMetalLayer *metalLayer;

- (BOOL)configureWithDevice:(id<MTLDevice>)device;

@end
