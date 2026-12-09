import Foundation
import CoreGraphics
import QuartzCore
import MedWandSDK
import Network
import UIKit
import os

/// The composition root: owns the `MedWandController`, the connection lifecycle, and the selected workflow.
///
/// Create it with ``create()``. There is no synchronous initializer, because `MWiPadOSSerialPortProvider()` has an
/// `async` initializer and a `MedWandController` cannot exist until it is awaited. The root view shows a loading
/// indicator while that runs (see ``SampleSwiftUIAppApp``).
///
/// ## Responsibilities
///
/// - **Connection.** ``connectAndInitialize()`` runs the SDK's startup sequence (`construct`, `connect`,
///   `initialize`, `configure`) and enables only the toolbar workflows that the license and the attached MedWand
///   support. ``disconnect()`` ends the session. `handleDeviceLost()` handles an unplug.
/// - **SDK callbacks.** `installCallbacks()` assigns each of the controller's callbacks once and passes what they
///   deliver to the right view model (see below).
/// - **Workflow switching.** ``selectWorkflow(_:)`` deactivates the current workflow's view model and activates the
///   new one.
/// - **Firmware.** After connecting, ``connectAndInitialize()`` asks the SDK at most once a day whether the MedWand needs
///   a firmware update; `connect()` also reports a MedWand left in bootloader mode. Either
///   way ``firmwareUpdateOffer`` is set and the user is asked. ``updateFirmware()`` shuts the controller down and runs a
///   `FirmwareController`; afterwards ``successor``, a new view model with a new controller, takes over and reconnects.
///
/// ## Data flow
///
/// ```
/// MedWand → SDK → controller callback → private AsyncStream → one main-actor task → view model → view
/// ```
///
/// The SDK delivers every sensor's readings through the single `onReadingReceived` callback, and `route(_:)` sends
/// each reading to the view model for its `sensorType`. ECG readings need no routing: the SDK draws the waveform
/// into ``ecgDisplayLayer`` itself.
@MainActor
final class AppViewModel: ObservableObject {
    /// The SDK controller that every workflow talks to.
    let controller: MedWandController
    /// The serial port provider the controller uses, kept for the firmware updater and the controller that replaces this one.
    private let provider: MWiPadOSSerialPortProvider

    let logger = Logger.init(subsystem: "SampleSwiftUIApp", category: "generic")

    /// `true` once the user has accepted the BETA notice. The app connects only after that.
    @Published var startupNoticeAccepted = false
    /// The workflow shown in the content area, or `nil` for the placeholder.
    @Published var selectedWorkflow: Workflow?
    /// The latest value from the controller's `onDeviceStateChanged` callback.
    @Published var deviceState: MedWandDeviceState = .notConnected
    /// Text for the status bar and the connecting screen.
    @Published var statusMessage = "Starting…"
    /// Text shown after connecting: the app and the device, read once per connect. `nil` when not connected.
    /// The main screen's placeholder shows ``DeviceInformation/text``.
    @Published var deviceInformation: DeviceInformation?
    /// `true` after a complete connect and initialize; `false` again after ``disconnect()`` or an unplug.
    @Published var isConnected = false
    /// A failure while connecting, shown in red on the connecting screen with a Retry button. Errors the device reports
    /// while connected go to ``deviceError`` instead.
    @Published var connectionError: String?
    /// An error the device reported while connected (a sensor that would not start, a failed transmit), shown in red in
    /// the main screen's status bar. It stays until the user's next action: any tap on the main screen, or selecting a
    /// workflow. See ``dismissDeviceError()``.
    @Published var deviceError: String?

