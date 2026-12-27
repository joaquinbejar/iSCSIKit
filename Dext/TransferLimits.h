#pragma once

#include <stdint.h>
#include "iSCSIKitProtocol.h"

namespace iscsikit {

// The software HBA maps the whole descriptor in its own address space. The
// older DMA path needs the transfer to fit in one contiguous 16 KiB page.
struct TransferLimits {
    uint64_t bytes;
    uint64_t segments;

    static constexpr TransferLimits forController(bool software)
    {
        return software ? TransferLimits{ISCSIKIT_MAX_TRANSFER, 256}
                        : TransferLimits{16384, 1};
    }

    bool fits(uint64_t requested, uint64_t mapped) const
    {
        return requested <= bytes && requested <= mapped;
    }
};

}  // namespace iscsikit
