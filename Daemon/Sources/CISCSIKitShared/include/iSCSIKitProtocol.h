// Wire protocol between iscsikitd (userspace daemon) and the iSCSIKit dext.
// Compiled into both sides; keep it C so Swift can import it unchanged.

#ifndef ISCSIKIT_PROTOCOL_H
#define ISCSIKIT_PROTOCOL_H

#include <stdint.h>

#define ISCSIKIT_SERVICE_NAME "iSCSIKitDext"

// Bumped on any incompatible change. The daemon must call Hello first; the
// dext refuses every other method until both sides agree.
#define ISCSIKIT_PROTOCOL_VERSION 3

// One IOConnectCallStructMethod round trip carries at most this much payload.
// Must match the HBA's reported maximum segment byte count.
#define ISCSIKIT_MAX_TRANSFER (1024 * 1024)

#define ISCSIKIT_CDB_SIZE 16

// Tasks the kernel may have outstanding (the dext's UserReportMaximumTaskCount).
#define ISCSIKIT_MAX_TASKS 64
#define ISCSIKIT_LIST_PENDING_BYTES ((1 + 3 * ISCSIKIT_MAX_TASKS) * 8)
#define ISCSIKIT_SENSE_SIZE 256
// Target ids are 0 ..< this.
#define ISCSIKIT_MAX_TARGETS 16

enum ISCSIKitSelector {
    // Async: registers the "task pending" callback. asyncData[0] = controller
    // task id, asyncData[1] = dext sequence number. Tasks that were waiting for
    // a daemon are announced at once: claim the targets first.
    kISCSIKitMethodRegisterCallback = 0,
    // Scalar in: targetID, already claimed. Publishes the SCSI target; no-op
    // if a previous daemon left it published.
    kISCSIKitMethodRegisterTarget = 1,
    // Scalars in: targetID. Removes the target.
    kISCSIKitMethodUnregisterTarget = 2,
    // Scalars in: controller task id, seq. Struct out: ISCSIKitTaskDescriptor
    // followed by dataOut payload for writes. kIOReturnNotFound: the task is
    // no longer waiting. Any other error: the dext has failed the task itself.
    kISCSIKitMethodDequeueTask = 3,
    // Struct in: ISCSIKitTaskResponse followed by dataIn payload for reads.
    // kIOReturnNotFound: stale or duplicate response, dropped.
    // kIOReturnNotAttached (from any method): the dext has cut this client off
    // and failed its tasks; close every session and exit.
    kISCSIKitMethodCompleteTask = 4,
    // Scalar in: minimum age in ms. Struct out: uint64_t count, then count
    // triples of uint64_t (taskID, ageMs, seq), zero padded to
    // ISCSIKIT_LIST_PENDING_BYTES, for tasks queued but never dequeued for
    // that long, i.e. tasks whose "task pending" notification never reached
    // the daemon.
    kISCSIKitMethodListPending = 5,
    // Scalar in: index of the next event the caller wants. Struct out:
    // ISCSIKitEventBatchHeader followed by header.count ISCSIKitEvent, at
    // most ISCSIKIT_EVENT_BATCH. firstIndex > requested index means the ring
    // overwrote (firstIndex - requested) events before they were read.
    kISCSIKitMethodReadEvents = 6,
    // Scalar in: ISCSIKIT_PROTOCOL_VERSION of the daemon. Scalars out: the
    // dext's version, client epoch. kIOReturnUnsupported on a mismatch.
    kISCSIKitMethodHello = 7,
    // Struct out: ISCSIKitStats.
    kISCSIKitMethodStats = 8,
    // Scalars in: targetID, identity (nonzero hash of target name and LUN).
    // Targets outlive the daemon, so a new one must not serve another LUN
    // under an id the kernel still has mounted: kIOReturnExclusiveAccess when
    // the id belongs to something else. Identity 0 only asks whether it is
    // free: success, or kIOReturnBusy until an unregister has finished. An id
    // whose removal failed stays busy; only another unregister can free it.
    kISCSIKitMethodClaimTarget = 9,
    // Stops the driver so that macOS starts the version that replaced it;
    // otherwise an upgrade only takes effect at the next restart.
    // kIOReturnBusy while any target exists.
    kISCSIKitMethodRetire = 10,
};

// Diagnostic trace: one event per step of a task's life in the dext. Every
// event carries the dext's own sequence number (seq), assigned on receipt,
// because controller task IDs and slots are reused.
#define ISCSIKIT_EVENT_RING 131072  // about a second at full speed
#define ISCSIKIT_EVENT_BATCH 1024

