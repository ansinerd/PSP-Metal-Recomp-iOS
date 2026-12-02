#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import "PSPMetalView.h"

#include "PSPAudio.h"
#import "PSPStickView.h"
#import "PSPControllerManager.h"
#import "PSPControlLayout.h"
#include <cstdint>
#include <cstring>

extern "C" int psp_ios_start(
    const char *, const char *, const char *, int);

extern "C" int psp_ios_frame();
extern "C" id<MTLDevice> psp_ios_metal_device();
extern "C" void psp_ios_set_metal_layer(CAMetalLayer *);
extern "C" uint64_t psp_ios_flips();
extern "C" uint32_t psp_ios_vcount();
extern "C" int psp_ios_set_resolution(int scale);
extern "C" int psp_ios_width();
extern "C" int psp_ios_height();


extern "C" void psp_ios_pad(
    uint32_t, uint8_t, uint8_t);

@interface GameViewController : UIViewController
@end

@implementation GameViewController {
    PSPMetalView *_screen;
    UILabel *_status;
    CADisplayLink *_displayLink;
    uint32_t _buttons;
    uint64_t _frames, _lastFlips;
    uint32_t _lastVcount;
    CFTimeInterval _sampleStart;
    BOOL _running;
    BOOL _audioReady;
    PSPStickView *_analog, *_dpad;
    PSPControllerManager *_controller;
    PSPControlLayout *_layout;
    UIButton *_settings;
    UIImpactFeedbackGenerator *_light, *_medium;
    CFTimeInterval _lastHaptic;
    BOOL _controllerConnected, _settingsOpen;
    CGFloat _hapticStrength;

}

- (BOOL)prefersStatusBarHidden {
    return YES;
}

- (BOOL)prefersHomeIndicatorAutoHidden {
    return YES;
}

- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    return UIInterfaceOrientationMaskLandscape;
}

- (void)viewDidLoad {
    [super viewDidLoad];

    self.view.backgroundColor = UIColor.blackColor;

    _screen = [[PSPMetalView alloc]
        initWithFrame:self.view.bounds];

    _screen.autoresizingMask =
        UIViewAutoresizingFlexibleWidth |
        UIViewAutoresizingFlexibleHeight;

    _screen.opaque = YES;
    _screen.userInteractionEnabled = NO;
    _screen.contentScaleFactor = self.view.window.screen.scale ?: UIScreen.mainScreen.scale;
    [self.view addSubview:_screen];

    _status = [[UILabel alloc]
        initWithFrame:CGRectMake(20, 15, self.view.bounds.size.width - 40, 48)];
    _status.numberOfLines = 2;
    _status.autoresizingMask = UIViewAutoresizingFlexibleWidth;

    _status.textColor = UIColor.whiteColor;
    _status.font = [UIFont monospacedSystemFontOfSize:13
        weight:UIFontWeightMedium];

    _status.text = @"Initializing God of War...";

    [self.view addSubview:_status];

    [self performSelector:@selector(startGame)
        withObject:nil afterDelay:0.2];
}

- (void)addButton:(NSString *)title
             mask:(uint32_t)mask
                x:(CGFloat)x
                y:(CGFloat)y
{
    UIButton *button = [UIButton
        buttonWithType:UIButtonTypeCustom];

    button.frame = CGRectMake(x, y, 52, 52);
    button.tag = mask;

    button.backgroundColor =
        [UIColor colorWithWhite:0.15 alpha:0.60];

    button.layer.cornerRadius = 26;
    button.layer.borderWidth = 1;
    button.layer.borderColor =
        [UIColor colorWithWhite:1 alpha:0.5].CGColor;

    [button setTitle:title forState:UIControlStateNormal];

    button.titleLabel.font =
        [UIFont boldSystemFontOfSize:20];

    [button addTarget:self
        action:@selector(buttonDown:)
        forControlEvents:UIControlEventTouchDown];

    [button addTarget:self
        action:@selector(buttonUp:)
        forControlEvents:
            UIControlEventTouchUpInside |
            UIControlEventTouchUpOutside |
            UIControlEventTouchCancel |
            UIControlEventTouchDragExit];

    [button addTarget:self action:@selector(buttonDown:) forControlEvents:UIControlEventTouchDragEnter];
    [self.view addSubview:button];
    [_layout registerControl:button identifier:title];
}

- (void)buttonDown:(UIButton *)sender {
    if (_settingsOpen || _layout.editing || _controllerConnected) return;
    uint32_t mask = (uint32_t)sender.tag;
    if (!(_buttons & mask) && _hapticStrength > 0) {
        CFTimeInterval now = CACurrentMediaTime();
        if (now - _lastHaptic >= 0.045) {
            UIImpactFeedbackGenerator *feedback = (mask & 0xF000) ? _medium : _light;
            [feedback impactOccurredWithIntensity:_hapticStrength];
            [feedback prepare];
            _lastHaptic = now;
        }
    }
    _buttons |= mask;
}

