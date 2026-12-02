#import "GeMetal.hpp"

#include <dispatch/dispatch.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstring>
#include <deque>
#include <limits>
#include <list>
#include <unordered_map>
#include <utility>
#include <vector>

namespace pspweb {
namespace {

constexpr std::uint32_t kVramSize = 0x200000u;
constexpr std::uint32_t kNotVram = std::numeric_limits<std::uint32_t>::max();
constexpr std::uint32_t kMaxSurfaceHeight = 512u;
constexpr std::size_t kMaxCachedTextures = 1024u;
constexpr int kMaxInflightFrames = 3;
constexpr std::size_t kRingBufferBytes = 8u * 1024u * 1024u;

NSString *const kMetalShaderSource = @R"(
#include <metal_stdlib>
using namespace metal;

struct VertexIn {
    float4 pos   [[attribute(0)]];
    float2 uv    [[attribute(1)]];
    float4 color [[attribute(2)]];
};

struct VertexOut {
    float4 position [[position]];
    float2 uv;
    float4 color;
    float  fog;
};

struct GeUniforms {
    float2 target;
    float2 origin;
    float2 fog;
    float2 tex_size;
    float2 tex_origin;
    float2 tex_window;
    float2 tex_clamp;
    float4 env;
    float4 src_scale;
    float4 fog_color;
    uint   flags;      // 0:clear 1:tex 2:tex_alpha 3:tex_double 4:tex_opaque 5:alpha_test 6:fog
    uint   tex_func;
    uint   alpha_func;
    int    alpha_ref;
    int    alpha_mask;
    uint   _pad0;
    uint   _pad1;
    uint   _pad2;
};

vertex VertexOut geVertexMain(VertexIn in [[stage_in]], constant GeUniforms &u [[buffer(1)]]) {
    VertexOut out;
    float w = in.pos.w;
    out.fog = w * u.fog.x + u.fog.y;
    float2 ndc = (in.pos.xy + u.origin) / u.target * 2.0 - 1.0;
    ndc.y = -ndc.y;
    float z = clamp(in.pos.z / 65535.0, 0.0, 1.0);
    out.position = float4(ndc * w, z * w, w);
    out.uv = in.uv;
    out.color = in.color;
    return out;
}

inline bool alphaCompare(uint f, int a, int b) {
    switch (f) {
    case 0: return false;
    case 1: return true;
    case 2: return a == b;
    case 3: return a != b;
    case 4: return a < b;
    case 5: return a <= b;
    case 6: return a > b;
    default: return a >= b;
    }
}

fragment float4 geFragmentMain(VertexOut in [[stage_in]],
                               constant GeUniforms &u [[buffer(1)]],
                               texture2d<float> tex [[texture(0)]],
                               sampler samp [[sampler(0)]]) {
    float4 c = in.color;
    if ((u.flags & 1u) != 0u) {
        return c;
    }
    if ((u.flags & 2u) != 0u) {
        float2 uv = in.uv;
        if (u.tex_window.x > 0.0) {
            float2 wrapped = uv - u.tex_window * floor(uv / u.tex_window);
            float2 clamped = clamp(uv, float2(0.5), u.tex_window - 0.5);
            uv = mix(wrapped, clamped, u.tex_clamp);
        }
        float4 t = tex.sample(samp, (uv + u.tex_origin) / u.tex_size);
        if ((u.flags & 16u) != 0u) t.a = 1.0;
        bool tex_alpha = (u.flags & 4u) != 0u;
        if (u.tex_func == 0u) {
            c.rgb *= t.rgb;
            if (tex_alpha) c.a *= t.a;
        } else if (u.tex_func == 1u) {
            c.rgb = tex_alpha ? mix(c.rgb, t.rgb, t.a) : t.rgb;
        } else if (u.tex_func == 2u) {
            c.rgb = mix(c.rgb, u.env.rgb, t.rgb);
            if (tex_alpha) c.a *= t.a;
        } else if (u.tex_func == 3u) {
            c.rgb = t.rgb;
            if (tex_alpha) c.a = t.a;
        } else {
            c.rgb += t.rgb;
            if (tex_alpha) c.a *= t.a;
        }
        if ((u.flags & 8u) != 0u) c.rgb *= 2.0;
        c = clamp(c, 0.0, 1.0);
    }
    if ((u.flags & 32u) != 0u) {
        int a = int(clamp(c.a, 0.0, 1.0) * 255.0 + 0.5) & u.alpha_mask;
        if (!alphaCompare(u.alpha_func, a, u.alpha_ref)) discard_fragment();
    }
    if ((u.flags & 64u) != 0u) {
        c.rgb = mix(u.fog_color.rgb, c.rgb, clamp(in.fog, 0.0, 1.0));
    }
    c.rgb *= u.src_scale.rgb;
    return c;
}

struct PresentUniforms {
    float2 dst_min;
    float2 dst_max;
    float2 src_origin;
    float2 src_rect;
    float2 tex_step;
    float  sharpness;
    int    visual_mode;
    int    bloom;
    int    _pad;
};

struct PresentOut {
    float4 position [[position]];
    float2 uv;
};

vertex PresentOut presentVertexMain(uint vid [[vertex_id]], constant PresentUniforms &u [[buffer(0)]]) {
    float2 p = float2(float(vid & 1u), float(vid >> 1u));
    float2 pos = mix(u.dst_min, u.dst_max, p);
    PresentOut out;
    out.position = float4(pos.x, -pos.y, 0.0, 1.0);
    out.uv = u.src_origin + p * u.src_rect;
    return out;
}

fragment float4 presentFragmentMain(PresentOut in [[stage_in]],
                                    constant PresentUniforms &u [[buffer(0)]],
                                    texture2d<float> tex [[texture(0)]],
                                    sampler samp [[sampler(0)]]) {
    float2 uv_min = u.src_origin + u.tex_step * 0.5;
    float2 uv_max = u.src_origin + u.src_rect - u.tex_step * 0.5;
    float2 uv = clamp(in.uv, uv_min, uv_max);
    float3 c = tex.sample(samp, uv).rgb;

    if (u.sharpness > 0.001 && u.tex_step.x > 0.0) {
        float3 n = tex.sample(samp, clamp(uv + float2(0.0, -u.tex_step.y), uv_min, uv_max)).rgb;
        float3 s = tex.sample(samp, clamp(uv + float2(0.0,  u.tex_step.y), uv_min, uv_max)).rgb;
        float3 w = tex.sample(samp, clamp(uv + float2(-u.tex_step.x, 0.0), uv_min, uv_max)).rgb;
        float3 e = tex.sample(samp, clamp(uv + float2( u.tex_step.x, 0.0), uv_min, uv_max)).rgb;
        float lc = dot(c, float3(0.299, 0.587, 0.114));
        float ln = dot(n, float3(0.299, 0.587, 0.114));
        float ls = dot(s, float3(0.299, 0.587, 0.114));
        float lw = dot(w, float3(0.299, 0.587, 0.114));
        float le = dot(e, float3(0.299, 0.587, 0.114));
        float mn = min(lc, min(min(ln, ls), min(lw, le)));
        float mx = max(lc, max(max(ln, ls), max(lw, le)));
        float amp = clamp(min(mn, 1.0 - mx) / max(mx, 1e-4), 0.0, 1.0);
        float weight = -sqrt(amp) * (0.145 * u.sharpness);
        c = clamp((c + (n + s + w + e) * weight) / max(1.0 + 4.0 * weight, 1e-3), 0.0, 1.0);
    }

    if (u.bloom != 0 && u.tex_step.x > 0.0) {
        float2 d1 = u.tex_step * 2.5;
        float2 d2 = u.tex_step * 5.5;
        float3 b = float3(0.0);
        b += max(tex.sample(samp, clamp(uv + float2(-d1.x, -d1.y), uv_min, uv_max)).rgb - 0.78, 0.0);
        b += max(tex.sample(samp, clamp(uv + float2( d1.x, -d1.y), uv_min, uv_max)).rgb - 0.78, 0.0);
        b += max(tex.sample(samp, clamp(uv + float2(-d1.x,  d1.y), uv_min, uv_max)).rgb - 0.78, 0.0);
        b += max(tex.sample(samp, clamp(uv + float2( d1.x,  d1.y), uv_min, uv_max)).rgb - 0.78, 0.0);
        b += max(tex.sample(samp, clamp(uv + float2(-d2.x,  0.0),  uv_min, uv_max)).rgb - 0.78, 0.0) * 0.65;
        b += max(tex.sample(samp, clamp(uv + float2( d2.x,  0.0),  uv_min, uv_max)).rgb - 0.78, 0.0) * 0.65;
        b += max(tex.sample(samp, clamp(uv + float2( 0.0, -d2.y), uv_min, uv_max)).rgb - 0.78, 0.0) * 0.65;
        b += max(tex.sample(samp, clamp(uv + float2( 0.0,  d2.y), uv_min, uv_max)).rgb - 0.78, 0.0) * 0.65;
        c = clamp(c + b * 0.085, 0.0, 1.0);
    }

    if (u.visual_mode == 0) {
        // OLED Remaster: deeper blacks, smooth contrast S-curve, adaptive vibrancy.
        c = clamp((c - 0.020) / 0.980, 0.0, 1.0);
        float3 smooth_c = c * c * (3.0 - 2.0 * c);
        c = mix(c, smooth_c, 0.26);
        float luma = dot(c, float3(0.299, 0.587, 0.114));
        float sat = max(max(c.r, c.g), c.b) - min(min(c.r, c.g), c.b);
        float boost = 1.0 + 0.22 * (1.0 - sat);
        c = clamp(mix(float3(luma), c, boost), 0.0, 1.0);
    } else if (u.visual_mode == 1) {
        // Crisp Natural: black-floor lift removal and gentle gamma crispness.
        c = clamp((c - 0.012) / 0.988, 0.0, 1.0);
        c = pow(c, float3(1.04));
    }

    return float4(c, 1.0);
}

fragment float4 uploadScaleFragmentMain(PresentOut in [[stage_in]],
                                        texture2d<float> tex [[texture(0)]],
                                        sampler samp [[sampler(0)]]) {
    return tex.sample(samp, in.uv);
}
)";

struct alignas(16) GeUniforms {
    float target[2];
    float origin[2];
    float fog[2];
    float tex_size[2];
    float tex_origin[2];
    float tex_window[2];
    float tex_clamp[2];
    float _pad_env[2];
    alignas(16) float env[4];
    alignas(16) float src_scale[4];
    alignas(16) float fog_color[4];
    std::uint32_t flags;
    std::uint32_t tex_func;
    std::uint32_t alpha_func;
    std::int32_t alpha_ref;
    std::int32_t alpha_mask;
    std::uint32_t _pad[3];
};
static_assert(offsetof(GeUniforms, env) == 64);
static_assert(offsetof(GeUniforms, flags) == 112);
static_assert(sizeof(GeUniforms) == 144);

struct PresentUniforms {
    float dst_min[2];
    float dst_max[2];
    float src_origin[2];
    float src_rect[2];
    float tex_step[2];
    float sharpness;
    std::int32_t visual_mode;
    std::int32_t bloom;
    std::int32_t _pad;
};
static_assert(offsetof(PresentUniforms, tex_step) == 32);
static_assert(sizeof(PresentUniforms) == 56);

inline bool color_close(std::uint32_t a, std::uint32_t b) {
    if (a == b) return true;
    const int da = std::abs(static_cast<int>(a >> 24u) - static_cast<int>(b >> 24u));
    if (da > 28) return false;
    const int dr = std::abs(static_cast<int>(a & 0xFFu) - static_cast<int>(b & 0xFFu));
    const int dg = std::abs(static_cast<int>((a >> 8u) & 0xFFu) - static_cast<int>((b >> 8u) & 0xFFu));
    const int db = std::abs(static_cast<int>((a >> 16u) & 0xFFu) - static_cast<int>((b >> 16u) & 0xFFu));
    return (dr + dg + db) <= 42;
}

inline std::uint32_t mix_rgba_3_1(std::uint32_t main_c, std::uint32_t edge_c) {
    if (main_c == edge_c) return main_c;
    const std::uint32_t r = ((main_c & 0xFFu) * 3u + (edge_c & 0xFFu)) >> 2u;
    const std::uint32_t g = (((main_c >> 8u) & 0xFFu) * 3u + ((edge_c >> 8u) & 0xFFu)) >> 2u;
    const std::uint32_t b = (((main_c >> 16u) & 0xFFu) * 3u + ((edge_c >> 16u) & 0xFFu)) >> 2u;
    const std::uint32_t a = (((main_c >> 24u) & 0xFFu) * 3u + ((edge_c >> 24u) & 0xFFu)) >> 2u;
    return r | (g << 8u) | (b << 16u) | (a << 24u);
}

void upscale_2x_rgba(const std::uint32_t *src, std::uint32_t w, std::uint32_t h, std::vector<std::uint32_t> &dst) {
    const std::uint32_t dw = w * 2u;
    const std::uint32_t dh = h * 2u;
    dst.resize(static_cast<std::size_t>(dw) * dh);
    for (std::uint32_t y = 0; y < h; ++y) {
        const std::uint32_t ym = (y > 0u) ? (y - 1u) : 0u;
        const std::uint32_t yp = (y + 1u < h) ? (y + 1u) : (h - 1u);
        const std::uint32_t *r0 = src + static_cast<std::size_t>(ym) * w;
        const std::uint32_t *r1 = src + static_cast<std::size_t>(y) * w;
        const std::uint32_t *r2 = src + static_cast<std::size_t>(yp) * w;
        std::uint32_t *out0 = dst.data() + static_cast<std::size_t>(y * 2u) * dw;
        std::uint32_t *out1 = out0 + dw;
        for (std::uint32_t x = 0; x < w; ++x) {
            const std::uint32_t xm = (x > 0u) ? (x - 1u) : 0u;
            const std::uint32_t xp = (x + 1u < w) ? (x + 1u) : (w - 1u);
            const std::uint32_t P = r1[x];
            const std::uint32_t N = r0[x], S = r2[x], W = r1[xm], E = r1[xp];
            std::uint32_t e0 = P, e1 = P, e2 = P, e3 = P;
            if (!color_close(N, S) && !color_close(W, E)) {
                if (color_close(W, N)) e0 = mix_rgba_3_1(N, W);
                if (color_close(N, E)) e1 = mix_rgba_3_1(N, E);
                if (color_close(W, S)) e2 = mix_rgba_3_1(S, W);
                if (color_close(S, E)) e3 = mix_rgba_3_1(S, E);
            }
            out0[x * 2u] = e0;
            out0[x * 2u + 1u] = e1;
            out1[x * 2u] = e2;
            out1[x * 2u + 1u] = e3;
        }
    }
}

inline std::uint32_t vram_offset(std::uint32_t address) {
    const std::uint32_t c = address & 0x1FFFFFFFu;
    if (c < 0x04000000u || c >= 0x04800000u) return kNotVram;
    return (c - 0x04000000u) & (kVramSize - 1u);
}

inline std::uint32_t bpp_of(std::uint32_t format) { return format == 3u ? 4u : 2u; }

inline std::uint32_t expand5(std::uint32_t v) { return (v << 3) | (v >> 2); }
inline std::uint32_t expand6(std::uint32_t v) { return (v << 2) | (v >> 4); }
inline std::uint32_t expand4(std::uint32_t v) { return v * 17u; }

inline std::uint32_t to_rgba(std::uint32_t v, std::uint32_t format) {
    switch (format) {
    case 0: return expand5(v & 31u) | (expand6((v >> 5) & 63u) << 8) | (expand5((v >> 11) & 31u) << 16) | 0xFF000000u;
    case 1: return expand5(v & 31u) | (expand5((v >> 5) & 31u) << 8) | (expand5((v >> 10) & 31u) << 16) | ((v >> 15) ? 0xFF000000u : 0u);
    default: return expand4(v & 15u) | (expand4((v >> 4) & 15u) << 8) | (expand4((v >> 8) & 15u) << 16) | (expand4((v >> 12) & 15u) << 24);
    }
}

inline std::uint32_t from_rgba(std::uint32_t rgba, std::uint32_t format) {
    const std::uint32_t r = rgba & 0xFFu, g = (rgba >> 8) & 0xFFu, b = (rgba >> 16) & 0xFFu, a = (rgba >> 24) & 0xFFu;
    switch (format) {
    case 0: return (r >> 3) | ((g >> 2) << 5) | ((b >> 3) << 11);
    case 1: return (r >> 3) | ((g >> 3) << 5) | ((b >> 3) << 10) | ((a >> 7) << 15);
    default: return (r >> 4) | ((g >> 4) << 4) | ((b >> 4) << 8) | ((a >> 4) << 12);
    }
}

inline MTLCompareFunction to_compare_func(std::uint32_t f) {
    static constexpr MTLCompareFunction kTable[8] = {
        MTLCompareFunctionNever, MTLCompareFunctionAlways,
        MTLCompareFunctionEqual, MTLCompareFunctionNotEqual,
        MTLCompareFunctionLess, MTLCompareFunctionLessEqual,
        MTLCompareFunctionGreater, MTLCompareFunctionGreaterEqual
    };
    return f < 8u ? kTable[f] : MTLCompareFunctionAlways;
}

inline MTLStencilOperation to_stencil_op(std::uint32_t op) {
    static constexpr MTLStencilOperation kTable[6] = {
        MTLStencilOperationKeep, MTLStencilOperationZero,
        MTLStencilOperationReplace, MTLStencilOperationInvert,
        MTLStencilOperationIncrementClamp, MTLStencilOperationDecrementClamp
    };
    return op < 6u ? kTable[op] : MTLStencilOperationKeep;
}

inline MTLBlendOperation to_blend_op(std::uint32_t eq) {
    switch (eq) {
    case 1: return MTLBlendOperationSubtract;
    case 2: return MTLBlendOperationReverseSubtract;
    case 3: return MTLBlendOperationMin;
    case 4: return MTLBlendOperationMax;
    default: return MTLBlendOperationAdd;
    }
}

inline MTLBlendFactor to_blend_factor(std::uint32_t f, bool is_src, std::uint32_t fix, bool &uses_const) {
    switch (f) {
    case 0: return is_src ? MTLBlendFactorDestinationColor : MTLBlendFactorSourceColor;
    case 1: return is_src ? MTLBlendFactorOneMinusDestinationColor : MTLBlendFactorOneMinusSourceColor;
    case 2: return MTLBlendFactorSourceAlpha;
    case 3: return MTLBlendFactorOneMinusSourceAlpha;
    case 4: return MTLBlendFactorDestinationAlpha;
    case 5: return MTLBlendFactorOneMinusDestinationAlpha;
    case 6: return MTLBlendFactorSourceAlpha;
    case 7: return MTLBlendFactorOneMinusSourceAlpha;
    case 8: return MTLBlendFactorDestinationAlpha;
    case 9: return MTLBlendFactorOneMinusDestinationAlpha;
    default: {
        const std::uint32_t c = fix & 0xFFFFFFu;
        if (c == 0u) return MTLBlendFactorZero;
        if (c == 0xFFFFFFu) return MTLBlendFactorOne;
        if (is_src) return MTLBlendFactorOne; // FixA scaled in shader via src_scale
        uses_const = true;
        return MTLBlendFactorBlendColor;
    }
    }
}

struct Rect {
    int x0{0}, y0{0}, x1{-1}, y1{-1};
    [[nodiscard]] bool empty() const { return x1 < x0 || y1 < y0; }
    void add(int ax0, int ay0, int ax1, int ay1) {
        if (ax1 < ax0 || ay1 < ay0) return;
        if (empty()) { x0 = ax0; y0 = ay0; x1 = ax1; y1 = ay1; }
        else { x0 = std::min(x0, ax0); y0 = std::min(y0, ay0); x1 = std::max(x1, ax1); y1 = std::max(y1, ay1); }
    }
    void add(const Rect &r) { add(r.x0, r.y0, r.x1, r.y1); }
    [[nodiscard]] bool intersects(const Rect &o) const {
        return !empty() && !o.empty() && x0 <= o.x1 && o.x0 <= x1 && y0 <= o.y1 && o.y0 <= y1;
    }
    [[nodiscard]] Rect clip(const Rect &o) const {
        if (!intersects(o)) return Rect{};
        return Rect{std::max(x0, o.x0), std::max(y0, o.y0), std::min(x1, o.x1), std::min(y1, o.y1)};
    }
};

struct Surface {
    std::uint32_t offset{}, stride{}, format{}, height{};
    id<MTLTexture> color{nil};
    id<MTLTexture> depth_stencil{nil};
    Rect content;
    Rect gpu_dirty;
    bool alive{true};
    bool dirty_in_frame{false};
    struct RowSpan {
        int cx0{0}, cx1{-1};
        int dx0{0}, dx1{-1};
    };
    std::vector<RowSpan> rows;
    std::vector<Rect> pending_uploads;
};

struct CachedTexture {
    id<MTLTexture> tex{nil};
    std::uint64_t hash{};
    std::uint32_t width{}, height{};
    bool upscaled{false};
    bool mipmapped{false};
    std::list<const void *>::iterator lru_it;
};

} // namespace

