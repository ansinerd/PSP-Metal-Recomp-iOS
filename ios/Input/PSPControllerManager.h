#pragma once

#import <Foundation/Foundation.h>
#import <GameController/GameController.h>

#include <stdint.h>

struct PSPExternalPad {
    uint32_t buttons = 0;
    uint8_t lx = 128;
    uint8_t ly = 128;
    bool connected = false;
};

@interface PSPControllerManager : NSObject

@property(nonatomic, readonly) BOOL connected;
@property(nonatomic, readonly) NSString *controllerName;

- (PSPExternalPad)readPad;

@end
