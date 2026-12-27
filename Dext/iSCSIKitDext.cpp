// iSCSIKit virtual HBA. Queues SCSI tasks from the kernel and hands them to
// iscsikitd through iSCSIKitUserClient; the daemon executes them over iSCSI
// and completes them back here.

#include <os/log.h>
#include <string.h>
#include <DriverKit/IOLib.h>
#include <DriverKit/IODispatchQueue.h>
#include <DriverKit/IOTimerDispatchSource.h>
#include <DriverKit/storage/IOStorageControllerCharacteristics.h>
#include <DriverKit/IOKitKeys.h>
#include <DriverKit/OSDictionary.h>
#include <DriverKit/OSBoolean.h>
#include <DriverKit/OSNumber.h>
#include <DriverKit/OSData.h>
#include <DriverKit/IOBufferMemoryDescriptor.h>
#include <DriverKit/IOMemoryMap.h>
#include <DriverKit/IOUserClient.h>
#include <time.h>
#include <SCSIControllerDriverKit/IOSCSIParallelControllerCharacteristics.h>
#include "iSCSIKitDext.h"
#include "iSCSIKitUserClient.h"
#include "iSCSIKitProtocol.h"
#include "TargetTable.h"
#include "TaskTable.h"

#define LOG(fmt, ...) os_log(OS_LOG_DEFAULT, "iSCSIKitDext: " fmt, ##__VA_ARGS__)

static constexpr uint32_t kMaxTaskCount = 64;
static_assert(kMaxTaskCount == ISCSIKIT_MAX_TASKS, "protocol header out of sync");
// The kernel may send the next task as soon as it sees a completion, before
// that call has returned here and freed the slot. Twice the task count means it
// always finds room.
static constexpr uint32_t kSlotCount = 2 * kMaxTaskCount;
// Max bytes per task. Kept in lockstep with the daemon's dequeue/complete
// buffers (ISCSIKIT_MAX_TRANSFER) so a single struct round trip always fits.
// A larger transfer amortizes the fixed per-task dext<->daemon IPC cost over
// more data: at ~10 ms/op that overhead dominated when tasks were 16 KiB.
static constexpr uint64_t kMaxTransferSize = ISCSIKIT_MAX_TRANSFER;
// Largest transfer one task can carry: one physically contiguous page (see
// the constraints in UserInitializeController).
static constexpr uint64_t kMaxTaskBytes = 16384;

// Used when the kernel gives a task no timeout of its own.
static constexpr uint32_t kDefaultTimeoutMs = 60000;
// How long past the task's timeout the daemon has to close the session and
// report it before the dext acts alone.
// The daemon checks its deadlines once a second and answers by itself. This is
// how much later the dext takes over: enough for a loaded machine to miss a few
// of those checks, since taking over a write means cutting the daemon off.
static constexpr uint64_t kDeadlineGraceMs = 10000;
// How long a target may take to give its tasks back before its removal fails.
static constexpr uint32_t kDrainTimeoutMs = 30000;
// How long tasks wait for a new daemon when one dies: launchd starts it again
// after at most 10 s, and it has to log in. Then the disk is given up.
static constexpr uint64_t kDaemonReturnMs = 40000;
static constexpr uint64_t kNsPerMs = 1000000;

using iscsikit::AdmitResult;
using iscsikit::EndReason;
using iscsikit::TaskState;

namespace {

// What a slot owns. Filled while `admitting`, read while `dequeuing` or
// `inFlight`, released by completeSlot.
struct TaskPayload {
    SCSIUserParallelTask task;
    OSAction * completion;
    IOBufferMemoryDescriptor * buffer;
    IOMemoryMap * map;
    uint64_t address;
    uint64_t length;
    // Write payload, copied inside UserProcessParallelTask: the only context
    // where the task's buffer may be fetched.
    uint8_t * staged;
    uint64_t stagedLength;
};

using TaskTable = iscsikit::TaskTable<TaskPayload, kSlotCount>;
using TaskSlot = TaskTable::Slot;
using iscsikit::ClaimResult;
using iscsikit::PublishResult;
using iscsikit::TargetState;

static uint64_t nowNs()
{
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

}  // namespace

struct iSCSIKitDext_IVars {
    IOLock * lock;  // guards everything below except the queues and the timer
    // Retained from connect until its Stop, even after being cut off: a new
    // daemon is accepted only once the old one's connection is really gone.
    iSCSIKitUserClient * userClient;
    TaskTable table;
    ISCSIKitStats stats;
    iscsikit::DeadlineTicker ticker;
    iscsikit::TargetTable<ISCSIKIT_MAX_TARGETS> targets;
    bool stopping;  // no new client, target or task
    bool serving;   // a daemon is connected and has registered its callback
    uint64_t lostAt;  // when the last one that served went away; 0 while serving
    // Event trace (see ISCSIKitEventType). Ring of ISCSIKIT_EVENT_RING
    // entries; ringNext counts every event ever written, so the reader can
    // tell how many it lost.
    ISCSIKitEvent * ring;
    uint64_t ringNext;
    uint64_t nextSeq;