    /// A firmware update the MedWand needs, which the user is asked to install. `nil` when there is none to offer.
    @Published var firmwareUpdateOffer: FirmwareUpdateOffer?
    /// `true` while a firmware update runs. The connecting screen shows its stage and progress in ``statusMessage``.
    @Published private(set) var isUpdatingFirmware = false
    /// The outcome of the last firmware update, shown until the user dismisses it with ``finishFirmwareUpdate()``.
    @Published var firmwareUpdateResult: String?
    /// The view model that replaces this one after a firmware update: a new controller on the same provider. The app's
    /// root view swaps it in, and it connects by itself.
    @Published private(set) var successor: AppViewModel?
    /// `true` for a ``successor``: it connects as soon as it is shown, without the BETA notice.
    let connectsWhenShown: Bool

    /// Which workflows the toolbar lets the user select. Set at the end of ``connectAndInitialize()``.
    @Published var toolbarEnabled: [Workflow: Bool] = [
        .thermometer: false, .pulseOximeter: false, .stethoscope: false,
        .camera: false, .ecg: false,
    ]

    // One view model per workflow. The thermometer and the pulse oximeter share `SimpleSensorViewModel` because
    // both are just "start, receive readings, stop".
    let thermometerViewModel: SimpleSensorViewModel
    let pulseOximeterViewModel: SimpleSensorViewModel
    let stethoscopeViewModel: StethoscopeViewModel
    let cameraViewModel: CameraViewModel
    let ecgViewModel: EcgViewModel

    /// The layer the SDK paints the live ECG waveform into.
    ///
    /// Created once and handed to the SDK in ``connectAndInitialize()`` through `configure(ecgLayer:)`.
    /// ``ECGWaveformView`` only attaches and detaches it as a sublayer; it never creates or destroys it, because
    /// the layer lives as long as the app, not as long as any one view.
    let ecgDisplayLayer: CALayer = {
        let layer = CALayer()
        layer.contentsGravity = .resize
        layer.actions = ["contents": NSNull()]
        return layer
    }()
    // One main-actor task per SDK callback; see `installCallbacks()`.
    private var callbackTasks: [Task<Void, Never>] = []

    // Set when the user exits or the app backgrounds, so the `.notConnected` that an intentional
    // `disconnect()` produces is not mistaken for the MedWand being unplugged. Never reset: that
    // path ends in `shutdown()`.
    private var isShuttingDown = false

    // Assigned in the init body, not as `lazy var` initializers: a `lazy
    // var`'s initializer expression on a `@MainActor` type that captures an
    // actor (non-MainActor) value in a closure trips a Swift 6 isolation
    // diagnostic ("default argument cannot be both main actor-isolated and
    // actor-isolated") — a quirk of how lazy-property initializers are
    // isolation-checked, not a real data race.
    private init(controller: MedWandController, provider: MWiPadOSSerialPortProvider, connectsWhenShown: Bool = false) {
        self.controller = controller
        self.provider = provider
        self.connectsWhenShown = connectsWhenShown
        self.startupNoticeAccepted = connectsWhenShown
        thermometerViewModel = SimpleSensorViewModel(
            start: { await controller.startThermometer() },
            stop: { await controller.stopSensor() }
        )
        pulseOximeterViewModel = SimpleSensorViewModel(
            start: { await controller.startPulseOximeter() },
            stop: { await controller.stopSensor() }
        )
        stethoscopeViewModel = StethoscopeViewModel(controller: controller)
        cameraViewModel = CameraViewModel(controller: controller)
        ecgViewModel = EcgViewModel(controller: controller)
    }

    /// Creates the serial port provider (an `async` step) and a controller that uses it, and returns the view model.
    static func create() async -> AppViewModel {
        let provider = await MWiPadOSSerialPortProvider()
        let controller = MedWandController(serialPortProvider: provider)
        return AppViewModel(controller: controller, provider: provider)
    }