struct GeMetal::Impl {
    explicit Impl(psprecomp::GuestMemory &mem) : memory(mem) {}
    ~Impl() { shutdown(); }

    psprecomp::GuestMemory &memory;
    id<MTLDevice> device{nil};
    id<MTLCommandQueue> queue{nil};
    id<MTLLibrary> library{nil};
    id<MTLFunction> ge_vs{nil};
    id<MTLFunction> ge_fs{nil};
    id<MTLFunction> present_vs{nil};
    id<MTLFunction> present_fs{nil};
    MTLVertexDescriptor *vertex_desc{nil};

    id<MTLRenderPipelineState> present_pso{nil};
    id<MTLRenderPipelineState> upload_scale_pso{nil};
    id<MTLTexture> blank_texture{nil};
    std::array<id<MTLTexture>, kMaxInflightFrames> cpu_fb_textures{};
    id<MTLTexture> feedback_scratch{nil};
    std::uint32_t feedback_w{0}, feedback_h{0};

    std::array<id<MTLSamplerState>, 16> samplers{};
    id<MTLSamplerState> present_nearest{nil};
    id<MTLSamplerState> present_linear{nil};

    std::unordered_map<std::uint64_t, id<MTLRenderPipelineState>> pso_cache;
    std::unordered_map<std::uint64_t, id<MTLDepthStencilState>> ds_cache;
    std::unordered_map<const void *, CachedTexture> textures;
    std::list<const void *> texture_lru;