    // The queue UserProcessParallelTask runs on. A completion must never run
    // here: the kernel may be holding its controller gate while it waits for
    // this queue to take the next task.
    IODispatchQueue * defaultQueue;
    // Completions that do not come from a daemon call.
    IODispatchQueue * completionQueue;
    IODispatchQueue * timerQueue;
    // Target create/destroy: UserCreateTargetForID blocks until the kernel has
    // probed the target, and the probe needs the RPC queues free.
    IODispatchQueue * targetOpsQueue;
    IOTimerDispatchSource * timer;
    OSAction * timerAction;
};

// Appends one trace event. Caller holds v->lock.
static void recordEventLocked(iSCSIKitDext_IVars * v, uint8_t type, uint64_t seq,
                              uint64_t taskID, uint32_t code, uint64_t value,
                              uint8_t extra = 0)
{
    if (!v->ring) {
        return;
    }
    ISCSIKitEvent & e = v->ring[v->ringNext % ISCSIKIT_EVENT_RING];
    e.seq = seq;
    e.timeNs = nowNs();
    e.taskID = taskID;
    e.value = value;
    e.code = code;
    e.type = type;
    e.extra = extra;
    e.reserved[0] = e.reserved[1] = 0;
    v->ringNext++;
}

static void recordEvent(iSCSIKitDext_IVars * v, uint8_t type, uint64_t seq,
                        uint64_t taskID, uint32_t code, uint64_t value,
                        uint8_t extra = 0)
{
    IOLockLock(v->lock);
    recordEventLocked(v, type, seq, taskID, code, value, extra);
    IOLockUnlock(v->lock);
}

#pragma mark - Completing tasks

static SCSIUserParallelResponse makeResponse(const SCSIUserParallelTask & task)
{
    SCSIUserParallelResponse response = {};
    response.version = kScsiUserParallelTaskResponseCurrentVersion1;
    response.fTargetID = task.fTargetID;
    response.fControllerTaskIdentifier = task.fControllerTaskIdentifier;
    return response;
}

static SCSIUserParallelResponse makeFailure(const SCSIUserParallelTask & task,
                                            SCSITaskStatus status)
{
    SCSIUserParallelResponse response = makeResponse(task);
    response.fCompletionStatus = status;
    response.fServiceResponse = kSCSIServiceResponse_SERVICE_DELIVERY_OR_TARGET_FAILURE;
    return response;
}

static SCSITaskStatus statusFor(EndReason reason)
{
    switch (reason) {
    case EndReason::deadline:
        return kSCSITaskStatus_TaskTimeoutOccurred;
    case EndReason::disconnect:
        return kSCSITaskStatus_DeviceNotPresent;
    default:
        return kSCSITaskStatus_No_Status;
    }
}

// Completes a task to the kernel and then frees its slot. The caller owns
// `slot` (it is `completing`) and does not hold the lock.
static void completeSlot(iSCSIKitDext * dext, iSCSIKitDext_IVars * v, TaskSlot * slot,
                         const SCSIUserParallelResponse & response)
{
    TaskPayload & p = slot->payload;
    // The buffer must be released no later than the completion call.
    OSSafeReleaseNULL(p.map);
    OSSafeReleaseNULL(p.buffer);
    if (p.staged) {
        IOFree(p.staged, p.stagedLength);
        p.staged = nullptr;
    }
    OSAction * completion = p.completion;
    dext->ParallelTaskCompletion(completion, response);

    IOLockLock(v->lock);
    recordEventLocked(v, kISCSIKitEvCompleted, slot->seq, slot->taskID,
                      response.fCompletionStatus, response.fBytesTransferred,
                      response.fServiceResponse);
    v->stats.completed++;
    v->table.finish(slot);
    IOLockUnlock(v->lock);
    OSSafeReleaseNULL(completion);
}

// Fails owned slots according to their end reason, on the completion queue.
static void failSlotAsync(iSCSIKitDext * dext, iSCSIKitDext_IVars * v, TaskSlot * slot)
{
    dext->retain();
    v->completionQueue->DispatchAsync(^{
        completeSlot(dext, v, slot, makeFailure(slot->payload.task, statusFor(slot->reason)));
        dext->release();
    });
}

// Fails a task that never got a slot. The caller has called refusalStarted().
static void refuseAsync(iSCSIKitDext * dext, iSCSIKitDext_IVars * v,
                        const SCSIUserParallelTask & task, OSAction * completion, uint64_t seq)
{
    SCSIUserParallelResponse response = makeFailure(task, kSCSITaskStatus_DeviceNotPresent);
    dext->retain();
    completion->retain();
    // Through the default queue first, so UserProcessParallelTask has returned.
    v->defaultQueue->DispatchAsync(^{
        v->completionQueue->DispatchAsync(^{
            dext->ParallelTaskCompletion(completion, response);
            IOLockLock(v->lock);
            recordEventLocked(v, kISCSIKitEvCompleted, seq, response.fControllerTaskIdentifier,
                              response.fCompletionStatus, 0, response.fServiceResponse);
            v->targets.refusalEnded(response.fTargetID);
            IOLockUnlock(v->lock);
            completion->release();
            dext->release();
        });
    });
}

// Takes every task of a client that is gone. Caller holds v->lock and fails
// the slots after releasing it.
static uint32_t takeOrphansLocked(iSCSIKitDext_IVars * v, TaskSlot ** out, uint32_t count)
{
    while (TaskSlot * slot = v->table.takeOrphan()) {
        recordEventLocked(v, kISCSIKitEvDisconnectFailed, slot->seq, slot->taskID,
                          slot->delivered, 0);
        out[count++] = slot;
    }
    return count;
}

// Stops waiting for a daemon that does not come back. The tasks that were
// waiting are orphans from then on. Caller holds v->lock.
static bool giveUpIfLostLocked(iSCSIKitDext_IVars * v, uint64_t now)
{
    if (v->lostAt == 0 || now < v->lostAt + kDaemonReturnMs * kNsPerMs || !v->table.accepting()) {
        return false;
    }
    v->table.giveUp();
    return true;
}

static void daemonLostLocked(iSCSIKitDext_IVars * v)
{
    if (v->serving) {
        v->serving = false;
        v->lostAt = nowNs();
    }
}

bool iSCSIKitDext::init()
{
    if (!super::init()) {
        return false;
    }
    ivars = IONewZero(iSCSIKitDext_IVars, 1);
    if (!ivars) {
        return false;
    }
    ivars->lock = IOLockAlloc();
    if (!ivars->lock) {
        return false;
    }
    ivars->ring = reinterpret_cast<ISCSIKitEvent *>(
        IOMallocZero(sizeof(ISCSIKitEvent) * ISCSIKIT_EVENT_RING));
    LOG("init");
    return true;
}

void iSCSIKitDext::free()
{
    if (ivars) {
        OSSafeReleaseNULL(ivars->timerAction);
        OSSafeReleaseNULL(ivars->timer);
        OSSafeReleaseNULL(ivars->defaultQueue);
        OSSafeReleaseNULL(ivars->completionQueue);
        OSSafeReleaseNULL(ivars->timerQueue);
        OSSafeReleaseNULL(ivars->targetOpsQueue);
        if (ivars->lock) {
            IOLockFree(ivars->lock);
        }
        if (ivars->ring) {
            IOFree(ivars->ring, sizeof(ISCSIKitEvent) * ISCSIKIT_EVENT_RING);
            ivars->ring = nullptr;
        }
        IOSafeDeleteNULL(ivars, iSCSIKitDext_IVars, 1);
    }
    super::free();
}

kern_return_t IMPL(iSCSIKitDext, Start)
{
    // Queues must exist before the kernel connection is wired up in the
    // super Start. The framework dispatches UserCreateTargetForID (and
    // friends marked QUEUENAME(AuxiliaryQueue)) onto a controller queue
    // named "AuxiliaryQueue" that the dext is expected to create; without
    // it they fall back to the Default queue and starve the probe I/O
    // callbacks that need it.
    IODispatchQueue * auxiliary = nullptr;
    kern_return_t ret = IODispatchQueue::Create("AuxiliaryQueue", 0, 0, &auxiliary);
    if (ret != kIOReturnSuccess || !auxiliary) {
        LOG("auxiliary queue creation failed: 0x%x", ret);
        return ret != kIOReturnSuccess ? ret : kIOReturnNoMemory;
    }
    ret = SetDispatchQueue("AuxiliaryQueue", auxiliary);
    auxiliary->release();
    if (ret != kIOReturnSuccess) {
        LOG("auxiliary queue set failed: 0x%x", ret);
        return ret;
    }
    struct {
        const char * name;
        IODispatchQueue ** queue;
    } queues[] = {
        { "iSCSIKitTargetOps", &ivars->targetOpsQueue },
        { "iSCSIKitCompletion", &ivars->completionQueue },
        { "iSCSIKitTimer", &ivars->timerQueue },
    };
    for (auto & q : queues) {
        ret = IODispatchQueue::Create(q.name, 0, 0, q.queue);
        if (ret != kIOReturnSuccess || !*q.queue) {
            LOG("%{public}s queue creation failed: 0x%x", q.name, ret);
            return ret != kIOReturnSuccess ? ret : kIOReturnNoMemory;
        }
    }
    ret = CopyDispatchQueue(kIOServiceDefaultQueueName, &ivars->defaultQueue);
    if (ret != kIOReturnSuccess || !ivars->defaultQueue) {
        LOG("no default queue: 0x%x", ret);
        return ret != kIOReturnSuccess ? ret : kIOReturnNoMemory;
    }
    ret = IOTimerDispatchSource::Create(ivars->timerQueue, &ivars->timer);
    if (ret == kIOReturnSuccess) {
        ret = CreateActionDeadlineTick(0, &ivars->timerAction);
    }
    if (ret == kIOReturnSuccess) {
        ret = ivars->timer->SetHandler(ivars->timerAction);
    }
    if (ret != kIOReturnSuccess) {
        LOG("deadline timer setup failed: 0x%x", ret);
        return ret;
    }

    ret = Start(provider, SUPERDISPATCH);
    if (ret != kIOReturnSuccess) {
        return ret;
    }
    LOG("started");
    return kIOReturnSuccess;
}

// The kernel has already ended the tasks of every target. What is left is ours:
// fail what the daemon holds, let the queued blocks finish, and only then hand
// over to the superclass.
kern_return_t IMPL(iSCSIKitDext, Stop)
{
    LOG("stopping");
    TaskSlot * orphans[kSlotCount];
    uint32_t count = 0;
    IOLockLock(ivars->lock);
    ivars->stopping = true;
    ivars->table.disconnect(ivars->table.epoch());
    ivars->table.giveUp();
    count = takeOrphansLocked(ivars, orphans, 0);
    IOLockUnlock(ivars->lock);
    for (uint32_t i = 0; i < count; i++) {
        failSlotAsync(this, ivars, orphans[i]);
    }
    if (!ivars->timer || !ivars->targetOpsQueue || !ivars->completionQueue) {
        return Stop(provider, SUPERDISPATCH);
    }
    retain();
    provider->retain();
    void (^finish)(void) = ^{
        kern_return_t ret = Stop(provider, SUPERDISPATCH);
        LOG("stopped: 0x%x", ret);
        provider->release();
        release();
    };
    ivars->targetOpsQueue->DispatchAsync(^{
        ivars->completionQueue->DispatchAsync(^{
            // The timer's action retains this object; cancelling drops that.
            if (ivars->timer->Cancel(finish) != kIOReturnSuccess) {
                finish();
            }
        });
    });
    return kIOReturnSuccess;
}

kern_return_t IMPL(iSCSIKitDext, NewUserClient)
{
    (void)type;
    IOService * client = nullptr;
    kern_return_t ret = Create(this, "UserClientProperties", &client);
    if (ret != kIOReturnSuccess) {
        LOG("NewUserClient create failed: 0x%x", ret);
        return ret;
    }
    *userClient = OSDynamicCast(IOUserClient, client);
    if (!*userClient) {
        client->release();
        return kIOReturnError;
    }
    return kIOReturnSuccess;
}

#pragma mark - Daemon plumbing

// The task is marked as notified. If the client is going away this has no
// effect: the task stays pending, and its Stop makes it wait for the next one.
static void notifyTask(iSCSIKitDext_IVars * v, iSCSIKitUserClient * client, uint64_t taskID,
                       uint64_t seq)
{
    const bool notified = client->NotifyTaskPending(taskID, seq);
    IOLockLock(v->lock);
    (notified ? v->stats.notified : v->stats.notifyFailed)++;
    recordEventLocked(v, notified ? kISCSIKitEvNotifyOK : kISCSIKitEvNotifyNoCallback, seq,
                      taskID, 0, 0);
    IOLockUnlock(v->lock);
}

uint64_t iSCSIKitDext::DaemonConnect(iSCSIKitUserClient * client)
{
    uint64_t epoch = 0;
    IOLockLock(ivars->lock);
    // One daemon at a time: a second one (app plus login agent) must not take
    // over the targets another is serving.
    if (!ivars->userClient && !ivars->stopping) {
        epoch = ivars->table.connect();
        if (epoch != 0) {
            client->retain();
            ivars->userClient = client;
        }
    }
    IOLockUnlock(ivars->lock);
    return epoch;
}

void iSCSIKitDext::DaemonDisconnect(iSCSIKitUserClient * client, uint64_t epoch)
{
    TaskSlot * orphans[kSlotCount];
    uint32_t count = 0;
    IOLockLock(ivars->lock);
    bool ours = ivars->userClient == client;
    if (ours) {
        ivars->userClient = nullptr;
        ivars->table.disconnect(epoch);
        daemonLostLocked(ivars);
        count = takeOrphansLocked(ivars, orphans, 0);
    }
    IOLockUnlock(ivars->lock);
    for (uint32_t i = 0; i < count; i++) {
        failSlotAsync(this, ivars, orphans[i]);
    }
    if (ours) {
        client->release();
    }
}

// The daemon can take tasks: hands it those that waited for it.
kern_return_t iSCSIKitDext::DaemonServe(iSCSIKitUserClient * client, uint64_t epoch)
{
    struct { uint64_t taskID, seq; } waiting[kSlotCount];
    uint32_t count = 0;
    IOLockLock(ivars->lock);
    if (ivars->userClient != client || !ivars->table.connected() || ivars->table.epoch() != epoch) {
        IOLockUnlock(ivars->lock);
        return kIOReturnNotAttached;
    }
    ivars->serving = true;
    ivars->lostAt = 0;
    ivars->table.serve(epoch);
    while (const TaskSlot * slot = ivars->table.takeUnnotified()) {
        waiting[count++] = { slot->taskID, slot->seq };
    }
    IOLockUnlock(ivars->lock);
    for (uint32_t i = 0; i < count; i++) {
        notifyTask(ivars, client, waiting[i].taskID, waiting[i].seq);
    }
    if (count > 0) {
        LOG("%u task(s) waited for this daemon", count);
    }
    return kIOReturnSuccess;
}

#pragma mark - Deadlines

static void checkDeadlines(iSCSIKitDext * dext, iSCSIKitDext_IVars * v);

// Schedules the next check. Runs on timerQueue, after ticker.wantsArm().
// WakeAtTime also enables the source. If it is refused, this queue itself waits
// the second: tasks must never be left without anyone watching them.
static void armTimer(iSCSIKitDext * dext, iSCSIKitDext_IVars * v)
{
    static mach_timebase_info_data_t timebase;
    if (timebase.denom == 0) {
        mach_timebase_info(&timebase);
    }
    const uint64_t second = 1000000000ULL * timebase.denom / timebase.numer;
    kern_return_t ret = v->timer->WakeAtTime(kIOTimerClockMachAbsoluteTime,
                                             mach_absolute_time() + second, second / 10);
    if (ret == kIOReturnSuccess) {
        return;
    }
    IOLockLock(v->lock);
    if (v->stats.timerFailures++ == 0) {
        recordEventLocked(v, kISCSIKitEvTimerFailed, 0, 0, static_cast<uint32_t>(ret), 0);
    }
    IOLockUnlock(v->lock);
    dext->retain();
    v->timerQueue->DispatchAsync(^{
        IOSleep(1000);
        checkDeadlines(dext, v);
        dext->release();
    });
}

static void checkDeadlines(iSCSIKitDext * dext, iSCSIKitDext_IVars * v)
{
    TaskSlot * ended[kSlotCount];
    uint32_t count = 0;
    const uint64_t now = nowNs();
    IOLockLock(v->lock);
    v->ticker.fired();
    while (const TaskSlot * slot = v->table.takeLate(now)) {
        recordEventLocked(v, kISCSIKitEvDeadlineLatched, slot->seq, slot->taskID,
                          static_cast<uint32_t>(slot->state), (now - slot->admittedAt) / kNsPerMs);
    }
    // A write the daemon still holds may reach the disk later. Its session
    // should have been closed by now, so the daemon is not working: cut it off
    // before failing anything. From here on nothing is sent to any target until
    // that process is gone and a new one has logged in and has had the target
    // confirm that nothing sent before is left to run.
    uint64_t fencedBy = 0;
    while (TaskSlot * slot = v->table.takeExpired(now)) {
        v->stats.expired++;
        recordEventLocked(v, kISCSIKitEvDeadlineExpired, slot->seq, slot->taskID, 0,
                          (now - slot->admittedAt) / kNsPerMs, slot->delivered);
        if (slot->delivered && slot->payload.task.fTransferDirection == kISCSIKitWrite) {
            fencedBy = slot->seq;
        }
        ended[count++] = slot;
    }
    if (fencedBy != 0 && v->table.connected()) {
        recordEventLocked(v, kISCSIKitEvClientFenced, fencedBy, 0, 0, v->table.epoch());
        v->table.disconnect(v->table.epoch());
        daemonLostLocked(v);
        count = takeOrphansLocked(v, ended, count);
    }
    if (giveUpIfLostLocked(v, now)) {
        count = takeOrphansLocked(v, ended, count);
    }
    const bool again = v->ticker.wantsArm(v->table.active());
    IOLockUnlock(v->lock);
    if (again) {
        armTimer(dext, v);
    }
    for (uint32_t i = 0; i < count; i++) {
        failSlotAsync(dext, v, ended[i]);
    }
}

void IMPL(iSCSIKitDext, DeadlineTick)
{
    (void)action;
    (void)time;
    checkDeadlines(this, ivars);
}

#pragma mark - Targets

kern_return_t iSCSIKitDext::DaemonRetire()
{
    IOLockLock(ivars->lock);
    const bool busy = !ivars->targets.empty();
    if (!busy) {
        ivars->stopping = true;  // no daemon may start using us now
    }
    IOLockUnlock(ivars->lock);
    if (busy) {
        return kIOReturnBusy;
    }
    retain();
    ivars->targetOpsQueue->DispatchAsync(^{
        kern_return_t ret = Terminate(0);
        LOG("retiring: 0x%x", ret);
        if (ret != kIOReturnSuccess) {
            IOLockLock(ivars->lock);
            ivars->stopping = false;
            IOLockUnlock(ivars->lock);
        }
        release();
    });
    return kIOReturnSuccess;
}

kern_return_t iSCSIKitDext::DaemonClaimTarget(uint64_t targetID, uint64_t identity)
{
    if (targetID >= ISCSIKIT_MAX_TARGETS) {
        return kIOReturnBadArgument;
    }
    IOLockLock(ivars->lock);
    const ClaimResult result = ivars->targets.claim(targetID, identity);
    IOLockUnlock(ivars->lock);
    switch (result) {
    case ClaimResult::ok:
        return kIOReturnSuccess;
    case ClaimResult::busy:
        return kIOReturnBusy;
    case ClaimResult::other:
        return kIOReturnExclusiveAccess;
    }
}

// Both calls below return before the work is done: the kernel probes (or
// flushes) the target meanwhile, and that I/O needs this daemon free.
kern_return_t iSCSIKitDext::DaemonRegisterTarget(uint64_t targetID)
{
    if (targetID >= ISCSIKIT_MAX_TARGETS) {
        return kIOReturnBadArgument;
    }
    IOLockLock(ivars->lock);
    const PublishResult result = ivars->stopping ? PublishResult::refused
                                                 : ivars->targets.beginPublish(targetID);
    IOLockUnlock(ivars->lock);
    if (result != PublishResult::start) {
        return result == PublishResult::already ? kIOReturnSuccess : kIOReturnNotPermitted;
    }
    retain();
    ivars->targetOpsQueue->DispatchAsync(^{
        kern_return_t ret = kIOReturnNoMemory;
        OSDictionary * props = OSDictionary::withCapacity(1);
        if (props) {
            ret = UserCreateTargetForID(targetID, props);
            props->release();
        }
        LOG("register target %llu: 0x%x", targetID, ret);
        if (ret != kIOReturnSuccess) {
            IOLockLock(ivars->lock);
            ivars->targets.publishFailed(targetID);
            IOLockUnlock(ivars->lock);
        }
        release();
    });
    return kIOReturnSuccess;
}

// Completes everything the target still has. UserDestroyTargetForID takes the
// target off the kernel's list without ending its tasks, and a completion that
// comes later is not matched to anything: its caller would wait forever. So if
// this does not end in time the target is not destroyed.
// Runs on targetOpsQueue, with the target in `removing`.
static bool drainTarget(iSCSIKitDext * dext, iSCSIKitDext_IVars * v, uint64_t targetID)
{
    static constexpr uint32_t kStepMs = 5;
    for (uint32_t waited = 0; waited < kDrainTimeoutMs;) {
        IOLockLock(v->lock);
        TaskSlot * slot = v->table.takeForTarget(targetID);
        const bool held = v->table.holds(targetID) || v->targets.refusing(targetID);
        IOLockUnlock(v->lock);
        if (slot) {
            failSlotAsync(dext, v, slot);
            continue;
        }
        if (!held) {
            return true;
        }
        IOSleep(kStepMs);
        waited += kStepMs;
    }
    return false;
}

kern_return_t iSCSIKitDext::DaemonUnregisterTarget(uint64_t targetID)
{
    if (targetID >= ISCSIKIT_MAX_TARGETS) {
        return kIOReturnBadArgument;
    }
    IOLockLock(ivars->lock);
    const bool start = ivars->targets.beginRemove(targetID);
    IOLockUnlock(ivars->lock);
    if (!start) {
        return kIOReturnSuccess;
    }
    retain();
    ivars->targetOpsQueue->DispatchAsync(^{
        kern_return_t ret = kIOReturnTimeout;
        if (drainTarget(this, ivars, targetID)) {
            IOLockLock(ivars->lock);
            const bool exists = ivars->targets.exists(targetID);
            IOLockUnlock(ivars->lock);
            ret = exists ? UserDestroyTargetForID(targetID) : kIOReturnSuccess;
        }
        LOG("unregister target %llu: 0x%x", targetID, ret);
        IOLockLock(ivars->lock);
        ivars->targets.endRemove(targetID, ret == kIOReturnSuccess);
        if (ret != kIOReturnSuccess) {
            recordEventLocked(ivars, kISCSIKitEvTargetStuck, 0, 0, static_cast<uint32_t>(ret), targetID);
        }
        IOLockUnlock(ivars->lock);
        release();
    });
    return kIOReturnSuccess;
}

#pragma mark - Daemon calls

// Returns `head` followed by `body` as the method's struct output. Large
// outputs arrive as a descriptor to fill; small ones as an OSData we create.
static kern_return_t writeOutput(IOUserClientMethodArguments * arguments, const void * head,
                                 uint64_t headLength, const void * body = nullptr,
                                 uint64_t bodyLength = 0)
{
    if (!arguments->structureOutputDescriptor) {
        OSData * data = OSData::withBytes(head, headLength);
        if (!data) {
            return kIOReturnNoMemory;
        }
        if (bodyLength > 0 && !data->appendBytes(body, bodyLength)) {
            data->release();
            return kIOReturnNoMemory;
        }
        arguments->structureOutput = data;
        return kIOReturnSuccess;
    }
    IOMemoryMap * map = nullptr;
    kern_return_t ret = arguments->structureOutputDescriptor->CreateMapping(0, 0, 0, 0, 0, &map);
    if (ret != kIOReturnSuccess || !map) {
        return ret != kIOReturnSuccess ? ret : kIOReturnNoMemory;
    }
    if (map->GetLength() < headLength + bodyLength) {
        ret = kIOReturnNoSpace;
    } else {
        uint8_t * out = reinterpret_cast<uint8_t *>(map->GetAddress());
        memcpy(out, head, headLength);
        if (bodyLength > 0) {
            memcpy(out + headLength, body, bodyLength);
        }
    }
    map->release();
    return ret;
}

// Caller holds v->lock.
static bool isAttachedLocked(iSCSIKitDext_IVars * v, uint64_t epoch)
{
    return v->table.connected() && v->table.epoch() == epoch;
}

kern_return_t iSCSIKitDext::DaemonDequeueTask(uint64_t epoch, uint64_t taskID, uint64_t seq,
                                              IOUserClientMethodArguments * arguments)
{
    IOLockLock(ivars->lock);
    if (!isAttachedLocked(ivars, epoch)) {
        IOLockUnlock(ivars->lock);
        return kIOReturnNotAttached;
    }
    TaskSlot * slot = ivars->table.beginDequeue(epoch, taskID, seq);
    if (!slot) {
        recordEventLocked(ivars, kISCSIKitEvDequeueNotFound, 0, taskID, kIOReturnNotFound, seq);
        IOLockUnlock(ivars->lock);
        return kIOReturnNotFound;
    }
    ivars->stats.dequeued++;
    IOLockUnlock(ivars->lock);

    // `dequeuing`: nobody else touches the slot until endDequeue.
    const SCSIUserParallelTask & task = slot->payload.task;
    ISCSIKitTaskDescriptor descriptor = {};
    descriptor.taskID = taskID;
    descriptor.targetID = task.fTargetID;
    // SAM logical unit bytes, big-endian; single-level LUN lives in byte 1.
    descriptor.lun = task.fLogicalUnitBytes[1];
    descriptor.transferLength = static_cast<uint32_t>(task.fRequestedTransferCount);
    descriptor.direction = task.fTransferDirection;
    descriptor.cdbLength = task.fCommandSize;
    memcpy(descriptor.cdb, task.fCommandDescriptorBlock, sizeof(descriptor.cdb));
    descriptor.seq = seq;
    descriptor.clientEpoch = epoch;
    // The daemon's own deadline, on the clock both sides share. Not the time
    // left: that would restart when the daemon gets to read it.
    descriptor.deadlineNs = slot->deadline - kDeadlineGraceMs * kNsPerMs;
    uint64_t length = slot->payload.stagedLength;
    kern_return_t ret = writeOutput(arguments, &descriptor, sizeof(descriptor),
                                    slot->payload.staged, length);

    IOLockLock(ivars->lock);
    TaskSlot * ended = ivars->table.endDequeue(seq, ret == kIOReturnSuccess);
    recordEventLocked(ivars, ended ? kISCSIKitEvDequeueFailed : kISCSIKitEvDequeueOK, seq, taskID,
                      static_cast<uint32_t>(ret), sizeof(descriptor) + length);
    IOLockUnlock(ivars->lock);
    if (!ended) {
        return kIOReturnSuccess;
    }
    // The copy failed, or the task ended meanwhile: the daemon gets an error,
    // so it never acts on the descriptor.
    failSlotAsync(this, ivars, ended);
    return ret != kIOReturnSuccess ? ret : kIOReturnAborted;
}

kern_return_t iSCSIKitDext::DaemonListPending(uint64_t epoch, uint64_t minAgeMs,
                                              IOUserClientMethodArguments * arguments)
{
    // Count, then triples of (taskID, ageMs, seq) for every task still waiting
    // to be dequeued after minAgeMs: its notification was lost. Fixed size, so
    // the output is never empty.
    uint64_t entries[1 + 3 * kMaxTaskCount] = {};
    uint64_t count = 0;
    uint64_t now = nowNs();
    IOLockLock(ivars->lock);
    if (!isAttachedLocked(ivars, epoch)) {
        IOLockUnlock(ivars->lock);
        return kIOReturnNotAttached;
    }
    for (uint32_t i = 0; i < kSlotCount && count < kMaxTaskCount; i++) {
        const TaskSlot & slot = ivars->table.at(i);
        uint64_t ageMs = now > slot.admittedAt ? (now - slot.admittedAt) / kNsPerMs : 0;
        if (slot.state == TaskState::pending && ageMs >= minAgeMs) {
            entries[1 + 3 * count] = slot.taskID;
            entries[2 + 3 * count] = ageMs;
            entries[3 + 3 * count] = slot.seq;
            count++;
        }
    }
    IOLockUnlock(ivars->lock);
    entries[0] = count;
    return writeOutput(arguments, entries, sizeof(entries));
}

kern_return_t iSCSIKitDext::DaemonStats(IOUserClientMethodArguments * arguments)
{
    uint64_t now = nowNs();
    IOLockLock(ivars->lock);
    ISCSIKitStats stats = ivars->stats;
    for (uint32_t i = 0; i < kSlotCount; i++) {
        const TaskSlot & slot = ivars->table.at(i);
        stats.pending += slot.state == TaskState::pending;
        stats.inFlight += slot.state == TaskState::inFlight;
        stats.completing += slot.state == TaskState::completing;
        stats.busy += slot.state == TaskState::admitting || slot.state == TaskState::dequeuing;
        if (slot.state == TaskState::pending && now > slot.admittedAt &&
            (now - slot.admittedAt) / kNsPerMs > stats.oldestPendingAgeMs) {
            stats.oldestPendingAgeMs = (now - slot.admittedAt) / kNsPerMs;
        }
    }
    stats.stuckTargets = ivars->targets.count(TargetState::stuck);
    IOLockUnlock(ivars->lock);
    return writeOutput(arguments, &stats, sizeof(stats));
}

kern_return_t iSCSIKitDext::DaemonReadEvents(uint64_t startIndex,
                                             IOUserClientMethodArguments * arguments)
{
    if (!ivars->ring) {
        return kIOReturnNoMemory;
    }
    const uint64_t maxBytes = sizeof(ISCSIKitEventBatchHeader) +
        sizeof(ISCSIKitEvent) * ISCSIKIT_EVENT_BATCH;
    uint8_t * out = reinterpret_cast<uint8_t *>(IOMallocZero(maxBytes));
    if (!out) {
        return kIOReturnNoMemory;
    }
    ISCSIKitEventBatchHeader header = {};
    ISCSIKitEvent * events = reinterpret_cast<ISCSIKitEvent *>(out + sizeof(header));
    IOLockLock(ivars->lock);
    uint64_t oldest = ivars->ringNext > ISCSIKIT_EVENT_RING
        ? ivars->ringNext - ISCSIKIT_EVENT_RING : 0;
    uint64_t first = startIndex < oldest ? oldest : startIndex;
    if (first > ivars->ringNext) {
        first = ivars->ringNext;  // reader ahead (dext restarted): resync
    }
    uint64_t count = ivars->ringNext - first;
    if (count > ISCSIKIT_EVENT_BATCH) {
        count = ISCSIKIT_EVENT_BATCH;
    }
    for (uint64_t i = 0; i < count; i++) {
        events[i] = ivars->ring[(first + i) % ISCSIKIT_EVENT_RING];
    }
    IOLockUnlock(ivars->lock);
    header.firstIndex = first;
    header.count = count;
    header.nextIndex = first + count;
    memcpy(out, &header, sizeof(header));

    // Fixed size output (the daemon passes a buffer of maxBytes); unused tail
    // is zero.
    kern_return_t ret = writeOutput(arguments, out, maxBytes);
    IOFree(out, maxBytes);
    return ret;
}

kern_return_t iSCSIKitDext::DaemonCompleteTask(uint64_t epoch, const void * bytes,
                                               uint64_t length)
{
    if (length < sizeof(ISCSIKitTaskResponse)) {
        return kIOReturnBadArgument;
    }
    ISCSIKitTaskResponse reply = {};
    memcpy(&reply, bytes, sizeof(reply));

    IOLockLock(ivars->lock);
    if (!isAttachedLocked(ivars, epoch)) {
        IOLockUnlock(ivars->lock);
        return kIOReturnNotAttached;
    }
    TaskSlot * slot = reply.clientEpoch == epoch
        ? ivars->table.respond(epoch, reply.targetID, reply.taskID, reply.seq) : nullptr;
    if (!slot) {
        ivars->stats.staleResponses++;
        recordEventLocked(ivars, kISCSIKitEvResponseNotFound, 0, reply.taskID, reply.status,
                          reply.seq);
        IOLockUnlock(ivars->lock);
        return kIOReturnNotFound;
    }
    recordEventLocked(ivars, kISCSIKitEvResponse, reply.seq, reply.taskID, reply.status,
                      reply.bytesTransferred, reply.outcome);
    IOLockUnlock(ivars->lock);

    // The slot is ours from here on.
    const TaskPayload & p = slot->payload;
    if (reply.outcome != kISCSIKitOutcomeStatus) {
        completeSlot(this, ivars, slot,
                     makeFailure(p.task, reply.outcome == kISCSIKitOutcomeTimeout
                                     ? kSCSITaskStatus_TaskTimeoutOccurred
                                     : kSCSITaskStatus_No_Status));
        return kIOReturnSuccess;
    }

    // The byte count goes straight up to the syscall: never more than was
    // requested, and for a read never more than was really copied.
    uint64_t transferred = reply.bytesTransferred;
    if (transferred > p.task.fRequestedTransferCount) {
        transferred = p.task.fRequestedTransferCount;
    }
    if (p.task.fTransferDirection == kISCSIKitRead && transferred > 0) {
        if (p.address == 0 || transferred > p.length ||
            transferred > length - sizeof(ISCSIKitTaskResponse)) {
            LOG("task %llu: read data of %llu bytes cannot be delivered", reply.taskID, transferred);
            completeSlot(this, ivars, slot, makeFailure(p.task, kSCSITaskStatus_No_Status));
            return kIOReturnSuccess;
        }
        memcpy(reinterpret_cast<void *>(p.address),
               reinterpret_cast<const uint8_t *>(bytes) + sizeof(ISCSIKitTaskResponse), transferred);
    }
    SCSIUserParallelResponse response = makeResponse(p.task);
    response.fCompletionStatus = static_cast<SCSITaskStatus>(reply.status);
    response.fServiceResponse = kSCSIServiceResponse_TASK_COMPLETE;
    response.fBytesTransferred = transferred;
    // senseLength is uint8_t, so it always fits kMaxSenseBufferSize (256).
    response.fSenseLength = reply.senseLength;
    memcpy(response.fSenseBuffer, reply.sense, reply.senseLength);
    completeSlot(this, ivars, slot, response);
    return kIOReturnSuccess;
}

#pragma mark - Completion type definitions

void IMPL(iSCSIKitDext, ParallelTaskCompletion)
{
    // Completions flow dext -> kernel through UserCompleteParallelTask;
    // this target method is never invoked on the dext.
    (void)action;
    (void)response;
}

void IMPL(iSCSIKitDext, BundledParallelTaskCompletion)
{
    (void)action;
    (void)parallelResponseSlotIndices;
    (void)parallelResponseSlotIndicesCount;
}

#pragma mark - HBA characterization

kern_return_t IMPL(iSCSIKitDext, UserReportHBAHighestLogicalUnitNumber)
{
    *value = 0;
    return kIOReturnSuccess;
}

kern_return_t IMPL(iSCSIKitDext, UserDoesHBASupportSCSIParallelFeature)
{
    (void)theValue;
    *result = false;
    return kIOReturnSuccess;
}

kern_return_t IMPL(iSCSIKitDext, UserInitializeTargetForID)
{
    LOG("initialize target %llu", targetID);
    return kIOReturnSuccess;
}

kern_return_t IMPL(iSCSIKitDext, UserDoesHBAPerformAutoSense)
{
    *result = true;
    return kIOReturnSuccess;
}

kern_return_t IMPL(iSCSIKitDext, UserDoesHBASupportMultiPathing)
{
    *result = false;
    return kIOReturnSuccess;
}

// Must not be one of our target ids: the kernel refuses to create that target.
kern_return_t IMPL(iSCSIKitDext, UserReportInitiatorIdentifier)
{
    *id = ISCSIKIT_MAX_TARGETS;
    return kIOReturnSuccess;
}

// One past the last target: on termination the kernel ends the tasks of the ids
// below this one only.
kern_return_t IMPL(iSCSIKitDext, UserReportHighestSupportedDeviceID)
{
    *id = ISCSIKIT_MAX_TARGETS;
    return kIOReturnSuccess;
}

kern_return_t IMPL(iSCSIKitDext, UserReportMaximumTaskCount)
{
    *count = kMaxTaskCount;
    return kIOReturnSuccess;
}

kern_return_t IMPL(iSCSIKitDext, UserDoesHBAPerformDeviceManagement)
{
    // Targets appear and disappear with iSCSI sessions; we manage them.
    *result = true;
    return kIOReturnSuccess;
}

kern_return_t IMPL(iSCSIKitDext, UserGetDMASpecification)
{
    *maxTransferSize = kMaxTransferSize;
    *alignment = 4;
    *numAddressBits = 64;
    *segmentType = kDMAOutputSegmentHost64;
    return kIOReturnSuccess;
}

kern_return_t IMPL(iSCSIKitDext, UserMapHBAData)
{
    static uint32_t nextTaskID = 1;
    *uniqueTaskID = nextTaskID++;
    return kIOReturnSuccess;
}

#pragma mark - Controller lifecycle

kern_return_t IMPL(iSCSIKitDext, UserInitializeController)
{
    LOG("initialize controller");

    // There is no hardware behind this controller. Saying so (27.3 and later)
    // makes the kernel skip the DMA mapping of every task, which we never used
    // and whose failure path can panic it. Only honoured from this method.
    if (__builtin_available(driverkit 27.3, *)) {
        OSDictionary * properties = OSDictionary::withCapacity(1);
        if (!properties) {
            return kIOReturnNoMemory;
        }
        properties->setObject(kIOPropertySoftwareIOKey, kOSBooleanTrue);
        kern_return_t set = UserSetHBAProperties(properties);
        properties->release();
        LOG("software controller: 0x%x", set);
        if (set != kIOReturnSuccess) {
            return set;
        }
    }

    OSDictionary * constraints = OSDictionary::withCapacity(8);
    if (!constraints) {
        return kIOReturnNoMemory;
    }

    auto setNumber = [&](const char * key, uint64_t value) {
        OSNumber * number = OSNumber::withNumber(value, 64);
        if (number) {
            constraints->setObject(key, number);
            number->release();
        }
    };

    // SCSIUserParallelTask carries a single fBufferIOVMAddr and no
    // scatter-gather list, and a virtual controller has no DART to make a
    // multi-page user buffer IOVM-contiguous. Allowing more than one segment
    // made every request larger than one page fail with EIO before it ever
    // reached the dext (build 25/26). So a task is bounded by one physically
    // contiguous page: 16 KiB on Apple Silicon. Throughput has to come from
    // queue depth (kMaxTaskCount tasks in flight), not from bigger tasks.
    setNumber(kIOMaximumSegmentCountReadKey, 1);
    setNumber(kIOMaximumSegmentCountWriteKey, 1);
    setNumber(kIOMaximumSegmentByteCountReadKey, kMaxTaskBytes);
    setNumber(kIOMaximumSegmentByteCountWriteKey, kMaxTaskBytes);
    setNumber(kIOMinimumSegmentAlignmentByteCountKey, 4);
    setNumber(kIOMaximumSegmentAddressableBitCountKey, 64);
    setNumber(kIOMinimumHBADataAlignmentMaskKey, 0xFFFFFFFFFFFFFFFF);

    kern_return_t ret = UserReportHBAConstraints(constraints);
    constraints->release();
    if (ret != kIOReturnSuccess) {
        return ret;
    }

    // The per-command transfer ceiling is NOT taken from the constraints
    // dictionary: the SDK states UserReportHBAConstraints ignores
    // kIOMaximumByteCount{Read,Write}Key and that they must be set as
    // properties on the dext. Without them the kernel keeps its default
    // (16 KiB) regardless of the segment byte count, which is exactly the
    // flat ~2 MiB/s at every I/O size measured with kMaxTransferSize = 1 MiB.
    OSDictionary * limits = OSDictionary::withCapacity(2);
    if (!limits) {
        return kIOReturnNoMemory;
    }
    auto setLimit = [&](const char * key, uint64_t value) {
        OSNumber * number = OSNumber::withNumber(value, 64);
        if (number) {
            limits->setObject(key, number);
            number->release();
        }
    };
    setLimit(kIOMaximumByteCountReadKey, kMaxTaskBytes);
    setLimit(kIOMaximumByteCountWriteKey, kMaxTaskBytes);
    ret = SetProperties(limits);
    limits->release();
    if (ret != kIOReturnSuccess) {
        LOG("SetProperties(max byte count) failed: 0x%x", ret);
    }
    return ret;
}

kern_return_t IMPL(iSCSIKitDext, UserStartController)
{
    LOG("start controller");
    return kIOReturnSuccess;
}

#pragma mark - Task processing

// Fetches the task's data buffer, and for a write copies the payload out. Only
// legal inside UserProcessParallelTask. On failure the slot keeps whatever was
// obtained; completeSlot releases it.
static kern_return_t fillPayload(iSCSIKitDext * dext, TaskPayload & p)
{
    const SCSIUserParallelTask & task = p.task;
    const uint64_t requested = task.fRequestedTransferCount;
    if (task.fTransferDirection == kISCSIKitNoData || requested == 0) {
        return kIOReturnSuccess;
    }
    if (requested > kMaxTransferSize) {
        return kIOReturnMessageTooLarge;
    }
    kern_return_t ret;
    // Same contract: a buffer we own and release before completing the task.
    if (__builtin_available(driverkit 27.3, *)) {
        ret = dext->UserCopyDataBuffer(task.fTargetID, task.fControllerTaskIdentifier, &p.buffer);
    } else {
        ret = dext->UserGetDataBuffer(task.fTargetID, task.fControllerTaskIdentifier, &p.buffer);
    }
    if (ret != kIOReturnSuccess || !p.buffer) {
        return ret != kIOReturnSuccess ? ret : kIOReturnNoMemory;
    }
    ret = p.buffer->CreateMapping(0, 0, 0, 0, 0, &p.map);
    if (ret != kIOReturnSuccess || !p.map) {
        return ret != kIOReturnSuccess ? ret : kIOReturnVMError;
    }
    p.address = p.map->GetAddress();
    p.length = p.map->GetLength();
    if (p.address == 0 || p.length < requested) {
        return kIOReturnUnderrun;
    }
    if (task.fTransferDirection == kISCSIKitWrite) {
        // A write reaches the daemon whole or not at all.
        p.staged = reinterpret_cast<uint8_t *>(IOMalloc(requested));
        if (!p.staged) {
            return kIOReturnNoMemory;
        }
        p.stagedLength = requested;
        memcpy(p.staged, reinterpret_cast<const void *>(p.address), requested);
    }
    return kIOReturnSuccess;
}

// Runs on the default queue after UserProcessParallelTask has returned.
static void publishTask(iSCSIKitDext * dext, iSCSIKitDext_IVars * v, uint64_t taskID, uint64_t seq)
{
    IOLockLock(v->lock);
    TaskSlot * ended = v->table.publish(seq);
    // Without a daemon to tell, it waits for DaemonServe.
    iSCSIKitUserClient * client =
        !ended && v->serving && v->table.markNotified(seq) ? v->userClient : nullptr;
    if (client) {
        client->retain();
    }
    IOLockUnlock(v->lock);

    if (client) {
        notifyTask(v, client, taskID, seq);
    }
    OSSafeReleaseNULL(client);
    if (ended) {
        failSlotAsync(dext, v, ended);
    }
}

// Answers Request_In_Process: every task, refused ones included, ends in exactly
// one ParallelTaskCompletion after this has returned. The exception is a target
// being destroyed, or gone (a sender may have been asleep since before): a later
// completion might not find it, so the failure is
// returned here and the kernel ends the task itself.
kern_return_t IMPL(iSCSIKitDext, UserProcessParallelTask)
{
    const uint64_t taskID = parallelRequest.fControllerTaskIdentifier;
    const uint64_t timeoutMs = parallelRequest.fTimeoutInMilliSec
        ? parallelRequest.fTimeoutInMilliSec : kDefaultTimeoutMs;
    const uint64_t now = nowNs();
    *response = kSCSIServiceResponse_Request_In_Process;

    TaskSlot * slot = nullptr;
    IOLockLock(ivars->lock);
    const uint64_t seq = ++ivars->nextSeq;
    ivars->stats.received++;
    recordEventLocked(ivars, kISCSIKitEvReceived, seq, taskID, parallelRequest.fTransferDirection,
                      parallelRequest.fRequestedTransferCount);
    if (ivars->stopping || !ivars->targets.accepts(parallelRequest.fTargetID)) {
        ivars->stats.refused++;
        recordEventLocked(ivars, kISCSIKitEvTargetRefused, seq, taskID, 0, parallelRequest.fTargetID);
        IOLockUnlock(ivars->lock);
        *response = kSCSIServiceResponse_SERVICE_DELIVERY_OR_TARGET_FAILURE;
        return kIOReturnSuccess;
    }
    giveUpIfLostLocked(ivars, now);  // the timer fails those already waiting
    AdmitResult admitted = ivars->table.admit(parallelRequest.fTargetID, taskID, seq, now,
                                              now + (timeoutMs + kDeadlineGraceMs) * kNsPerMs,
                                              &slot);
    bool arm = false;
    if (admitted == AdmitResult::admitted) {
        uint64_t held = 0;
        for (uint32_t i = 0; i < kSlotCount; i++) {
            held += ivars->table.at(i).state != TaskState::free_;
        }
        if (held > ivars->stats.maxPending) {
            ivars->stats.maxPending = held;
        }
        recordEventLocked(ivars, kISCSIKitEvSlotReserved, seq, taskID,
                          static_cast<uint32_t>(timeoutMs), held);
        arm = ivars->ticker.wantsArm(true);
    } else {
        ivars->stats.refused++;
        ivars->targets.refusalStarted(parallelRequest.fTargetID);
        recordEventLocked(ivars, admitted == AdmitResult::noClient ? kISCSIKitEvNoClient
                                                                   : kISCSIKitEvNoSlot,
                          seq, taskID, 0, 0);
    }
    IOLockUnlock(ivars->lock);
    if (arm) {
        retain();
        ivars->timerQueue->DispatchAsync(^{
            armTimer(this, ivars);
            release();
        });
    }
    if (!slot) {
        refuseAsync(this, ivars, parallelRequest, completion, seq);
        return kIOReturnSuccess;
    }

    // `admitting`: the payload is ours until publishTask.
    slot->payload.task = parallelRequest;
    completion->retain();
    slot->payload.completion = completion;
    kern_return_t ret = fillPayload(this, slot->payload);
    if (ret != kIOReturnSuccess) {
        LOG("task %llu: no data buffer: 0x%x", taskID, ret);
        IOLockLock(ivars->lock);
        recordEventLocked(ivars, kISCSIKitEvBufferFailed, seq, taskID, static_cast<uint32_t>(ret), 0);
        ivars->table.fail(seq);  // latched; publishTask completes it
        IOLockUnlock(ivars->lock);
    }
    retain();
    ivars->defaultQueue->DispatchAsync(^{
        publishTask(this, ivars, taskID, seq);
        release();
    });
    return kIOReturnSuccess;
}

kern_return_t IMPL(iSCSIKitDext, UserMapBundledParallelTaskCommandAndResponseBuffers)
{
    // Decline shared buffers; use the single-task path for now.
    (void)parallelCommandIOMemoryDescriptor;
    (void)parallelResponseIOMemoryDescriptor;
    return kIOReturnUnsupported;
}

void IMPL(iSCSIKitDext, UserProcessBundledParallelTasks)
{
    (void)parallelRequestSlotIndices;
    (void)parallelRequestSlotIndicesCount;
    (void)completion;
}

#pragma mark - SAM-2 task management

// Not implemented: say so. The previous answer, 0, means Request_In_Process and
// would leave the kernel waiting. Every task still ends by its own deadline.
// Recorded, because the kernel asking for one means it gave up on a task.
static kern_return_t rejectFunction(iSCSIKitDext_IVars * v, ISCSIKitTaskManagement function,
                                    uint64_t targetID, uint64_t tag, uint32_t * response)
{
    LOG("task management %d for target %llu rejected", function, targetID);
    recordEvent(v, kISCSIKitEvTaskManagement, 0, tag, function, targetID);
    *response = kSCSIServiceResponse_FUNCTION_REJECTED;
    return kIOReturnSuccess;
}

kern_return_t IMPL(iSCSIKitDext, UserAbortTaskRequest)
{
    (void)theL;
    return rejectFunction(ivars, kISCSIKitAbortTask, theT, theQ, response);
}

kern_return_t IMPL(iSCSIKitDext, UserAbortTaskSetRequest)
{
    (void)theL;
    return rejectFunction(ivars, kISCSIKitAbortTaskSet, theT, 0, response);
}

kern_return_t IMPL(iSCSIKitDext, UserClearACARequest)
{
    (void)theL;
    return rejectFunction(ivars, kISCSIKitClearACA, theT, 0, response);
}

kern_return_t IMPL(iSCSIKitDext, UserClearTaskSetRequest)
{
    (void)theL;
    return rejectFunction(ivars, kISCSIKitClearTaskSet, theT, 0, response);
}

kern_return_t IMPL(iSCSIKitDext, UserLogicalUnitResetRequest)
{
    (void)theL;
    return rejectFunction(ivars, kISCSIKitLogicalUnitReset, theT, 0, response);
}

kern_return_t IMPL(iSCSIKitDext, UserTargetResetRequest)
{
    return rejectFunction(ivars, kISCSIKitTargetReset, theT, 0, response);
}
