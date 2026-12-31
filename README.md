# Pablo Mixer

**Individual volume controls for macOS apps.** A native SwiftUI mixer for lowering or muting an application without changing the Mac’s overall volume.

## What it does

- Lists open apps and indicates which currently have audio output.
- Provides attenuation from 0 to 100%, plus mute, for individual apps represented by Core Audio process objects.
- Restores normal audio when you reset the control, choose 100%, or quit.
- Keeps its controls available in the menu bar even after closing the window.

## Requirements

Apple Silicon Mac, macOS 26 or later, Xcode 26 or later with command-line tools, and Python 3 for the build script. The application uses native Core Audio process taps; individual control of protected, exclusive or unusual audio paths is not guaranteed. The current UI is in Spanish.

## Quick start

1. Download the release ZIP, unzip, and move Pablo Mixer.app to Applications.
2. Open it; start playing sound in an app. Expand **Guía rápida / Quick start** for guidance.
3. Lower that app’s slider or mute it. On first use, macOS may ask for permission to capture system audio. Grant it if you want to use the feature. You can manage this in System Settings > Privacy & Security.
4. Choose **Restablecer todo** to restore normal audio, or **Salir de Pablo Mixer** to quit from the menu bar.

Do not run Pablo Sound at the same time. If the output device or process objects change, the mixer may restore the original route instead of continuing to intercept audio. Actual audio quality, protected content and physical hardware compatibility require testing with your setup.

## Build and verification

Run `./build.sh` from the repository directory. It compiles the editable Icon Composer artwork and Swift source, signs the app ad hoc, verifies the signature, runs PCM and read-only inventory tests, and produces a ZIP in `build/`. No installation, app launch, or audio capture occurs during the build.

The ZIP is an Apple Silicon test build, **ad-hoc signed, not Developer ID signed or notarized**. macOS may block it; inspect the source and build locally if desired. No Gatekeeper changes are required or recommended. Tests validate software behavior, not physical audio playback.

## Privacy

Processing happens locally. No account, external service, audio files, or network access are required. The mixer enumerates running apps and audio streams to display controls; it does not save PCM or upload recordings. macOS manages capture authorization. The included icon consists of original vector fader shapes; it uses no external asset package.

## Español

Mezclador por aplicación para macOS (Apple Silicon). Abre una aplicación, reproduce audio y usa el control de volumen de Pablo Mixer. La guía rápida explica el permiso de audio, el botón de restablecer y el menú. El programa es una versión experimental, sin notarizar.

## Status

Public preview 0.2.2. No license grant is included in this repository. Apple SDK frameworks are linked but not redistributed.