    std::deque<Surface> surfaces;

    // Frame pipelining: single command buffer + ring buffer per inflight slot.
    dispatch_semaphore_t inflight_sem{nil};
    std::array<id<MTLBuffer>, kMaxInflightFrames> ring_buffers{};
    id<MTLCommandBuffer> last_committed{nil};
    id<MTLCommandBuffer> frame_cmd{nil};
    id<MTLRenderCommandEncoder> encoder{nil};
    Surface *encoder_target{nullptr};
    std::uint32_t ring_slot{0};
    std::size_t ring_offset{0};
    bool slot_acquired{false};

    // Pending draw batch from Ge.
    GlDrawState state{};
    bool state_valid{false};
    std::vector<GlVertex> batch;
    std::vector<std::uint32_t> indices;
    std::vector<std::uint32_t> scratch_pixels;
    std::vector<std::uint32_t> upscale_pixels;

    RenderOptions opts{};
    int scale{1};
    int max_scale{4};
    bool initialized{false};
    bool healthy{false};

    std::function<void(std::uint32_t, std::uint32_t)> vram_write_hook;
    std::uint64_t draw_calls{0}, downloads{0}, uploads{0};

    bool init();
    void shutdown();

    void ensure_frame_cmd();
    void end_encoder();
    void wait_idle();

    id<MTLRenderPipelineState> pipeline_for(std::uint64_t key, bool blend,
                                            MTLBlendFactor src, MTLBlendFactor dst,
                                            MTLBlendOperation op, MTLColorWriteMask mask);
    id<MTLDepthStencilState> depth_stencil_for(std::uint64_t key, bool z_test, bool z_write,
                                               MTLCompareFunction z_func, bool stencil_on,
                                               MTLCompareFunction s_func, std::uint32_t s_read,
                                               std::uint32_t s_write, MTLStencilOperation s_fail,
                                               MTLStencilOperation s_zfail, MTLStencilOperation s_pass);

    Surface *find_surface(std::uint32_t offset, std::uint32_t stride, std::uint32_t format, int &ox, int &oy);
    Surface &surface_for_draw(std::uint32_t offset, std::uint32_t stride, std::uint32_t format,
                              std::uint32_t min_rows, int &ox, int &oy);
    void allocate_surface(Surface &s, std::uint32_t height);
    void grow_surface(Surface &s, std::uint32_t height);
    void mark_drawn(Surface &s, const Rect &r);
    void recompute_bounds(Surface &s);
    void apply_pending_uploads(Surface &s);
    void upload_rect(Surface &s, const Rect &rect);
    void download_surface(Surface &s);

    id<MTLTexture> upload_static_texture(const std::uint32_t *texels, std::uint32_t w, std::uint32_t h,
                                         bool &did_upscale, bool &did_mip);
    id<MTLTexture> resolve_texture(const GlDrawState &st, Surface *src_surface, int src_ox, int src_oy,
                                   Surface *dst_surface, GeUniforms &u);
    void flush_batch();
    bool present(CAMetalLayer *layer, std::uint32_t fb_address, std::uint32_t stride,
                 std::uint32_t format);
};

bool GeMetal::Impl::init() {
    if (initialized) return healthy;
    initialized = true;

    device = MTLCreateSystemDefaultDevice();
    if (!device) return false;
    queue = [device newCommandQueue];
    if (!queue) return false;

    NSError *err = nil;
    library = [device newLibraryWithSource:kMetalShaderSource options:nil error:&err];
    if (!library) {
        NSLog(@"[GeMetal] shader compile failed: %@", err);
        return false;
    }

    ge_vs = [library newFunctionWithName:@"geVertexMain"];
    ge_fs = [library newFunctionWithName:@"geFragmentMain"];
    present_vs = [library newFunctionWithName:@"presentVertexMain"];
    present_fs = [library newFunctionWithName:@"presentFragmentMain"];
    id<MTLFunction> upload_fs = [library newFunctionWithName:@"uploadScaleFragmentMain"];
    if (!ge_vs || !ge_fs || !present_vs || !present_fs || !upload_fs) return false;

    vertex_desc = [[MTLVertexDescriptor alloc] init];
    vertex_desc.attributes[0].format = MTLVertexFormatFloat4;
    vertex_desc.attributes[0].offset = offsetof(GlVertex, x);
    vertex_desc.attributes[0].bufferIndex = 0;
    vertex_desc.attributes[1].format = MTLVertexFormatFloat2;
    vertex_desc.attributes[1].offset = offsetof(GlVertex, u);
    vertex_desc.attributes[1].bufferIndex = 0;
    vertex_desc.attributes[2].format = MTLVertexFormatUChar4Normalized;
    vertex_desc.attributes[2].offset = offsetof(GlVertex, r);
    vertex_desc.attributes[2].bufferIndex = 0;
    vertex_desc.layouts[0].stride = sizeof(GlVertex);
    vertex_desc.layouts[0].stepRate = 1;
    vertex_desc.layouts[0].stepFunction = MTLVertexStepFunctionPerVertex;

    // Present pipeline (writes directly to CAMetalLayer BGRA8Unorm drawable).
    MTLRenderPipelineDescriptor *pdesc = [[MTLRenderPipelineDescriptor alloc] init];
    pdesc.vertexFunction = present_vs;
    pdesc.fragmentFunction = present_fs;
    pdesc.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    present_pso = [device newRenderPipelineStateWithDescriptor:pdesc error:&err];
    if (!present_pso) {
        NSLog(@"[GeMetal] present PSO failed: %@", err);
        return false;
    }

    pdesc.fragmentFunction = upload_fs;
    pdesc.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    upload_scale_pso = [device newRenderPipelineStateWithDescriptor:pdesc error:&err];
    if (!upload_scale_pso) {
        NSLog(@"[GeMetal] upload_scale PSO failed: %@", err);
        return false;
    }

    for (int i = 0; i < 16; ++i) {
        MTLSamplerDescriptor *sd = [[MTLSamplerDescriptor alloc] init];
        const bool clamp_u = (i & 1) != 0;
        const bool clamp_v = (i & 2) != 0;
        const bool linear = (i & 4) != 0;
        const bool aniso = (i & 8) != 0;
        sd.sAddressMode = clamp_u ? MTLSamplerAddressModeClampToEdge : MTLSamplerAddressModeRepeat;
        sd.tAddressMode = clamp_v ? MTLSamplerAddressModeClampToEdge : MTLSamplerAddressModeRepeat;
        sd.minFilter = linear ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
        sd.magFilter = linear ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
        sd.mipFilter = aniso ? MTLSamplerMipFilterLinear : MTLSamplerMipFilterNotMipmapped;
        sd.maxAnisotropy = (linear && aniso) ? 8 : 1;
        samplers[static_cast<std::size_t>(i)] = [device newSamplerStateWithDescriptor:sd];
    }
    present_nearest = samplers[3]; // clamp_u + clamp_v + nearest
    present_linear = samplers[7];  // clamp_u + clamp_v + linear

    MTLTextureDescriptor *bdesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                     width:1 height:1 mipmapped:NO];
    bdesc.storageMode = MTLStorageModeShared;
    blank_texture = [device newTextureWithDescriptor:bdesc];
    const std::uint32_t white = 0xFFFFFFFFu;
    [blank_texture replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:&white bytesPerRow:4];

    inflight_sem = dispatch_semaphore_create(kMaxInflightFrames);
    for (int i = 0; i < kMaxInflightFrames; ++i) {
        ring_buffers[static_cast<std::size_t>(i)] = [device newBufferWithLength:kRingBufferBytes
                                                                       options:MTLResourceStorageModeShared];
        if (!ring_buffers[static_cast<std::size_t>(i)]) return false;
    }

    max_scale = 4;
    healthy = true;
    return true;
}

void GeMetal::Impl::shutdown() {
    wait_idle();
    end_encoder();
    frame_cmd = nil;
    last_committed = nil;
    pso_cache.clear();
    ds_cache.clear();
    textures.clear();
    texture_lru.clear();
    surfaces.clear();
    for (auto &b : ring_buffers) b = nil;
    blank_texture = nil;
    for (auto &t : cpu_fb_textures) t = nil;
    feedback_scratch = nil;
    present_pso = nil;
    upload_scale_pso = nil;
    library = nil;
    queue = nil;
    device = nil;
}

void GeMetal::Impl::ensure_frame_cmd() {
    if (frame_cmd != nil) return;
    if (!slot_acquired && inflight_sem != nil) {
        dispatch_semaphore_wait(inflight_sem, DISPATCH_TIME_FOREVER);
        slot_acquired = true;
        ring_slot = (ring_slot + 1u) % kMaxInflightFrames;
        ring_offset = 0;
    }
    frame_cmd = [queue commandBuffer];
}

void GeMetal::Impl::end_encoder() {
    if (encoder != nil) {
        [encoder endEncoding];
        encoder = nil;
        encoder_target = nullptr;
    }
}

