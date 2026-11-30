#import "PSPAudio.h"
#import "PSPControlLayout.h"
#import "PSPControllerManager.h"
#import "PSPInputMath.hpp"
#import "PSPMetalView.h"
#import "PSPStickView.h"

#import <AVFoundation/AVFoundation.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>

#include <algorithm>
#include <cstdint>

extern "C" int psp_ios_start(const char *module_path, const char *disc_path,
                             const char *iso_path, const char *save_path, int scale);
extern "C" int psp_ios_frame(void);
extern "C" int psp_ios_width(void);
extern "C" int psp_ios_height(void);
extern "C" id<MTLDevice> psp_ios_metal_device(void);
extern "C" void psp_ios_set_metal_layer(CAMetalLayer *layer);
extern "C" int psp_ios_set_resolution(int scale);
extern "C" void psp_ios_set_filtering(int linear);
extern "C" void psp_ios_set_display_mode(int mode);
extern "C" void psp_ios_set_visual_mode(int mode);
extern "C" void psp_ios_set_sharpness(float s);
extern "C" void psp_ios_set_bloom(int enabled);
extern "C" void psp_ios_set_anisotropy(int enabled);
extern "C" void psp_ios_set_tex_upscale(int enabled);
extern "C" void psp_ios_pad(uint32_t buttons, uint8_t lx, uint8_t ly);

namespace {
constexpr NSInteger kSettingsSchemaVersion = 3;

UIColor *accentGold() { return [UIColor colorWithRed:0.98 green:0.72 blue:0.18 alpha:1.0]; }
UIColor *accentCyan() { return [UIColor colorWithRed:0.24 green:0.80 blue:1.00 alpha:1.0]; }
UIColor *accentRed()  { return [UIColor colorWithRed:0.95 green:0.30 blue:0.28 alpha:1.0]; }
UIColor *accentMint() { return [UIColor colorWithRed:0.32 green:0.88 blue:0.56 alpha:1.0]; }
} // namespace

@interface PSPRacingButton : UIButton
@property(nonatomic) uint32_t mask;
@property(nonatomic, strong) UIColor *accentColor;
- (void)configureTitle:(NSString *)title subtitle:(NSString *)subtitle accent:(UIColor *)accent fontSize:(CGFloat)fontSize;
@end

@implementation PSPRacingButton {
    UILabel *_titleLbl;
    UILabel *_subLbl;
}

- (void)configureTitle:(NSString *)title subtitle:(NSString *)subtitle accent:(UIColor *)accent fontSize:(CGFloat)fontSize {
    _accentColor = accent ?: UIColor.whiteColor;
    self.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.60];
    self.layer.borderWidth = 1.25;
    self.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.30].CGColor;
    self.layer.shadowColor = UIColor.blackColor.CGColor;
    self.layer.shadowOpacity = 0.35f;
    self.layer.shadowRadius = 4.0f;
    self.layer.shadowOffset = CGSizeMake(0, 2);

    _titleLbl = [[UILabel alloc] init];
    _titleLbl.text = title;
    _titleLbl.textAlignment = NSTextAlignmentCenter;
    _titleLbl.textColor = UIColor.whiteColor;
    _titleLbl.font = [UIFont systemFontOfSize:fontSize weight:UIFontWeightBold];
    _titleLbl.userInteractionEnabled = NO;
    [self addSubview:_titleLbl];

    if (subtitle.length > 0) {
        _subLbl = [[UILabel alloc] init];
        _subLbl.text = subtitle;
        _subLbl.textAlignment = NSTextAlignmentCenter;
        _subLbl.textColor = [UIColor colorWithWhite:0.82 alpha:0.72];
        _subLbl.font = [UIFont systemFontOfSize:9 weight:UIFontWeightSemibold];
        _subLbl.userInteractionEnabled = NO;
        [self addSubview:_subLbl];
    }
}

- (void)layoutSubviews {
    [super layoutSubviews];
    self.layer.cornerRadius = MIN(self.bounds.size.width, self.bounds.size.height) * 0.5;
    if (_subLbl) {
        const CGFloat w = self.bounds.size.width;
        const CGFloat h = self.bounds.size.height;
        _titleLbl.frame = CGRectMake(2, h * 0.18, w - 4, h * 0.44);
        _subLbl.frame = CGRectMake(2, h * 0.60, w - 4, h * 0.24);
    } else {
        _titleLbl.frame = self.bounds;
    }
}

- (void)setActiveHighlight:(BOOL)active {
    if (active) {
        self.backgroundColor = [_accentColor colorWithAlphaComponent:0.30];
        self.layer.borderColor = [_accentColor colorWithAlphaComponent:0.95].CGColor;
        self.transform = CGAffineTransformMakeScale(0.94, 0.94);
    } else {
        self.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.60];
        self.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.30].CGColor;
        self.transform = CGAffineTransformIdentity;
    }
}

@end

@interface GameViewController : UIViewController
@end

@implementation GameViewController {
    PSPMetalView *_screen;
    UIVisualEffectView *_fpsPill;
    UILabel *_fpsLabel;
    UIView *_launchOverlay;
    UIVisualEffectView *_toastPill;
    UILabel *_toastLabel;
    UIView *_pauseBackdrop;
    UIVisualEffectView *_pauseCard;
    UILabel *_pauseSubtitle;

    CADisplayLink *_displayLink;
    uint32_t _buttons;
    PSPStickView *_stick;
    PSPControllerManager *_controllerManager;
    PSPControlLayout *_controlLayout;
    UIButton *_pauseButton;

    UISegmentedControl *_resControl;
    UISegmentedControl *_visualControl;
    UISegmentedControl *_aspectControl;
    UISegmentedControl *_steerControl;
    UISlider *_sharpnessSlider;
    UISlider *_opacitySlider;
    UISlider *_volumeSlider;
    UISwitch *_upscaleSwitch;
    UISwitch *_anisoSwitch;
    UISwitch *_bloomSwitch;
    UISwitch *_filterSwitch;
    UISwitch *_fpsSwitch;
    UISwitch *_hapticsSwitch;
    UISwitch *_muteSwitch;

    UIImpactFeedbackGenerator *_lightHaptic;
    UIImpactFeedbackGenerator *_mediumHaptic;

    BOOL _controlsReady;
    BOOL _controllerConnected;
    BOOL _paused;
    BOOL _audioReady;
    BOOL _audioInterrupted;
    BOOL _showFPS;
    BOOL _hapticsEnabled;
    BOOL _firstFramePresented;
    BOOL _running;
    CFTimeInterval _fpsStart;
    unsigned _fpsFrames;
}