enum ISCSIKitEventType {
    kISCSIKitEvReceived = 1,         // UserProcessParallelTask; value = requested bytes, code = direction
    kISCSIKitEvBufferFailed = 2,     // no data buffer or staging failed; code = kern_return
    kISCSIKitEvNoClient = 3,         // no daemon for too long; task failed
    kISCSIKitEvSlotReserved = 4,     // value = pending count after reserving, code = timeout in ms
    kISCSIKitEvNoSlot = 5,           // all slots busy; task failed
    kISCSIKitEvNotifyOK = 6,         // AsyncCompletion issued (its delivery is not observable)
    kISCSIKitEvNotifyNoCallback = 7, // daemon going away; the task waits for the next
    kISCSIKitEvDequeueOK = 8,        // value = bytes sent to the daemon
    kISCSIKitEvDequeueFailed = 9,    // code = kern_return (underrun, nospace, mapping, nomem); task failed
    kISCSIKitEvDequeueNotFound = 10, // no pending slot with that task id; seq = 0
    kISCSIKitEvResponse = 11,        // daemon response; code = SCSI status, value = bytesTransferred
    kISCSIKitEvResponseNotFound = 12,// no in-flight slot with that task id; seq = 0
    kISCSIKitEvCompleted = 13,       // ParallelTaskCompletion; code = status, extra = service response, value = bytes
    kISCSIKitEvDisconnectFailed = 14,// daemon went away; task failed
    kISCSIKitEvDeadlineExpired = 15, // no answer in time; task failed. extra = 1 if the daemon held it
    kISCSIKitEvClientFenced = 16,    // a delivered write expired: client cut off. seq = that write
    kISCSIKitEvDeadlineLatched = 17, // expired inside a kernel call of ours; ends when that returns
    kISCSIKitEvTimerFailed = 18,     // the deadline timer was refused; code = kern_return. seq = 0
    kISCSIKitEvTargetRefused = 19,   // no such target, or going away; failed at once, no Completed
    kISCSIKitEvTaskManagement = 20,  // abort or reset asked for, and rejected. seq = 0,
                                     // code = ISCSIKitTaskManagement, value = target
    kISCSIKitEvTargetStuck = 21,     // removal failed; the id is not reused. seq = 0, value = target
};
// Every failure of a task above still ends in kISCSIKitEvCompleted, except
// TargetRefused.

enum ISCSIKitTaskManagement {
    kISCSIKitAbortTask = 1, kISCSIKitAbortTaskSet = 2, kISCSIKitClearACA = 3,
    kISCSIKitClearTaskSet = 4, kISCSIKitLogicalUnitReset = 5, kISCSIKitTargetReset = 6,
};

typedef struct ISCSIKitStats {
    uint64_t received, notified, notifyFailed, dequeued, completed;
    uint64_t refused;        // no daemon or no slot
    uint64_t expired;        // failed by deadline
    uint64_t staleResponses; // responses that matched no task
    uint64_t pending, inFlight, completing, maxPending, oldestPendingAgeMs;
    uint64_t busy;           // inside a kernel call: admitting or dequeuing
    uint64_t timerFailures;
    uint64_t stuckTargets;
} ISCSIKitStats;

typedef struct ISCSIKitEvent {
    uint64_t seq;
    uint64_t timeNs;   // CLOCK_UPTIME_RAW
    uint64_t taskID;
    uint64_t value;
    uint32_t code;
    uint8_t type;      // ISCSIKitEventType
    uint8_t extra;
    uint8_t reserved[2];
} ISCSIKitEvent;

typedef struct ISCSIKitEventBatchHeader {
    uint64_t firstIndex;  // index of the first event returned
    uint64_t count;
    uint64_t nextIndex;   // pass this back on the next call
} ISCSIKitEventBatchHeader;

enum ISCSIKitDirection {
    kISCSIKitNoData = 0,
    kISCSIKitWrite = 1,  // initiator -> target
    kISCSIKitRead = 2,   // target -> initiator
};

typedef struct ISCSIKitTaskDescriptor {
    uint64_t taskID;
    uint64_t targetID;
    uint64_t lun;
    uint32_t transferLength;
    uint8_t direction;  // ISCSIKitDirection
    uint8_t cdbLength;
    uint8_t cdb[ISCSIKIT_CDB_SIZE];
    uint8_t reserved[2];
    uint64_t seq;          // dext sequence number, unique for the dext's life
    uint64_t clientEpoch;  // echo back in the response
    uint64_t deadlineNs;   // CLOCK_UPTIME_RAW. Answer before it, or drop the session
    // uint8_t dataOut[transferLength] follows when direction == kISCSIKitWrite
} ISCSIKitTaskDescriptor;

enum ISCSIKitOutcome {
    kISCSIKitOutcomeStatus = 0,     // the target answered; status and sense are valid
    kISCSIKitOutcomeTransport = 1,  // no answer: session lost, never sent
    kISCSIKitOutcomeTimeout = 2,    // no answer in time
};

// taskID, targetID, seq and clientEpoch must all match the task.
typedef struct ISCSIKitTaskResponse {
    uint64_t taskID;
    uint64_t targetID;
    uint64_t seq;
    uint64_t clientEpoch;
    uint64_t bytesTransferred;
    uint8_t status;           // SCSI status byte (0x00 GOOD, 0x02 CHECK CONDITION…)
    uint8_t senseLength;
    uint8_t sense[ISCSIKIT_SENSE_SIZE];
    uint8_t outcome;          // ISCSIKitOutcome
    uint8_t reserved[5];
    // uint8_t dataIn[bytesTransferred] follows when the task was a read
} ISCSIKitTaskResponse;

#endif /* ISCSIKIT_PROTOCOL_H */