void GeMetal::Impl::wait_idle() {
    if (frame_cmd != nil) {
        end_encoder();
        id<MTLCommandBuffer> cmd = frame_cmd;
        frame_cmd = nil;
        dispatch_semaphore_t sem = slot_acquired ? inflight_sem : nil;
        slot_acquired = false;
        if (sem != nil) {
            [cmd addCompletedHandler:^(id<MTLCommandBuffer>) { dispatch_semaphore_signal(sem); }];
        }
        [cmd commit];
        [cmd waitUntilCompleted];
        last_committed = nil;
        for (auto &s : surfaces) s.dirty_in_frame = false;
    } else if (last_committed != nil) {
        [last_committed waitUntilCompleted];
        last_committed = nil;
    }
}

id<MTLRenderPipelineState> GeMetal::Impl::pipeline_for(std::uint64_t key, bool blend,
                                                       MTLBlendFactor src, MTLBlendFactor dst,
                                                       MTLBlendOperation op, MTLColorWriteMask mask) {
    auto it = pso_cache.find(key);
    if (it != pso_cache.end()) return it->second;

    MTLRenderPipelineDescriptor *desc = [[MTLRenderPipelineDescriptor alloc] init];
    desc.vertexFunction = ge_vs;
    desc.fragmentFunction = ge_fs;
    desc.vertexDescriptor = vertex_desc;
    MTLRenderPipelineColorAttachmentDescriptor *att = desc.colorAttachments[0];
    att.pixelFormat = MTLPixelFormatRGBA8Unorm;
    att.writeMask = mask;
    att.blendingEnabled = blend;
    if (blend) {
        att.rgbBlendOperation = op;
        att.alphaBlendOperation = op;
        att.sourceRGBBlendFactor = src;
        att.destinationRGBBlendFactor = dst;
        att.sourceAlphaBlendFactor = src;
        att.destinationAlphaBlendFactor = dst;
    }
    desc.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
    desc.stencilAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;

    NSError *err = nil;
    id<MTLRenderPipelineState> pso = [device newRenderPipelineStateWithDescriptor:desc error:&err];
    if (!pso) {
        NSLog(@"[GeMetal] pipeline error: %@", err);
        healthy = false;
        return nil;
    }
    pso_cache[key] = pso;
    return pso;
}

id<MTLDepthStencilState> GeMetal::Impl::depth_stencil_for(std::uint64_t key, bool z_test, bool z_write,
                                                          MTLCompareFunction z_func, bool stencil_on,
                                                          MTLCompareFunction s_func, std::uint32_t s_read,
                                                          std::uint32_t s_write, MTLStencilOperation s_fail,
                                                          MTLStencilOperation s_zfail, MTLStencilOperation s_pass) {
    auto it = ds_cache.find(key);
    if (it != ds_cache.end()) return it->second;

    MTLDepthStencilDescriptor *desc = [[MTLDepthStencilDescriptor alloc] init];
    desc.depthCompareFunction = z_test ? z_func : MTLCompareFunctionAlways;
    desc.depthWriteEnabled = z_test && z_write;
    if (stencil_on) {
        MTLStencilDescriptor *sd = [[MTLStencilDescriptor alloc] init];
        sd.stencilCompareFunction = s_func;
        sd.stencilFailureOperation = s_fail;
        sd.depthFailureOperation = s_zfail;
        sd.depthStencilPassOperation = s_pass;
        sd.readMask = s_read;
        sd.writeMask = s_write;
        desc.frontFaceStencil = sd;
        desc.backFaceStencil = sd;
    }
    id<MTLDepthStencilState> state_obj = [device newDepthStencilStateWithDescriptor:desc];
    ds_cache[key] = state_obj;
    return state_obj;
}

void GeMetal::Impl::allocate_surface(Surface &s, std::uint32_t height) {
    s.height = std::min(height, kMaxSurfaceHeight);
    const std::uint32_t pw = std::max(s.stride, 1u) * static_cast<std::uint32_t>(scale);
    const std::uint32_t ph = std::max(s.height, 1u) * static_cast<std::uint32_t>(scale);

    MTLTextureDescriptor *cdesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                     width:pw height:ph mipmapped:NO];
    cdesc.storageMode = MTLStorageModeShared;
    cdesc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    s.color = [device newTextureWithDescriptor:cdesc];

    MTLTextureDescriptor *ddesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float_Stencil8
                                                                                     width:pw height:ph mipmapped:NO];
    ddesc.storageMode = MTLStorageModePrivate;
    ddesc.usage = MTLTextureUsageRenderTarget;
    s.depth_stencil = [device newTextureWithDescriptor:ddesc];

    // Clear initial color/depth/stencil cleanly (matching GeGl::allocate).
    end_encoder();
    ensure_frame_cmd();
    MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
    rpd.colorAttachments[0].texture = s.color;
    rpd.colorAttachments[0].loadAction = MTLLoadActionClear;
    rpd.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 0.0);
    rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
    rpd.depthAttachment.texture = s.depth_stencil;
    rpd.depthAttachment.loadAction = MTLLoadActionClear;
    rpd.depthAttachment.clearDepth = 0.0;
    rpd.depthAttachment.storeAction = MTLStoreActionStore;
    rpd.stencilAttachment.texture = s.depth_stencil;
    rpd.stencilAttachment.loadAction = MTLLoadActionClear;
    rpd.stencilAttachment.clearStencil = 0;
    rpd.stencilAttachment.storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> init_enc = [frame_cmd renderCommandEncoderWithDescriptor:rpd];
    [init_enc endEncoding];
    s.dirty_in_frame = true;

    s.rows.assign(s.height, Surface::RowSpan{});
}

