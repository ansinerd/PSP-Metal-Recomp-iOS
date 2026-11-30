#pragma once

#include <algorithm>
#include <cmath>
#include <cstdint>

namespace pspinput {

constexpr uint32_t SELECT   = 0x0001;
constexpr uint32_t START    = 0x0008;
constexpr uint32_t UP       = 0x0010;
constexpr uint32_t RIGHT    = 0x0020;
constexpr uint32_t DOWN     = 0x0040;
constexpr uint32_t LEFT     = 0x0080;
constexpr uint32_t L        = 0x0100;
constexpr uint32_t R        = 0x0200;
constexpr uint32_t TRIANGLE = 0x1000;
constexpr uint32_t CIRCLE   = 0x2000;
constexpr uint32_t CROSS    = 0x4000;
constexpr uint32_t SQUARE   = 0x8000;

struct PadState {
    uint32_t buttons = 0;
    uint8_t lx = 128;
    uint8_t ly = 128;
};

inline uint8_t encode_axis(float value) {
    value = std::clamp(value, -1.0f, 1.0f);
    const float range = value < 0.0f ? 128.0f : 127.0f;
    return static_cast<uint8_t>(std::clamp(std::lround(128.0f + value * range), 0L, 255L));
}

inline PadState analog(float x, float y, float deadzone = 0.12f, float sensitivity = 1.0f) {
    PadState state;
    deadzone = std::clamp(deadzone, 0.0f, 0.95f);
    sensitivity = std::clamp(sensitivity, 0.25f, 2.0f);
    const float magnitude = std::hypot(x, y);
    if (magnitude <= deadzone) return state;

    const float strength = std::clamp(((std::min(magnitude, 1.0f) - deadzone) / (1.0f - deadzone)) * sensitivity, 0.0f, 1.0f);
    state.lx = encode_axis((x / magnitude) * strength);
    state.ly = encode_axis((y / magnitude) * strength);
    return state;
}

inline PadState dpad(float x, float y, bool mirror_analog = true) {
    PadState state;
    if (std::hypot(x, y) < 0.25f) return state;

    const float angle = std::atan2(y, x);
    constexpr float kPi = 3.14159265358979323846f;
    const int sector = (static_cast<int>(std::lround(angle / (kPi / 4.0f))) + 8) % 8;
    constexpr uint32_t kDirections[8] = {
        RIGHT, RIGHT | DOWN, DOWN, DOWN | LEFT, LEFT, LEFT | UP, UP, UP | RIGHT
    };
    state.buttons = kDirections[sector];

    if (mirror_analog) {
        float dx = 0.0f, dy = 0.0f;
        if (state.buttons & LEFT)  dx -= 1.0f;
        if (state.buttons & RIGHT) dx += 1.0f;
        if (state.buttons & UP)    dy -= 1.0f;
        if (state.buttons & DOWN)  dy += 1.0f;
        const PadState stick = analog(dx, dy, 0.0f);
        state.lx = stick.lx;
        state.ly = stick.ly;
    }
    return state;
}

} // namespace pspinput
