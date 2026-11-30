#import "PSPControllerManager.h"
#include "PSPInputMath.hpp"

#include <algorithm>
#include <cmath>

@implementation PSPControllerManager

- (GCController *)activeController {
    for (GCController *controller in GCController.controllers) {
        if (controller.extendedGamepad) return controller;
    }
    return nil;
}

- (BOOL)connected {
    return [self activeController] != nil;
}

- (NSString *)controllerName {
    GCController *controller = [self activeController];
    return controller.vendorName ?: @"No controller connected";
}

- (PSPExternalPad)readPad {
    PSPExternalPad result;
    GCController *controller = [self activeController];
    GCExtendedGamepad *pad = controller.extendedGamepad;
    if (!pad) return result;

    result.connected = true;

    if (pad.dpad.up.pressed)       result.buttons |= pspinput::UP;
    if (pad.dpad.right.pressed)    result.buttons |= pspinput::RIGHT;
    if (pad.dpad.down.pressed)     result.buttons |= pspinput::DOWN;
    if (pad.dpad.left.pressed)     result.buttons |= pspinput::LEFT;
    if (pad.leftShoulder.pressed)  result.buttons |= pspinput::L;
    if (pad.rightShoulder.pressed) result.buttons |= pspinput::R;
    if (pad.buttonY.pressed)       result.buttons |= pspinput::TRIANGLE;
    if (pad.buttonB.pressed)       result.buttons |= pspinput::CIRCLE;
    if (pad.buttonA.pressed)       result.buttons |= pspinput::CROSS;
    if (pad.buttonX.pressed)       result.buttons |= pspinput::SQUARE;
    if (pad.buttonMenu.pressed)    result.buttons |= pspinput::START;
    if (pad.buttonOptions.pressed) result.buttons |= pspinput::SELECT;

    // Ergonomic racing trigger support alongside A/X.
    if (pad.rightTrigger.value > 0.25f) result.buttons |= pspinput::CROSS;
    if (pad.leftTrigger.value > 0.25f)  result.buttons |= pspinput::SQUARE;

    float deadzone = 0.12f;
    NSUserDefaults *prefs = NSUserDefaults.standardUserDefaults;
    if ([prefs objectForKey:@"PSPControllerDeadzone"]) {
        deadzone = std::clamp([prefs floatForKey:@"PSPControllerDeadzone"], 0.05f, 0.40f);
    }

    const pspinput::PadState stick = pspinput::analog(
        pad.leftThumbstick.xAxis.value,
        -pad.leftThumbstick.yAxis.value,
        deadzone, 1.0f);
    result.lx = stick.lx;
    result.ly = stick.ly;
    return result;
}

@end