void GeMetal::Impl::grow_surface(Surface &s, std::uint32_t new_height) {
    new_height = std::min(new_height, kMaxSurfaceHeight);
    if (new_height <= s.height) return;

    end_encoder();
    ensure_frame_cmd();

    id<MTLTexture> old_c = s.color;
    id<MTLTexture> old_d = s.depth_stencil;
    const std::uint32_t old_h = s.height;

    s.height = new_height;
    const std::uint32_t pw = s.stride * static_cast<std::uint32_t>(scale);
    const std::uint32_t ph = s.height * static_cast<std::uint32_t>(scale);

    MTLTextureDescriptor *cdesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                     width:pw height:ph mipmapped:NO];
    cdesc.storageMode = MTLStorageModeShared;
    cdesc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    s.color = [device newTextureWithDescriptor:cdesc];

    MTLTextureDescriptor *ddesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float_Stencil8
                                                                                     width:pw height:ph mipmapped:NO];
    ddesc.storageMode = MTLStorageModePrivate;
    ddesc.usage = MTLTextureUsageRenderTarget;
    s.depth_stencil = [device newTextureWithDescriptor:ddesc];

    MTLRenderPassDescriptor *clear_rpd = [MTLRenderPassDescriptor renderPassDescriptor];
    clear_rpd.colorAttachments[0].texture = s.color;
    clear_rpd.colorAttachments[0].loadAction = MTLLoadActionClear;
    clear_rpd.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 0.0);
    clear_rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
    clear_rpd.depthAttachment.texture = s.depth_stencil;
    clear_rpd.depthAttachment.loadAction = MTLLoadActionClear;
    clear_rpd.depthAttachment.clearDepth = 0.0;
    clear_rpd.depthAttachment.storeAction = MTLStoreActionStore;
    clear_rpd.stencilAttachment.texture = s.depth_stencil;
    clear_rpd.stencilAttachment.loadAction = MTLLoadActionClear;
    clear_rpd.stencilAttachment.clearStencil = 0;
    clear_rpd.stencilAttachment.storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> clear_enc = [frame_cmd renderCommandEncoderWithDescriptor:clear_rpd];
    [clear_enc endEncoding];

    if (old_c && old_h > 0u) {
        id<MTLBlitCommandEncoder> blit = [frame_cmd blitCommandEncoder];
        const NSUInteger copy_h = old_h * static_cast<NSUInteger>(scale);
        [blit copyFromTexture:old_c sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                   sourceSize:MTLSizeMake(pw, copy_h, 1)
                    toTexture:s.color destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
        if (old_d) {
            [blit copyFromTexture:old_d sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                       sourceSize:MTLSizeMake(pw, copy_h, 1)
                        toTexture:s.depth_stencil destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
        }
        [blit endEncoding];
        s.dirty_in_frame = true;
    }
    s.rows.resize(s.height, Surface::RowSpan{});
}

Surface *GeMetal::Impl::find_surface(std::uint32_t offset, std::uint32_t stride, std::uint32_t format, int &ox, int &oy) {
    const std::uint32_t bpp = bpp_of(format);
    for (auto &s : surfaces) {
        if (!s.alive || s.stride != stride || bpp_of(s.format) != bpp || offset < s.offset) continue;
        const std::uint32_t rel = offset - s.offset;
        const std::uint32_t row_bytes = s.stride * bpp;
        if (row_bytes == 0u || (rel % bpp) != 0u) continue;
        const std::uint32_t y = rel / row_bytes;
        const std::uint32_t x = (rel % row_bytes) / bpp;
        if (y < s.height && x < s.stride) {
            ox = static_cast<int>(x);
            oy = static_cast<int>(y);
            return &s;
        }
    }
    return nullptr;
}

Surface &GeMetal::Impl::surface_for_draw(std::uint32_t offset, std::uint32_t stride, std::uint32_t format,
                                         std::uint32_t min_rows, int &ox, int &oy) {
    stride = std::clamp(stride, 1u, 1024u);
    const std::uint32_t wanted_h = std::clamp(min_rows, 272u, kMaxSurfaceHeight);
    if (Surface *existing = find_surface(offset, stride, format, ox, oy)) {
        const std::uint32_t needed = static_cast<std::uint32_t>(oy) + wanted_h;
        if (needed > existing->height) grow_surface(*existing, needed);
        existing->format = format;
        return *existing;
    }

    surfaces.emplace_back();
    Surface &s = surfaces.back();
    s.offset = offset;
    s.stride = stride;
    s.format = format;
    allocate_surface(s, wanted_h);
    upload_rect(s, Rect{0, 0, static_cast<int>(s.stride) - 1, static_cast<int>(s.height) - 1});
    ox = 0;
    oy = 0;
    return s;
}

void GeMetal::Impl::mark_drawn(Surface &s, const Rect &r) {
    const Rect clipped = r.clip(Rect{0, 0, static_cast<int>(s.stride) - 1, static_cast<int>(s.height) - 1});
    if (clipped.empty()) return;
    s.content.add(clipped);
    s.gpu_dirty.add(clipped);
    for (int y = clipped.y0; y <= clipped.y1; ++y) {
        auto &row = s.rows[static_cast<std::size_t>(y)];
        row.cx0 = (row.cx1 < row.cx0) ? clipped.x0 : std::min(row.cx0, clipped.x0);
        row.cx1 = (row.cx1 < row.cx0) ? clipped.x1 : std::max(row.cx1, clipped.x1);
        row.dx0 = (row.dx1 < row.dx0) ? clipped.x0 : std::min(row.dx0, clipped.x0);
        row.dx1 = (row.dx1 < row.dx0) ? clipped.x1 : std::max(row.dx1, clipped.x1);
    }
}

void GeMetal::Impl::recompute_bounds(Surface &s) {
    s.content = Rect{};
    s.gpu_dirty = Rect{};
    for (std::size_t y = 0; y < s.rows.size(); ++y) {
        if (s.rows[y].cx0 <= s.rows[y].cx1) s.content.add(s.rows[y].cx0, static_cast<int>(y), s.rows[y].cx1, static_cast<int>(y));
        if (s.rows[y].dx0 <= s.rows[y].dx1) s.gpu_dirty.add(s.rows[y].dx0, static_cast<int>(y), s.rows[y].dx1, static_cast<int>(y));
    }
}

void GeMetal::Impl::upload_rect(Surface &s, const Rect &rect) {
    const std::uint8_t *vram = memory.raw_pointer(0x04000000u, kVramSize);
    const Rect r = rect.clip(Rect{0, 0, static_cast<int>(s.stride) - 1, static_cast<int>(s.height) - 1});
    if (!vram || r.empty() || !s.color) return;

    if (s.dirty_in_frame) wait_idle();

    const std::uint32_t x0 = static_cast<std::uint32_t>(r.x0);
    const std::uint32_t y0 = static_cast<std::uint32_t>(r.y0);
    const std::uint32_t w = static_cast<std::uint32_t>(r.x1 - r.x0 + 1);
    const std::uint32_t h = static_cast<std::uint32_t>(r.y1 - r.y0 + 1);
    const std::uint32_t bpp = bpp_of(s.format);

    scratch_pixels.resize(static_cast<std::size_t>(w) * h);
    for (std::uint32_t y = 0; y < h; ++y) {
        const std::uint32_t row_at = s.offset + ((y0 + y) * s.stride + x0) * bpp;
        if (bpp == 4u && row_at + w * 4u <= kVramSize) {
            std::memcpy(&scratch_pixels[static_cast<std::size_t>(y) * w], vram + row_at, w * 4u);
            continue;
        }
        for (std::uint32_t x = 0; x < w; ++x) {
            const std::uint32_t at = row_at + x * bpp;
            if (at + bpp > kVramSize) break;
            const std::uint32_t raw = static_cast<std::uint32_t>(vram[at]) | (static_cast<std::uint32_t>(vram[at + 1u]) << 8u);
            scratch_pixels[static_cast<std::size_t>(y) * w + x] = to_rgba(raw, s.format);
        }
    }

    if (scale == 1) {
        [s.color replaceRegion:MTLRegionMake2D(x0, y0, w, h)
                   mipmapLevel:0
                     withBytes:scratch_pixels.data()
                   bytesPerRow:w * 4u];
    } else {
        // Upload to temporary native-res texture and blit-scale via present shader.
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                      width:w height:h mipmapped:NO];
        td.storageMode = MTLStorageModeShared;
        td.usage = MTLTextureUsageShaderRead;
        id<MTLTexture> tmp = [device newTextureWithDescriptor:td];
        [tmp replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:scratch_pixels.data() bytesPerRow:w * 4u];

        end_encoder();
        ensure_frame_cmd();
        MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
        rpd.colorAttachments[0].texture = s.color;
        rpd.colorAttachments[0].loadAction = MTLLoadActionLoad;
        rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> enc = [frame_cmd renderCommandEncoderWithDescriptor:rpd];
        const float sw = static_cast<float>(s.stride), sh = static_cast<float>(s.height);
        const PresentUniforms pu{
            {static_cast<float>(x0) / sw * 2.0f - 1.0f, static_cast<float>(y0) / sh * 2.0f - 1.0f},
            {static_cast<float>(x0 + w) / sw * 2.0f - 1.0f, static_cast<float>(y0 + h) / sh * 2.0f - 1.0f},
            {0.0f, 0.0f}, {1.0f, 1.0f},
            {0.0f, 0.0f}, 0.0f, 2, 0, 0
        };
        [enc setRenderPipelineState:upload_scale_pso];
        [enc setVertexBytes:&pu length:sizeof(pu) atIndex:0];
        [enc setFragmentTexture:tmp atIndex:0];
        [enc setFragmentSamplerState:present_nearest atIndex:0];
        [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
        [enc endEncoding];
    }
    ++uploads;
}

void GeMetal::Impl::apply_pending_uploads(Surface &s) {
    if (s.pending_uploads.empty()) return;
    std::vector<Rect> rects;
    rects.swap(s.pending_uploads);
    for (const Rect &r : rects) upload_rect(s, r);
}

void GeMetal::Impl::download_surface(Surface &s) {
    apply_pending_uploads(s);
    std::uint8_t *vram = memory.raw_pointer(0x04000000u, kVramSize);
    const Rect r = s.gpu_dirty.clip(Rect{0, 0, static_cast<int>(s.stride) - 1, static_cast<int>(s.height) - 1});
    s.gpu_dirty = Rect{};
    std::vector<std::pair<int, int>> spans(s.rows.size(), {0, -1});
    for (std::size_t y = 0; y < s.rows.size(); ++y) {
        spans[y] = {s.rows[y].dx0, s.rows[y].dx1};
        s.rows[y].dx0 = 0;
        s.rows[y].dx1 = -1;
    }
    if (!vram || r.empty() || !s.color) return;

    wait_idle();
    ++downloads;

    const std::uint32_t x0 = static_cast<std::uint32_t>(r.x0);
    const std::uint32_t y0 = static_cast<std::uint32_t>(r.y0);
    const std::uint32_t w = static_cast<std::uint32_t>(r.x1 - r.x0 + 1);
    const std::uint32_t h = static_cast<std::uint32_t>(r.y1 - r.y0 + 1);
    const std::uint32_t bpp = bpp_of(s.format);
    const std::size_t sw = static_cast<std::size_t>(w) * static_cast<std::size_t>(scale);
    const std::size_t sh = static_cast<std::size_t>(h) * static_cast<std::size_t>(scale);
    scratch_pixels.resize(sw * sh);
    [s.color getBytes:scratch_pixels.data()
          bytesPerRow:sw * 4u
           fromRegion:MTLRegionMake2D(x0 * static_cast<std::uint32_t>(scale), y0 * static_cast<std::uint32_t>(scale), sw, sh)
          mipmapLevel:0];

    for (std::uint32_t y = 0; y < h; ++y) {
        const auto &span = spans[y0 + y];
        for (std::uint32_t x = 0; x < w; ++x) {
            const int px = static_cast<int>(x0 + x);
            if (px < span.first || px > span.second) continue;
            const std::uint32_t at = s.offset + ((y0 + y) * s.stride + x0 + x) * bpp;
            if (at + bpp > kVramSize) break;
            const std::uint32_t rgba = scratch_pixels[(static_cast<std::size_t>(y) * static_cast<std::size_t>(scale)) * sw +
                                                      (static_cast<std::size_t>(x) * static_cast<std::size_t>(scale))];
            if (bpp == 4u) {
                std::memcpy(vram + at, &rgba, 4u);
            } else {
                const std::uint32_t packed = from_rgba(rgba, s.format);
                vram[at] = static_cast<std::uint8_t>(packed);
                vram[at + 1u] = static_cast<std::uint8_t>(packed >> 8u);
            }
        }
    }
    if (vram_write_hook) vram_write_hook(0x04000000u + s.offset + y0 * s.stride * bpp, h * s.stride * bpp);
}

id<MTLTexture> GeMetal::Impl::upload_static_texture(const std::uint32_t *texels, std::uint32_t w, std::uint32_t h,
                                                    bool &did_upscale, bool &did_mip) {
    const std::uint32_t *src = texels;
    std::uint32_t up_w = w, up_h = h;
    did_upscale = opts.tex_upscale && w >= 4u && h >= 4u && w <= 256u && h <= 256u;
    if (did_upscale) {
        upscale_2x_rgba(texels, w, h, upscale_pixels);
        src = upscale_pixels.data();
        up_w = w * 2u;
        up_h = h * 2u;
    }

    const bool is_pow2 = (up_w >= 16u && up_h >= 16u && (up_w & (up_w - 1u)) == 0u && (up_h & (up_h - 1u)) == 0u);
    did_mip = opts.anisotropy && is_pow2;

    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                  width:up_w height:up_h mipmapped:did_mip];
    td.storageMode = MTLStorageModeShared;
    td.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> tex = [device newTextureWithDescriptor:td];
    [tex replaceRegion:MTLRegionMake2D(0, 0, up_w, up_h)
           mipmapLevel:0
             withBytes:src
           bytesPerRow:up_w * 4u];
    if (did_mip && tex.mipmapLevelCount > 1u) {
        end_encoder();
        ensure_frame_cmd();
        id<MTLBlitCommandEncoder> blit = [frame_cmd blitCommandEncoder];
        [blit generateMipmapsForTexture:tex];
        [blit endEncoding];
    }
    return tex;
}

