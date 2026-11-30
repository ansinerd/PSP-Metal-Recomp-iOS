#import "PSPStickView.h"
#include "PSPInputMath.hpp"

#include <cmath>

@implementation PSPStickView {
    __weak UITouch *_activeTouch;
    pspinput::PadState _state;
    CGPoint _knobOffset;
    BOOL _touchActive;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = UIColor.clearColor;
        self.opaque = NO;
        self.multipleTouchEnabled = NO;
        _deadzone = 0.12f;
        _sensitivity = 1.0f;
        _mirrorAnalog = YES;
        _controlMode = PSPStickModeSteer;
        _digitalMode = NO;
        [self resetInput];
    }
    return self;
}

- (uint32_t)buttons { return _state.buttons; }
- (uint8_t)lx { return _state.lx; }
- (uint8_t)ly { return _state.ly; }

- (void)resetInput {
    _activeTouch = nil;
    _touchActive = NO;
    _state = pspinput::PadState{};
    _knobOffset = CGPointZero;
    [self setNeedsDisplay];
}

- (void)setControlMode:(PSPStickMode)controlMode {
    if (_controlMode == controlMode) return;
    _controlMode = controlMode;
    _digitalMode = (controlMode == PSPStickModeDPad);
    [self resetInput];
}

- (void)setDigitalMode:(BOOL)mode {
    _digitalMode = mode;
    _controlMode = mode ? PSPStickModeDPad : PSPStickModeAnalog;
    [self resetInput];
}

- (void)updateTouch:(UITouch *)touch {
    const CGPoint point = [touch locationInView:self];
    _touchActive = YES;

    if (_controlMode == PSPStickModeSteer) {
        const CGFloat w = MAX(1.0, self.bounds.size.width);
        const CGFloat h = MAX(1.0, self.bounds.size.height);
        const float nx = static_cast<float>((point.x - w * 0.5) / (w * 0.5));
        const float ny = static_cast<float>((point.y - h * 0.5) / (h * 0.5));

        pspinput::PadState next;
        if (nx < -0.22f) {
            next.buttons |= pspinput::LEFT;
            const float mag = std::clamp((-nx - 0.15f) / 0.65f, 0.35f, 1.0f);
            next.lx = pspinput::encode_axis(-mag);
        } else if (nx > 0.22f) {
            next.buttons |= pspinput::RIGHT;
            const float mag = std::clamp((nx - 0.15f) / 0.65f, 0.35f, 1.0f);
            next.lx = pspinput::encode_axis(mag);
        } else if (ny < -0.20f) {
            next.buttons |= pspinput::UP;
            next.ly = 0;
        } else if (ny > 0.20f) {
            next.buttons |= pspinput::DOWN;
            next.ly = 255;
        }
        _state = next;
        _knobOffset = CGPointMake(std::clamp(nx, -1.0f, 1.0f), std::clamp(ny, -1.0f, 1.0f));
        [self setNeedsDisplay];
        return;
    }

    const CGFloat radius = MAX(1.0, MIN(self.bounds.size.width, self.bounds.size.height) * 0.35);
    float x = static_cast<float>((point.x - CGRectGetMidX(self.bounds)) / radius);
    float y = static_cast<float>((point.y - CGRectGetMidY(self.bounds)) / radius);

    _state = (_controlMode == PSPStickModeDPad || _digitalMode)
        ? pspinput::dpad(x, y, _mirrorAnalog)
        : pspinput::analog(x, y, _deadzone, _sensitivity);

    const float length = std::hypot(x, y);
    if (length > 1.0f) {
        x /= length;
        y /= length;
    }
    _knobOffset = CGPointMake(x * radius, y * radius);
    [self setNeedsDisplay];
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (_activeTouch) return;
    _activeTouch = touches.anyObject;
    if (_activeTouch) [self updateTouch:_activeTouch];
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (_activeTouch && [touches containsObject:_activeTouch]) [self updateTouch:_activeTouch];
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (_activeTouch && [touches containsObject:_activeTouch]) [self resetInput];
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [self resetInput];
}

