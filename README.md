# MedWand SDK — External Distribution

This repository is what gets handed to a third-party organization integrating MedWand hardware support into their own iPadOS application.

## Requirements

| | |
|---|---|
| **Xcode and Swift** | **Xcode 27.0 or later.** This release was built with Xcode 27.2 (Swift 6.4.2) and tested with Xcode 27.0 and 27.2. See *Compiler compatibility* below. |
| **Deployment target** | iPadOS 18 or later. |
| **Run destination** | A physical iPad (arm64). The frameworks have no Simulator slice, so a Simulator destination fails with "no library for this platform was found". The SDK needs a real iPad and a MedWand in any case. |
| **Package product** | `MedWandSDK` must be added to your app target under **Frameworks, Libraries, and Embedded Content**. Adding the package to the project is not enough. |

### Compiler compatibility

`MedWandSDK` ships with a Swift module interface (a `.swiftinterface` text file) instead of a compiled Swift module, so your Xcode builds its own copy of the module and the compiler does not have to be the one that built the framework. Any Xcode from 27.0 on can import it. Xcode older than 27.0 has not been tested.

Releases before `3.0.2-1` shipped a compiled module only. They can be imported only by the exact compiler that built them; with a different Xcode you see *Unable to resolve Swift module dependency to a compatible module: 'MedWandSDK'*. Check your compiler with `xcrun swiftc --version`.

| Release | Version tag | Framework build | Built with | Tested with |
|---|---|---|---|---|
| 3.0.2 | `3.0.2-1` | 3.0.2 (1) | Xcode 27.2 (Swift 6.4.2) | Xcode 27.0 and 27.2 |
| Beta 3 | `0.0.0-3` | 0.0.0 (3) | Xcode 27.2 (Swift 6.4.2) | Xcode 27.2 only: needs that exact compiler (`swiftlang-6.4.2.1.9`) |

## Getting started

### 1. Add the package

Add this repository as a Swift Package dependency, by its URL (use the **Exact Version** rule with a tag from the table above, for example `3.0.2-1`) or as a local package from a folder you've copied it to, and add the `MedWandSDK` product to your app target. Nothing else needs adding: the package has no external dependencies, and your target needs no special build settings.

### 2. `import MedWandSDK`

That's it for the SDK side.

### 3. Set up `CDCDriver-Template`

The DriverKit system extension ships as source, not a compiled binary — you rebuild, re-sign, and embed it yourself under your own Apple Developer team and bundle identifier. Follow `CDCDriver-Template/MEDWAND-TEMPLATE-README.md` for the exact checklist. The bundle identifier and team are set by two lines in `Configuration/Driver.xcconfig`.

### 4. Request DriverKit entitlements from Apple, under your own team

`com.apple.developer.driverkit` and the USB transport vendor-ID capability need Apple approval on your own Apple Developer account — this has been reported to take 3+ weeks, so start it well before you need to ship. Detailed in `CDCDriver-Template/MEDWAND-TEMPLATE-README.md`.

### 5. Look at `SampleSwiftUIApp/` for a complete, working example

It links `MedWandSDK` and embeds a `CDCDriver` reconfigured exactly as described above — a real app doing everything this README describes, not just a snippet. You supply the driver: see the note under *Contents* about creating `CDCDriver/` from the template.

## Contents

- `Package.swift` + `Sources/MedWandSDKGlue/` + `Frameworks/MedWandSDK.xcframework` — the compiled MedWandSDK distribution: one framework with a Swift module interface, re-exported through a small glue target.
- `CDCDriver-Template/` — a reconfigurable template of the DriverKit system extension project. See its own `MEDWAND-TEMPLATE-README.md` for the exact reconfiguration checklist. It ships as source rather than a compiled `.dext` because Apple's system-extension code-signing model requires the extension's bundle identifier to be nested under, and signed by the same team as, the app that embeds it.
- `SampleSwiftUIApp/` — a worked example: a sample iPadOS app that links `MedWandSDK` and embeds a driver reconfigured from `CDCDriver-Template`, the way a real integration does. **The driver itself is not included.** The app's project references `../CDCDriver/CDCDriver.xcodeproj`, so before opening it, create `CDCDriver/` at the root of this repository from `CDCDriver-Template/` (copy `CDCDriver-Template/CDCDriver` to `CDCDriver`; it uses this repository's `Configuration/` folder next to it. Then edit the two lines in `Configuration/Driver.xcconfig`: set `DEVELOPMENT_TEAM` to your own team, and leave `APP_BUNDLE_IDENTIFIER` set to the Sample app's `com.medwand.SampleSwiftUIApp` (the driver's identifier becomes `com.medwand.SampleSwiftUIApp.CDCDriver`, nested under the app's), or change it and the Sample app's bundle identifier to your own). Until then the app's driver reference is unresolved, and Xcode builds the app anyway, without a driver extension, so the app cannot reach the MedWand. The app also needs `SampleSwiftUIApp/SampleSwiftUIApp/License.swift`, which is not published: copy `License.swift.example` to `License.swift` and put in your own MedWand-issued license and its public key (the file is gitignored; never commit it). The app's development team is left empty too: choose your own in Signing & Capabilities for the app target.