id<MTLTexture> GeMetal::Impl::resolve_texture(const GlDrawState &st, Surface *src_surface, int src_ox, int src_oy,
                                              Surface *dst_surface, GeUniforms &u) {
    if (st.tex_from_target && src_surface != nullptr && src_surface->color != nil) {
        u.tex_size[0] = static_cast<float>(src_surface->stride);
        u.tex_size[1] = static_cast<float>(src_surface->height);
        u.tex_origin[0] = static_cast<float>(src_ox);
        u.tex_origin[1] = static_cast<float>(src_oy);
        u.tex_window[0] = static_cast<float>(st.tex_width);
        u.tex_window[1] = static_cast<float>(st.tex_height);
        if (st.tex_format == 0u) u.flags |= 16u;

        if (src_surface == dst_surface) {
            end_encoder();
            ensure_frame_cmd();
            const std::uint32_t pw = src_surface->stride * static_cast<std::uint32_t>(scale);
            const std::uint32_t ph = src_surface->height * static_cast<std::uint32_t>(scale);
            if (!feedback_scratch || feedback_w != pw || feedback_h != ph) {
                MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                              width:pw height:ph mipmapped:NO];
                td.storageMode = MTLStorageModePrivate;
                td.usage = MTLTextureUsageShaderRead;
                feedback_scratch = [device newTextureWithDescriptor:td];
                feedback_w = pw;
                feedback_h = ph;
            }
            id<MTLBlitCommandEncoder> blit = [frame_cmd blitCommandEncoder];
            [blit copyFromTexture:src_surface->color sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                       sourceSize:MTLSizeMake(pw, ph, 1)
                        toTexture:feedback_scratch destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
            [blit endEncoding];
            return feedback_scratch;
        }
        return src_surface->color;
    }

    if (st.texels == nullptr || st.tex_width == 0u || st.tex_height == 0u) return blank_texture;

    u.tex_size[0] = static_cast<float>(st.tex_width);
    u.tex_size[1] = static_cast<float>(st.tex_height);
    u.tex_origin[0] = 0.0f;
    u.tex_origin[1] = 0.0f;
    u.tex_window[0] = 0.0f;
    u.tex_window[1] = 0.0f;

    const bool want_upscale = opts.tex_upscale && st.tex_width >= 4u && st.tex_height >= 4u &&
                              st.tex_width <= 256u && st.tex_height <= 256u;
    const std::uint32_t eff_w = want_upscale ? st.tex_width * 2u : st.tex_width;
    const std::uint32_t eff_h = want_upscale ? st.tex_height * 2u : st.tex_height;
    const bool want_mips = opts.anisotropy && eff_w >= 16u && eff_h >= 16u &&
                           (eff_w & (eff_w - 1u)) == 0u && (eff_h & (eff_h - 1u)) == 0u;

    auto it = textures.find(st.texture_identity);
    if (it != textures.end()) {
        texture_lru.splice(texture_lru.begin(), texture_lru, it->second.lru_it);
        CachedTexture &ct = it->second;
        if (ct.hash != st.texture_hash || ct.width != st.tex_width || ct.height != st.tex_height ||
            ct.upscaled != want_upscale || ct.mipmapped != want_mips || !ct.tex) {
            bool did_upscale = false, did_mip = false;
            ct.tex = upload_static_texture(st.texels, st.tex_width, st.tex_height, did_upscale, did_mip);
            ct.width = st.tex_width;
            ct.height = st.tex_height;
            ct.hash = st.texture_hash;
            ct.upscaled = did_upscale;
            ct.mipmapped = did_mip;
        }
        return ct.tex;
    }

    while (textures.size() >= kMaxCachedTextures && !texture_lru.empty()) {
        const void *victim = texture_lru.back();
        texture_lru.pop_back();
        textures.erase(victim);
    }

    bool did_upscale = false, did_mip = false;
    id<MTLTexture> tex = upload_static_texture(st.texels, st.tex_width, st.tex_height, did_upscale, did_mip);
    texture_lru.push_front(st.texture_identity);
    textures.emplace(st.texture_identity,
                     CachedTexture{tex, st.texture_hash, st.tex_width, st.tex_height, did_upscale, did_mip, texture_lru.begin()});
    return tex;
}

void GeMetal::Impl::flush_batch() {
    if (batch.empty() || indices.empty() || !healthy) {
        batch.clear();
        indices.clear();
        return;
    }

    const GlDrawState &s = state;
    int ox = 0, oy = 0;
    Surface &surface = surface_for_draw(s.fb_offset, s.fb_stride, s.fb_format,
                                        static_cast<std::uint32_t>(std::max(s.sy2, 0) + 1), ox, oy);
    apply_pending_uploads(surface);

    Surface *source = nullptr;
    int source_ox = 0, source_oy = 0;
    if (!s.clear && s.texture && s.tex_from_target) {
        source = find_surface(vram_offset(s.tex_address), s.tex_buf_width, s.tex_format, source_ox, source_oy);
        if (source != nullptr) apply_pending_uploads(*source);
    }

    GeUniforms u{};
    u.target[0] = static_cast<float>(surface.stride);
    u.target[1] = static_cast<float>(surface.height);
    u.origin[0] = static_cast<float>(ox);
    u.origin[1] = static_cast<float>(oy);
    u.fog[0] = s.fog ? s.fog_w : 0.0f;
    u.fog[1] = s.fog ? s.fog_bias : 0.0f;
    u.tex_clamp[0] = s.clamp_u ? 1.0f : 0.0f;
    u.tex_clamp[1] = s.clamp_v ? 1.0f : 0.0f;
    u.env[0] = static_cast<float>(s.env & 0xFFu) / 255.0f;
    u.env[1] = static_cast<float>((s.env >> 8u) & 0xFFu) / 255.0f;
    u.env[2] = static_cast<float>((s.env >> 16u) & 0xFFu) / 255.0f;
    u.env[3] = 1.0f;
    u.src_scale[0] = 1.0f;
    u.src_scale[1] = 1.0f;
    u.src_scale[2] = 1.0f;
    u.src_scale[3] = 1.0f;
    u.fog_color[0] = static_cast<float>(s.fog_color & 0xFFu) / 255.0f;
    u.fog_color[1] = static_cast<float>((s.fog_color >> 8u) & 0xFFu) / 255.0f;
    u.fog_color[2] = static_cast<float>((s.fog_color >> 16u) & 0xFFu) / 255.0f;
    u.fog_color[3] = 1.0f;
    u.tex_func = s.tex_func;
    u.alpha_func = s.alpha_func;
    u.alpha_ref = static_cast<std::int32_t>(s.alpha_ref & 0xFFu);
    u.alpha_mask = static_cast<std::int32_t>(s.alpha_mask & 0xFFu);
    if (s.clear) u.flags |= 1u;
    if (!s.clear && s.texture) u.flags |= 2u;
    if (s.tex_alpha) u.flags |= 4u;
    if (s.tex_double) u.flags |= 8u;
    if (!s.clear && s.alpha_test) u.flags |= 32u;
    if (!s.clear && s.fog) u.flags |= 64u;

    id<MTLTexture> bound_tex = (!s.clear && s.texture)
        ? resolve_texture(s, source, source_ox, source_oy, &surface, u)
        : blank_texture;

    ensure_frame_cmd();

    // Open or reuse render command encoder for this surface.
    if (encoder_target != &surface) {
        end_encoder();
        MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
        rpd.colorAttachments[0].texture = surface.color;
        rpd.colorAttachments[0].loadAction = MTLLoadActionLoad;
        rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
        rpd.depthAttachment.texture = surface.depth_stencil;
        rpd.depthAttachment.loadAction = MTLLoadActionLoad;
        rpd.depthAttachment.storeAction = MTLStoreActionStore;
        rpd.stencilAttachment.texture = surface.depth_stencil;
        rpd.stencilAttachment.loadAction = MTLLoadActionLoad;
        rpd.stencilAttachment.storeAction = MTLStoreActionStore;
        encoder = [frame_cmd renderCommandEncoderWithDescriptor:rpd];
        encoder_target = &surface;

        const MTLViewport vp{
            0.0, 0.0,
            static_cast<double>(surface.stride) * scale,
            static_cast<double>(surface.height) * scale,
            0.0, 1.0
        };
        [encoder setViewport:vp];
    }

    // Pipeline state: blend + color write mask.
    MTLColorWriteMask mask = MTLColorWriteMaskNone;
    bool blend_on = false;
    MTLBlendFactor src_f = MTLBlendFactorOne, dst_f = MTLBlendFactorZero;
    MTLBlendOperation eq = MTLBlendOperationAdd;
    bool uses_const = false;

    if (s.clear) {
        if ((s.clear_flags & 0x100u) != 0u) mask |= (MTLColorWriteMaskRed | MTLColorWriteMaskGreen | MTLColorWriteMaskBlue);
        if ((s.clear_flags & 0x200u) != 0u) mask |= MTLColorWriteMaskAlpha;
    } else {
        if ((s.mask_rgb & 0x0000FFu) != 0x0000FFu) mask |= MTLColorWriteMaskRed;
        if ((s.mask_rgb & 0x00FF00u) != 0x00FF00u) mask |= MTLColorWriteMaskGreen;
        if ((s.mask_rgb & 0xFF0000u) != 0xFF0000u) mask |= MTLColorWriteMaskBlue;
        // Alpha lives in hardware stencil on normal draws (matching GeGl::apply_state).

        blend_on = s.blend;
        if (blend_on) {
            src_f = to_blend_factor(s.src_factor, true, s.fix_a, uses_const);
            dst_f = to_blend_factor(s.dst_factor, false, s.fix_b, uses_const);
            eq = to_blend_op(s.equation);
            if (s.src_factor >= 10u && src_f == MTLBlendFactorOne && (s.fix_a & 0xFFFFFFu) != 0xFFFFFFu) {
                u.src_scale[0] = static_cast<float>(s.fix_a & 0xFFu) / 255.0f;
                u.src_scale[1] = static_cast<float>((s.fix_a >> 8u) & 0xFFu) / 255.0f;
                u.src_scale[2] = static_cast<float>((s.fix_a >> 16u) & 0xFFu) / 255.0f;
            }
        }
    }

    const std::uint64_t pso_key =
        (static_cast<std::uint64_t>(blend_on ? 1u : 0u) << 0) |
        (static_cast<std::uint64_t>(src_f) << 1) |
        (static_cast<std::uint64_t>(dst_f) << 7) |
        (static_cast<std::uint64_t>(eq) << 13) |
        (static_cast<std::uint64_t>(mask) << 17);
    id<MTLRenderPipelineState> pso = pipeline_for(pso_key, blend_on, src_f, dst_f, eq, mask);
    if (!pso) {
        batch.clear();
        indices.clear();
        return;
    }

    // Depth + Stencil state.
    const bool stencil_on = s.clear ? ((s.clear_flags & 0x200u) != 0u) : s.stencil;
    const bool z_test = s.clear ? ((s.clear_flags & 0x400u) != 0u) : s.z_test;
    const bool z_write = s.clear ? ((s.clear_flags & 0x400u) != 0u) : s.z_write;
    const MTLCompareFunction z_func = s.clear ? MTLCompareFunctionAlways : to_compare_func(s.z_func);

    MTLCompareFunction s_func = MTLCompareFunctionAlways;
    MTLStencilOperation s_fail = MTLStencilOperationReplace, s_zfail = MTLStencilOperationReplace, s_pass = MTLStencilOperationReplace;
    std::uint32_t s_read = 0xFFu, s_write = 0xFFu, s_ref = static_cast<std::uint32_t>(batch[0].a);
    if (stencil_on && !s.clear) {
        s_func = to_compare_func(s.stencil_func & 7u);
        s_ref = (s.stencil_func >> 8u) & 0xFFu;
        s_read = (s.stencil_func >> 16u) & 0xFFu;
        s_fail = to_stencil_op(s.stencil_ops & 0xFFu);
        s_zfail = to_stencil_op((s.stencil_ops >> 8u) & 0xFFu);
        s_pass = to_stencil_op((s.stencil_ops >> 16u) & 0xFFu);
        s_write = (~s.mask_alpha) & 0xFFu;
    }
    const std::uint64_t ds_key =
        (static_cast<std::uint64_t>(z_test ? 1u : 0u) << 0) |
        (static_cast<std::uint64_t>(z_write ? 1u : 0u) << 1) |
        (static_cast<std::uint64_t>(z_func) << 2) |
        (static_cast<std::uint64_t>(stencil_on ? 1u : 0u) << 6) |
        (static_cast<std::uint64_t>(s_func) << 7) |
        (static_cast<std::uint64_t>(s_fail) << 11) |
        (static_cast<std::uint64_t>(s_zfail) << 15) |
        (static_cast<std::uint64_t>(s_pass) << 19) |
        (static_cast<std::uint64_t>(s_read) << 24) |
        (static_cast<std::uint64_t>(s_write) << 32);
    id<MTLDepthStencilState> ds = depth_stencil_for(ds_key, z_test, z_write, z_func,
                                                    stencil_on, s_func, s_read, s_write, s_fail, s_zfail, s_pass);

    // Scissor rect clamped to render target dimensions.
    const int x1 = std::max(s.sx1, 0) + ox;
    const int y1 = std::max(s.sy1, 0) + oy;
    const int x2 = std::min(s.sx2 + ox, static_cast<int>(surface.stride) - 1);
    const int y2 = std::min(s.sy2 + oy, static_cast<int>(surface.height) - 1);
    const NSUInteger sx = static_cast<NSUInteger>(std::clamp(x1 * scale, 0, static_cast<int>(surface.stride) * scale));
    const NSUInteger sy = static_cast<NSUInteger>(std::clamp(y1 * scale, 0, static_cast<int>(surface.height) * scale));
    const NSUInteger sw = static_cast<NSUInteger>(std::max((x2 - x1 + 1) * scale, 0));
    const NSUInteger sh = static_cast<NSUInteger>(std::max((y2 - y1 + 1) * scale, 0));
    if (sw == 0 || sh == 0) {
        batch.clear();
        indices.clear();
        return;
    }

    // Copy vertex & index data into current frame's ring buffer.
    const std::size_t vbytes = batch.size() * sizeof(GlVertex);
    const std::size_t ibytes = indices.size() * sizeof(std::uint32_t);
    const std::size_t align_mask = 15u;
    const std::size_t voff = (ring_offset + align_mask) & ~align_mask;
    const std::size_t ioff = (voff + vbytes + align_mask) & ~align_mask;
    const std::size_t total = ioff + ibytes;

    id<MTLBuffer> vbuf = nil;
    std::size_t vbuf_off = 0, ibuf_off = 0;
    if (total <= kRingBufferBytes) {
        vbuf = ring_buffers[ring_slot];
        std::uint8_t *ptr = static_cast<std::uint8_t *>(vbuf.contents);
        std::memcpy(ptr + voff, batch.data(), vbytes);
        if (ibytes > 0u) std::memcpy(ptr + ioff, indices.data(), ibytes);
        vbuf_off = voff;
        ibuf_off = ioff;
        ring_offset = total;
    } else {
        vbuf = [device newBufferWithLength:vbytes + ibytes + 16u options:MTLResourceStorageModeShared];
        std::uint8_t *ptr = static_cast<std::uint8_t *>(vbuf.contents);
        std::memcpy(ptr, batch.data(), vbytes);
        const std::size_t off = (vbytes + align_mask) & ~align_mask;
        if (ibytes > 0u) std::memcpy(ptr + off, indices.data(), ibytes);
        vbuf_off = 0;
        ibuf_off = off;
    }

    [encoder setRenderPipelineState:pso];
    [encoder setDepthStencilState:ds];
    [encoder setCullMode:MTLCullModeNone];
    [encoder setScissorRect:MTLScissorRect{sx, sy, sw, sh}];
    if (stencil_on) [encoder setStencilReferenceValue:s_ref];
    if (uses_const) {
        [encoder setBlendColorRed:static_cast<float>(s.fix_b & 0xFFu) / 255.0f
                            green:static_cast<float>((s.fix_b >> 8u) & 0xFFu) / 255.0f
                             blue:static_cast<float>((s.fix_b >> 16u) & 0xFFu) / 255.0f
                            alpha:1.0f];
    }

    const bool clamp_u = s.clamp_u || s.tex_from_target;
    const bool clamp_v = s.clamp_v || s.tex_from_target;
    const bool use_aniso = opts.anisotropy && !s.tex_from_target && !s.clear && s.texture && bound_tex.mipmapLevelCount > 1u;
    const std::size_t samp_idx = (clamp_u ? 1u : 0u) | (clamp_v ? 2u : 0u) | (s.linear ? 4u : 0u) | (use_aniso ? 8u : 0u);
    [encoder setVertexBuffer:vbuf offset:vbuf_off atIndex:0];
    [encoder setVertexBytes:&u length:sizeof(u) atIndex:1];
    [encoder setFragmentBytes:&u length:sizeof(u) atIndex:1];
    [encoder setFragmentTexture:bound_tex atIndex:0];
    [encoder setFragmentSamplerState:samplers[samp_idx] atIndex:0];

    [encoder drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                        indexCount:indices.size()
                         indexType:MTLIndexTypeUInt32
                       indexBuffer:vbuf
                 indexBufferOffset:ibuf_off];

    Rect drawn;
    for (const GlVertex &v : batch) drawn.add(static_cast<int>(std::floor(v.x)) + ox, static_cast<int>(std::floor(v.y)) + oy,
                                             static_cast<int>(std::ceil(v.x)) + ox, static_cast<int>(std::ceil(v.y)) + oy);
    mark_drawn(surface, drawn.clip(Rect{x1, y1, x2, y2}));
    surface.dirty_in_frame = true;
    ++draw_calls;

    batch.clear();
    indices.clear();
}

