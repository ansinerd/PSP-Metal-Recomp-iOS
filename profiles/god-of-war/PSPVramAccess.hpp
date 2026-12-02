#pragma once

#include <cstddef>
#include <cstdint>

namespace psprecomp {

class GuestMemory;

namespace vram_access {

enum class Access {
    Read,
    Write
};

using Callback = bool (*)(
    void *,
    std::uint32_t,
    std::size_t,
    Access
);

struct Binding {
    const GuestMemory *memory{};
    void *context{};
    Callback callback{};
};

inline thread_local Binding binding{};
inline thread_local unsigned bypassDepth = 0;

class ScopedBypass {
public:
    ScopedBypass() noexcept {
        ++bypassDepth;
    }

    ~ScopedBypass() {
        --bypassDepth;
    }

    ScopedBypass(const ScopedBypass &) = delete;
    ScopedBypass &operator=(const ScopedBypass &) = delete;
};

inline void attach(
    const GuestMemory &memory,
    void *context,
    Callback callback)
{
    binding = {&memory, context, callback};
}

inline void detach(const GuestMemory &memory)
{
    if (binding.memory == &memory)
        binding = {};
}

inline bool notify(
    const GuestMemory &memory,
    std::uint32_t address,
    std::size_t bytes,
    Access access)
{
    if (!bytes || bypassDepth ||
        binding.memory != &memory ||
        !binding.callback)
        return true;

    const auto canonical =
        address & 0x1FFFFFFFu;

    if (canonical < 0x04000000u ||
        canonical >= 0x04800000u)
        return true;

    ScopedBypass bypass;

    return binding.callback(
        binding.context,
        address,
        bytes,
        access);
}

}

}
