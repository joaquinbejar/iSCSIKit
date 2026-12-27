// Life cycle of the SCSI tasks the dext holds, with no DriverKit dependency so
// it can be tested on the host (Tests/TaskTable).
//
//   free -> admitting -> pending -> dequeuing -> inFlight -> completing -> free
//
// Rules:
//  - Whoever moves a task to `completing` owns it and must complete it to the
//    kernel exactly once, outside the lock, then call finish(). Everyone else
//    gets nullptr.
//  - A slot stays visible and is not reused until finish().
//  - `admitting` (UserProcessParallelTask has not returned) and `dequeuing`
//    (the payload is being copied outside the lock) cannot be ended by others:
//    the reason is latched, and the call that leaves that state gets the task
//    back already in `completing`.
//  - A task belongs to nobody until it is dequeued. When the daemon goes, those
//    it never got wait for the next one, until giveUp() or their deadline.
//    Those it had are ended: it may have sent them.
//  - A daemon response counts only if client epoch, target, task ID and seq all
//    match: the kernel reuses task IDs.
//
// Zero-filled memory is a valid empty table.
//
// Not thread safe: the caller holds its lock around every call. Time is always
// a parameter.
#ifndef ISCSIKIT_TASK_TABLE_H
#define ISCSIKIT_TASK_TABLE_H

#include <stdint.h>

namespace iscsikit {

enum class TaskState : uint8_t { free_, admitting, pending, dequeuing, inFlight, completing };

// `lost`: its daemon is gone, but tasks are still accepted, so the kernel should
// try it again. `disconnect`: there is nobody left to try it with.
enum class EndReason : uint8_t { none, response, deadline, disconnect, abort, failed, lost };

enum class AdmitResult : uint8_t { admitted, noClient, noSlot };

static constexpr uint64_t kNoDeadline = UINT64_MAX;

template <typename Payload, uint32_t N>
class TaskTable {
public:
    struct Slot {
        TaskState state = TaskState::free_;
        EndReason reason = EndReason::none;  // latched while busy, final once completing
        uint64_t epoch = 0;
        uint64_t targetID = 0;
        uint64_t taskID = 0;
        uint64_t seq = 0;
        uint64_t admittedAt = 0;
        uint64_t deadline = kNoDeadline;
        bool delivered = false;  // the daemon holds the descriptor
        bool lateReported = false;
        bool notified = false;   // the present daemon has been told about it
        Payload payload = {};
    };

    // MARK: Client

    // Epoch of the new client, or 0 when another one is connected.
    uint64_t connect()
    {
        if (connected_) {
            return 0;
        }
        connected_ = true;
        accepting_ = true;
        return ++epoch_;
    }

    // Tasks are still accepted, for the next client. Then call takeOrphan() until
    // it returns nullptr.
    void disconnect(uint64_t epoch)
    {
        if (connected_ && epoch == epoch_) {
            connected_ = false;
            for (auto & slot : slots_) {
                slot.notified = false;
            }
        }
    }

    // No client is expected any more: stops admission. Then takeOrphan().
    void giveUp() { accepting_ = false; }
    // The client is ready to take tasks, also when it had been given up on.
    void serve(uint64_t epoch) { accepting_ = accepting_ || (connected_ && epoch == epoch_); }
    bool accepting() const { return accepting_; }

    // Next pending task the client has not been told about, now marked as told.
    // Call until nullptr when it is ready to take them.
    const Slot * takeUnnotified()
    {
        for (auto & slot : slots_) {
            if (slot.state == TaskState::pending && !slot.notified) {
                slot.notified = true;
                return &slot;
            }
        }
        return nullptr;
    }

    // The same for one task. False: it is not pending, or was already told.
    bool markNotified(uint64_t seq)
    {
        Slot * slot = find(seq);
        if (!slot || slot->state != TaskState::pending || slot->notified) {
            return false;
        }
        return slot->notified = true;
    }

    bool connected() const { return connected_; }
    uint64_t epoch() const { return epoch_; }