    /// Connects to the MedWand and prepares it for use. Called after the BETA notice is accepted, and again by Retry.
    ///
    /// The steps are: install the callbacks, `construct` (which checks the license), `connect`, `initialize`, and
    /// `configure`. Each step is checked. If one fails, ``connectionError`` is set and the sequence stops, which
    /// leaves the Retry button on screen. `connect` and `initialize` throw `.licenseInvalid` if the license is not
    /// valid; every other failure shows only as a state the following check sees.
    func connectAndInitialize() async {
        installCallbacks()

        await controller.construct(license: mwSDKLicense, publicKey: mwSDKPublicKey)
        guard await controller.isLicenseValid else {
            connectionError = "MedWand license is not valid."
            return
        }

        statusMessage = "Connecting to MedWand…"
        do {
            try await controller.connect()
        } catch let error as MedWandDeviceError where error.code == .licenseInvalid {
            connectionError = "MedWand license is not valid."
            return
        } catch {
            connectionError = error.localizedDescription
            return
        }

        // A MedWand in bootloader mode (an interrupted update leaves it there): `connect()` reported
        // `.firmwareUpdateRequired` on `onDeviceError`, which sets `firmwareUpdateOffer`.
        if await controller.deviceState == .firmwareUpdateRequired {
            statusMessage = "The MedWand needs a firmware update."
            return
        }

        guard await controller.isConnected else {
            connectionError = "MedWand not found. Please connect your MedWand and try again."
            return
        }

        // After connecting, ask whether the firmware needs updating; at most once a day for each MedWand.
        // The SDK returns normally both when the firmware is current and when the server cannot be reached,
        // so a check counts only when the iPad had a network connection.
        let deviceId = await controller.deviceId
        if FirmwareCheckSchedule.isDue(for: deviceId) {
            statusMessage = "Checking the MedWand's firmware…"
            let isOnline = await NetworkStatus.isAvailable()
            do {
                try await controller.checkFirmwareVersion()
                if isOnline { FirmwareCheckSchedule.recordCheck(for: deviceId) }
            } catch let error as MedWandDeviceError {
                if case .firmwareUpdateRequired(let current, let required) = error.code {
                    firmwareUpdateOffer = FirmwareUpdateOffer(current: current, required: required, deviceId: deviceId)
                    statusMessage = "The MedWand needs a firmware update."
                    return
                }
            } catch {}
        }

        statusMessage = "Initializing MedWand…"
        do {
            try await controller.initialize()
        } catch let error as MedWandDeviceError where error.code == .licenseInvalid {
            connectionError = "MedWand license is not valid."
            return
        } catch {
            connectionError = error.localizedDescription
            return
        }

        guard await controller.isInitialized else {
            connectionError = "MedWand did not initialize."
            return
        }

        // Give the SDK the ECG display layer. It paints each composited ECG frame into the layer itself,
        // making its own main-actor hop, so the app needs no callback or Task for the waveform.
        await controller.configure(ecgLayer: ECGLayerHandle(layer: ecgDisplayLayer))
        await stethoscopeViewModel.installRecordingCallback()

        let information = await readDeviceInformation()
        let licenseInfo = await controller.licenseInfo
        logger.debug("License: \(licenseInfo)")
        deviceInformation = information

        isConnected = true
        let canUseCamera = await controller.canUseCamera
        let hasValidOtoscope = await controller.hasValidOtoscope
        toolbarEnabled = [
            .thermometer: true,
            .pulseOximeter: true,
            .stethoscope: await controller.hasValidStethoscope,
            .camera: canUseCamera && hasValidOtoscope,
            .ecg: await controller.hasValidEcg,
        ]
        statusMessage = information.summary
    }