- (BOOL)prefersStatusBarHidden { return YES; }
- (BOOL)prefersHomeIndicatorAutoHidden { return YES; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskLandscape; }

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.blackColor;
    self.view.multipleTouchEnabled = YES;

    _lightHaptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    _mediumHaptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];

    _screen = [[PSPMetalView alloc] initWithFrame:self.view.bounds];
    _screen.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _screen.userInteractionEnabled = NO;
    [self.view addSubview:_screen];

    [self buildLaunchOverlay];
    [self buildFpsPill];
    [self buildToastPill];

    [self performSelector:@selector(startGame) withObject:nil afterDelay:0.10];
}

- (void)buildLaunchOverlay {
    _launchOverlay = [[UIView alloc] initWithFrame:self.view.bounds];
    _launchOverlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _launchOverlay.backgroundColor = [UIColor colorWithRed:0.04 green:0.05 blue:0.07 alpha:1.0];

    UIStackView *stack = [[UIStackView alloc] init];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.alignment = UIStackViewAlignmentCenter;
    stack.spacing = 8;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [_launchOverlay addSubview:stack];

    UILabel *brand = [[UILabel alloc] init];
    brand.text = @"NEED FOR SPEED";
    brand.textColor = [UIColor colorWithWhite:0.75 alpha:1.0];
    brand.font = [UIFont systemFontOfSize:13 weight:UIFontWeightBold];
    brand.textAlignment = NSTextAlignmentCenter;

    UILabel *title = [[UILabel alloc] init];
    title.text = @"MOST WANTED 5-1-0";
    title.textColor = accentGold();
    title.font = [UIFont systemFontOfSize:26 weight:UIFontWeightHeavy];
    title.textAlignment = NSTextAlignmentCenter;

    UIActivityIndicatorView *spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    spinner.color = accentGold();
    [spinner startAnimating];

    UILabel *sub = [[UILabel alloc] init];
    sub.text = @"Starting Metal Graphics Engine...";
    sub.textColor = [UIColor colorWithWhite:0.65 alpha:1.0];
    sub.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];

    [stack addArrangedSubview:brand];
    [stack addArrangedSubview:title];
    [stack addArrangedSubview:spinner];
    [stack addArrangedSubview:sub];

    [NSLayoutConstraint activateConstraints:@[
        [stack.centerXAnchor constraintEqualToAnchor:_launchOverlay.centerXAnchor],
        [stack.centerYAnchor constraintEqualToAnchor:_launchOverlay.centerYAnchor]
    ]];
    [self.view addSubview:_launchOverlay];
}

- (void)buildFpsPill {
    UIBlurEffect *blur = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterialDark];
    _fpsPill = [[UIVisualEffectView alloc] initWithEffect:blur];
    _fpsPill.layer.cornerRadius = 11;
    _fpsPill.clipsToBounds = YES;
    _fpsPill.layer.borderWidth = 0.8;
    _fpsPill.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.16].CGColor;
    _fpsPill.hidden = YES;

    _fpsLabel = [[UILabel alloc] initWithFrame:CGRectMake(10, 0, 210, 22)];
    _fpsLabel.textColor = [UIColor colorWithWhite:0.95 alpha:0.92];
    _fpsLabel.font = [UIFont monospacedSystemFontOfSize:10.5 weight:UIFontWeightSemibold];
    _fpsLabel.textAlignment = NSTextAlignmentCenter;
    _fpsLabel.text = @"Metal 960x544 · 60 FPS";
    [_fpsPill.contentView addSubview:_fpsLabel];
    _fpsPill.frame = CGRectMake(0, 0, 230, 22);
    [self.view addSubview:_fpsPill];
}

- (void)buildToastPill {
    UIBlurEffect *blur = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterialDark];
    _toastPill = [[UIVisualEffectView alloc] initWithEffect:blur];
    _toastPill.frame = CGRectMake(0, 0, 280, 32);
    _toastPill.layer.cornerRadius = 16;
    _toastPill.clipsToBounds = YES;
    _toastPill.layer.borderWidth = 1.0;
    _toastPill.layer.borderColor = [accentGold() colorWithAlphaComponent:0.55].CGColor;
    _toastPill.alpha = 0.0;

    _toastLabel = [[UILabel alloc] initWithFrame:CGRectMake(14, 0, 252, 32)];
    _toastLabel.textColor = UIColor.whiteColor;
    _toastLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    _toastLabel.textAlignment = NSTextAlignmentCenter;
    [_toastPill.contentView addSubview:_toastLabel];
    [self.view addSubview:_toastPill];
}

- (void)showToast:(NSString *)message {
    _toastLabel.text = message;
    const CGRect area = UIEdgeInsetsInsetRect(self.view.bounds, self.view.safeAreaInsets);
    _toastPill.center = CGPointMake(CGRectGetMidX(area), CGRectGetMinY(area) + 22.0);
    _toastPill.transform = CGAffineTransformMakeTranslation(0, -14);
    [self.view bringSubviewToFront:_toastPill];
    [UIView animateWithDuration:0.22 animations:^{
        self->_toastPill.alpha = 1.0;
        self->_toastPill.transform = CGAffineTransformIdentity;
    } completion:^(BOOL) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [UIView animateWithDuration:0.28 animations:^{
                self->_toastPill.alpha = 0.0;
            }];
        });
    }];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    const CGRect area = UIEdgeInsetsInsetRect(self.view.bounds, self.view.safeAreaInsets);
    if (_controlsReady) {
        [_controlLayout applyLayout];
        _pauseButton.frame = CGRectMake(CGRectGetMinX(area) + 6, CGRectGetMinY(area) + 6, 36, 36);
    }
    _fpsPill.center = CGPointMake(CGRectGetMidX(area), CGRectGetMinY(area) + 16);
    if (_pauseCard) {
        _pauseBackdrop.frame = self.view.bounds;
        const CGFloat cardW = MIN(520.0, CGRectGetWidth(area) - 24.0);
        const CGFloat cardH = MIN(328.0, CGRectGetHeight(area) - 20.0);
        _pauseCard.frame = CGRectMake(CGRectGetMidX(area) - cardW * 0.5, CGRectGetMidY(area) - cardH * 0.5, cardW, cardH);
    }
}

