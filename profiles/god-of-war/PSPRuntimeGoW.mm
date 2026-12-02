#import <Foundation/Foundation.h>
#import "MetalCompat.h"

#include "GeMetal.hpp"
#include "kernel.hpp"
#include "PSPVramAccess.hpp"
#include <chrono>
#include <fstream>
#include "PSPAudio.h"
#include "psprecomp/elf32.hpp"
#include "psprecomp/interpreter.hpp"
#include "psprecomp/runtime.hpp"

#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <filesystem>
#include <memory>
#include <vector>
#include <sstream>
#include <iomanip>
#include <exception>
#include <string>

namespace psprecomp {
    void register_dynamic_code();
}

namespace {

std::unique_ptr<psprecomp::Runtime> runtime;
std::unique_ptr<pspweb::GeMetal> renderer;
std::unique_ptr<pspweb::Kernel> kernel;
std::ofstream perf;
using Clock = std::chrono::steady_clock;
std::uint64_t guestSyncs = 0;

CAMetalLayer *displayLayer = nil;

bool linearFiltering = true;
bool stretchDisplay = false;

int width = 480;
int height = 272;
bool running = false;
std::uint64_t diagnosticFrame = 0;
std::string diagnosticReport;

int diagnosticStop(const char *phase, const char *reason) {
    running = false;
    std::ostringstream report;
    report << "God of War 0.9.5 PSP Metal\n"
           << "Phase: " << phase << "\n"
           << "Reason: " << (reason ? reason : "unknown") << "\n"
           << "Attempted frame: " << diagnosticFrame << "\n"
           << "Render size: " << width << "x" << height << "\n";
    if (runtime) {
        const auto &cpu = runtime->cpu();
        report << std::hex << std::setfill('0')
               << "Guest PC: 0x" << std::setw(8) << cpu.pc << "\n"
               << "Guest RA: 0x" << std::setw(8) << cpu.gpr[31] << "\n"
               << "Guest SP: 0x" << std::setw(8) << cpu.gpr[29] << "\n"
               << "Dispatch PC: 0x" << std::setw(8)
               << psprecomp::runtime_dispatch_pc() << "\n"
               << std::dec << "Thread UID: " << psprecomp::runtime_thread_uid() << "\n"
               << "Thread name: " << psprecomp::runtime_thread_name() << "\n"
               << "Runtime stop reason (may be last slice): " << runtime->stop_reason() << "\n";
    }
    if (kernel) {
        const auto &d = kernel->display();
        report << "Kernel halt reason: " << kernel->halt_reason() << "\n"
               << "GE worker threaded: " << kernel->ge_worker().threaded() << "\n"
               << "Vcount: " << d.vcount << " flips: " << d.flips << "\n"
               << "Display framebuffer: 0x" << std::hex << d.framebuffer << std::dec
               << " stride=" << d.stride << " format=" << d.format << "\n";
    }
    diagnosticReport = report.str();
    NSLog(@"%s", diagnosticReport.c_str());
    return 0;
}



}

extern "C" int psp_ios_start(
    const char *modulePath,
    const char *discPath,
    const char *savePath,
    int scale)
{
    @autoreleasepool {
        try {
            if (runtime) return diagnosticStop("startup", "Runtime already exists");
            diagnosticFrame = 0;
            diagnosticReport.clear();

            runtime = std::make_unique<psprecomp::Runtime>();

            auto elf =
                psprecomp::Elf32Image::from_file(modulePath);

            const uint32_t base =
                psprecomp::kDefaultPspUserLoadBase;

            elf.load_and_relocate(runtime->memory(), base);

            auto module =
                elf.find_module_info(runtime->memory(), base);

            if (!module) return diagnosticStop("startup", "ELF module info missing");

            auto imports =
                elf.scan_imports(runtime->memory(), *module);

            uint32_t imageEnd = base;

            for (size_t i = 0; i < elf.segments().size(); ++i) {
                const auto &segment = elf.segments()[i];

                if (segment.type != 1u) continue;

                imageEnd = std::max(
                    imageEnd,
                    elf.segment_runtime_address(i, base)
                        + segment.memory_size);
            }

            psprecomp::register_generated_functions(*runtime);
            psprecomp::register_dynamic_code();

            psprecomp::set_runtime_missing_code_handler(
                &psprecomp::run_dynamic_code);

            kernel = std::make_unique<pspweb::Kernel>(*runtime);

            kernel->reserve(
                base, imageEnd - base,
                "module:" + module->name);

            kernel->set_roots(discPath, savePath);

            kernel->set_flash_root(
                std::filesystem::path(modulePath)
                    .parent_path() / "flash0");

            kernel->add_main_module(
                *module, base, imageEnd - base);

            kernel->install(imports);

            kernel->set_audio_sink(&psp_audio_push);

            kernel->boot(
                elf.runtime_entry(base),
                module->gp,
                "disc0:/PSP_GAME/SYSDIR/EBOOT.BIN");


            bool initialized = false;
            std::exception_ptr initError;
            kernel->ge_worker().start([&] {
                @autoreleasepool {
                    try {
                        renderer = std::make_unique<pspweb::GeMetal>(runtime->memory());
                        if (!renderer->init()) return;
                        int actual = renderer->set_render_scale(scale);
                        width = 480 * actual;
                        height = 272 * actual;
                        kernel->ge().set_backend(renderer.get());
                        initialized = true;
                    } catch (...) {
                        initError = std::current_exception();
                    }
                }
            });
            if (initError) std::rethrow_exception(initError);
            if (!initialized) return diagnosticStop("startup", "Metal initialization failed");
            psprecomp::vram_access::attach(runtime->memory(), nullptr,
                [](void *, uint32_t address, size_t bytes, psprecomp::vram_access::Access access) {
                    ++guestSyncs;
                    kernel->ge_worker().call([&] {
                        renderer->sync_guest_range(address, bytes, access == psprecomp::vram_access::Access::Write);
                    });
                    return true;
                });
            perf.open(std::filesystem::path(savePath).parent_path() / "MetalPerformance.log");
            perf << "God of War 0.9.5 | PSP Metal | GE threaded=" << kernel->ge_worker().threaded()
                 << " | kernel budget 16 ms" << std::endl;
            running = true;

            NSLog(@"PSP: runtime initialized at %dx%d",
                width, height);

            return 1;

        } catch (const std::exception &e) {
            return diagnosticStop("startup exception", e.what());
        }
    }
}


