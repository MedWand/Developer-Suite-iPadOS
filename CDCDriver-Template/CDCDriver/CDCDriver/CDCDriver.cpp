// ---------------------------------------------------------------------------
// MedWand CDCDriver — driver implementation. DO NOT MODIFY.
//
// This file implements the actual USB CDC device protocol handling and is
// paired with a specific MedWandSDK release (see MEDWAND-TEMPLATE-README.md
// in the repo root). Changes here can silently break wire-protocol
// compatibility with MedWandSDK, or the ability to claim the real MedWand
// USB hardware.
//
// Settings that ARE meant to be reconfigured for your own app (bundle
// identifier, team, provisioning, entitlements) live in
// CDCDriver.xcodeproj's build settings and Configuration/Common.xcconfig,
// not in this file — see MEDWAND-TEMPLATE-README.md for the exact list.
// ---------------------------------------------------------------------------

#include <os/log.h>

#include <DriverKit/IOUserServer.h>
#include <DriverKit/IOLib.h>
#include <USBDriverKit/USBDriverKit.h>
#include <DriverKit/IOUserClient.h>

#include "CDCDriver.h"
#include "CDCDriverClient.h"
#include "USBCDCInterface.hpp"
#include "Utilities.hpp"
#include "ioreturn_strings.h"

struct CDCDriver_IVars
{
    IOUSBHostDevice *device = nullptr;
    USBCDCInterface *cdcInterface = nullptr;
    CDCDriverClient *client = nullptr;
};

bool
CDCDriver::init()
{
    bool result = false;

    os_log(OS_LOG_DEFAULT, "[Driver] init");

    result = super::init();
    __Require(true == result, Exit, "super init");

    ivars = IONewZero(CDCDriver_IVars, 1);
    __Require_Action(NULL != ivars, Exit, result = false);

Exit:
    return result;
}

kern_return_t
IMPL(CDCDriver, Start)
{
    kern_return_t                    ret;
    const IOUSBDeviceDescriptor *deviceDescriptor = nullptr;
    uint8_t numConfigs = 0;
//    bool spin = true;
    
    ret = Start(provider, SUPERDISPATCH);
    __Require(kIOReturnSuccess == ret, Exit, "[Driver] super start failed");

    ivars->device = OSDynamicCast(IOUSBHostDevice, provider);
    __Require_Action(NULL != ivars->device, Exit, ret = kIOReturnNoDevice);
    
//    while (spin) {
//        IOSleep(1);
//    }

    os_log(OS_LOG_DEFAULT, "[Driver] Opening device");
    ret = ivars->device->Open(this, 0, NULL);
    __Require(kIOReturnSuccess == ret, Exit, "[Driver] device open failed");
    
    deviceDescriptor = ivars->device->CopyDeviceDescriptor();
    numConfigs = deviceDescriptor->bNumConfigurations;
    __Require(numConfigs >= 1, Exit, "[Driver] No configs found");
    
    os_log(OS_LOG_DEFAULT, "[Driver] Searching for CDC Interface");
    for (size_t i=0; i<numConfigs; i++) {
        // The interface takes the copied descriptor and frees it when it is deleted.
        auto configDesc = ivars->device->CopyConfigurationDescriptor(i);
        auto cdcInterface = new USBCDCInterface{this, ivars->device, configDesc};
        if (cdcInterface->is_valid()) {
            ivars->cdcInterface = cdcInterface;
            break;
        }
        delete cdcInterface;
    }
    
    __Require(nullptr != ivars->cdcInterface, Exit, "[Driver] Device not CDC compliant");
    
    os_log(OS_LOG_DEFAULT, "[Driver] Configuring device");
    ret = ivars->cdcInterface->configure_device();
    __Require(kIOReturnSuccess == ret, Exit, "[Driver] Unable to configure device");
    
    os_log(OS_LOG_DEFAULT, "[Driver] Fetching interfaces");
    ret = ivars->cdcInterface->fetchInterfaces();
    __Require(kIOReturnSuccess == ret, Exit, "[Driver] Unable to get interfaces");
    
    os_log(OS_LOG_DEFAULT, "[Driver] Opening control endpoint");
    ret = ivars->cdcInterface->openControlEndpoint();
    __Require(kIOReturnSuccess == ret, Exit, "[Driver] Unable to open control interface");

    os_log(OS_LOG_DEFAULT, "[Driver] Setting baud rate");
    ret = ivars->cdcInterface->setBaudRate(19200);
    __Require(kIOReturnSuccess == ret, Exit, "[Driver] Unable to set baud rate");

    os_log(OS_LOG_DEFAULT, "[Driver] Opening data endpoints");
    ret = ivars->cdcInterface->openDataEndpoints();
    __Require(kIOReturnSuccess == ret, Exit, "[Driver] Unable to open control interface");

    // DTR stays low, and nothing is read, until an app connects: see USBCDCInterface::appConnected().
    os_log(OS_LOG_DEFAULT, "[Driver] Setting DTR low until an app connects");
    ret = ivars->cdcInterface->setDTRHigh(false);
    __Require(kIOReturnSuccess == ret, Exit, "[Driver] Unable to set DTR line");

    os_log(OS_LOG_DEFAULT, "[Driver] Setting name");
    ret = SetName("MedwandCDCDriver");
    __Require(kIOReturnSuccess == ret, Exit, "[Driver] Unable to set service name");
    
    os_log(OS_LOG_DEFAULT, "[Driver] Registering service");
    ret = RegisterService();
    __Require(kIOReturnSuccess == ret, Exit, "[Driver] Unable to register service");
    
    os_log(OS_LOG_DEFAULT, "[Driver] Driver service is running and registered");
    
Exit:
    IOUSBHostFreeDescriptor(deviceDescriptor);
    if (ret != kIOReturnSuccess) {
        os_log(OS_LOG_DEFAULT, "[Driver] Driver failed to start: %{public}s", djt_ioreturn_string(ret));
    }
    return ret;
}