bool GeMetal::Impl::present(CAMetalLayer *layer, std::uint32_t fb_address, std::uint32_t stride,
                            std::uint32_t format) {
    if (!healthy || !layer) return false;
    flush_batch();
    end_encoder();
    ensure_frame_cmd();

    id<CAMetalDrawable> drawable = [layer nextDrawable];
    if (!drawable || !drawable.texture) {
        // Still commit pending frame command cleanly so semaphore balances.
        id<MTLCommandBuffer> cmd = frame_cmd;
        frame_cmd = nil;
        dispatch_semaphore_t sem = slot_acquired ? inflight_sem : nil;
        slot_acquired = false;
        if (sem != nil) [cmd addCompletedHandler:^(id<MTLCommandBuffer>) { dispatch_semaphore_signal(sem); }];
        [cmd commit];
        last_committed = cmd;
        for (auto &s : surfaces) s.dirty_in_frame = false;
        return false;
    }

    constexpr std::uint32_t kPspW = 480u, kPspH = 272u;
    id<MTLTexture> src_tex = nil;
    float rect_w = 1.0f, rect_h = 1.0f, origin_x = 0.0f, origin_y = 0.0f;

    const std::uint32_t offset = vram_offset(fb_address);
    int ox = 0, oy = 0;
    Surface *s = offset != kNotVram ? find_surface(offset, stride, format, ox, oy) : nullptr;
    if (s != nullptr && !s->content.empty() && s->color != nil) {
        apply_pending_uploads(*s);
        src_tex = s->color;
        rect_w = static_cast<float>(kPspW) / static_cast<float>(s->stride);
        rect_h = static_cast<float>(kPspH) / static_cast<float>(s->height);
        origin_x = static_cast<float>(ox) / static_cast<float>(s->stride);
        origin_y = static_cast<float>(oy) / static_cast<float>(s->height);
    } else if (fb_address != 0u) {
        id<MTLTexture> slot_tex = cpu_fb_textures[ring_slot];
        if (!slot_tex) {
            MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                          width:kPspW height:kPspH mipmapped:NO];
            td.storageMode = MTLStorageModeShared;
            slot_tex = [device newTextureWithDescriptor:td];
            cpu_fb_textures[ring_slot] = slot_tex;
        }
        const std::uint32_t bpp = bpp_of(format);
        scratch_pixels.assign(kPspW * kPspH, 0xFF000000u);
        for (std::uint32_t y = 0; y < kPspH; ++y) {
            const std::uint8_t *row = memory.raw_pointer(fb_address + y * stride * bpp, kPspW * bpp);
            if (!row) continue;
            if (bpp == 4u) {
                std::memcpy(&scratch_pixels[y * kPspW], row, kPspW * 4u);
            } else {
                for (std::uint32_t x = 0; x < kPspW; ++x) {
                    const std::uint32_t raw = static_cast<std::uint32_t>(row[x * 2u]) | (static_cast<std::uint32_t>(row[x * 2u + 1u]) << 8u);
                    scratch_pixels[y * kPspW + x] = to_rgba(raw, format);
                }
            }
        }
        [slot_tex replaceRegion:MTLRegionMake2D(0, 0, kPspW, kPspH) mipmapLevel:0
                      withBytes:scratch_pixels.data() bytesPerRow:kPspW * 4u];
        src_tex = slot_tex;
    }

    const float dw = static_cast<float>(drawable.texture.width);
    const float dh = static_cast<float>(drawable.texture.height);
    float sx_scale = 1.0f, sy_scale = 1.0f;
    if (opts.display_mode != 2 && dw > 0.0f && dh > 0.0f) {
        const float target_aspect = static_cast<float>(kPspW) / static_cast<float>(kPspH);
        const float view_aspect = dw / dh;
        if (opts.display_mode == 1) {
            // Edge-to-edge fill while preserving aspect ratio.
            if (view_aspect > target_aspect) sy_scale = view_aspect / target_aspect;
            else sx_scale = target_aspect / view_aspect;
        } else {
            // 16:9 Fit.
            if (view_aspect > target_aspect) sx_scale = target_aspect / view_aspect;
            else sy_scale = view_aspect / target_aspect;
        }
    }

    MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
    rpd.colorAttachments[0].texture = drawable.texture;
    rpd.colorAttachments[0].loadAction = MTLLoadActionClear;
    rpd.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 1.0);
    rpd.colorAttachments[0].storeAction = MTLStoreActionStore;

    id<MTLRenderCommandEncoder> enc = [frame_cmd renderCommandEncoderWithDescriptor:rpd];
    if (src_tex != nil) {
        const float step_x = src_tex.width > 0 ? 1.0f / static_cast<float>(src_tex.width) : 0.0f;
        const float step_y = src_tex.height > 0 ? 1.0f / static_cast<float>(src_tex.height) : 0.0f;
        const PresentUniforms pu{
            {-sx_scale, -sy_scale}, {sx_scale, sy_scale}, {origin_x, origin_y}, {rect_w, rect_h},
            {step_x, step_y}, std::clamp(opts.sharpness, 0.0f, 1.0f),
            std::clamp(opts.visual_mode, 0, 2), opts.bloom ? 1 : 0, 0
        };
        [enc setRenderPipelineState:present_pso];
        [enc setVertexBytes:&pu length:sizeof(pu) atIndex:0];
        [enc setFragmentBytes:&pu length:sizeof(pu) atIndex:0];
        [enc setFragmentTexture:src_tex atIndex:0];
        [enc setFragmentSamplerState:(opts.linear_filtering ? present_linear : present_nearest) atIndex:0];
        [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
    }
    [enc endEncoding];

    id<MTLCommandBuffer> cmd = frame_cmd;
    frame_cmd = nil;
    dispatch_semaphore_t sem = slot_acquired ? inflight_sem : nil;
    slot_acquired = false;
    if (sem != nil) [cmd addCompletedHandler:^(id<MTLCommandBuffer>) { dispatch_semaphore_signal(sem); }];
    [cmd presentDrawable:drawable];
    [cmd commit];
    last_committed = cmd;
    for (auto &surf : surfaces) surf.dirty_in_frame = false;
    return true;
}