    /// Reads the app and the device details once, in the order and with the names the Windows sample uses
    /// (`DeviceInformation()` and `GeneralStatus`). A value that is missing or blank reads "unknown".
    private func readDeviceInformation() async -> DeviceInformation {
        func shown(_ value: String?) -> String {
            let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? "unknown" : trimmed
        }
        func bundle(_ key: String) -> String { shown(Bundle.main.object(forInfoDictionaryKey: key) as? String) }

        let comPort = shown(await controller.comPort)
        let vendorId = shown(await controller.vendorId)
        let productId = shown(await controller.productId)
        let deviceId = shown(await controller.deviceId)
        let udi = shown(await controller.udi)
        let firmware = await controller.firmwareVersion?.description ?? "unknown"
        let generation = await controller.generation.displayName
        let isBootloaderMode = await controller.isBootloaderMode()
        let lastFirmwareCheck = FirmwareCheckSchedule.lastCheck(for: await controller.deviceId).map {
            $0.formatted(date: .abbreviated, time: .shortened)
        } ?? "never"

        let text = """
        Application Information:
        --------------------------------
        Product: \(bundle("CFBundleDisplayName"))
        Version: \(bundle("CFBundleShortVersionString"))
        Build: \(bundle("CFBundleVersion"))

        Device Information:
        --------------------------------
        ComPort: \(comPort)
        VendorId: \(vendorId)
        ProductId: \(productId)
        DeviceId: \(deviceId)
        UDI: \(udi)
        DeviceState: \(await controller.deviceState)
        IsConnected: \(await controller.isConnected)
        IsInitialized: \(await controller.isInitialized)
        IsBootloaderMode: \(isBootloaderMode)
        InstalledFirmware: \(firmware)
        LastFirmwareCheckDate: \(lastFirmwareCheck)
        Generation: \(generation)
        Camera: \(shown(await controller.cameraModel))
        """
        return DeviceInformation(
            text: text,
            summary: "Device: \(comPort)/\(vendorId)/\(productId) | \(udi) | \(generation) v\(firmware)"
        )
    }

    /// Ends the session: stops any active sensor, disconnects, and shuts the controller down.
    ///
    /// Used by the toolbar's Exit button and when the app moves to the background. The SDK's `shutdown()` clears
    /// its callbacks, and the UI returns to the connecting screen with the status "Disconnected".
    func disconnect() async {
        isShuttingDown = true
        selectedWorkflow = nil
        thermometerViewModel.deactivate()
        pulseOximeterViewModel.deactivate()
        stethoscopeViewModel.deactivate()
        cameraViewModel.deactivate()
        ecgViewModel.deactivate()

        await controller.stopSensor()
        await controller.disconnect()
        await controller.shutdown()

        isConnected = false
        deviceInformation = nil
        deviceError = nil
        toolbarEnabled = toolbarEnabled.mapValues { _ in false }
        statusMessage = "Disconnected"
    }

    /// The MedWand was unplugged while connected. The SDK has already stopped any active sensor and
    /// finished its reading stream; this resets the UI and shows the connecting screen, whose Retry
    /// button runs `connectAndInitialize()` again. Reconnection is manual: the SDK emits no event
    /// when the device comes back.
    private func handleDeviceLost() {
        deactivateCurrentWorkflow()
        thermometerViewModel.deactivate()
        pulseOximeterViewModel.deactivate()
        stethoscopeViewModel.deactivate()
        cameraViewModel.deactivate()
        ecgViewModel.deactivate()

        selectedWorkflow = nil
        isConnected = false
        deviceInformation = nil
        deviceError = nil
        toolbarEnabled = toolbarEnabled.mapValues { _ in false }
        statusMessage = "MedWand disconnected."
        connectionError = "MedWand disconnected. Plug it back in and tap Retry."
    }

    // MARK: - Firmware update

    /// The user declined the firmware update. The app stays disconnected; Retry connects and asks again.
    func declineFirmwareUpdate() {
        firmwareUpdateOffer = nil
        connectionError = "The MedWand needs a firmware update before it can be used. Tap Retry to be asked again."
    }

    /// The user accepted the firmware update: takes the offer and starts ``updateFirmware(_:)``.
    func acceptFirmwareUpdate() {
        guard let offer = firmwareUpdateOffer, !isUpdatingFirmware else { return }
        firmwareUpdateOffer = nil
        Task { await updateFirmware(offer) }
    }