extern "C" id<MTLDevice> psp_ios_metal_device()
{
    return renderer ? renderer->device() : nil;
}

extern "C" void psp_ios_set_metal_layer(
    CAMetalLayer *layer)
{
    displayLayer = layer;
}

extern "C" int psp_ios_set_resolution(int scale)
{
    if (!running) return 0;
    int actual = 0;
    kernel->ge_worker().call([&] { actual = renderer->set_render_scale(scale); });
    width = 480 * actual;
    height = 272 * actual;
    return 1;
}

extern "C" void psp_ios_set_filtering(int linear)
{
    linearFiltering = linear != 0;
}

extern "C" void psp_ios_set_stretch(int stretch)
{
    stretchDisplay = stretch != 0;
}

extern "C" const char *psp_ios_diagnostic_report() {
    return diagnosticReport.c_str();
}

extern "C" int psp_ios_frame()
{
    if (!running || !kernel ||
        !renderer || !displayLayer)
        return diagnosticStop("frame guard", "Runtime, kernel, renderer or display layer unavailable");

    ++diagnosticFrame;

    @autoreleasepool {

        try {

            static auto sample = Clock::now();
            static uint64_t flips = 0, draws = 0, downloads = 0, uploads = 0, syncs = 0;
            static double cpuMs = 0, geMs = 0;
            auto before = Clock::now();
            running = kernel->frame(16.0);
            cpuMs += std::chrono::duration<double, std::milli>(Clock::now() - before).count();

            if (!running)
                return diagnosticStop("kernel frame", "Kernel frame returned false");

            const auto &display = kernel->display();

            pspweb::GeMetal::RenderOptions opts;
            opts.linear_filtering = linearFiltering;
            opts.display_mode = stretchDisplay ? 2 : 0;
            opts.visual_mode = 2;
            opts.sharpness = [NSUserDefaults.standardUserDefaults boolForKey:@"MetalCrispUpscale"] ? 0.5f : 0.f;
            opts.bloom = opts.anisotropy = opts.tex_upscale = false;
            bool presented = false, healthy = false;
            uint64_t d = 0, down = 0, up = 0;
            kernel->ge_worker().call([&] {
                renderer->set_render_options(opts);
                presented = renderer->present(displayLayer, display.framebuffer, display.stride, display.format);
                healthy = renderer->healthy();
                d = renderer->draw_calls();
                down = renderer->downloads();
                up = renderer->uploads();
            });
            auto now = Clock::now();
            double elapsed = std::chrono::duration<double>(now - sample).count();
            if (elapsed >= 3.0) {
                double busy = kernel->ge_worker().busy_ms();
                if (perf) perf << width << "x" << height << " flips/s=" << (display.flips-flips)/elapsed
                    << " cpu-frame-ms/s=" << cpuMs/elapsed << " ge-worker-ms/s=" << (busy-geMs)/elapsed
                    << " draws/s=" << (d-draws)/elapsed << " downloads/s=" << (down-downloads)/elapsed
                    << " uploads/s=" << (up-uploads)/elapsed << " cpu-vram-sync/s=" << (guestSyncs-syncs)/elapsed << std::endl;
                sample = now; flips = display.flips; draws = d; downloads = down; uploads = up;
                cpuMs = 0; geMs = busy; syncs = guestSyncs;
            }
            if (!healthy) {
                return diagnosticStop("Metal presentation", "Renderer unhealthy");
            }

            if (!presented) {

                static unsigned failures = 0;

                if (++failures <= 5)
                    NSLog(@"PSP Metal presentation skipped");
            }

            return 1;

        } catch (const std::exception &e) {

            return diagnosticStop("frame exception", e.what());
        } catch (...) {
            return diagnosticStop("frame exception", "Unknown C++ exception");
        }
    }
}

extern "C" int psp_ios_width()
{
    return width;
}

extern "C" int psp_ios_height()
{
    return height;
}

extern "C" void psp_ios_pad(
    uint32_t buttons,
    uint8_t lx,
    uint8_t ly)
{
    if (kernel)
        kernel->set_pad(buttons, lx, ly);
}

extern "C" void psp_ios_save_choice(int index)
{
    if (kernel)
        kernel->savedata_choose(index);
}


extern "C" uint64_t psp_ios_flips()
{
    return kernel ? kernel->display().flips : 0;
}
extern "C" uint32_t psp_ios_vcount()
{
    return kernel ? kernel->display().vcount : 0;
}
