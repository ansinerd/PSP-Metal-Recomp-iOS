#import <Foundation/Foundation.h>

#include "GeMetal.hpp"
#include "PSPAudio.h"
#include "ge.hpp"
#include "ge_worker.hpp"
#include "kernel.hpp"
#include "psprecomp/elf32.hpp"
#include "psprecomp/interpreter.hpp"
#include "psprecomp/runtime.hpp"

#include <algorithm>
#include <cstdint>
#include <filesystem>
#include <memory>

namespace psprecomp {
void register_dynamic_code();
}

namespace {

std::unique_ptr<psprecomp::Runtime> g_runtime;
std::unique_ptr<pspweb::Kernel> g_kernel;
std::unique_ptr<pspweb::GeMetal> g_renderer;

CAMetalLayer *g_display_layer = nil;
pspweb::GeMetal::RenderOptions g_render_opts{};
int g_width = 480;
int g_height = 272;
bool g_running = false;

} // namespace

extern "C" int psp_ios_start(const char *module_path, const char *disc_path,
                             const char *iso_path, const char *save_path, int scale) {
    @autoreleasepool {
        try {
            if (g_runtime) return 1;

            g_runtime = std::make_unique<psprecomp::Runtime>();
            auto elf = psprecomp::Elf32Image::from_file(module_path);
            const std::uint32_t base = psprecomp::kDefaultPspUserLoadBase;
            const auto relocs = elf.load_and_relocate(g_runtime->memory(), base);
            (void)relocs;

            auto module = elf.find_module_info(g_runtime->memory(), base);
            if (!module) return 0;

            auto imports = elf.scan_imports(g_runtime->memory(), *module);
            std::uint32_t image_end = base;
            for (std::size_t i = 0; i < elf.segments().size(); ++i) {
                const auto &segment = elf.segments()[i];
                if (segment.type != 1u) continue;
                image_end = std::max(image_end, elf.segment_runtime_address(i, base) + segment.memory_size);
            }

            psprecomp::register_generated_functions(*g_runtime);
            psprecomp::register_dynamic_code();
            psprecomp::set_runtime_missing_code_handler(&psprecomp::run_dynamic_code);

            g_kernel = std::make_unique<pspweb::Kernel>(*g_runtime);
            g_kernel->reserve(base, image_end - base, "module:" + module->name);
            g_kernel->set_roots(disc_path ? disc_path : "", save_path ? save_path : "");
            if (iso_path && *iso_path && std::filesystem::exists(iso_path)) {
                g_kernel->set_iso_path(iso_path);
            }
            g_kernel->set_flash_root(std::filesystem::path(module_path).parent_path() / "flash0");
            g_kernel->add_main_module(*module, base, image_end - base);
            g_kernel->install(imports);
            g_kernel->set_audio_sink(&psp_audio_push);
            g_kernel->boot(elf.runtime_entry(base), module->gp, "disc0:/PSP_GAME/SYSDIR/EBOOT.BIN");

            bool init_ok = false;
            const int clamped_scale = std::clamp(scale, 1, 4);
            g_kernel->ge_worker().start([&] {
                g_renderer = std::make_unique<pspweb::GeMetal>(g_runtime->memory());
                init_ok = g_renderer->init();
                if (init_ok) {
                    g_renderer->set_render_scale(clamped_scale);
                    g_kernel->ge().set_backend(g_renderer.get());
                }
            });

            if (!init_ok || !g_renderer || !g_renderer->healthy()) {
                NSLog(@"PSP Metal initialization failed");
                g_renderer.reset();
                g_kernel.reset();
                g_runtime.reset();
                return 0;
            }

            g_width = 480 * g_renderer->render_scale();
            g_height = 272 * g_renderer->render_scale();
            g_running = true;
            NSLog(@"PSP: NFS Most Wanted 5-1-0 initialized at %dx%d (GE worker threaded)", g_width, g_height);
            return 1;
        } catch (const std::exception &e) {
            NSLog(@"PSP startup error: %s", e.what());
            return 0;
        }
    }
}

extern "C" id<MTLDevice> psp_ios_metal_device() {
    return g_renderer ? g_renderer->device() : nil;
}

extern "C" void psp_ios_set_metal_layer(CAMetalLayer *layer) {
    g_display_layer = layer;
}

extern "C" int psp_ios_set_resolution(int scale) {
    if (!g_renderer || !g_renderer->healthy() || !g_kernel) return 0;
    const int clamped = std::clamp(scale, 1, 4);
    int actual = 1;
    g_kernel->ge_worker().call([&] { actual = g_renderer->set_render_scale(clamped); });
    g_width = 480 * actual;
    g_height = 272 * actual;
    return 1;
}

extern "C" void psp_ios_set_filtering(int linear) { g_render_opts.linear_filtering = linear != 0; }
extern "C" void psp_ios_set_display_mode(int mode) { g_render_opts.display_mode = std::clamp(mode, 0, 2); }
extern "C" void psp_ios_set_stretch(int stretch) { g_render_opts.display_mode = stretch ? 2 : 0; }
extern "C" void psp_ios_set_visual_mode(int mode) { g_render_opts.visual_mode = std::clamp(mode, 0, 2); }
extern "C" void psp_ios_set_sharpness(float s) { g_render_opts.sharpness = std::clamp(s, 0.0f, 1.0f); }
extern "C" void psp_ios_set_bloom(int enabled) { g_render_opts.bloom = enabled != 0; }
extern "C" void psp_ios_set_anisotropy(int enabled) { g_render_opts.anisotropy = enabled != 0; }
extern "C" void psp_ios_set_tex_upscale(int enabled) { g_render_opts.tex_upscale = enabled != 0; }

extern "C" int psp_ios_frame() {
    if (!g_running || !g_kernel || !g_renderer || !g_display_layer) return 0;

    @autoreleasepool {
        try {
            const pspweb::GeMetal::RenderOptions opts = g_render_opts;
            g_kernel->ge_worker().call([&] { g_renderer->set_render_options(opts); });

            g_running = g_kernel->frame(16.0);
            if (!g_running) return 0;

            const auto &display = g_kernel->display();
            bool presented = false;
            bool healthy = true;
            g_kernel->ge_worker().call([&] {
                presented = g_renderer->present(
                    g_display_layer, display.framebuffer, display.stride, display.format);
                healthy = g_renderer->healthy();
            });

            if (!healthy) {
                NSLog(@"PSP Metal renderer failed");
                g_running = false;
                return 0;
            }
            (void)presented;
            return 1;
        } catch (const std::exception &e) {
            NSLog(@"PSP Metal frame error: %s", e.what());
            g_running = false;
            return 0;
        }
    }
}

extern "C" int psp_ios_width() { return g_width; }
extern "C" int psp_ios_height() { return g_height; }

extern "C" void psp_ios_pad(std::uint32_t buttons, std::uint8_t lx, std::uint8_t ly) {
    if (g_kernel) g_kernel->set_pad(buttons, lx, ly);
}

extern "C" void psp_ios_save_choice(int index) {
    if (g_kernel) g_kernel->savedata_choose(index);
}