    /// Installs the offered firmware: shuts the controller down (the updater needs the MedWand to itself), runs a
    /// `FirmwareController` while showing its stage and progress, and keeps the screen awake meanwhile. The outcome goes to
    /// ``firmwareUpdateResult``; ``finishFirmwareUpdate()`` then hands over to a new controller.
    private func updateFirmware(_ offer: FirmwareUpdateOffer) async {
        guard !isUpdatingFirmware else { return }
        connectionError = nil
        isUpdatingFirmware = true
        isShuttingDown = true
        statusMessage = "Firmware update starting…"
        UIApplication.shared.isIdleTimerDisabled = true
        defer { UIApplication.shared.isIdleTimerDisabled = false }

        await controller.shutdown()

        let updater = FirmwareController(serialPortProvider: provider)
        let (events, eventsOut) = AsyncStream.makeStream(of: FirmwareEvent.self)
        updater.firmwareStateChanged = { eventsOut.yield(.state($0)) }
        updater.firmwareProgressChanged = { eventsOut.yield(.progress($0)) }
        updater.firmwareError = { eventsOut.yield(.error($0.message)) }
        updater.deviceErrorReceived = { eventsOut.yield(.error($0.message)) }

        // As the Windows sample shows it: "<stage>(<percent>%)".
        let reader = Task { @MainActor in
            var stage = "Initializing"
            var failure: String?
            for await event in events {
                switch event {
                case .state(let state): stage = state.displayName
                case .progress(let percent): statusMessage = "Firmware update: \(stage) (\(percent)%). Do not disconnect your MedWand."
                case .error(let message): failure = message
                }
            }
            return failure
        }

        let installed = await updater.start()
        await updater.shutdown()
        eventsOut.finish()
        let failure = await reader.value

        if installed, let deviceId = offer.deviceId { FirmwareCheckSchedule.recordCheck(for: deviceId) }
        isUpdatingFirmware = false
        statusMessage = installed ? "Firmware updated." : "Firmware update failed."
        firmwareUpdateResult = installed
            ? "Version \(offer.required) is installed."
            : "The firmware update did not complete\(failure.map { ": \($0)" } ?? ".") Tap OK to connect and try again."
    }

    /// Hands over to a new view model with a new controller, which connects to the MedWand.
    func finishFirmwareUpdate() {
        firmwareUpdateResult = nil
        successor = AppViewModel(controller: MedWandController(serialPortProvider: provider), provider: provider,
                                 connectsWhenShown: true)
    }

    /// Clears the device error. Called on the user's next action, so a message about something that went wrong does not
    /// stay on screen after things work again.
    func dismissDeviceError() {
        deviceError = nil
    }

    /// Shows `workflow` (or the placeholder, for `nil`), deactivating the previous workflow first.
    func selectWorkflow(_ workflow: Workflow?) {
        dismissDeviceError()
        deactivateCurrentWorkflow()
        selectedWorkflow = workflow
        activateWorkflow(workflow)
    }

    // Starts the view model of the workflow being shown, if it has anything to start.
    private func activateWorkflow(_ workflow: Workflow?) {
        switch workflow {
        case .stethoscope: stethoscopeViewModel.activate()
        case .camera: break // CameraViewModel activates lazily on mode selection
        case .ecg: ecgViewModel.activate()
        case .thermometer, .pulseOximeter, nil: break
        }
    }

    // Stops the view model of the workflow being left.
    private func deactivateCurrentWorkflow() {
        switch selectedWorkflow {
        case .thermometer: thermometerViewModel.deactivate()
        case .pulseOximeter: pulseOximeterViewModel.deactivate()
        case .stethoscope: stethoscopeViewModel.deactivate()
        case .camera: cameraViewModel.deactivate()
        case .ecg: ecgViewModel.deactivate()
        case nil: break
        }
    }

