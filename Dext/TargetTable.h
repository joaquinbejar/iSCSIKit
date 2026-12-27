// The targets of the controller, with no DriverKit dependency so it can be
// tested on the host (Tests/TaskTable).
//
//   free -> claimed -> published -> removing -> free
//                                       \-> stuck -> removing (another try)
//
// Rules:
//  - Only a published target takes tasks.
//  - An id is free again only when the kernel is known to have let go of the
//    target. If the removal fails or does not end, the id stays `stuck`: it
//    takes no tasks and cannot be claimed, not even by the same LUN.
//
// Zero-filled memory is a valid empty table. Not thread safe: the caller holds
// its lock around every call.
#ifndef ISCSIKIT_TARGET_TABLE_H
#define ISCSIKIT_TARGET_TABLE_H

#include <stdint.h>

namespace iscsikit {

enum class TargetState : uint8_t { free_, claimed, published, removing, stuck };

enum class ClaimResult : uint8_t { ok, busy, other };

enum class PublishResult : uint8_t { start, already, refused };

template <uint32_t N>
class TargetTable {
public:
    // Identity 0 only asks whether the id is free.
    ClaimResult claim(uint64_t id, uint64_t identity)
    {
        Target & t = targets_[id];
        if (t.state == TargetState::removing || t.state == TargetState::stuck) {
            return ClaimResult::busy;
        }
        if (identity == 0) {
            return t.state == TargetState::free_ ? ClaimResult::ok : ClaimResult::busy;
        }
        if (t.state == TargetState::free_) {
            t.state = TargetState::claimed;
            t.identity = identity;
            return ClaimResult::ok;
        }
        return t.identity == identity ? ClaimResult::ok : ClaimResult::other;
    }

    // `start`: the caller must create the target, and call publishFailed() if
    // it cannot. Tasks are accepted at once: creating it probes it.
    PublishResult beginPublish(uint64_t id)
    {
        Target & t = targets_[id];
        if (t.state == TargetState::published) {
            return PublishResult::already;
        }
        if (t.state != TargetState::claimed) {
            return PublishResult::refused;
        }
        t.state = TargetState::published;
        t.exists = true;
        return PublishResult::start;
    }

    void publishFailed(uint64_t id)
    {
        Target & t = targets_[id];
        t.exists = false;
        if (t.state == TargetState::published) {
            t.state = TargetState::claimed;
        }
    }

    // True: the caller must remove the target and then call endRemove().
    bool beginRemove(uint64_t id)
    {
        Target & t = targets_[id];
        if (t.state == TargetState::claimed) {
            t = Target{};
        }
        if (t.state != TargetState::published && t.state != TargetState::stuck) {
            return false;
        }
        t.state = TargetState::removing;
        return true;
    }

    // Whether the kernel has the target. False when creating it had failed.
    bool exists(uint64_t id) const { return targets_[id].exists; }

    void endRemove(uint64_t id, bool removed)
    {
        Target & t = targets_[id];
        if (t.state != TargetState::removing) {
            return;
        }
        if (removed) {
            t = Target{};
        } else {
            t.state = TargetState::stuck;
        }
    }

    bool accepts(uint64_t id) const { return id < N && targets_[id].state == TargetState::published; }

    // Refused tasks hold no slot but are completed later all the same.
    void refusalStarted(uint64_t id) { targets_[id].refusals++; }
    void refusalEnded(uint64_t id)
    {
        if (targets_[id].refusals > 0) {
            targets_[id].refusals--;
        }
    }
    bool refusing(uint64_t id) const { return targets_[id].refusals > 0; }

    uint32_t count(TargetState state) const
    {
        uint32_t n = 0;
        for (const auto & t : targets_) {
            n += t.state == state;
        }
        return n;
    }
    bool empty() const { return count(TargetState::free_) == N; }

private:
    struct Target {
        uint64_t identity = 0;
        uint32_t refusals = 0;
        TargetState state = TargetState::free_;
        bool exists = false;
    };
    Target targets_[N];
};

// Whether the periodic deadline check is scheduled. Somebody must always own
// that while tasks are held: scheduling can fail, and then the caller falls
// back to another clock instead of believing it is armed.
class DeadlineTicker {
public:
    // True: the caller must schedule the next check.
    bool wantsArm(bool active)
    {
        if (armed_ || !active) {
            return false;
        }
        armed_ = true;
        return true;
    }
    // The check is running: nothing is scheduled any more.
    void fired() { armed_ = false; }
    bool armed() const { return armed_; }

private:
    bool armed_ = false;
};

}  // namespace iscsikit

#endif  // ISCSIKIT_TARGET_TABLE_H
