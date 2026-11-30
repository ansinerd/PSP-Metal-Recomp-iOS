#import "PSPControlLayout.h"

namespace {
NSString *const kLayoutDefaultsKey = @"PSPCustomControlLayoutV2";
NSString *const kOpacityDefaultsKey = @"PSPControlOpacity";
}

@interface PSPControlLayout ()
@property(nonatomic, weak) UIView *host;
@end

@implementation PSPControlLayout {
    NSMutableDictionary<NSString *, UIView *> *_controls;
    NSMutableDictionary<NSString *, NSDictionary *> *_defaults;
    NSMutableDictionary<NSString *, NSDictionary *> *_layout;
    NSMutableArray<UIView *> *_handles;
    UIView *_editBanner;
    BOOL _editing;
    BOOL _temporarilyHidden;
}

- (instancetype)initWithHost:(UIView *)host {
    self = [super init];
    if (self) {
        self.host = host;
        _controls = [NSMutableDictionary dictionary];
        _defaults = [NSMutableDictionary dictionary];
        _handles = [NSMutableArray array];

        NSUserDefaults *prefs = NSUserDefaults.standardUserDefaults;
        _layout = [[prefs dictionaryForKey:kLayoutDefaultsKey] mutableCopy];
        if (!_layout) _layout = [NSMutableDictionary dictionary];

        NSNumber *opacity = [prefs objectForKey:kOpacityDefaultsKey];
        _opacity = opacity ? opacity.doubleValue : 0.72;
    }
    return self;
}

- (BOOL)editing { return _editing; }
- (BOOL)temporarilyHidden { return _temporarilyHidden; }

- (CGRect)safeArea {
    CGRect area = UIEdgeInsetsInsetRect(self.host.bounds, self.host.safeAreaInsets);
    if (area.size.width < 1 || area.size.height < 1) area = self.host.bounds;
    return area;
}

- (void)save {
    NSUserDefaults *prefs = NSUserDefaults.standardUserDefaults;
    [prefs setObject:_layout forKey:kLayoutDefaultsKey];
    [prefs setDouble:_opacity forKey:kOpacityDefaultsKey];
}

- (void)registerControl:(UIView *)view identifier:(NSString *)identifier {
    if (!view || !identifier) return;
    const CGRect area = [self safeArea];
    const CGFloat x = (view.center.x - area.origin.x) / MAX(area.size.width, 1);
    const CGFloat y = (view.center.y - area.origin.y) / MAX(area.size.height, 1);

    _controls[identifier] = view;
    _defaults[identifier] = @{
        @"x": @(x), @"y": @(y),
        @"w": @(view.bounds.size.width), @"h": @(view.bounds.size.height),
        @"scale": @1.0, @"hidden": @NO
    };
    if (!_layout[identifier]) _layout[identifier] = _defaults[identifier];
}

- (void)setBaseSize:(CGSize)size forIdentifier:(NSString *)identifier {
    if (!identifier || size.width <= 0 || size.height <= 0) return;
    if (_defaults[identifier]) {
        NSMutableDictionary *def = [_defaults[identifier] mutableCopy];
        def[@"w"] = @(size.width);
        def[@"h"] = @(size.height);
        _defaults[identifier] = def;
    }
    if (_layout[identifier]) {
        NSMutableDictionary *item = [_layout[identifier] mutableCopy];
        item[@"w"] = @(size.width);
        item[@"h"] = @(size.height);
        _layout[identifier] = item;
    }
    [self applyLayout];
    [self save];
}

- (void)setHidden:(BOOL)hidden forIdentifier:(NSString *)identifier {
    if (!identifier || !_layout[identifier]) return;
    NSMutableDictionary *item = [_layout[identifier] mutableCopy];
    item[@"hidden"] = @(hidden);
    _layout[identifier] = item;
    [self applyLayout];
    [self save];
}

- (BOOL)isHiddenForIdentifier:(NSString *)identifier {
    return [_layout[identifier][@"hidden"] boolValue];
}

- (NSArray<NSString *> *)registeredIdentifiers {
    return [[_controls allKeys] sortedArrayUsingSelector:@selector(compare:)];
}

- (void)setOpacity:(CGFloat)value {
    _opacity = MIN(1.0, MAX(0.15, value));
    [self applyLayout];
    [self save];
}

- (void)setTemporarilyHidden:(BOOL)value {
    if (_temporarilyHidden == value) return;
    _temporarilyHidden = value;
    [self applyLayout];
}

- (void)applyLayout {
    const CGRect area = [self safeArea];
    for (NSString *key in _controls) {
        UIView *view = _controls[key];
        NSDictionary *item = _layout[key] ?: _defaults[key];
        const CGFloat scale = MIN(1.8, MAX(0.55, [item[@"scale"] doubleValue]));
        const CGFloat w = MIN(area.size.width, [item[@"w"] doubleValue] * scale);
        const CGFloat h = MIN(area.size.height, [item[@"h"] doubleValue] * scale);
        CGFloat x = area.origin.x + [item[@"x"] doubleValue] * area.size.width;
        CGFloat y = area.origin.y + [item[@"y"] doubleValue] * area.size.height;

        x = MIN(CGRectGetMaxX(area) - w / 2, MAX(CGRectGetMinX(area) + w / 2, x));
        y = MIN(CGRectGetMaxY(area) - h / 2, MAX(CGRectGetMinY(area) + h / 2, y));

        view.bounds = CGRectMake(0, 0, w, h);
        view.center = CGPointMake(x, y);
        view.alpha = _editing ? 1.0 : _opacity;
        view.hidden = !_editing && (_temporarilyHidden || [item[@"hidden"] boolValue]);
        if ([view isKindOfClass:UIButton.class]) view.layer.cornerRadius = MIN(w, h) * 0.5;
        [view setNeedsDisplay];
    }
    for (UIView *handle in _handles) {
        UIView *control = _controls[handle.accessibilityIdentifier];
        if (control) handle.frame = control.frame;
    }
    if (_editBanner) {
        _editBanner.center = CGPointMake(CGRectGetMidX(area), CGRectGetMinY(area) + 28.0);
    }
}