- (void)buttonUp:(UIButton *)sender {
    _buttons &= ~(uint32_t)sender.tag;
}

- (void)resetControls {
    _buttons = 0;
    [_analog resetInput];
    [_dpad resetInput];
    psp_ios_pad(0, 128, 128);
}

- (void)createControls {
    CGRect area = UIEdgeInsetsInsetRect(self.view.bounds, self.view.safeAreaInsets);
    CGFloat l = CGRectGetMinX(area), r = CGRectGetMaxX(area);
    CGFloat t = CGRectGetMinY(area), b = CGRectGetMaxY(area);
    CGFloat mid = CGRectGetMidX(area);
    _layout = [[PSPControlLayout alloc] initWithHost:self.view];
    _controller = [PSPControllerManager new];
    _light = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    _medium = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
    NSNumber *strength = [NSUserDefaults.standardUserDefaults objectForKey:@"GL06HapticStrength"];
    _hapticStrength = strength ? MAX(0, MIN(1, strength.doubleValue)) : 0.65;
    _analog = [[PSPStickView alloc] initWithFrame:CGRectMake(l+16,b-126,110,110)];
    _dpad = [[PSPStickView alloc] initWithFrame:CGRectMake(l+16,MAX(t+52,b-238),94,94)];
    _dpad.digitalMode = YES;
    _dpad.mirrorAnalog = YES;
    [self.view addSubview:_analog];
    [self.view addSubview:_dpad];
    [_layout registerControl:_analog identifier:@"Analog"];
    [_layout registerControl:_dpad identifier:@"D-pad"];
    [self addButton:@"△" mask:0x1000 x:r-120 y:b-180];
    [self addButton:@"×" mask:0x4000 x:r-120 y:b-66];
    [self addButton:@"□" mask:0x8000 x:r-177 y:b-123];
    [self addButton:@"○" mask:0x2000 x:r-63 y:b-123];
    [self addButton:@"L" mask:0x0100 x:l+18 y:t+12];
    [self addButton:@"R" mask:0x0200 x:r-70 y:t+12];
    [self addButton:@"SEL" mask:0x0001 x:mid-62 y:b-58];
    [self addButton:@"II" mask:0x0008 x:mid+10 y:b-58];
    _settings = [UIButton buttonWithType:UIButtonTypeSystem];
    _settings.frame = CGRectMake(mid-35,t+8,70,36);
    _settings.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin;
    _settings.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55];
    _settings.layer.cornerRadius = 10;
    [_settings setTitle:@"Controls" forState:UIControlStateNormal];
    [_settings setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    [_settings addTarget:self action:@selector(controlSettings) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:_settings];
    [_layout applyLayout];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [_layout applyLayout];
}

- (void)controlSettings {
    [self resetControls];
    if (_layout.editing) {
        [_layout endEditing];
        [_settings setTitle:@"Controls" forState:UIControlStateNormal];
        return;
    }
    if (_settingsOpen) return;
    _settingsOpen = YES;
    UIAlertController *menu = [UIAlertController alertControllerWithTitle:@"Game settings" message:@"Drag and pinch controls in edit mode. Haptics respond to touch buttons." preferredStyle:UIAlertControllerStyleAlert];
    [menu addAction:[UIAlertAction actionWithTitle:@"Graphics resolution" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a){
        self->_settingsOpen = NO;
        [self performSelector:@selector(graphicsSettings) withObject:nil afterDelay:0.4];
    }]];
    [menu addAction:[UIAlertAction actionWithTitle:@"Edit positions and sizes" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a){
        self->_settingsOpen = NO;
        [self->_layout beginEditing];
        [self.view bringSubviewToFront:self->_settings];
        [self->_settings setTitle:@"Done" forState:UIControlStateNormal];
    }]];
    for (NSNumber *n in @[@25,@50,@75,@100]) {
        [menu addAction:[UIAlertAction actionWithTitle:[NSString stringWithFormat:@"Opacity %@%%",n] style:UIAlertActionStyleDefault handler:^(UIAlertAction *a){self->_layout.opacity=n.doubleValue/100; self->_settingsOpen=NO;}]];
    }
    for (NSNumber *n in @[@0,@35,@65,@100]) {
        [menu addAction:[UIAlertAction actionWithTitle:[NSString stringWithFormat:@"Haptics %@%%",n] style:UIAlertActionStyleDefault handler:^(UIAlertAction *a){
            self->_hapticStrength=n.doubleValue/100;
            [NSUserDefaults.standardUserDefaults setDouble:self->_hapticStrength forKey:@"GL06HapticStrength"];
            self->_settingsOpen=NO;
        }]];
    }
    [menu addAction:[UIAlertAction actionWithTitle:@"Reset layout" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a){[self->_layout resetLayout]; self->_settingsOpen=NO;}]];
    [menu addAction:[UIAlertAction actionWithTitle:@"Close" style:UIAlertActionStyleCancel handler:^(UIAlertAction *a){self->_settingsOpen=NO;}]];
    [self presentViewController:menu animated:YES completion:nil];
}