- (PSPRacingButton *)addButton:(NSString *)title subtitle:(NSString *)sub accent:(UIColor *)accent
                          mask:(uint32_t)mask size:(CGSize)sz center:(CGPoint)center fontSize:(CGFloat)fontSize identifier:(NSString *)ident {
    PSPRacingButton *button = [PSPRacingButton buttonWithType:UIButtonTypeCustom];
    button.frame = CGRectMake(center.x - sz.width * 0.5, center.y - sz.height * 0.5, sz.width, sz.height);
    button.mask = mask;
    [button configureTitle:title subtitle:sub accent:accent fontSize:fontSize];

    [button addTarget:self action:@selector(buttonDown:) forControlEvents:UIControlEventTouchDown | UIControlEventTouchDragEnter];
    [button addTarget:self action:@selector(buttonUp:) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel | UIControlEventTouchDragExit];

    [self.view addSubview:button];
    [_controlLayout registerControl:button identifier:ident];
    return button;
}

- (void)buttonDown:(PSPRacingButton *)sender {
    if (_paused) return;
    if ((_buttons & sender.mask) == 0 && _hapticsEnabled) {
        if (sender.mask == pspinput::CIRCLE || sender.mask == pspinput::START) [_mediumHaptic impactOccurred];
        else [_lightHaptic impactOccurred];
    }
    _buttons |= sender.mask;
    [sender setActiveHighlight:YES];
}

- (void)buttonUp:(PSPRacingButton *)sender {
    _buttons &= ~sender.mask;
    [sender setActiveHighlight:NO];
}

- (void)releaseGameInput {
    _buttons = 0;
    for (UIView *v in self.view.subviews) {
        if ([v isKindOfClass:[PSPRacingButton class]]) [(PSPRacingButton *)v setActiveHighlight:NO];
    }
    [_stick resetInput];
    psp_ios_pad(0, 128, 128);
}

- (void)updateControllerVisibility {
    if (!_controlsReady || _controlLayout.editing) return;
    _controlLayout.temporarilyHidden = _controllerConnected;
}

- (CGSize)stickSizeForMode:(PSPStickMode)mode inArea:(CGRect)area {
    if (mode == PSPStickModeSteer) {
        const CGFloat w = std::clamp(CGRectGetWidth(area) * 0.24, 152.0, 196.0);
        const CGFloat h = std::clamp(CGRectGetHeight(area) * 0.25, 82.0, 104.0);
        return CGSizeMake(w, h);
    }
    const CGFloat d = std::clamp(CGRectGetHeight(area) * 0.39, 126.0, 152.0);
    return CGSizeMake(d, d);
}

- (void)createControls {
    if (_controlsReady) return;
    _controlsReady = YES;

    _controlLayout = [[PSPControlLayout alloc] initWithHost:self.view];
    __weak GameViewController *weakSelf = self;
    _controlLayout.onEndEditing = ^{
        GameViewController *s = weakSelf;
        if (!s) return;
        s->_paused = NO;
        psp_audio_resume();
    };

    const CGRect area = UIEdgeInsetsInsetRect(self.view.bounds, self.view.safeAreaInsets);
    const CGFloat left = CGRectGetMinX(area);
    const CGFloat right = CGRectGetMaxX(area);
    const CGFloat top = CGRectGetMinY(area);
    const CGFloat bottom = CGRectGetMaxY(area);
    const CGFloat midX = CGRectGetMidX(area);
    const CGFloat midY = CGRectGetMidY(area);

    NSUserDefaults *prefs = NSUserDefaults.standardUserDefaults;
    const PSPStickMode mode = static_cast<PSPStickMode>(std::clamp([prefs integerForKey:@"PSPControlMode"], (NSInteger)0, (NSInteger)2));
    const CGSize stickSz = [self stickSizeForMode:mode inArea:area];

    _stick = [[PSPStickView alloc] initWithFrame:CGRectMake(left + 8, bottom - stickSz.height - 10, stickSz.width, stickSz.height)];
    _stick.controlMode = mode;
    if ([prefs objectForKey:@"PSPAnalogDeadzone"]) _stick.deadzone = [prefs floatForKey:@"PSPAnalogDeadzone"];
    if ([prefs objectForKey:@"PSPAnalogSensitivity"]) _stick.sensitivity = [prefs floatForKey:@"PSPAnalogSensitivity"];
    [self.view addSubview:_stick];
    [_controlLayout registerControl:_stick identifier:@"Movement"];

    // Right-side ergonomic racing pedals & actions (Gas, Brake, Nitro, Camera).
    [self addButton:@"GAS" subtitle:@"×" accent:accentMint() mask:pspinput::CROSS    size:CGSizeMake(72, 72) center:CGPointMake(right - 46, bottom - 46)  fontSize:15 identifier:@"Gas"];
    [self addButton:@"BRK" subtitle:@"□" accent:accentRed()  mask:pspinput::SQUARE   size:CGSizeMake(60, 60) center:CGPointMake(right - 122, bottom - 42) fontSize:14 identifier:@"Brake"];
    [self addButton:@"N2O" subtitle:@"○" accent:accentCyan() mask:pspinput::CIRCLE   size:CGSizeMake(58, 58) center:CGPointMake(right - 44, bottom - 122) fontSize:13 identifier:@"Nitro"];
    [self addButton:@"CAM" subtitle:@"△" accent:accentGold() mask:pspinput::TRIANGLE size:CGSizeMake(48, 48) center:CGPointMake(right - 114, bottom - 110) fontSize:12 identifier:@"Camera"];

    // Tucked into left/right mid margins (clear of Lap/Standings HUD above and Steer/Pedals below).
    [self addButton:@"HANDBRK" subtitle:nil accent:accentGold() mask:pspinput::L size:CGSizeMake(70, 32) center:CGPointMake(left + 43, midY - 20)  fontSize:10.5 identifier:@"Handbrake"];
    [self addButton:@"LOOK"    subtitle:nil accent:accentCyan() mask:pspinput::R size:CGSizeMake(62, 32) center:CGPointMake(right - 39, midY - 26) fontSize:10.5 identifier:@"LookBack"];

    // Low-profile Select / Start pills at bottom center (under rear bumper, never blocking car).
    [self addButton:@"SEL" subtitle:nil accent:UIColor.whiteColor mask:pspinput::SELECT size:CGSizeMake(50, 24) center:CGPointMake(midX - 36, bottom - 18) fontSize:10 identifier:@"Select"];
    [self addButton:@"STA" subtitle:nil accent:UIColor.whiteColor mask:pspinput::START  size:CGSizeMake(50, 24) center:CGPointMake(midX + 36, bottom - 18) fontSize:10 identifier:@"Start"];

    // Sleek circular frosted Pause button at top-left edge (clear of mirror and lap timer).
    _pauseButton = [UIButton buttonWithType:UIButtonTypeSystem];
    _pauseButton.frame = CGRectMake(left + 6, top + 6, 36, 36);
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:14 weight:UIImageSymbolWeightBold];
    UIImage *pauseIcon = [UIImage systemImageNamed:@"pause.fill" withConfiguration:cfg];
    if (pauseIcon) [_pauseButton setImage:pauseIcon forState:UIControlStateNormal];
    else [_pauseButton setTitle:@"||" forState:UIControlStateNormal];
    _pauseButton.tintColor = UIColor.whiteColor;
    _pauseButton.backgroundColor = [UIColor colorWithWhite:0.10 alpha:0.62];
    _pauseButton.layer.cornerRadius = 18;
    _pauseButton.layer.borderWidth = 1.0;
    _pauseButton.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.24].CGColor;
    [_pauseButton addTarget:self action:@selector(openPauseMenu) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:_pauseButton];

    [_controlLayout applyLayout];
    [self.view bringSubviewToFront:_fpsPill];
    [self.view bringSubviewToFront:_toastPill];
}

