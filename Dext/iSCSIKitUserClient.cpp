// User client bridging iscsikitd to the virtual HBA.

#include <os/log.h>
#include <string.h>
#include <DriverKit/IOLib.h>
#include <DriverKit/IODispatchQueue.h>
#include <DriverKit/IOMemoryMap.h>
#include <DriverKit/OSData.h>
#include "iSCSIKitDext.h"
#include "iSCSIKitUserClient.h"
#include "iSCSIKitProtocol.h"

#define LOG(fmt, ...) os_log(OS_LOG_DEFAULT, "iSCSIKitUserClient: " fmt, ##__VA_ARGS__)

struct iSCSIKitUserClient_IVars {
    iSCSIKitDext * controller;      // provider, not retained; null once stopped
    IOLock * lock;                  // guards controller and pendingCallback
    OSAction * pendingCallback;     // retained
    uint64_t epoch;                 // this client's epoch in the controller
    bool helloDone;                 // protocol version agreed
};

// The controller, retained, or nullptr once stopped. Stop runs on another queue
// than the external methods.
static iSCSIKitDext * copyController(iSCSIKitUserClient_IVars * v)
{
    IOLockLock(v->lock);
    iSCSIKitDext * controller = v->controller;
    if (controller) {
        controller->retain();
    }
    IOLockUnlock(v->lock);
    return controller;
}

// Replaces the callback (nullptr clears it), releasing the old one unlocked.
static void setCallback(iSCSIKitUserClient_IVars * v, OSAction * callback)
{
    if (callback) {
        callback->retain();
    }
    IOLockLock(v->lock);
    OSAction * old = v->pendingCallback;
    v->pendingCallback = callback;
    IOLockUnlock(v->lock);
    OSSafeReleaseNULL(old);
}

bool iSCSIKitUserClient::init()
{
    if (!super::init()) {
        return false;
    }
    ivars = IONewZero(iSCSIKitUserClient_IVars, 1);
    if (!ivars) {
        return false;
    }
    ivars->lock = IOLockAlloc();
    return ivars->lock != nullptr;
}

void iSCSIKitUserClient::free()
{
    if (ivars) {
        OSSafeReleaseNULL(ivars->pendingCallback);
        if (ivars->lock) {
            IOLockFree(ivars->lock);
        }
        IOSafeDeleteNULL(ivars, iSCSIKitUserClient_IVars, 1);
    }
    super::free();
}

kern_return_t IMPL(iSCSIKitUserClient, Start)
{
    // ExternalMethod carries QUEUENAME(IOUserClientQueueExternalMethod): give
    // it a dedicated serial queue, and install it BEFORE the super Start
    // wires this object to the kernel; later registration is ignored.
    IODispatchQueue * methodQueue = nullptr;
    kern_return_t ret = IODispatchQueue::Create("IOUserClientQueueExternalMethod", 0, 0, &methodQueue);
    if (ret != kIOReturnSuccess || !methodQueue) {
        LOG("failed to create external-method queue: 0x%x", ret);
        return ret != kIOReturnSuccess ? ret : kIOReturnNoMemory;
    }
    ret = SetDispatchQueue("IOUserClientQueueExternalMethod", methodQueue);
    methodQueue->release();
    if (ret != kIOReturnSuccess) {
        LOG("failed to set external-method queue: 0x%x", ret);
        return ret;
    }

    ret = Start(provider, SUPERDISPATCH);
    if (ret != kIOReturnSuccess) {
        return ret;
    }
    ivars->controller = OSDynamicCast(iSCSIKitDext, provider);
    if (!ivars->controller) {
        return kIOReturnBadArgument;
    }
    ivars->epoch = ivars->controller->DaemonConnect(this);
    if (ivars->epoch == 0) {
        // Another daemon already owns the controller; refuse this client.
        LOG("rejected: controller already has a client");
        ivars->controller = nullptr;
        return kIOReturnExclusiveAccess;
    }
    LOG("daemon connected");
    return kIOReturnSuccess;
}

kern_return_t IMPL(iSCSIKitUserClient, Stop)
{
    LOG("daemon disconnected");
    IOLockLock(ivars->lock);
    iSCSIKitDext * controller = ivars->controller;
    ivars->controller = nullptr;
    IOLockUnlock(ivars->lock);
    if (controller) {
        controller->DaemonDisconnect(this, ivars->epoch);
    }
    setCallback(ivars, nullptr);
    return Stop(provider, SUPERDISPATCH);
}

bool iSCSIKitUserClient::NotifyTaskPending(uint64_t taskID, uint64_t seq)
{
    // Runs on the controller's queue while RegisterCallback runs on the
    // external-method queue: hold our own reference across the call.
    IOLockLock(ivars->lock);
    OSAction * callback = ivars->pendingCallback;
    if (callback) {
        callback->retain();
    }
    IOLockUnlock(ivars->lock);
    if (!callback) {
        LOG("task %llu pending but no callback registered", taskID);
        return false;
    }
    uint64_t asyncData[2] = { taskID, seq };
    // AsyncCompletion returns void: a mach send failure in the kernel
    // (sendAsyncResult64) is invisible here, so it cannot be counted.
    AsyncCompletion(callback, kIOReturnSuccess, asyncData, 2);
    callback->release();
    return true;
}