- (void)drawArrowInContext:(CGContextRef)ctx center:(CGPoint)c dx:(CGFloat)dx dy:(CGFloat)dy size:(CGFloat)s active:(BOOL)active {
    UIBezierPath *arrow = [UIBezierPath bezierPath];
    const CGFloat px = -dy, py = dx;
    [arrow moveToPoint:CGPointMake(c.x + dx * s, c.y + dy * s)];
    [arrow addLineToPoint:CGPointMake(c.x - dx * s * 0.65 + px * s * 0.78, c.y - dy * s * 0.65 + py * s * 0.78)];
    [arrow addLineToPoint:CGPointMake(c.x - dx * s * 0.65 - px * s * 0.78, c.y - dy * s * 0.65 - py * s * 0.78)];
    [arrow closePath];

    UIColor *fill = active
        ? [UIColor colorWithRed:0.98 green:0.72 blue:0.18 alpha:0.95]
        : [UIColor colorWithWhite:0.95 alpha:0.78];
    [fill setFill];
    [arrow fill];
}

- (void)drawRect:(CGRect)rect {
    (void)rect;
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) return;

    if (_controlMode == PSPStickModeSteer) {
        const CGRect b = CGRectInset(self.bounds, 3.0, 3.0);
        const CGFloat w = b.size.width;
        const CGFloat h = b.size.height;
        const CGFloat gap = 6.0;
        const CGFloat sideW = (w - gap * 2.0) * 0.40;
        const CGFloat midW = w - sideW * 2.0 - gap * 2.0;

        const BOOL leftOn = (_state.buttons & pspinput::LEFT) != 0;
        const BOOL rightOn = (_state.buttons & pspinput::RIGHT) != 0;
        const BOOL upOn = (_state.buttons & pspinput::UP) != 0;
        const BOOL downOn = (_state.buttons & pspinput::DOWN) != 0;

        CGRect leftRect = CGRectMake(b.origin.x, b.origin.y, sideW, h);
        CGRect rightRect = CGRectMake(b.origin.x + sideW + gap + midW + gap, b.origin.y, sideW, h);
        CGRect upRect = CGRectMake(b.origin.x + sideW + gap, b.origin.y, midW, (h - gap) * 0.5);
        CGRect downRect = CGRectMake(b.origin.x + sideW + gap, b.origin.y + (h + gap) * 0.5, midW, (h - gap) * 0.5);

        struct PadDraw { CGRect r; CGFloat rad; BOOL active; CGFloat dx; CGFloat dy; CGFloat arrow; };
        const PadDraw pads[4] = {
            {leftRect, 18.0, leftOn, -1.0, 0.0, MIN(sideW, h) * 0.22},
            {rightRect, 18.0, rightOn, 1.0, 0.0, MIN(sideW, h) * 0.22},
            {upRect, 10.0, upOn, 0.0, -1.0, MIN(midW, upRect.size.height) * 0.24},
            {downRect, 10.0, downOn, 0.0, 1.0, MIN(midW, downRect.size.height) * 0.24},
        };

        for (int i = 0; i < 4; ++i) {
            const PadDraw &p = pads[i];
            UIBezierPath *path = [UIBezierPath bezierPathWithRoundedRect:p.r cornerRadius:p.rad];
            UIColor *bg = p.active
                ? [UIColor colorWithRed:0.98 green:0.72 blue:0.18 alpha:0.28]
                : [UIColor colorWithWhite:0.08 alpha:(i < 2 ? 0.62 : 0.42)];
            UIColor *border = p.active
                ? [UIColor colorWithRed:0.98 green:0.75 blue:0.25 alpha:0.92]
                : [UIColor colorWithWhite:1.0 alpha:(i < 2 ? 0.34 : 0.18)];
            [bg setFill];
            [path fill];
            path.lineWidth = p.active ? 1.75 : 1.1;
            [border setStroke];
            [path stroke];
            [self drawArrowInContext:ctx center:CGPointMake(CGRectGetMidX(p.r), CGRectGetMidY(p.r))
                                  dx:p.dx dy:p.dy size:p.arrow active:p.active];
        }
        return;
    }

    const CGFloat size = MIN(self.bounds.size.width, self.bounds.size.height);
    const CGFloat cx = CGRectGetMidX(self.bounds);
    const CGFloat cy = CGRectGetMidY(self.bounds);
    const CGFloat r = size * 0.46;
    const CGRect base = CGRectMake(cx - r, cy - r, r * 2, r * 2);

    CGContextSetFillColorWithColor(ctx, [UIColor colorWithWhite:0.06 alpha:0.56].CGColor);
    CGContextFillEllipseInRect(ctx, base);
    CGContextSetStrokeColorWithColor(ctx, [UIColor colorWithWhite:1.0 alpha:0.32].CGColor);
    CGContextSetLineWidth(ctx, 1.35);
    CGContextStrokeEllipseInRect(ctx, base);

    if (_controlMode == PSPStickModeDPad || _digitalMode) {
        const CGFloat arm = size * 0.14;
        const CGFloat span = size * 0.34;
        UIBezierPath *cross = [UIBezierPath bezierPath];
        [cross moveToPoint:CGPointMake(cx - arm, cy - span)];
        [cross addLineToPoint:CGPointMake(cx + arm, cy - span)];
        [cross addLineToPoint:CGPointMake(cx + arm, cy - arm)];
        [cross addLineToPoint:CGPointMake(cx + span, cy - arm)];
        [cross addLineToPoint:CGPointMake(cx + span, cy + arm)];
        [cross addLineToPoint:CGPointMake(cx + arm, cy + arm)];
        [cross addLineToPoint:CGPointMake(cx + arm, cy + span)];
        [cross addLineToPoint:CGPointMake(cx - arm, cy + span)];
        [cross addLineToPoint:CGPointMake(cx - arm, cy + arm)];
        [cross addLineToPoint:CGPointMake(cx - span, cy + arm)];
        [cross addLineToPoint:CGPointMake(cx - span, cy - arm)];
        [cross addLineToPoint:CGPointMake(cx - arm, cy - arm)];
        [cross closePath];

        [[UIColor colorWithWhite:0.28 alpha:0.78] setFill];
        [cross fill];
        [[UIColor colorWithWhite:0.9 alpha:0.45] setStroke];
        cross.lineWidth = 1.25;
        [cross stroke];

        CGContextSetFillColorWithColor(ctx, [UIColor colorWithRed:0.98 green:0.72 blue:0.18 alpha:0.85].CGColor);
        const CGFloat mark = size * 0.13;
        if (_state.buttons & pspinput::UP)    CGContextFillEllipseInRect(ctx, CGRectMake(cx - mark / 2, cy - span + 2, mark, mark));
        if (_state.buttons & pspinput::DOWN)  CGContextFillEllipseInRect(ctx, CGRectMake(cx - mark / 2, cy + span - mark - 2, mark, mark));
        if (_state.buttons & pspinput::LEFT)  CGContextFillEllipseInRect(ctx, CGRectMake(cx - span + 2, cy - mark / 2, mark, mark));
        if (_state.buttons & pspinput::RIGHT) CGContextFillEllipseInRect(ctx, CGRectMake(cx + span - mark - 2, cy - mark / 2, mark, mark));
    } else {
        // Subtle directional ticks inside outer ring.
        CGContextSetStrokeColorWithColor(ctx, [UIColor colorWithWhite:1.0 alpha:0.14].CGColor);
        CGContextSetLineWidth(ctx, 1.0);
        CGContextStrokeEllipseInRect(ctx, CGRectMake(cx - r * 0.55, cy - r * 0.55, r * 1.1, r * 1.1));

        const CGFloat knobRadius = size * 0.19;
        const CGRect knob = CGRectMake(cx + _knobOffset.x - knobRadius, cy + _knobOffset.y - knobRadius,
                                       knobRadius * 2, knobRadius * 2);
        UIColor *knobFill = _touchActive
            ? [UIColor colorWithRed:0.98 green:0.72 blue:0.18 alpha:0.75]
            : [UIColor colorWithWhite:0.35 alpha:0.82];
        UIColor *knobStroke = _touchActive
            ? [UIColor colorWithRed:1.0 green:0.84 blue:0.40 alpha:0.95]
            : [UIColor colorWithWhite:1.0 alpha:0.55];
        CGContextSetFillColorWithColor(ctx, knobFill.CGColor);
        CGContextFillEllipseInRect(ctx, knob);
        CGContextSetStrokeColorWithColor(ctx, knobStroke.CGColor);
        CGContextSetLineWidth(ctx, 1.4);
        CGContextStrokeEllipseInRect(ctx, knob);
    }
}

@end