- (UIView *)makeSectionHeader:(NSString *)title {
    UILabel *lbl = [[UILabel alloc] init];
    lbl.text = title.uppercaseString;
    lbl.textColor = accentGold();
    lbl.font = [UIFont systemFontOfSize:11 weight:UIFontWeightBold];
    return lbl;
}

- (UIView *)makeLabeledRow:(NSString *)label rightView:(UIView *)rightView {
    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[
        ({
            UILabel *l = [[UILabel alloc] init];
            l.text = label;
            l.textColor = [UIColor colorWithWhite:0.94 alpha:1.0];
            l.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
            l;
        }),
        rightView
    ]];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.alignment = UIStackViewAlignmentCenter;
    row.distribution = UIStackViewDistributionEqualSpacing;
    row.spacing = 12;
    return row;
}

- (void)openPauseMenu {
    if (_pauseBackdrop) return;
    _paused = YES;
    [self releaseGameInput];
    psp_audio_pause();
    if (_hapticsEnabled) [_lightHaptic impactOccurred];

    _pauseBackdrop = [[UIView alloc] initWithFrame:self.view.bounds];
    _pauseBackdrop.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.48];
    _pauseBackdrop.alpha = 0.0;

    UIBlurEffect *blur = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterialDark];
    _pauseCard = [[UIVisualEffectView alloc] initWithEffect:blur];
    _pauseCard.layer.cornerRadius = 22;
    _pauseCard.clipsToBounds = YES;
    _pauseCard.layer.borderWidth = 1.0;
    _pauseCard.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.18].CGColor;

    const CGRect area = UIEdgeInsetsInsetRect(self.view.bounds, self.view.safeAreaInsets);
    const CGFloat cardW = MIN(520.0, CGRectGetWidth(area) - 24.0);
    const CGFloat cardH = MIN(328.0, CGRectGetHeight(area) - 20.0);
    _pauseCard.frame = CGRectMake(CGRectGetMidX(area) - cardW * 0.5, CGRectGetMidY(area) - cardH * 0.5, cardW, cardH);

    // Header bar
    UIView *header = [[UIView alloc] initWithFrame:CGRectMake(0, 0, cardW, 54)];
    header.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    header.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.04];

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(18, 9, cardW - 148, 20)];
    title.text = @"MOST WANTED 5-1-0";
    title.textColor = UIColor.whiteColor;
    title.font = [UIFont systemFontOfSize:16 weight:UIFontWeightHeavy];
    [header addSubview:title];

    _pauseSubtitle = [[UILabel alloc] initWithFrame:CGRectMake(18, 30, cardW - 148, 16)];
    _pauseSubtitle.text = [NSString stringWithFormat:@"Metal %dx%d · %@", psp_ios_width(), psp_ios_height(),
                           _controllerConnected ? (_controllerManager.controllerName ?: @"Controller") : @"Touch Racing"];
    _pauseSubtitle.textColor = [UIColor colorWithWhite:0.72 alpha:1.0];
    _pauseSubtitle.font = [UIFont systemFontOfSize:11 weight:UIFontWeightMedium];
    [header addSubview:_pauseSubtitle];

    UIButton *resumeBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    resumeBtn.frame = CGRectMake(cardW - 122, 11, 106, 32);
    resumeBtn.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
    [resumeBtn setTitle:@"RESUME" forState:UIControlStateNormal];
    [resumeBtn setTitleColor:UIColor.blackColor forState:UIControlStateNormal];
    resumeBtn.backgroundColor = accentGold();
    resumeBtn.layer.cornerRadius = 16;
    resumeBtn.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightHeavy];
    [resumeBtn addTarget:self action:@selector(closePauseMenu) forControlEvents:UIControlEventTouchUpInside];
    [header addSubview:resumeBtn];
    [_pauseCard.contentView addSubview:header];

    // Scrollable settings body
    UIScrollView *scroll = [[UIScrollView alloc] initWithFrame:CGRectMake(0, 54, cardW, cardH - 54)];
    scroll.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    scroll.showsVerticalScrollIndicator = YES;

    UIStackView *stack = [[UIStackView alloc] init];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 12;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [scroll addSubview:stack];

    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:scroll.topAnchor constant:14],
        [stack.bottomAnchor constraintEqualToAnchor:scroll.bottomAnchor constant:-18],
        [stack.leadingAnchor constraintEqualToAnchor:scroll.leadingAnchor constant:18],
        [stack.trailingAnchor constraintEqualToAnchor:scroll.trailingAnchor constant:-18],
        [stack.widthAnchor constraintEqualToAnchor:scroll.widthAnchor constant:-36]
    ]];

    NSUserDefaults *prefs = NSUserDefaults.standardUserDefaults;

    // Graphics section
    [stack addArrangedSubview:[self makeSectionHeader:@"Graphics & Remaster"]];

    _resControl = [[UISegmentedControl alloc] initWithItems:@[@"1× PSP", @"2× HD", @"3× Retina", @"4× Ultra"]];
    NSInteger curRes = std::clamp([prefs integerForKey:@"PSPInternalResolution"], (NSInteger)1, (NSInteger)4);
    _resControl.selectedSegmentIndex = curRes - 1;
    [_resControl addTarget:self action:@selector(onResolutionChanged:) forControlEvents:UIControlEventValueChanged];
    [stack addArrangedSubview:[self makeLabeledRow:@"Internal Resolution" rightView:_resControl]];

    _visualControl = [[UISegmentedControl alloc] initWithItems:@[@"Remaster", @"Natural", @"Classic"]];
    _visualControl.selectedSegmentIndex = std::clamp([prefs integerForKey:@"PSPVisualMode"], (NSInteger)0, (NSInteger)2);
    [_visualControl addTarget:self action:@selector(onVisualModeChanged:) forControlEvents:UIControlEventValueChanged];
    [stack addArrangedSubview:[self makeLabeledRow:@"Color & Tone" rightView:_visualControl]];

    _aspectControl = [[UISegmentedControl alloc] initWithItems:@[@"16:9 Fit", @"Full Screen", @"Stretch"]];
    _aspectControl.selectedSegmentIndex = std::clamp([prefs integerForKey:@"PSPDisplayMode"], (NSInteger)0, (NSInteger)2);
    [_aspectControl addTarget:self action:@selector(onDisplayModeChanged:) forControlEvents:UIControlEventValueChanged];
    [stack addArrangedSubview:[self makeLabeledRow:@"Screen Aspect" rightView:_aspectControl]];

    _sharpnessSlider = [[UISlider alloc] init];
    _sharpnessSlider.minimumValue = 0.0f;
    _sharpnessSlider.maximumValue = 1.0f;
    _sharpnessSlider.value = [prefs objectForKey:@"PSPSharpness"] ? [prefs floatForKey:@"PSPSharpness"] : 0.50f;
    _sharpnessSlider.tintColor = accentGold();
    [_sharpnessSlider.widthAnchor constraintEqualToConstant:175].active = YES;
    [_sharpnessSlider addTarget:self action:@selector(onSharpnessChanged:) forControlEvents:UIControlEventValueChanged];
    [stack addArrangedSubview:[self makeLabeledRow:@"Sharpness (RCAS)" rightView:_sharpnessSlider]];

    _upscaleSwitch = [[UISwitch alloc] init];
    _upscaleSwitch.onTintColor = accentGold();
    _upscaleSwitch.on = ![prefs objectForKey:@"PSPTexUpscale"] || [prefs boolForKey:@"PSPTexUpscale"];
    [_upscaleSwitch addTarget:self action:@selector(onTexUpscaleChanged:) forControlEvents:UIControlEventValueChanged];
    [stack addArrangedSubview:[self makeLabeledRow:@"2× UI & Texture Upscale" rightView:_upscaleSwitch]];

    _anisoSwitch = [[UISwitch alloc] init];
    _anisoSwitch.onTintColor = accentGold();
    _anisoSwitch.on = ![prefs objectForKey:@"PSPAnisotropy"] || [prefs boolForKey:@"PSPAnisotropy"];
    [_anisoSwitch addTarget:self action:@selector(onAnisotropyChanged:) forControlEvents:UIControlEventValueChanged];
    [stack addArrangedSubview:[self makeLabeledRow:@"8× Anisotropic Filtering" rightView:_anisoSwitch]];

    _bloomSwitch = [[UISwitch alloc] init];
    _bloomSwitch.onTintColor = accentGold();
    _bloomSwitch.on = ![prefs objectForKey:@"PSPBloom"] || [prefs boolForKey:@"PSPBloom"];
    [_bloomSwitch addTarget:self action:@selector(onBloomChanged:) forControlEvents:UIControlEventValueChanged];
    [stack addArrangedSubview:[self makeLabeledRow:@"Dusk & Headlight Bloom" rightView:_bloomSwitch]];

    _filterSwitch = [[UISwitch alloc] init];
    _filterSwitch.onTintColor = accentGold();
    _filterSwitch.on = ![prefs objectForKey:@"PSPLinearFiltering"] || [prefs boolForKey:@"PSPLinearFiltering"];
    [_filterSwitch addTarget:self action:@selector(onFilteringChanged:) forControlEvents:UIControlEventValueChanged];
    [stack addArrangedSubview:[self makeLabeledRow:@"Smooth Image Scaling" rightView:_filterSwitch]];

    _fpsSwitch = [[UISwitch alloc] init];
    _fpsSwitch.onTintColor = accentGold();
    _fpsSwitch.on = _showFPS;
    [_fpsSwitch addTarget:self action:@selector(onFpsToggleChanged:) forControlEvents:UIControlEventValueChanged];
    [stack addArrangedSubview:[self makeLabeledRow:@"Performance Overlay (FPS)" rightView:_fpsSwitch]];

    // Controls section
    [stack addArrangedSubview:[self makeSectionHeader:@"Controls & Feel"]];

    _steerControl = [[UISegmentedControl alloc] initWithItems:@[@"Steer ◀▶", @"Analog", @"D-Pad"]];
    _steerControl.selectedSegmentIndex = static_cast<NSInteger>(_stick.controlMode);
    [_steerControl addTarget:self action:@selector(onSteerModeChanged:) forControlEvents:UIControlEventValueChanged];
    [stack addArrangedSubview:[self makeLabeledRow:@"Touch Steering" rightView:_steerControl]];

    _opacitySlider = [[UISlider alloc] init];
    _opacitySlider.minimumValue = 0.20f;
    _opacitySlider.maximumValue = 1.00f;
    _opacitySlider.value = static_cast<float>(_controlLayout.opacity);
    _opacitySlider.tintColor = accentGold();
    [_opacitySlider.widthAnchor constraintEqualToConstant:175].active = YES;
    [_opacitySlider addTarget:self action:@selector(onOpacityChanged:) forControlEvents:UIControlEventValueChanged];
    [stack addArrangedSubview:[self makeLabeledRow:@"Touch Opacity" rightView:_opacitySlider]];

    _hapticsSwitch = [[UISwitch alloc] init];
    _hapticsSwitch.onTintColor = accentGold();
    _hapticsSwitch.on = _hapticsEnabled;
    [_hapticsSwitch addTarget:self action:@selector(onHapticsChanged:) forControlEvents:UIControlEventValueChanged];
    [stack addArrangedSubview:[self makeLabeledRow:@"Button Haptics" rightView:_hapticsSwitch]];

    UIButton *editLayoutBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [editLayoutBtn setTitle:@"Move & Resize Buttons" forState:UIControlStateNormal];
    [editLayoutBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    editLayoutBtn.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.12];
    editLayoutBtn.layer.cornerRadius = 10;
    editLayoutBtn.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    [editLayoutBtn.heightAnchor constraintEqualToConstant:36].active = YES;
    [editLayoutBtn addTarget:self action:@selector(onEditLayoutTapped) forControlEvents:UIControlEventTouchUpInside];

    UIButton *resetLayoutBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [resetLayoutBtn setTitle:@"Reset Defaults" forState:UIControlStateNormal];
    [resetLayoutBtn setTitleColor:accentRed() forState:UIControlStateNormal];
    resetLayoutBtn.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];
    resetLayoutBtn.layer.cornerRadius = 10;
    resetLayoutBtn.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    [resetLayoutBtn.heightAnchor constraintEqualToConstant:36].active = YES;
    [resetLayoutBtn.widthAnchor constraintEqualToConstant:124].active = YES;
    [resetLayoutBtn addTarget:self action:@selector(onResetLayoutTapped) forControlEvents:UIControlEventTouchUpInside];

    UIStackView *layoutRow = [[UIStackView alloc] initWithArrangedSubviews:@[editLayoutBtn, resetLayoutBtn]];
    layoutRow.spacing = 10;
    [stack addArrangedSubview:layoutRow];

    // Audio section
    [stack addArrangedSubview:[self makeSectionHeader:@"Audio"]];

    _volumeSlider = [[UISlider alloc] init];
    _volumeSlider.minimumValue = 0.0f;
    _volumeSlider.maximumValue = 1.0f;
    _volumeSlider.value = [prefs objectForKey:@"PSPMasterVolume"] ? [prefs floatForKey:@"PSPMasterVolume"] : 1.0f;
    _volumeSlider.tintColor = accentGold();
    [_volumeSlider.widthAnchor constraintEqualToConstant:175].active = YES;
    [_volumeSlider addTarget:self action:@selector(onVolumeChanged:) forControlEvents:UIControlEventValueChanged];
    [stack addArrangedSubview:[self makeLabeledRow:@"Master Volume" rightView:_volumeSlider]];

    _muteSwitch = [[UISwitch alloc] init];
    _muteSwitch.onTintColor = accentRed();
    _muteSwitch.on = [prefs boolForKey:@"PSPAudioMuted"];
    [_muteSwitch addTarget:self action:@selector(onMuteChanged:) forControlEvents:UIControlEventValueChanged];
    [stack addArrangedSubview:[self makeLabeledRow:@"Mute Sound" rightView:_muteSwitch]];

    [_pauseCard.contentView addSubview:scroll];
    [_pauseBackdrop addSubview:_pauseCard];
    [self.view addSubview:_pauseBackdrop];

    [UIView animateWithDuration:0.20 animations:^{
        self->_pauseBackdrop.alpha = 1.0;
    }];
}