- (void)graphicsSettings {
    if (_settingsOpen || self.presentedViewController) return;
    [self resetControls];
    _settingsOpen = YES;
    NSString *message = [NSString stringWithFormat:@"Active: %d × %d. Changes apply immediately.", psp_ios_width(), psp_ios_height()];
    UIAlertController *menu = [UIAlertController alertControllerWithTitle:@"Internal resolution" message:message preferredStyle:UIAlertControllerStyleAlert];
    BOOL crisp = [NSUserDefaults.standardUserDefaults boolForKey:@"MetalCrispUpscale"];
    [menu addAction:[UIAlertAction actionWithTitle:(crisp ? @"Crisp upscale: On (turn off)" : @"Crisp upscale: Off (turn on)") style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        [NSUserDefaults.standardUserDefaults setBool:!crisp forKey:@"MetalCrispUpscale"];
        self->_settingsOpen = NO;
    }]];
    NSArray<NSString *> *labels = @[@"1× — 480 × 272", @"2× — 960 × 544", @"3× — 1440 × 816", @"4× — 1920 × 1088"];
    for (NSInteger i = 1; i <= 4; ++i) {
        [menu addAction:[UIAlertAction actionWithTitle:labels[i-1] style:UIAlertActionStyleDefault handler:^(UIAlertAction *a){
            if (psp_ios_set_resolution((int)i)) {
                [NSUserDefaults.standardUserDefaults setInteger:i forKey:@"MetalRenderScale"];
                self->_sampleStart = 0;
            } else {
                self->_status.text = @"Metal could not switch resolution.";
            }
            self->_settingsOpen = NO;
        }]];
    }
    [menu addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:^(UIAlertAction *a){self->_settingsOpen=NO;}]];
    [self presentViewController:menu animated:YES completion:nil];
}

- (void)startGame {
    NSString *root = [[NSBundle mainBundle]
        pathForResource:@"game" ofType:nil];

    if (!root) {
        _status.text = @"ERROR: Game resources missing";
        return;
    }

    NSString *module =
        [root stringByAppendingPathComponent:@"EBOOT.BIN"];

    NSString *disc =
        [root stringByAppendingPathComponent:@"disc"];

    NSString *documents =
        NSSearchPathForDirectoriesInDomains(
            NSDocumentDirectory,
            NSUserDomainMask, YES).firstObject;

    NSString *ms =
        [documents stringByAppendingPathComponent:@"ms0"];

    NSError *error = nil;

    if (![[NSFileManager defaultManager]
        createDirectoryAtPath:ms
        withIntermediateDirectories:YES
        attributes:nil error:&error]) {

        _status.text = error.localizedDescription;
        return;
    }

    NSUserDefaults *prefs = NSUserDefaults.standardUserDefaults;
    NSInteger requestedScale = [prefs integerForKey:@"MetalRenderScale"];
    if (requestedScale < 1 || requestedScale > 4) requestedScale = 1;
    if ([prefs boolForKey:@"MetalStartupPending"]) {
        requestedScale = 1;
        [prefs setInteger:1 forKey:@"MetalRenderScale"];
    }
    [prefs setBool:YES forKey:@"MetalStartupPending"];
    [prefs synchronize];
    _running = psp_ios_start(
        module.fileSystemRepresentation,
        disc.fileSystemRepresentation,
        ms.fileSystemRepresentation,
        (int)requestedScale);

    if (!_running) {
        _status.text = @"ERROR: PSP runtime startup failed";
        return;
    }

    if (![_screen configureWithDevice:psp_ios_metal_device()]) {
        _running = NO;
        _status.text = @"Metal display unavailable.";
        return;
    }
    psp_ios_set_metal_layer(_screen.metalLayer);
    _status.text = @"Metal renderer ready";

    _audioReady = psp_audio_start() != 0;
    if (!_audioReady) NSLog(@"GL05: audio unavailable; continuing silently");
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserver:self selector:@selector(audioWillResign:)
        name:UIApplicationWillResignActiveNotification object:nil];
    [nc addObserver:self selector:@selector(audioDidBecome:)
        name:UIApplicationDidBecomeActiveNotification object:nil];
    if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive)
        psp_audio_pause();
    [self createControls];

    _displayLink = [CADisplayLink
        displayLinkWithTarget:self
        selector:@selector(gameTick:)];

    _displayLink.preferredFramesPerSecond = 60;

    [_displayLink addToRunLoop:NSRunLoop.mainRunLoop
        forMode:NSRunLoopCommonModes];
}