    // Next task of a client that is gone, in `completing`. Busy ones are
    // latched and come back from publish() or endDequeue().
    Slot * takeOrphan()
    {
        for (auto & slot : slots_) {
            const bool owned = slot.state == TaskState::dequeuing || slot.state == TaskState::inFlight;
            if (owned ? connected_ && slot.epoch == epoch_ : accepting_) {
                continue;
            }
            if (Slot * mine = end(slot, accepting_ ? EndReason::lost : EndReason::disconnect)) {
                return mine;
            }
        }
        return nullptr;
    }

    // MARK: Admission

    // Reserves a slot in `admitting`; the caller fills slot->payload without the
    // lock. Every admission must be followed by publish().
    AdmitResult admit(uint64_t targetID, uint64_t taskID, uint64_t seq, uint64_t now,
                      uint64_t deadline, Slot ** out)
    {
        *out = nullptr;
        if (!accepting_) {
            return AdmitResult::noClient;
        }
        for (auto & slot : slots_) {
            if (slot.state != TaskState::free_) {
                continue;
            }
            slot = Slot{};
            slot.state = TaskState::admitting;
            slot.targetID = targetID;
            slot.taskID = taskID;
            slot.seq = seq;
            slot.admittedAt = now;
            slot.deadline = deadline;
            *out = &slot;
            return AdmitResult::admitted;
        }
        return AdmitResult::noSlot;
    }

    // UserProcessParallelTask has returned Request_In_Process. nullptr: the
    // task is pending, notify the daemon. Otherwise it was ended meanwhile and
    // the caller must complete it.
    Slot * publish(uint64_t seq) { return leaveBusy(seq, TaskState::admitting, TaskState::pending); }

    // The dext could not serve the task (no buffer, no callback). nullptr while
    // busy: publish() or endDequeue() hands it back.
    Slot * fail(uint64_t seq)
    {
        Slot * slot = find(seq);
        return slot ? end(*slot, EndReason::failed) : nullptr;
    }

    // MARK: Daemon

    // Moves a pending task to `dequeuing`: its payload may be read without the
    // lock until endDequeue().
    Slot * beginDequeue(uint64_t epoch, uint64_t taskID, uint64_t seq)
    {
        Slot * slot = find(seq);
        if (!connected_ || epoch != epoch_ || !slot || slot->state != TaskState::pending ||
            slot->taskID != taskID) {
            return nullptr;
        }
        slot->epoch = epoch;
        slot->state = TaskState::dequeuing;
        return slot;
    }

    // nullptr: the daemon has the task. Otherwise the caller must complete it,
    // because the copy failed or the task was ended meanwhile.
    Slot * endDequeue(uint64_t seq, bool delivered)
    {
        Slot * slot = find(seq);
        if (slot && slot->state == TaskState::dequeuing && !delivered) {
            latch(*slot, EndReason::failed);
        }
        Slot * mine = leaveBusy(seq, TaskState::dequeuing, TaskState::inFlight);
        if (slot && slot->state == TaskState::inFlight) {
            slot->delivered = true;
        }
        return mine;
    }

    // nullptr: stale, duplicate or foreign response; drop it.
    Slot * respond(uint64_t epoch, uint64_t targetID, uint64_t taskID, uint64_t seq)
    {
        Slot * slot = find(seq);
        if (!slot || slot->state != TaskState::inFlight || slot->epoch != epoch ||
            slot->targetID != targetID || slot->taskID != taskID) {
            return nullptr;
        }
        return end(*slot, EndReason::response);
    }

    // MARK: Ends that do not come from the daemon

    // A task past its deadline that cannot be ended yet because a kernel call of
    // ours has not returned. The deadline is when the decision is taken; for
    // these the end comes when that call returns. Each is returned once.
    const Slot * takeLate(uint64_t now)
    {
        for (auto & slot : slots_) {
            if (busy(slot) && slot.deadline <= now && !slot.lateReported) {
                slot.lateReported = true;
                return &slot;
            }
        }
        return nullptr;
    }