- (void)closePauseMenu {
    if (!_pauseBackdrop) return;
    UIView *bd = _pauseBackdrop;
    _pauseBackdrop = nil;
    _pauseCard = nil;
    _paused = NO;
    psp_audio_resume();
    [UIView animateWithDuration:0.18 animations:^{
        bd.alpha = 0.0;
    } completion:^(BOOL) {
        [bd removeFromSuperview];
    }];
}

- (void)onResolutionChanged:(UISegmentedControl *)seg {
    const int s = static_cast<int>(seg.selectedSegmentIndex) + 1;
    [NSUserDefaults.standardUserDefaults setInteger:s forKey:@"PSPInternalResolution"];
    psp_ios_set_resolution(s);
    _pauseSubtitle.text = [NSString stringWithFormat:@"Metal %dx%d · %@", psp_ios_width(), psp_ios_height(),
                           _controllerConnected ? (_controllerManager.controllerName ?: @"Controller") : @"Touch Racing"];
}

- (void)onVisualModeChanged:(UISegmentedControl *)seg {
    const int mode = static_cast<int>(seg.selectedSegmentIndex);
    [NSUserDefaults.standardUserDefaults setInteger:mode forKey:@"PSPVisualMode"];
    psp_ios_set_visual_mode(mode);
}