    /// Assigns the SDK's callbacks, once for the controller's lifetime (Retry calls `connectAndInitialize()`
    /// again, which finds them already installed). This must happen before `construct`/`connect`: an event
    /// raised while a callback is `nil` is dropped, with no replay.
    ///
    /// The SDK calls each callback off the main actor, in order, one value at a time. Each callback only
    /// yields into a stream this class owns, and one main-actor task reads that stream — which keeps the
    /// order (a `Task { @MainActor in … }` per event would not) and puts the handling on the main actor.
    /// The streams are private to this class, so nothing else reads them.
    private func installCallbacks() {
        guard callbackTasks.isEmpty else { return }

        let (states, statesOut) = AsyncStream.makeStream(of: MedWandDeviceState.self)
        let (errors, errorsOut) = AsyncStream.makeStream(of: MedWandDeviceError.self)
        let (readingStates, readingStatesOut) = AsyncStream.makeStream(of: MedWandReadingState.self)
        let (readings, readingsOut) = AsyncStream.makeStream(of: MedWandReading.self)
        let (intensities, intensitiesOut) = AsyncStream.makeStream(of: Int.self)
        let (licenseStates, licenseStatesOut) = AsyncStream.makeStream(of: LicenseState.self)

        controller.onDeviceStateChanged = { statesOut.yield($0) }
        controller.onDeviceError = { errorsOut.yield($0) }
        controller.onReadingStateChanged = { readingStatesOut.yield($0) }
        controller.onReadingReceived = { readingsOut.yield($0) }
        controller.onLedIntensityChanged = { intensitiesOut.yield($0) }
        controller.onLicenseError = { licenseStatesOut.yield($0) }

        callbackTasks = [
            Task {
                for await state in states {
                    deviceState = state
                    // `isConnected` is only true after a full connect + initialize, so the
                    // `.notConnected` events emitted while connecting are ignored.
                    if state == .notConnected, isConnected, !isShuttingDown {
                        handleDeviceLost()
                    }
                }
            },
            Task {
                for await error in errors {
                    // `connect()` reports a MedWand in bootloader mode this way: offer the update instead of an error.
                    if case .firmwareUpdateRequired(let current, let required) = error.code {
                        // A MedWand in bootloader mode cannot say its id.
                        firmwareUpdateOffer = FirmwareUpdateOffer(current: current, required: required, deviceId: nil)
                        continue
                    }
                    // A MedWand that is unplugged while connected raises `.serialPortClosedError` as well as the `.notConnected`
                    // state. `handleDeviceLost()` shows its own message for that, and a late error here would replace it.
                    if error.code == .serialPortClosedError, !isConnected { continue }
                    // While connecting, the error belongs to the connecting screen. Once connected it is shown in the
                    // main screen's status bar until the user's next action.
                    let message = error.message.isEmpty ? "\(error.code)" : error.message
                    if isConnected { deviceError = message } else { connectionError = message }
                }
            },
            Task {
                // A sensor session ends without a reading: the user stopped it, the MedWand was unplugged,
                // or an error occurred. The simple-sensor view models return to Ready.
                for await state in readingStates where state == .stopped || state == .error {
                    thermometerViewModel.sessionEnded()
                    pulseOximeterViewModel.sessionEnded()
                }
            },
            Task {
                for await reading in readings {
                    route(reading)
                }
            },
            Task {
                for await intensity in intensities {
                    cameraViewModel.ledIntensity = intensity
                }
            },
            Task {
                for await licenseState in licenseStates {
                    logger.debug("LicenseError: \(licenseState)")
                }
            }
        ]
    }

    /// The SDK delivers every sensor's readings through `onReadingReceived`; `sensorType` says whose they are.
    /// ECG readings need no handling here: the SDK draws them into `ecgDisplayLayer` itself.
    private func route(_ reading: MedWandReading) {
        switch reading.sensorType {
        case "Thermometer": thermometerViewModel.receive(reading)
        case "PulseOximeter": pulseOximeterViewModel.receive(reading)
        default: break
        }
    }
}