kern_return_t
IMPL(CDCDriver, Stop)
{
    os_log(OS_LOG_DEFAULT, "[Driver] Stop beginning.");

    // From here on the app's connection must not send through the interface.
    if (ivars->client != nullptr) {
        ivars->client->setInterface(nullptr);
    }

    USBCDCInterface *cdcInterface = ivars->cdcInterface;
    OSAction *readAction = (cdcInterface != nullptr) ? cdcInterface->getReadAction() : nullptr;

    // Ends the pending read and closes the data interface. No read is started afterwards.
    if (cdcInterface != nullptr) {
        kern_return_t ret = cdcInterface->stop();
        if (ret != kIOReturnSuccess) {
            os_log(OS_LOG_DEFAULT, "[Driver] Error closing cdc interface: 0x%08x", ret);
        }
    }

    // Closes the device and passes the stop on. DriverKit may free this object once super's Stop is called, so
    // nothing may touch it afterwards. The interface is deleted in free(), after every read completion has run.
    void (^finishStop)(void) = ^{
        os_log(OS_LOG_DEFAULT, "[Driver] Stopping");
        if (ivars->device != nullptr) {
            kern_return_t ret = ivars->device->Close(this, 0);
            if (ret != kIOReturnSuccess) {
                os_log(OS_LOG_DEFAULT, "[Driver] Error closing device: 0x%08x", ret);
            }
        }
        os_log(OS_LOG_DEFAULT, "[Driver] Stop finished.");
        kern_return_t ret = Stop(provider, SUPERDISPATCH);
        if (ret != kIOReturnSuccess) {
            os_log(OS_LOG_DEFAULT, "[Driver] Error in super Stop: 0x%08x", ret);
        }
    };

    if (readAction == nullptr) {
        finishStop();
        return kIOReturnSuccess;
    }

    // The handler runs once no read completion can still run, so the read buffer and the interface outlive them all.
    kern_return_t ret = readAction->Cancel(finishStop);
    if (ret != kIOReturnSuccess) {
        os_log(OS_LOG_DEFAULT, "[Driver] Error cancelling the read action: 0x%08x", ret);
        finishStop();
    }
    return kIOReturnSuccess;
}

void
CDCDriver::free()
{
    os_log(OS_LOG_DEFAULT, "[Driver] free");
        
    if (ivars->cdcInterface) {
        delete ivars->cdcInterface;
        ivars->cdcInterface = nullptr;
    }
    OSSafeReleaseNULL(ivars->client);
    IOSafeDeleteNULL(ivars, CDCDriver_IVars, 1);
    
    super::free();
}

// When an application attaches to the DEXT via IOServiceOpen, this method is called
kern_return_t IMPL(CDCDriver, NewUserClient)
{
    kern_return_t ret = kIOReturnSuccess;
    IOService* client = nullptr;

    os_log(OS_LOG_DEFAULT, "[Driver] NewUserClient()");

    ret = Create(this, "UserClientProperties", &client);
    if (ret != kIOReturnSuccess) {
        os_log(OS_LOG_DEFAULT, "[Driver] NewUserClient() - Failed to create UserClientProperties with error: 0x%08x.", ret);
        goto Exit;
    }

    *userClient = OSDynamicCast(IOUserClient, client);
    if (*userClient == NULL) {
        os_log(OS_LOG_DEFAULT, "[Driver] NewUserClient() - Failed to cast new client.");
        client->release();
        ret = kIOReturnError;
        goto Exit;
    }

    OSSafeReleaseNULL(ivars->client);
    ivars->client = OSDynamicCast(CDCDriverClient, client);
    ivars->client->retain();   // ✅ CDCDriver now owns its own reference
    ivars->client->setInterface(ivars->cdcInterface);
    if (ivars->cdcInterface != nullptr) {
        ivars->cdcInterface->appConnected(ivars->client);
    }

    os_log(OS_LOG_DEFAULT, "[Driver] NewUserClient() - Finished.");

Exit:
    return ret;
}

// Whether a read's status means the read was cancelled or the device is gone, so no further read is started. A read
// that ends with a timeout (one every 100 ms while the MedWand is quiet) or an error the device can recover from is
// started again.
static bool readEndedForGood(IOReturn status)
{
    switch (status) {
        case kIOReturnAborted:
        case kIOReturnNoDevice:
        case kIOReturnNotAttached:
        case kIOReturnNotResponding:
        case kIOReturnOffline:
            return true;
        default:
            return false;
    }
}

void IMPL(CDCDriver, ReadComplete)
{
    auto cdcInterface = ivars->cdcInterface;
    if (cdcInterface == nullptr) {
        return;
    }

    cdcInterface->noteReadCompleted();

    // Get the read buffer
    auto readDataBuffer = cdcInterface->GetReadBuffer(status, actualByteCount, completionTimestamp);
    if (actualByteCount > 0) {
        if (ivars->client != nullptr) {
            ivars->client->dataWasReceived(readDataBuffer, actualByteCount);
        }
    }
    // Poll for next incoming data, unless the driver is stopping, the device is gone or no app is connected.
    if (cdcInterface->isStopping() || readEndedForGood(status) || !cdcInterface->isAppConnected()) {
        return;
    }
    cdcInterface->pollForData();
}