- (void)onDisplayModeChanged:(UISegmentedControl *)seg {
    const int mode = static_cast<int>(seg.selectedSegmentIndex);
    [NSUserDefaults.standardUserDefaults setInteger:mode forKey:@"PSPDisplayMode"];
    psp_ios_set_display_mode(mode);
}

- (void)onSharpnessChanged:(UISlider *)sl {
    [NSUserDefaults.standardUserDefaults setFloat:sl.value forKey:@"PSPSharpness"];
    psp_ios_set_sharpness(sl.value);
}

- (void)onTexUpscaleChanged:(UISwitch *)sw {
    [NSUserDefaults.standardUserDefaults setBool:sw.on forKey:@"PSPTexUpscale"];
    psp_ios_set_tex_upscale(sw.on ? 1 : 0);
}

- (void)onAnisotropyChanged:(UISwitch *)sw {
    [NSUserDefaults.standardUserDefaults setBool:sw.on forKey:@"PSPAnisotropy"];
    psp_ios_set_anisotropy(sw.on ? 1 : 0);
}

- (void)onBloomChanged:(UISwitch *)sw {
    [NSUserDefaults.standardUserDefaults setBool:sw.on forKey:@"PSPBloom"];
    psp_ios_set_bloom(sw.on ? 1 : 0);
}