- (void)dragControl:(UIPanGestureRecognizer *)gesture {
    UIView *handle = gesture.view;
    NSString *key = handle.accessibilityIdentifier;
    UIView *control = _controls[key];
    if (!control) return;

    const CGPoint delta = [gesture translationInView:self.host];
    const CGRect area = [self safeArea];
    NSMutableDictionary *item = [_layout[key] mutableCopy];
    item[@"x"] = @((control.center.x + delta.x - area.origin.x) / MAX(area.size.width, 1));
    item[@"y"] = @((control.center.y + delta.y - area.origin.y) / MAX(area.size.height, 1));
    _layout[key] = item;
    [gesture setTranslation:CGPointZero inView:self.host];
    [self applyLayout];

    if (gesture.state == UIGestureRecognizerStateEnded || gesture.state == UIGestureRecognizerStateCancelled) {
        item[@"x"] = @((control.center.x - area.origin.x) / MAX(area.size.width, 1));
        item[@"y"] = @((control.center.y - area.origin.y) / MAX(area.size.height, 1));
        _layout[key] = item;
        [self save];
    }
}

- (void)resizeControl:(UIPinchGestureRecognizer *)gesture {
    NSString *key = gesture.view.accessibilityIdentifier;
    NSMutableDictionary *item = [_layout[key] mutableCopy];
    if (!item) return;

    const CGFloat scale = [item[@"scale"] doubleValue] * gesture.scale;
    item[@"scale"] = @(MIN(1.8, MAX(0.55, scale)));
    _layout[key] = item;
    gesture.scale = 1.0;
    [self applyLayout];
    [self save];
}

- (void)beginEditing {
    if (_editing) return;
    _editing = YES;
    for (NSString *key in _controls) {
        UIView *control = _controls[key];
        UIView *handle = [[UIView alloc] initWithFrame:control.frame];
        handle.accessibilityIdentifier = key;
        handle.backgroundColor = [UIColor colorWithRed:0.98 green:0.72 blue:0.18 alpha:0.16];
        handle.layer.borderWidth = 1.75;
        handle.layer.borderColor = [UIColor colorWithRed:0.98 green:0.75 blue:0.25 alpha:0.9].CGColor;
        handle.layer.cornerRadius = 12;
        handle.multipleTouchEnabled = YES;
        [handle addGestureRecognizer:[[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(dragControl:)]];
        [handle addGestureRecognizer:[[UIPinchGestureRecognizer alloc] initWithTarget:self action:@selector(resizeControl:)]];
        [self.host addSubview:handle];
        [_handles addObject:handle];
    }

    UIBlurEffect *blur = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterialDark];
    UIVisualEffectView *bar = [[UIVisualEffectView alloc] initWithEffect:blur];
    bar.frame = CGRectMake(0, 0, 380, 40);
    bar.layer.cornerRadius = 20;
    bar.clipsToBounds = YES;
    bar.layer.borderWidth = 1.0;
    bar.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.18].CGColor;

    UILabel *hint = [[UILabel alloc] initWithFrame:CGRectMake(16, 0, 210, 40)];
    hint.text = @"Drag to Move · Pinch Size";
    hint.textColor = [UIColor colorWithWhite:0.92 alpha:0.9];
    hint.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
    [bar.contentView addSubview:hint];

    UIButton *resetBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    resetBtn.frame = CGRectMake(230, 6, 62, 28);
    [resetBtn setTitle:@"Reset" forState:UIControlStateNormal];
    [resetBtn setTitleColor:UIColor.systemRedColor forState:UIControlStateNormal];
    resetBtn.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    [resetBtn addTarget:self action:@selector(resetLayout) forControlEvents:UIControlEventTouchUpInside];
    [bar.contentView addSubview:resetBtn];

    UIButton *doneBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    doneBtn.frame = CGRectMake(298, 6, 70, 28);
    [doneBtn setTitle:@"Done" forState:UIControlStateNormal];
    [doneBtn setTitleColor:UIColor.blackColor forState:UIControlStateNormal];
    doneBtn.backgroundColor = [UIColor colorWithRed:0.98 green:0.72 blue:0.18 alpha:1.0];
    doneBtn.layer.cornerRadius = 14;
    doneBtn.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightBold];
    [doneBtn addTarget:self action:@selector(endEditing) forControlEvents:UIControlEventTouchUpInside];
    [bar.contentView addSubview:doneBtn];

    [self.host addSubview:bar];
    _editBanner = bar;

    [self applyLayout];
}

- (void)endEditing {
    for (UIView *handle in _handles) [handle removeFromSuperview];
    [_handles removeAllObjects];
    [_editBanner removeFromSuperview];
    _editBanner = nil;
    _editing = NO;
    [self applyLayout];
    [self save];
    if (self.onEndEditing) self.onEndEditing();
}

- (void)resetLayout {
    _layout = [_defaults mutableCopy];
    _opacity = 0.72;
    [self applyLayout];
    [self save];
}

@end
