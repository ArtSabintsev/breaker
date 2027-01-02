fastlane documentation
----

# Installation

Make sure you have the latest version of the Xcode command line tools installed:

```sh
xcode-select --install
```

For _fastlane_ installation instructions, see [Installing _fastlane_](https://docs.fastlane.tools/#installing-fastlane)

# Available Actions

## iOS

### ios screenshots

```sh
[bundle exec] fastlane ios screenshots
```

Capture Breaker screenshots with fake demo data on iPhone 6.9" and iPad 13" simulators and frame for App Store Connect

### ios upload_metadata

```sh
[bundle exec] fastlane ios upload_metadata
```

Upload metadata and screenshots for v1.0.0 to App Store Connect WITHOUT submitting for review

### ios upload_build

```sh
[bundle exec] fastlane ios upload_build
```

Archive and upload iOS Release build to TestFlight (never resets build number)

### ios prepare_v1

```sh
[bundle exec] fastlane ios prepare_v1
```

Capture screenshots, upload v1.0.0 build, metadata, and screenshots — without submitting for review

----

This README.md is auto-generated and will be re-generated every time [_fastlane_](https://fastlane.tools) is run.

More information about _fastlane_ can be found on [fastlane.tools](https://fastlane.tools).

The documentation of _fastlane_ can be found on [docs.fastlane.tools](https://docs.fastlane.tools).