- (void)onFilteringChanged:(UISwitch *)sw {
    [NSUserDefaults.standardUserDefaults setBool:sw.on forKey:@"PSPLinearFiltering"];
    psp_ios_set_filtering(sw.on ? 1 : 0);
}

- (void)onFpsToggleChanged:(UISwitch *)sw {
    _showFPS = sw.on;
    _fpsPill.hidden = !_showFPS;
    [NSUserDefaults.standardUserDefaults setBool:_showFPS forKey:@"PSPShowFPS"];
}

- (void)onSteerModeChanged:(UISegmentedControl *)seg {
    const PSPStickMode mode = static_cast<PSPStickMode>(seg.selectedSegmentIndex);
    [NSUserDefaults.standardUserDefaults setInteger:mode forKey:@"PSPControlMode"];
    _stick.controlMode = mode;
    const CGRect area = UIEdgeInsetsInsetRect(self.view.bounds, self.view.safeAreaInsets);
    [_controlLayout setBaseSize:[self stickSizeForMode:mode inArea:area] forIdentifier:@"Movement"];
}

- (void)onOpacityChanged:(UISlider *)sl {
    _controlLayout.opacity = sl.value;
}

- (void)onHapticsChanged:(UISwitch *)sw {
    _hapticsEnabled = sw.on;
    [NSUserDefaults.standardUserDefaults setBool:sw.on forKey:@"PSPHapticsEnabled"];
}

- (void)onEditLayoutTapped {
    UIView *bd = _pauseBackdrop;
    _pauseBackdrop = nil;
    _pauseCard = nil;
    [bd removeFromSuperview];
    [_controlLayout beginEditing];
}

- (void)onResetLayoutTapped {
    [_controlLayout resetLayout];
    _opacitySlider.value = static_cast<float>(_controlLayout.opacity);
    [self showToast:@"Button Layout Reset"];
}

- (void)onVolumeChanged:(UISlider *)sl {
    [NSUserDefaults.standardUserDefaults setFloat:sl.value forKey:@"PSPMasterVolume"];
    psp_audio_set_volume(sl.value);
}

- (void)onMuteChanged:(UISwitch *)sw {
    [NSUserDefaults.standardUserDefaults setBool:sw.on forKey:@"PSPAudioMuted"];
    psp_audio_set_muted(sw.on ? 1 : 0);
}

- (void)audioWillResign:(NSNotification *)n { (void)n; [self releaseGameInput]; psp_audio_pause(); }
- (void)audioDidBecomeActive:(NSNotification *)n { (void)n; if (_running && !_audioInterrupted && !_paused && !_controlLayout.editing) psp_audio_resume(); }
- (void)audioInterruption:(NSNotification *)note {
    const auto type = [note.userInfo[AVAudioSessionInterruptionTypeKey] unsignedIntegerValue];
    if (type == AVAudioSessionInterruptionTypeBegan) { _audioInterrupted = YES; psp_audio_pause(); }
    else { _audioInterrupted = NO; if (_running && !_paused && !_controlLayout.editing) psp_audio_resume(); }
}

- (void)startGame {
    NSString *bundle = NSBundle.mainBundle.bundlePath;
    NSString *gameDir = [bundle stringByAppendingPathComponent:@"game"];
    NSString *module = [gameDir stringByAppendingPathComponent:@"EBOOT.BIN"];
    NSString *disc = [gameDir stringByAppendingPathComponent:@"disc"];
    NSString *iso = [gameDir stringByAppendingPathComponent:@"nfsmw510.iso"];

    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    NSString *ms = [docs stringByAppendingPathComponent:@"ms0"];
    NSError *err = nil;
    if (![NSFileManager.defaultManager createDirectoryAtPath:ms withIntermediateDirectories:YES attributes:nil error:&err]) {
        [self showToast:err.localizedDescription ?: @"Storage error"];
        return;
    }

    NSUserDefaults *prefs = NSUserDefaults.standardUserDefaults;
    const NSInteger curVer = [prefs integerForKey:@"PSPSettingsSchemaVersion"];
    if (curVer < 2) {
        [prefs setInteger:2 forKey:@"PSPInternalResolution"];
        [prefs setBool:NO forKey:@"PSPShowFPS"];
        [prefs setInteger:0 forKey:@"PSPDisplayMode"];
        [prefs setInteger:PSPStickModeSteer forKey:@"PSPControlMode"];
        [prefs setBool:YES forKey:@"PSPHapticsEnabled"];
    }
    if (curVer < kSettingsSchemaVersion) {
        [prefs setInteger:kSettingsSchemaVersion forKey:@"PSPSettingsSchemaVersion"];
        [prefs setInteger:0 forKey:@"PSPVisualMode"];
        [prefs setFloat:0.50f forKey:@"PSPSharpness"];
        [prefs setBool:YES forKey:@"PSPTexUpscale"];
        [prefs setBool:YES forKey:@"PSPAnisotropy"];
        [prefs setBool:YES forKey:@"PSPBloom"];
    }

    NSInteger res = [prefs integerForKey:@"PSPInternalResolution"];
    if (res < 1 || res > 4) res = 2;

    _running = psp_ios_start(module.fileSystemRepresentation, disc.fileSystemRepresentation,
                             iso.fileSystemRepresentation, ms.fileSystemRepresentation, static_cast<int>(res));
    if (!_running || ![_screen configureWithDevice:psp_ios_metal_device()]) {
        _running = NO;
        [self showToast:@"Graphics Engine Initialization Failed"];
        return;
    }

    psp_ios_set_metal_layer(_screen.metalLayer);
    psp_ios_set_filtering(![prefs objectForKey:@"PSPLinearFiltering"] || [prefs boolForKey:@"PSPLinearFiltering"]);
    psp_ios_set_display_mode(static_cast<int>(std::clamp([prefs integerForKey:@"PSPDisplayMode"], (NSInteger)0, (NSInteger)2)));
    psp_ios_set_visual_mode(static_cast<int>(std::clamp([prefs integerForKey:@"PSPVisualMode"], (NSInteger)0, (NSInteger)2)));
    psp_ios_set_sharpness([prefs objectForKey:@"PSPSharpness"] ? [prefs floatForKey:@"PSPSharpness"] : 0.50f);
    psp_ios_set_tex_upscale(![prefs objectForKey:@"PSPTexUpscale"] || [prefs boolForKey:@"PSPTexUpscale"]);
    psp_ios_set_anisotropy(![prefs objectForKey:@"PSPAnisotropy"] || [prefs boolForKey:@"PSPAnisotropy"]);
    psp_ios_set_bloom(![prefs objectForKey:@"PSPBloom"] || [prefs boolForKey:@"PSPBloom"]);

    const float gain = [prefs objectForKey:@"PSPMasterVolume"] ? [prefs floatForKey:@"PSPMasterVolume"] : 1.0f;
    psp_audio_set_volume(gain);
    psp_audio_set_muted([prefs boolForKey:@"PSPAudioMuted"]);
    _audioReady = psp_audio_start();

    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserver:self selector:@selector(audioWillResign:) name:UIApplicationWillResignActiveNotification object:nil];
    [nc addObserver:self selector:@selector(audioDidBecomeActive:) name:UIApplicationDidBecomeActiveNotification object:nil];
    [nc addObserver:self selector:@selector(audioInterruption:) name:AVAudioSessionInterruptionNotification object:nil];

    [self createControls];
    _controllerManager = [[PSPControllerManager alloc] init];
    _controllerConnected = _controllerManager.connected;
    [self updateControllerVisibility];
    [GCController startWirelessControllerDiscoveryWithCompletionHandler:nil];

    _hapticsEnabled = ![prefs objectForKey:@"PSPHapticsEnabled"] || [prefs boolForKey:@"PSPHapticsEnabled"];
    _showFPS = [prefs boolForKey:@"PSPShowFPS"];
    _fpsPill.hidden = !_showFPS;
    _fpsStart = CACurrentMediaTime();
    _fpsFrames = 0;

    _displayLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(gameTick:)];
    _displayLink.preferredFramesPerSecond = 60;
    [_displayLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}

