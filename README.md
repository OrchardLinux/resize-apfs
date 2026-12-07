# Resize APFS

Shrink your iPhone or iPad's storage to make room for Linux, and grow it back.

**Back up your device first.**

<p>
  <img src="docs/screenshots/01-storage-overview.png" alt="Storage overview" width="30%">
  <img src="docs/screenshots/02-adjust-size.png" alt="Adjust size" width="30%">
  <img src="docs/screenshots/03-shrinking-apfs.png" alt="Shrinking APFS in steps" width="30%">
</p>

## Use

Already jailbroken? Install Resize APFS from your package manager instead: no computer
needed ([below](#already-jailbroken)). Otherwise you need a Mac or a Linux PC (Python 3.9+)
and a USB cable. Download the [latest release](https://github.com/OrchardLinux/resize-apfs/releases),
unzip it and open Terminal in the `ResizeAPFS-v…` folder. Then pick the method for your device:

| Method | Devices | iOS/iPadOS |
| --- | --- | --- |
| **DFU** (palera1n) | A8 to A11 | 15 or later |
| **DFU** (checkra1n) | A7 to A11 | 12 to 14 |
| **Dopamine**, no DFU | A8 to A13 | 15.0 to 18.7.1, 26.0 to 26.0.1 |
| | A14 and later | 15.0 to 17.3.1 |
| **Amethyst**, no DFU | every device | 12.0 to 13.7 |
| **Package manager**, jailbroken already | every device | 12 or later |

### Via DFU (checkra1n / palera1n)

1. Run `./resize-apfs boot` and answer which iOS version the device runs.
2. Put the device in DFU mode when asked.
3. Unlock the device after iOS starts. Resize APFS opens by itself.
4. On iOS 12 to 14: when you are done, type `done` in the terminal to remove the app.

If the boot fails, enter DFU and run it again; it often takes a few tries. Stuck at
the Apple logo: unplug the cable briefly. Close browsers that use WebUSB first.

### Via Dopamine

1. Connect the device, unlock it and trust the computer.
2. Run `./resize-apfs boot --dopamine`.
3. Sign in with your Apple ID when asked; it goes only to Apple. On a Mac signed in
   to Xcode, that account is used. Resize APFS is installed on the device.
4. Turn on Developer Mode: **Settings > Privacy & Security > Developer Mode**. It
   appears only now. The device restarts; confirm **Turn On**.
5. Trust your Apple ID on the device: **Settings > General > VPN & Device Management**,
   then press Enter in the terminal.
6. Open Resize APFS and tap **Continue**. The screen restarts; unlock the device when
   it comes back, and Resize APFS opens again and shows your storage. If it does not
   open again by itself, open it within 20 seconds.

The device needs an internet connection for step 6. After a restart of the device,
just open Resize APFS again. A free Apple ID signs the app for 7 days; run step 2
again when it stops opening.

Storage access comes from [Dopamine](https://github.com/opa334/Dopamine), which the
app carries inside.

### Via Amethyst

For iOS 12.0 to 13.7, the iPhone 5s, iPad Air and iPad mini 2 and 3 included.

1. Connect the device, unlock it and trust the computer.
2. Run `./resize-apfs boot --amethyst`.
3. Sign in with your Apple ID when asked; it goes only to Apple. Resize APFS is
   installed on the device.
4. Trust your Apple ID on the device: **Settings > General > Profiles & Device
   Management**.
5. Open Resize APFS and tap **Continue**. The first time, the device restarts once:
   open Resize APFS again when it is back and tap **Continue** again. Then the screen
   restarts; unlock the device when it comes back, and Resize APFS opens again and
   shows your storage.

Before a shrink, Resize APFS offers to remove the `orig-fs` snapshot made in step 5:
iOS can't shrink while it is there. A free Apple ID signs the app for 7 days; run step
2 again when it stops opening.

Storage access comes from [Amethyst](https://github.com/staturnzz/amethyst), which the
app carries inside. Amethyst doesn't run on a device that has another jailbreak
installed (unc0ver, Chimera, checkra1n with Cydia): install Resize APFS from that
jailbreak's package manager instead.

### Already jailbroken

For a device that has a jailbreak with a package manager (Cydia, Sileo or Zebra):
Resize APFS uses that jailbreak's own access. No second jailbreak, and nothing of
yours is removed.

1. In your package manager, add the source
   `https://github.com/OrchardLinux/packages/releases/download/repo-ios/`.
2. Install **Resize APFS**. It appears on the Home Screen.
3. Open Resize APFS. It shows your storage.

On iOS 12 to 14 the package installs into the system (`iphoneos-arm`, for unc0ver,
Chimera, Odyssey and checkra1n); on iOS 15 and later under `/var/jb` (`iphoneos-arm64`,
for Dopamine and palera1n). Each release also has both `.deb` files to install by hand,
with Filza or Sileo. After a restart, re-run your jailbreak as usual and open Resize
APFS again.

### In the app

Choose **Adjust size**, enter the new size, confirm, and wait for **Completed and
verified**. Large shrinks run in steps; you can close the app, but don't restart the
device until it is done.

## Tested devices

| Device | iOS/iPadOS | Method |
| --- | --- | --- |
| iPhone XR | 18.3.2 | Dopamine |
| iPad (6th generation) | 17.7.11 | Dopamine |
| iPhone 8 Plus | 16.7.16 | Dopamine |
| iPhone X (d221) | 16.7 | DFU (palera1n), Linux host |
| iPad (6th generation) | 17.7.11 | DFU (palera1n) |
| iPad mini 4 (J96) | 15.8.3 | DFU (palera1n), Linux host |
| iPad Air (J71) | 12.5.3 | DFU (checkra1n) |
| iPod touch 6 (N102) | 12.4 | DFU (checkra1n) |

## Development

Open `ResizeAPFS.xcodeproj`, or run `./scripts/run-simulator.sh`. Host tests:
`swift test -j 2`. Build a release ZIP with `./scripts/build-device.sh`,
`./scripts/build-device-ios12.sh` and `./scripts/package-release.sh preview`.
Details: [Device/README.md](Device/README.md).

Pull requests are checked with the host tests (`Check` workflow). To release, raise
the version in `VERSION` in a pull request. When it is merged, the `Publish` workflow
builds that commit, tags it `vX.Y.Z` and publishes the release with all assets, as
the latest, in about 15 minutes. A push to `main` whose version is already tagged
releases nothing. A hand-pushed `v*` tag still builds and publishes as before.

## License

[MIT](LICENSE). See [third-party notices](THIRD_PARTY_NOTICES.md).
Built on prior work from [Hoolock Linux](https://github.com/HoolockLinux/docs)
and [palera1n](https://github.com/palera1n), including jbinit.