    // Next task whose deadline has passed. Call until nullptr.
    Slot * takeExpired(uint64_t now)
    {
        for (auto & slot : slots_) {
            if (slot.deadline > now) {
                continue;
            }
            if (Slot * mine = end(slot, EndReason::deadline)) {
                return mine;
            }
        }
        return nullptr;
    }

    // When to run takeExpired() next; kNoDeadline when nothing is waiting.
    uint64_t nextDeadline() const
    {
        uint64_t next = kNoDeadline;
        for (const auto & slot : slots_) {
            if (endable(slot) && slot.deadline < next) {
                next = slot.deadline;
            }
        }
        return next;
    }

    // True while any slot is in use.
    bool active() const
    {
        for (const auto & slot : slots_) {
            if (slot.state != TaskState::free_) {
                return true;
            }
        }
        return false;
    }

    // Next task the kernel aborted. Call until nullptr.
    Slot * takeAborted(uint64_t targetID, uint64_t taskID)
    {
        for (auto & slot : slots_) {
            if (slot.targetID != targetID || slot.taskID != taskID) {
                continue;
            }
            if (Slot * mine = end(slot, EndReason::abort)) {
                return mine;
            }
        }
        return nullptr;
    }

    // MARK: Removing a target

    // Next task of a target about to be destroyed. Call until nullptr, then
    // again until holds() is false: busy ones are latched and end by themselves.
    // The kernel must still know the target when they are completed.
    Slot * takeForTarget(uint64_t targetID)
    {
        for (auto & slot : slots_) {
            if (slot.targetID != targetID) {
                continue;
            }
            if (Slot * mine = end(slot, EndReason::disconnect)) {
                return mine;
            }
        }
        return nullptr;
    }

    // True until every task of the target has been completed and finished.
    bool holds(uint64_t targetID) const
    {
        for (const auto & slot : slots_) {
            if (slot.state != TaskState::free_ && slot.targetID == targetID) {
                return true;
            }
        }
        return false;
    }

    // MARK: Completion

    // The completion call to the kernel has returned; the slot can be reused.
    void finish(Slot * slot)
    {
        if (slot && slot->state == TaskState::completing) {
            *slot = Slot{};
        }
    }

    static constexpr uint32_t capacity() { return N; }
    const Slot & at(uint32_t index) const { return slots_[index]; }

private:
    static bool busy(const Slot & slot)
    {
        return slot.state == TaskState::admitting || slot.state == TaskState::dequeuing;
    }

    static bool endable(const Slot & slot)
    {
        return slot.state == TaskState::pending || slot.state == TaskState::inFlight;
    }

    // The first reason wins.
    static void latch(Slot & slot, EndReason reason)
    {
        if (slot.reason == EndReason::none) {
            slot.reason = reason;
        }
    }

    static Slot * end(Slot & slot, EndReason reason)
    {
        if (busy(slot)) {
            latch(slot, reason);
            return nullptr;
        }
        if (!endable(slot)) {
            return nullptr;
        }
        slot.reason = reason;
        slot.state = TaskState::completing;
        return &slot;
    }

    Slot * leaveBusy(uint64_t seq, TaskState from, TaskState to)
    {
        Slot * slot = find(seq);
        if (!slot || slot->state != from) {
            return nullptr;
        }
        if (slot->reason != EndReason::none) {
            slot->state = TaskState::completing;
            return slot;
        }
        slot->state = to;
        return nullptr;
    }

    Slot * find(uint64_t seq)
    {
        for (auto & slot : slots_) {
            if (slot.state != TaskState::free_ && slot.seq == seq) {
                return &slot;
            }
        }
        return nullptr;
    }

    Slot slots_[N];
    uint64_t epoch_ = 0;
    bool connected_ = false;
    bool accepting_ = false;
};

}  // namespace iscsikit

#endif  // ISCSIKIT_TASK_TABLE_H