- (void)gameTick:(CADisplayLink *)link {
    (void)link;
    if (!_running) return;
    if (_paused || _controlLayout.editing || UIApplication.sharedApplication.applicationState != UIApplicationStateActive) {
        [self releaseGameInput];
        return;
    }

    @autoreleasepool {
        const PSPExternalPad physical = [_controllerManager readPad];
        if (physical.connected != _controllerConnected) {
            _controllerConnected = physical.connected;
            [self releaseGameInput];
            [self updateControllerVisibility];
            [self showToast:(_controllerConnected
                             ? [NSString stringWithFormat:@"%@ Connected", _controllerManager.controllerName]
                             : @"Touch Controls Active")];
        }

        const uint32_t combined = _buttons | _stick.buttons | physical.buttons;
        uint8_t lx = _stick.lx, ly = _stick.ly;
        if (physical.connected && (physical.lx != 128 || physical.ly != 128)) {
            lx = physical.lx;
            ly = physical.ly;
        }
        psp_ios_pad(combined, lx, ly);

        if (!psp_ios_frame()) {
            _running = NO;
            psp_audio_stop();
            [_displayLink invalidate];
            [self showToast:@"Game Session Ended"];
            return;
        }

        if (!_firstFramePresented) {
            _firstFramePresented = YES;
            UIView *overlay = _launchOverlay;
            _launchOverlay = nil;
            [UIView animateWithDuration:0.26 animations:^{
                overlay.alpha = 0.0;
            } completion:^(BOOL) {
                [overlay removeFromSuperview];
            }];
            if (_controllerConnected) {
                [self showToast:[NSString stringWithFormat:@"%@ Connected", _controllerManager.controllerName]];
            }
        }

        ++_fpsFrames;
        const CFTimeInterval now = CACurrentMediaTime();
        const double elapsed = now - _fpsStart;
        if (elapsed >= 1.0) {
            if (_showFPS) {
                _fpsLabel.text = [NSString stringWithFormat:@"Metal %dx%d · %.1f FPS",
                                  psp_ios_width(), psp_ios_height(), _fpsFrames / elapsed];
            }
            _fpsStart = now;
            _fpsFrames = 0;
        }
    }
}

@end

@interface SceneDelegate : UIResponder <UIWindowSceneDelegate>
@property(nonatomic, strong) UIWindow *window;
@end

@implementation SceneDelegate
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)opts {
    (void)session; (void)opts;
    if (![scene isKindOfClass:[UIWindowScene class]]) return;
    self.window = [[UIWindow alloc] initWithWindowScene:static_cast<UIWindowScene *>(scene)];
    self.window.rootViewController = [[GameViewController alloc] init];
    [self.window makeKeyAndVisible];
}
@end

@interface AppDelegate : UIResponder <UIApplicationDelegate>
@end

@implementation AppDelegate
- (BOOL)application:(UIApplication *)app didFinishLaunchingWithOptions:(NSDictionary *)opts { (void)app; (void)opts; return YES; }
- (UISceneConfiguration *)application:(UIApplication *)app configurationForConnectingSceneSession:(UISceneSession *)sess options:(UISceneConnectionOptions *)opts {
    (void)app; (void)opts;
    UISceneConfiguration *cfg = [[UISceneConfiguration alloc] initWithName:@"Game Scene" sessionRole:sess.role];
    cfg.sceneClass = [UIWindowScene class];
    cfg.delegateClass = [SceneDelegate class];
    return cfg;
}
- (UIInterfaceOrientationMask)application:(UIApplication *)app supportedInterfaceOrientationsForWindow:(UIWindow *)w {
    (void)app; (void)w;
    return UIInterfaceOrientationMaskLandscape;
}
@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([AppDelegate class]));
    }
}