// ---------------------------------------------------------------------------
// Public GeMetal forwarding

GeMetal::GeMetal(psprecomp::GuestMemory &memory) : impl_(std::make_unique<Impl>(memory)) {}
GeMetal::~GeMetal() = default;

bool GeMetal::init() { return impl_->init(); }
id<MTLDevice> GeMetal::device() const noexcept { return impl_->device; }
bool GeMetal::healthy() const noexcept { return impl_->healthy; }
int GeMetal::render_scale() const noexcept { return impl_->scale; }
int GeMetal::max_render_scale() const noexcept { return impl_->max_scale; }

void GeMetal::set_render_options(const RenderOptions &opts) { impl_->opts = opts; }
const GeMetal::RenderOptions &GeMetal::render_options() const noexcept { return impl_->opts; }

int GeMetal::set_render_scale(int scale) {
    scale = std::clamp(scale, 1, impl_->max_scale);
    if (scale == impl_->scale) return impl_->scale;
    impl_->flush_batch();
    impl_->wait_idle();
    for (auto &s : impl_->surfaces) {
        if (s.alive && !s.gpu_dirty.empty()) impl_->download_surface(s);
    }
    impl_->surfaces.clear();
    impl_->feedback_scratch = nil;
    impl_->scale = scale;
    return impl_->scale;
}

bool GeMetal::present(CAMetalLayer *layer, std::uint32_t fb_address, std::uint32_t stride,
                      std::uint32_t format) {
    return impl_->present(layer, fb_address, stride, format);
}

void GeMetal::sync_guest_range(std::uint32_t address, std::size_t bytes, bool write) {
    const auto offset = vram_offset(address);
    if (!bytes || offset == kNotVram) return;
    impl_->flush_batch();
    const auto sync = [&](std::uint32_t start, std::uint32_t length) {
        const auto overlaps = [&](const Surface &s) {
            return s.offset < start + length &&
                   s.offset + s.stride * bpp_of(s.format) * s.height > start;
        };
        for (auto &s : impl_->surfaces) {
            if (overlaps(s) && !s.gpu_dirty.empty()) impl_->download_surface(s);
        }
        if (write) {
            if (std::any_of(impl_->surfaces.begin(), impl_->surfaces.end(), overlaps)) {
                impl_->end_encoder();
                std::erase_if(impl_->surfaces, overlaps);
            }
            if (impl_->vram_write_hook) impl_->vram_write_hook(0x04000000u + start, length);
        }
    };
    if (bytes >= kVramSize) {
        sync(0, kVramSize);
    } else {
        auto first = std::min(static_cast<std::uint32_t>(bytes), kVramSize - offset);
        sync(offset, first);
        if (bytes > first) sync(0, static_cast<std::uint32_t>(bytes) - first);
    }
}

void GeMetal::next_frame() {}

bool GeMetal::is_gpu_target(std::uint32_t address, std::uint32_t format, std::uint32_t buf_width) const {
    const std::uint32_t offset = vram_offset(address);
    if (offset == kNotVram || format > 3u || buf_width == 0u) return false;
    int ox = 0, oy = 0;
    Surface *s = impl_->find_surface(offset, buf_width, format, ox, oy);
    return s != nullptr && !s->content.empty();
}

bool GeMetal::prepare_vram_read(std::uint32_t address, std::uint32_t bytes) {
    const std::uint32_t start = vram_offset(address);
    if (start == kNotVram || bytes == 0u) return false;
    const std::uint32_t end = std::min(start + bytes, kVramSize);
    bool downloaded = false;
    for (auto &s : impl_->surfaces) {
        if (!s.alive || s.gpu_dirty.empty()) continue;
        const std::uint32_t s_end = s.offset + s.stride * bpp_of(s.format) * s.height;
        if (s_end <= start || s.offset >= end) continue;
        impl_->flush_batch();
        impl_->download_surface(s);
        downloaded = true;
    }
    return downloaded;
}

void GeMetal::set_state(const GlDrawState &state) {
    if (impl_->state_valid && impl_->state == state) return;
    impl_->flush_batch();
    impl_->state = state;
    impl_->state_valid = true;
}

void GeMetal::triangle(const GlVertex &a, const GlVertex &b, const GlVertex &c) {
    const auto base = static_cast<std::uint32_t>(impl_->batch.size());
    impl_->batch.push_back(a);
    impl_->batch.push_back(b);
    impl_->batch.push_back(c);
    impl_->indices.push_back(base);
    impl_->indices.push_back(base + 1u);
    impl_->indices.push_back(base + 2u);
}

std::uint32_t GeMetal::vertex(const GlVertex &v) {
    impl_->batch.push_back(v);
    return static_cast<std::uint32_t>(impl_->batch.size() - 1u);
}

void GeMetal::indexed_triangle(std::uint32_t a, std::uint32_t b, std::uint32_t c) {
    impl_->indices.push_back(a);
    impl_->indices.push_back(b);
    impl_->indices.push_back(c);
}

void GeMetal::flush() { impl_->flush_batch(); }

void GeMetal::forget_texture(const void *identity) {
    auto it = impl_->textures.find(identity);
    if (it == impl_->textures.end()) return;
    impl_->texture_lru.erase(it->second.lru_it);
    impl_->textures.erase(it);
}

void GeMetal::before_transfer(const TransferRect &src, const TransferRect &dst) {
    const std::uint32_t src_off = vram_offset(src.base);
    if (src_off != kNotVram) prepare_vram_read(src.base + src.y * src.stride * src.bpp, src.height * src.stride * src.bpp);
    (void)dst;
}

void GeMetal::after_transfer(const TransferRect &dst) {
    const std::uint32_t dst_off = vram_offset(dst.base);
    if (dst_off == kNotVram || dst.width == 0u || dst.height == 0u) return;
    for (auto &s : impl_->surfaces) {
        if (!s.alive || s.content.empty() || s.stride == 0u) continue;
        const std::uint32_t bpp = bpp_of(s.format);
        const std::uint32_t s_row_bytes = s.stride * bpp;
        const std::uint32_t s_end = s.offset + s_row_bytes * s.height;
        bool flushed = false, retired = false;
        Rect partial;
        for (std::uint32_t row = 0; row < dst.height; ++row) {
            const std::uint32_t seg_start = (dst_off + ((dst.y + row) * dst.stride + dst.x) * dst.bpp) & (kVramSize - 1u);
            const std::uint32_t seg_len = dst.width * dst.bpp;
            if (seg_len == 0u) continue;
            const std::uint32_t seg_end = seg_start + seg_len;
            if (seg_end <= s.offset || seg_start >= s_end) continue;
            const std::uint32_t c_start = std::max(seg_start, s.offset);
            const std::uint32_t c_end = std::min(seg_end, s_end);
            std::uint32_t pos = c_start;
            while (pos < c_end) {
                const std::uint32_t rel = pos - s.offset;
                const int sy = static_cast<int>(rel / s_row_bytes);
                const std::uint32_t off_in_row = rel % s_row_bytes;
                const std::uint32_t take = std::min(c_end - pos, s_row_bytes - off_in_row);
                const int x0 = static_cast<int>(off_in_row / bpp);
                const int x1 = static_cast<int>((off_in_row + take - 1u) / bpp);
                pos += take;
                if (sy < 0 || static_cast<std::size_t>(sy) >= s.rows.size()) continue;
                auto &span = s.rows[static_cast<std::size_t>(sy)];
                if (span.cx1 < span.cx0 || x1 < span.cx0 || span.cx1 < x0) continue;
                if (!flushed && !impl_->batch.empty()) impl_->flush_batch();
                flushed = true;
                if (x0 <= span.cx0 && span.cx1 <= x1) {
                    span = Surface::RowSpan{};
                    retired = true;
                } else {
                    partial.add(std::max(x0, span.cx0), sy, std::min(x1, span.cx1), sy);
                }
            }
        }
        if (retired) impl_->recompute_bounds(s);
        if (!partial.empty()) {
            s.pending_uploads.push_back(partial);
            if (s.pending_uploads.size() > 64u) impl_->apply_pending_uploads(s);
        }
    }
}

void GeMetal::set_vram_write_hook(std::function<void(std::uint32_t, std::uint32_t)> hook) {
    impl_->vram_write_hook = std::move(hook);
}

std::uint64_t GeMetal::draw_calls() const noexcept { return impl_->draw_calls; }
std::uint64_t GeMetal::downloads() const noexcept { return impl_->downloads; }
std::uint64_t GeMetal::uploads() const noexcept { return impl_->uploads; }
void GeMetal::reset_counters() { impl_->draw_calls = 0; impl_->downloads = 0; impl_->uploads = 0; }

} // namespace pspweb
