#pragma once

#include <math.h>
#ifndef INFINITY
#define INFINITY (__builtin_inff())
#endif

#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>

#include "ge_backend.hpp"
#include "psprecomp/guest_memory.hpp"

#include <cstdint>
#include <functional>
#include <memory>
#include <vector>

namespace pspweb {

class GeMetal : public GeBackend {
public:
    explicit GeMetal(psprecomp::GuestMemory &memory);
    ~GeMetal() override;

    GeMetal(const GeMetal &) = delete;
    GeMetal &operator=(const GeMetal &) = delete;

    bool init();

    [[nodiscard]] id<MTLDevice> device() const noexcept;
    [[nodiscard]] bool healthy() const noexcept;

    struct RenderOptions {
        bool linear_filtering{true};
        int display_mode{0};    // 0 = 16:9 Fit, 1 = Full Screen, 2 = Stretch
        int visual_mode{0};     // 0 = OLED Remaster, 1 = Crisp Natural, 2 = Original PSP
        float sharpness{0.50f}; // 0.0 .. 1.0 RCAS edge sharpening
        bool bloom{true};       // Subtle headlight/dusk highlight bloom
        bool anisotropy{true};  // 8x anisotropic filtering with generated mipmaps
        bool tex_upscale{true}; // 2x edge-aware texture upscale (UI, menus, decals)
    };

    void set_render_options(const RenderOptions &opts);
    [[nodiscard]] const RenderOptions &render_options() const noexcept;

    int set_render_scale(int scale);
    [[nodiscard]] int render_scale() const noexcept;
    [[nodiscard]] int max_render_scale() const noexcept;

    // Presents `fb_address` (PSP VRAM/RAM) into `layer`, committing any queued frame work.
    bool present(CAMetalLayer *layer, std::uint32_t fb_address, std::uint32_t stride,
                 std::uint32_t format);

    void sync_guest_range(std::uint32_t address, std::size_t bytes, bool write);
    void next_frame();

    [[nodiscard]] bool is_gpu_target(std::uint32_t address, std::uint32_t format,
                                     std::uint32_t buf_width) const override;
    bool prepare_vram_read(std::uint32_t address, std::uint32_t bytes) override;

    void set_state(const GlDrawState &state) override;
    void triangle(const GlVertex &a, const GlVertex &b, const GlVertex &c) override;
    std::uint32_t vertex(const GlVertex &v) override;
    void indexed_triangle(std::uint32_t a, std::uint32_t b, std::uint32_t c) override;
    void flush() override;
    void forget_texture(const void *identity) override;

    void before_transfer(const TransferRect &src, const TransferRect &dst) override;
    void after_transfer(const TransferRect &dst) override;
    void set_vram_write_hook(std::function<void(std::uint32_t, std::uint32_t)> hook) override;

    [[nodiscard]] std::uint64_t draw_calls() const noexcept;
    [[nodiscard]] std::uint64_t downloads() const noexcept;
    [[nodiscard]] std::uint64_t uploads() const noexcept;
    void reset_counters();

private:
    struct Impl;
    std::unique_ptr<Impl> impl_;
};

} // namespace pspweb