extension LicenseState: @retroactive CustomStringConvertible {
    public var description: String {
        switch self {
        case .expired: "License is expired."
        case .expiring: "License is expiring."
        case .invalid: "License is invalid."
        case .invalidFeature: "Invalid license feature."
        @unknown default: "License state is not recognized."
        }
    }
}

/// The app and device details shown after connecting.
struct DeviceInformation {
    /// The multi-line block shown in the placeholder area.
    let text: String
    /// The one-line summary for the status bar: port, vendor and product, UDI, generation and firmware version.
    let summary: String
}

extension MedWandGeneration {
    /// "Generation 1", "Generation 2" or "unknown".
    var displayName: String {
        switch self {
        case .generation1: "Generation 1"
        case .generation2: "Generation 2"
        case .unknown, .notReady: "unknown"
        @unknown default: "unknown"
        }
    }
}

/// A firmware update the MedWand needs: the version it has (`0.0.0.0` in bootloader mode), the one to install, and the
/// MedWand's id (`nil` in bootloader mode), so a successful update counts as that MedWand's check.
struct FirmwareUpdateOffer: Equatable {
    let current: Version
    let required: Version
    let deviceId: String?

    /// What the sample asks before updating.
    var message: String {
        "Firmware update required from \(current) to \(required). Do not disconnect your MedWand."
    }
}

/// What the firmware updater reports, in the order it reports it.
private enum FirmwareEvent: Sendable {
    case state(UpdaterState)
    case progress(Int)
    case error(String)
}

/// When each MedWand's firmware was last checked, so the check runs at most once a day for each. The dates are kept by
/// device id: a check of one MedWand says nothing about another. (The Windows sample keeps one date for the app, as
/// "MedWandFirmwareCheckDate".) Your MedWand contract says how often to check.
enum FirmwareCheckSchedule {
    private static let key = "MedWandFirmwareCheckDates"
    private static let interval: TimeInterval = 24 * 60 * 60

    private static var dates: [String: Date] {
        get { UserDefaults.standard.dictionary(forKey: key) as? [String: Date] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }

    /// When the MedWand with `deviceId` was last checked, or `nil`. Always `nil` for an empty id.
    static func lastCheck(for deviceId: String) -> Date? {
        deviceId.isEmpty ? nil : dates[deviceId]
    }

    /// Whether the MedWand with `deviceId` is due a check: never checked, or not in the last day. Always due for an empty id.
    static func isDue(for deviceId: String) -> Bool {
        guard let last = lastCheck(for: deviceId) else { return true }
        return Date().timeIntervalSince(last) > interval
    }

    /// Records a completed check of the MedWand with `deviceId`. Does nothing for an empty id.
    static func recordCheck(for deviceId: String) {
        guard !deviceId.isEmpty else { return }
        dates[deviceId] = Date()
    }
}

/// Whether the iPad has a network connection now. It does not show that the firmware server answered; the SDK does not report that.
enum NetworkStatus {
    static func isAvailable() async -> Bool {
        await withCheckedContinuation { continuation in
            let monitor = NWPathMonitor()
            let resumed = OSAllocatedUnfairLock(initialState: false)
            monitor.pathUpdateHandler = { path in
                // The handler can run more than once before `cancel()` takes effect; resume only the first time.
                let isFirst = resumed.withLock { done in
                    defer { done = true }
                    return !done
                }
                guard isFirst else { return }
                monitor.cancel()
                continuation.resume(returning: path.status == .satisfied)
            }
            monitor.start(queue: DispatchQueue(label: "SampleSwiftUIApp.NetworkStatus"))
        }
    }
}

extension UpdaterState {
    /// The stage's name as the Windows sample shows it.
    var displayName: String {
        switch self {
        case .reconnecting: "Reconnecting"
        case .initializing: "Initializing"
        case .erasing: "Erasing"
        case .programming: "Programming"
        case .reading: "Reading"
        case .verifying: "Verifying"
        case .committing: "Committing"
        case .complete: "Complete"
        @unknown default: "Updating"
        }
    }
}
