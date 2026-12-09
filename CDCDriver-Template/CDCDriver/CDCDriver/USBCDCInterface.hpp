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

//
//  USBCDCInterface.hpp
//  Driver
//
//  Created by Andrew Madsen on 01/29/24.
//

#ifndef USBCDCInterface_hpp
#define USBCDCInterface_hpp
#include <stdio.h>
#include <DriverKit/IOLib.h>
#include <USBDriverKit/USBDriverKit.h>
#include <Utilities.hpp>

class CDCDriver;

struct USBCDCInterface {
public:
    USBCDCInterface(CDCDriver *driver,
                    IOUSBHostDevice *device,
                    const IOUSBConfigurationDescriptor *configDesc);
    ~USBCDCInterface();
    
    bool is_valid();
    
    kern_return_t configure_device();
    kern_return_t fetchInterfaces();
    
    kern_return_t openControlEndpoint();
    // Opens the data pipes. Reading starts when an app connects.
    kern_return_t openDataEndpoints();
    
    kern_return_t sendData(IOBufferMemoryDescriptor *buffer, uint32_t numBytesToSend);
    
    IOBufferMemoryDescriptor *GetReadBuffer(IOReturn status,
                                          uint32_t actualByteCount,
                                          uint64_t completionTimestamp);
    
    kern_return_t pollForData();

    // Stops reading and closes the data interface, for the driver's Stop. No read is started afterwards.
    kern_return_t stop();
    bool isStopping();
    // The action the read pipe completes to; the driver cancels it when it stops.
    OSAction *getReadAction();

    // DTR and reading follow the app's connection, as they follow an open serial port on Windows: while no app is
    // connected, DTR is low and nothing is read. The MedWand restarts after a mode change (the switch into its
    // bootloader, or a firmware commit) only once the host has closed the port in this way.

    // An app connected. Called on the driver's queue.
    void appConnected(void *client);
    // A connection stopped. Called from the connection's queue. Does nothing for a connection that a newer one has
    // replaced.
    void appDisconnected(void *client);
    bool isAppConnected();
    // The outstanding read completed. Called on the driver's queue.
    void noteReadCompleted();
    
    int getBaudRate();
    kern_return_t setBaudRate(uint32_t value);

    bool getDTRHigh();
    kern_return_t setDTRHigh(bool value);

    // Neither is owned: the driver owns this object, and the device is the driver's provider.
    CDCDriver *driver = nullptr;
    IOUSBHostDevice *device = nullptr;
    // Owned: copied from the device, freed by the destructor.
    const IOUSBConfigurationDescriptor *configurationDescription = nullptr;
    
    IOUSBHostInterface *controlInterface = nullptr;
    const IOUSBInterfaceDescriptor *controlInterfaceDesc = nullptr;
    const IOUSBEndpointDescriptor *controlEndpoint = nullptr;
    
    IOUSBHostInterface *dataInterface = nullptr;
    const IOUSBInterfaceDescriptor *dataInterfaceDesc = nullptr;
    const IOUSBEndpointDescriptor *readEndpoint = nullptr;
    const IOUSBEndpointDescriptor *writeEndpoint = nullptr;
    
    
private:
    IOUSBHostPipe *controlPipe = nullptr;
    IOBufferMemoryDescriptor *controlDataBuffer = nullptr;
    
    IOUSBHostPipe *readPipe = nullptr;
    IOUSBHostPipe *writePipe = nullptr;
    IOBufferMemoryDescriptor *readDataBuffer = nullptr;
    IOBufferMemoryDescriptor *writeDataBuffer = nullptr;
    OSAction *readAction = nullptr;
    
    uint32_t baudRate = 0;
    bool stopping = false;
    // Held while the connection changes and while the driver stops, so that one connection's changes to DTR and
    // reading cannot interleave with another's.
    IOLock *connectionLock = nullptr;
    // The connection DTR and reading follow, or null. Accessed atomically: the read completion reads it without the lock.
    void *connectedClient = nullptr;
    // Whether a read is outstanding. Used only on the driver's queue.
    bool readPending = false;
    kern_return_t updateLineCodingState();

    bool dtrHigh = false;
    kern_return_t updateControlLinesState();
};

#endif /* USBCDCInterface_hpp */