- (void)audioWillResign:(NSNotification *)notification {
    (void)notification;
    [self resetControls];
    _sampleStart = 0;
    if (_audioReady) psp_audio_pause();
}

- (void)audioDidBecome:(NSNotification *)notification {
    (void)notification;
    _sampleStart = 0;
    if (_running && _audioReady) psp_audio_resume();
}

- (void)gameTick:(CADisplayLink *)link {
    if (!_running) return;

    if (UIApplication.sharedApplication.applicationState
        != UIApplicationStateActive) {
        _buttons = 0;
        _sampleStart = 0;
        return;
    }

    @autoreleasepool {
        PSPExternalPad external = [_controller readPad];
        if (_controllerConnected != external.connected) {
            [self resetControls];
            _controllerConnected = external.connected;
            _layout.temporarilyHidden = external.connected;
        }
        uint32_t buttons = _buttons | _dpad.buttons;
        uint8_t lx = _analog.lx, ly = _analog.ly;
        if (lx == 128 && ly == 128) { lx = _dpad.lx; ly = _dpad.ly; }
        if (external.connected) { buttons = external.buttons; lx = external.lx; ly = external.ly; }
        if (_layout.editing || _settingsOpen) { buttons = 0; lx = ly = 128; }
        psp_ios_pad(buttons, lx, ly);

        if (!psp_ios_frame()) {
            _running = NO;
            psp_audio_stop();
            _audioReady = NO;
            [_displayLink invalidate];
            _status.text = @"Guest or Metal presentation stopped";
            return;
        }

        const CFTimeInterval now = CACurrentMediaTime();
        const uint64_t flips = psp_ios_flips();
        const uint32_t vcount = psp_ios_vcount();
        if (_sampleStart == 0) {
            _sampleStart = now;
            _lastFlips = flips;
            _lastVcount = vcount;
            _frames = 0;
        } else {
            if (_frames == 0) {
            [NSUserDefaults.standardUserDefaults removeObjectForKey:@"MetalStartupPending"];
        }
        ++_frames;
            const double elapsed = now - _sampleStart;
            if (elapsed >= 1.0) {
                _status.text = [NSString stringWithFormat:
                    @"%dx%d | Present %.1f/s | Flip %.1f/s | VBlank %.1f/s\nAudio %@ | U %llu | O %llu",
                    psp_ios_width(), psp_ios_height(), _frames / elapsed,
                    (flips - _lastFlips) / elapsed,
                    uint32_t(vcount - _lastVcount) / elapsed,
                    _audioReady ? @"started" : @"unavailable",
                    (unsigned long long)psp_audio_underruns(),
                    (unsigned long long)psp_audio_overruns()];
                _sampleStart = now;
                _lastFlips = flips;
                _lastVcount = vcount;
                _frames = 0;
            }
        }
    }
}

@end


@interface SceneDelegate : UIResponder <UIWindowSceneDelegate>
@property(nonatomic, strong) UIWindow *window;
@end

@implementation SceneDelegate

- (void)scene:(UIScene *)scene
    willConnectToSession:(UISceneSession *)session
    options:(UISceneConnectionOptions *)connectionOptions
{
    if (![scene isKindOfClass:[UIWindowScene class]]) {
        return;
    }

    UIWindowScene *windowScene = (UIWindowScene *)scene;

    self.window = [[UIWindow alloc]
        initWithWindowScene:windowScene];

    self.window.rootViewController =
        [[GameViewController alloc] init];

    [self.window makeKeyAndVisible];

    NSLog(@"GodOfWar: UIWindowScene connected");
}

@end

@interface AppDelegate : UIResponder <UIApplicationDelegate>
@end

@implementation AppDelegate

- (BOOL)application:(UIApplication *)application
    didFinishLaunchingWithOptions:(NSDictionary *)options
{
    NSLog(@"GodOfWar: application launched");
    return YES;
}

- (UISceneConfiguration *)application:
    (UIApplication *)application
    configurationForConnectingSceneSession:
    (UISceneSession *)connectingSceneSession
    options:(UISceneConnectionOptions *)options
{
    UISceneConfiguration *config =
        [[UISceneConfiguration alloc]
            initWithName:@"Game Scene"
            sessionRole:connectingSceneSession.role];

    config.sceneClass = [UIWindowScene class];
    config.delegateClass = [SceneDelegate class];

    return config;
}

- (UIInterfaceOrientationMask)application:
    (UIApplication *)application
    supportedInterfaceOrientationsForWindow:
    (UIWindow *)window
{
    return UIInterfaceOrientationMaskLandscape;
}

@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(
            argc, argv, nil,
            NSStringFromClass([AppDelegate class]));
    }
}