kern_return_t iSCSIKitUserClient::ExternalMethod(uint64_t selector,
                                                 IOUserClientMethodArguments * arguments,
                                                 const IOUserClientMethodDispatch * dispatch,
                                                 OSObject * target,
                                                 void * reference)
{
    (void)dispatch;
    (void)target;
    (void)reference;

    iSCSIKitDext * controller = copyController(ivars);
    if (!controller) {
        return kIOReturnNotReady;
    }
    kern_return_t ret = Dispatch(controller, selector, arguments);
    controller->release();
    return ret;
}

kern_return_t iSCSIKitUserClient::Dispatch(iSCSIKitDext * controller, uint64_t selector,
                                           IOUserClientMethodArguments * arguments)
{
    if (selector == kISCSIKitMethodHello) {
        if (arguments->scalarInputCount < 1 || !arguments->scalarOutput ||
            arguments->scalarOutputCount < 2) {
            return kIOReturnBadArgument;
        }
        arguments->scalarOutput[0] = ISCSIKIT_PROTOCOL_VERSION;
        arguments->scalarOutput[1] = ivars->epoch;
        ivars->helloDone = arguments->scalarInput[0] == ISCSIKIT_PROTOCOL_VERSION;
        return ivars->helloDone ? kIOReturnSuccess : kIOReturnUnsupported;
    }
    // Any version may ask for this one: it is how a newer daemon gets rid of us.
    if (selector == kISCSIKitMethodRetire) {
        return controller->DaemonRetire();
    }
    if (!ivars->helloDone) {
        LOG("method %llu refused: daemon speaks another protocol version", selector);
        return kIOReturnUnsupported;
    }

    switch (selector) {
    case kISCSIKitMethodRegisterCallback:
        if (!arguments->completion) {
            return kIOReturnBadArgument;
        }
        setCallback(ivars, arguments->completion);
        LOG("callback registered");
        return controller->DaemonServe(this, ivars->epoch);

    case kISCSIKitMethodClaimTarget:
        if (arguments->scalarInputCount < 2) {
            return kIOReturnBadArgument;
        }
        return controller->DaemonClaimTarget(arguments->scalarInput[0],
                                                    arguments->scalarInput[1]);

    case kISCSIKitMethodRegisterTarget:
        if (arguments->scalarInputCount < 1) {
            return kIOReturnBadArgument;
        }
        return controller->DaemonRegisterTarget(arguments->scalarInput[0]);

    case kISCSIKitMethodUnregisterTarget:
        if (arguments->scalarInputCount < 1) {
            return kIOReturnBadArgument;
        }
        return controller->DaemonUnregisterTarget(arguments->scalarInput[0]);

    case kISCSIKitMethodDequeueTask:
        if (arguments->scalarInputCount < 2) {
            return kIOReturnBadArgument;
        }
        return controller->DaemonDequeueTask(ivars->epoch, arguments->scalarInput[0],
                                                    arguments->scalarInput[1], arguments);

    case kISCSIKitMethodListPending:
        if (arguments->scalarInputCount < 1) {
            return kIOReturnBadArgument;
        }
        return controller->DaemonListPending(ivars->epoch, arguments->scalarInput[0], arguments);

    case kISCSIKitMethodReadEvents:
        if (arguments->scalarInputCount < 1) {
            return kIOReturnBadArgument;
        }
        return controller->DaemonReadEvents(arguments->scalarInput[0], arguments);

    case kISCSIKitMethodStats:
        return controller->DaemonStats(arguments);

    case kISCSIKitMethodCompleteTask: {
        // Large inputs arrive as an IOMemoryDescriptor, small ones as OSData.
        if (arguments->structureInputDescriptor) {
            IOMemoryMap * map = nullptr;
            kern_return_t ret = arguments->structureInputDescriptor->CreateMapping(
                kIOMemoryMapReadOnly, 0, 0, 0, 0, &map);
            if (ret != kIOReturnSuccess || !map) {
                return ret != kIOReturnSuccess ? ret : kIOReturnNoMemory;
            }
            ret = controller->DaemonCompleteTask(
                ivars->epoch, reinterpret_cast<const void *>(map->GetAddress()), map->GetLength());
            map->release();
            return ret;
        }
        if (!arguments->structureInput) {
            return kIOReturnBadArgument;
        }
        const void * bytes = arguments->structureInput->getBytesNoCopy();
        uint64_t length = arguments->structureInput->getLength();
        if (!bytes) {
            return kIOReturnBadArgument;
        }
        return controller->DaemonCompleteTask(ivars->epoch, bytes, length);
    }

    default:
        return kIOReturnBadArgument;
    }
}
