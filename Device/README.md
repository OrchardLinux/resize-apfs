# Device backend and overlay

## Status

See the tested devices in the [README](../README.md#requirements). The iOS 12-14
route, erasing Linux partitions and removing the `orig-fs` snapshot have not run on
a device yet.

## Build and prepare

Developers need Xcode and `ldid`:

```sh
./scripts/build-device.sh
./scripts/package-release.sh preview
```

Release users run `./resize-apfs prepare` or `./resize-apfs boot` from the extracted
ZIP. The launcher downloads the pinned palera1n into Orchard's shared cache (or uses
the one `PALERA1N` names) and checks its version, overlay capability and embedded
filesystem layout. `upstream.lock.json` records
the original reference build, not a runtime whitelist.

The launcher extracts that binpack locally and replaces the stock loader app with
Resize APFS. The original boot hooks and daemon remain. The release ZIP contains
our payload, launcher, Linux host tools and their corresponding source.

The loader bundle retains the stock `palera1nLoader.app` path for boot compatibility;
its bundle identifier is `org.orchardlinux.resize-apfs`. Overlay SSH, telnet and debug
shell listeners are disabled. Existing jailbreak services outside this overlay
are not removed or reconfigured.

Preparation modifies only generated image files. It does not contact a device.
Storage writes require a review and confirmation in the app; booting does not
change storage.

## Host image preparation

macOS uses the system image tools. Linux uses the bundled GPL-3.0 `dmg` and
`hfsplus` utilities; their complete source and build script accompany the ZIP.
No filesystem mounts or root privileges are needed to prepare images on Linux.
The backend validates UDIF geometry/CRCs, filesystem metadata, unique outer/inner
IDs, root ownership, executable modes, symlinks and every app resource's readback.

Linux-generated overlays have been hardware-tested through macOS palera1n.
Native Linux-host USB/DFU handling remains untested.

## Privileges and operation lifetime

The app runs as mobile. A separate root launchd helper serves protected local IPC
at `/var/run/resize-apfs/helper.sock`, with peer credentials, executable-path
validation and a rotating capability token. There is no TCP or arbitrary-shell
endpoint. This is not a security boundary against root or injection into the
trusted app on an already-compromised device.

Authorization, worker PID, operation state and original GPT snapshots are saved
under `/var/root/Library/ResizeAPFS/`. GPT snapshots are not user-data backups.
These files have no data protection (class D): the helper starts at boot and must read
them before anyone unlocks the device; they hold partition geometry and step state, no
user data, in a root-only folder. The helper still waits for the first unlock since boot
(MobileKeyBag `MKBDeviceUnlockedSinceBoot`) before it starts serving, because files from
earlier versions, its token and the app need it; it then moves older files to class D.
A completed and verified operation is history: it is reported once, while the layout is
still the one it produced, and never as an error after the layout changed later.
A gated child process executes resizing independently of the UI. Reopening the
app queries the existing operation; it does not repeat a start request. A helper
restart with an interrupted operation records an unknown outcome, not a retry.

Heartbeats observe the actual child and reuse an authenticated socket connection.
Blocking metadata reads run outside Swift's cooperative executor. Confirmation
older than 15 seconds displays **Status unavailable**, never fabricated activity
or an automatic retry. Device-wide freezes can still interrupt communication.

## Storage handling

Inspection validates both GPT copies and checksummed APFS metadata. The helper
works on one APFS physical store on disk0: the partition whose container holds
the running system, found from where the system and data volumes are mounted
(statfs of `/` and `/private/var`, `/dev/disk0s1s1` names partition `disk0s1`),
never by size or name. Every other APFS partition is left untouched: tvOS 14 and
later keep Apple's recovery system in a second, small APFS partition
(`RecoveryOSContainer`) at the end of an Apple TV HD's disk. A disk with several
APFS partitions none or more than one of which holds the running system is
refused. Partitions approved for erasing (`replacing`) can only be the Linux
partitions right after the system's container, up to the first partition of any
other kind; anything else listed there is refused, and anything else after APFS
stays and limits how far APFS and a new Linux partition can grow. Unknown layouts
are refused rather than repaired.

The helper resolves `APFSContainerGetMinimalSize` and `APFSContainerResize` from
Apple's APFS framework already installed on the device. The private API ABI is
not a compatibility guarantee; unavailable or implausible sizing limits are
refused.

Shrinking changes APFS before GPT; growing expands GPT before APFS. The fenced
GPT writer updates backup then primary metadata, flushes and reads back, and
preserves the MBR and unrelated entries. Completion requires the requested APFS
size and GPT layout to match readback.

Growth also checks kernel-visible partition capacity. After the expanded GPT is
written and verified, the helper asks the kernel to read the partition table again
(`IOServiceRequestProbe` on disk0's partition scheme, else its media) and waits up to
10 seconds for the APFS partition device to report the new size. Each attempt (probe
results, size before and after) goes to the helper log and to `reprobe.log` in the
journal folder. If iOS still retains the old boundary, the operation can stop after
expanding GPT and explain that another boot may be needed. It never forces an unmount
or reboot.

Linux partition creation changes GPT only. It does not format, wipe, mount or
install Linux. Previously used space can still contain old bytes.

## Testing and signing

Host tests use disposable regular-file disks; host physical disks and the APFS
mutation API are refused. Simulator builds use synthetic storage. Neither proves
real-device APFS behavior or data integrity.

Binaries are ad-hoc signed. Release packaging checks signatures, file hashes and
package contents.
Generated overlays are audited read-only for root ownership, payload hashes,
configuration and disabled network listeners.

## iOS 12-14 (checkra1n route)

`scripts/checkra1n_route.py` copies `out/device-ios12/ResizeAPFS.app` and
`out/device-ios12/resize-helper` to `/private/var/ResizeAPFS` (root-owned, mode 755)
over checkra1n's SSH server, for one session only. On the device it uses only
`sh`, `mkdir`, `cat`, `chmod`, `rm` and `kill`.

Nothing is copied to the system partition. A stock checkra1n boot mounts / from iOS's
update snapshot (`com.apple.os.update-` and the boot manifest hash; `mount -uw /` fails
with EBUSY), and that snapshot keeps APFS from shrinking past what the system used when
it was taken. The session never asks for checkra1n's "Install Cydia". Instead the app
offers "Rename and restart": the helper renames that snapshot to `orig-fs`, as Install
Cydia does (`fs_snapshot_rename` on `/`, which checkra1n's kernel patches allow for the
mounted snapshot), only when `statfs("/")` shows / mounted from it and the boot data
names the same snapshot. It then takes the app off the Home Screen and restarts the
device. Without a snapshot of that name iOS boots the live system volume, and the next
session offers to remove `orig-fs`. If the rename fails, nothing changes and the device
does not restart. The app is
registered as an unsandboxed system app from the data partition, as checkra1n 0.12.4
registers its own loader on every boot: its post-mount hook runs
`/binpack/usr/bin/uicache --path /var/binpack/Applications/loader.app/`, with the loader
image mounted at `/var/binpack`. checkra1n's kernel patches let ad-hoc signed binaries run
from any path. Earlier releases used `/Applications/ResizeAPFS.app` and
`/var/root/ResizeAPFS/session` (only on a writable system partition); the route removes
leftovers from there too. The iOS 12-14 helper must accept:

- `--register-app PATH` / `--unregister-app PATH`: add the app to, or remove it from, the
  home screen (what `uicache` does), exit 0 on success. PATH must be an app bundle directly
  in `/private/var/ResizeAPFS`. Unregistering quits a running app
  first: FrontBoard terminates it (`FBSSystemService`, entitlement
  `com.apple.multitasking.termination`), as the app switcher does, and the app is removed
  only once its process is gone and FrontBoard no longer reports one for it. Each wait has a
  10-second deadline; an app FrontBoard did not end is killed and waited for once more, and an
  app still running after that is not removed (exit 1). An app removed while it runs leaves a
  black screen the Home button does not leave.
- `--session --allow-writes --ui-path PATH`: serve the app in the foreground as on the
  palera1n route, trusting the app executable at PATH instead of the overlay's.
- `--operation-active`: exit 0 while a resize it started is still running, else 1.
- `--reprobe diskNsM` (testing only, not used by the route): ask the kernel to read the disk's
  GPT again and print the partition's size before and after; also appended to `reprobe.log`.
  Writes nothing to the disk.

`scripts/build-device-ios12.sh` builds both for iOS 12.0 and later (not yet part of a release).
iOS 12.0 and 12.1 have no Swift runtime, so the app bundles Apple's back-deployment runtime in
`ResizeAPFS.app/Frameworks`; both binaries search `/usr/lib/swift` first, so iOS 12.2 and later
use the system's. The helper's second search path is `/private/var/ResizeAPFS/ResizeAPFS.app/Frameworks`:
on iOS 12.0-12.1 every helper command needs the app installed, which the route guarantees by
copying the app before the first helper command and removing it after the last.

## Jailbroken already

A device that has a jailbreak with a package manager (Cydia, Sileo, Zebra, or Filza for a
single file) gets Resize APFS as a package, with that jailbreak's own root: no other
jailbreak is put on it and nothing of the one there is removed. Every release has two,
built by `scripts/jailbreak_package.py` from the device payloads:

- `resize-apfs_<version>_iphoneos-arm.deb`: jailbreaks that install into the system itself
  (iOS 12 to 14: unc0ver, Chimera, Odyssey, checkra1n with Cydia), from `out/device-ios12`.
- `resize-apfs_<version>_iphoneos-arm64.deb`: rootless jailbreaks under `/var/jb` (iOS 15
  and later: Dopamine, palera1n), from `out/device`.

Each installs `Applications/ResizeAPFS.app`, `usr/libexec/resize-apfs/resize-helper` and
the launch daemon `Library/LaunchDaemons/org.orchardlinux.resize-apfs.package.plist` (under
`/var/jb` for the rootless one). The daemon runs the helper as root with
`--installed-app <the app's executable> --allow-writes`: it serves that app, by its path,
over `/var/run/resize-apfs` as for the palera1n route, and never opens it; the user does.
On a boot through DFU that brings Resize APFS's own overlay, it stays idle. The package's
`postinst` adds the app to the Home Screen (`uicache`) and loads the daemon; `prerm`
unloads it and takes the app off again. The helper logs to `/var/log/resize-apfs-helper.log`.

The app has the identifier of the app installed with an Apple ID; a device has one or the
other.

## Without DFU

One app, installed with the user's Apple ID: the official [Dopamine](https://github.com/opa334/Dopamine)
release with Resize APFS in it. On the device it shows only Resize APFS.

### What is pinned, and what we add

`scripts/tools.py` pins `Dopamine.ipa` (3.0.13) by URL, size and SHA-256; the launcher downloads
it into Orchard's cache. Nothing of Dopamine is rebuilt, patched in its code or removed.
`scripts/embed.py` changes three things on the user's computer, before signing:

- the executable loads one more library, `Frameworks/ResizeAccess.dylib` (a load command added
  in the unused space after the existing ones);
- `Info.plist` loses Dopamine's scene configuration, so its app delegate makes no window, and
  takes the name, icon, launch screen and fonts of Resize APFS;
- the Resize APFS resources and `resize-helper.payload` are added to the bundle.

`ResizeAccess.dylib` (`scripts/build-device.sh`, in `out/device/access`) is the app's own
interface, the same sources as `ResizeAPFS.app` without `AppDelegate.swift`, plus the `Access`
folder: `AccessBridge.m` and `StorageAccess.swift`. The Orchard installer (tools repository)
is the same kind of app and compiles that folder and `scripts/embed.py` from a checkout of
this repository; what differs between the two apps is `StorageAccess.Configuration`
(`App/EmbeddedApp.swift` here). Both carry the same identifier for iOS, so installing one
replaces the other on a device, and each removes the other's launch daemon. All it uses of Dopamine is in `Access/DopamineInterface.h`: three
classes, eight methods and one setting, looked up by name at run time. `embed.py` refuses a
Dopamine release whose executable lacks one of those names, and a test keeps its list and the
header the same.

Dopamine's own files all stay, its image catalog too (its code draws from it); the app icon
comes from loose files. Dopamine's app delegate answers for scenes, so iOS gives the app a
scene even without a scene configuration; the Resize APFS window joins that scene.

**Moving to a newer Dopamine:** [docs/updating-dopamine.md](../docs/updating-dopamine.md) has
the steps, what we depend on and what to do when something changed.

### Amethyst (iOS 12 and 13)

On iOS 12.0 to 13.7 the app is the official [Amethyst](https://github.com/staturnzz/amethyst)
release (1.1, pinned in `scripts/tools.py` like Dopamine) with Resize APFS in it, installed the
same way (`scripts/amethyst_route.py`; xtool always signs, as Xcode builds nothing for iOS 12
and 13). The differences:

- **The executable is built from source.** The released one is stripped, so the functions the
  bridge calls have no names. `scripts/build-amethyst.sh` compiles Amethyst's source at the
  pinned commit (`AMETHYST_SOURCE`), unchanged, with clang for iOS 12.0 (current Xcode refuses
  the project's deployment target), and checks the names are exported. It goes into
  `out/device-ios12/access/host/Amethyst`; `embed.py` puts it in place of the official one and
  refuses a stripped executable. Every other file is the official release's.
- **The interface** is `Access/AmethystInterface.h` and `Access/AmethystBridge.m`: five
  functions and two objects, looked up by name; `embed.py` and a test keep the names the same.
  Amethyst's app delegate always makes its window; the bridge hides it and Resize APFS's window
  takes its place. Amethyst's first-run question (install Sileo and Zebra) is answered no and
  closed by the bridge.
- **The helper goes in before the screen restart.** Amethyst's run ends with a userspace
  reboot itself; right before it, it posts `fade` on its own thread with root, and the bridge
  installs the helper then. Amethyst is rootful: the helper and its launch daemon go to
  `/usr/libexec` and `/Library/LaunchDaemons` (`StorageAccess.Configuration.rooted(at:)`,
  asked from the bridge's `jailbreakRoot`), and the SSH server for developers is not offered.
- **The first run restarts the device.** While iOS runs from its system snapshot, Amethyst
  renames it to orig-fs and needs a full restart (`JB_ERROR_REMOUNT_REBOOT`); the bridge
  restarts the device as Amethyst's screen would. The page says so beforehand
  (`needsDeviceRestart`: `/` mounted from a snapshot), the attempt is noted as `rebooting`, and
  opened again the app starts from its first page. Afterwards iOS runs from the live volume,
  so the app's existing "Remove snapshot" frees orig-fs before a shrink (Amethyst's own
  restore-rootfs needs orig-fs and stops working then).
- **The Swift runtime comes along.** Amethyst's executable brings none, so the payload carries
  the app's back-deployment runtime in `Resources/Frameworks`, which lands in the app's
  `Frameworks` next to the library. iOS 12.0 and 12.1 load it from there; 12.2 and later take
  their own from `/usr/lib/swift`, searched first.

Moving to a newer Amethyst: [docs/updating-amethyst.md](../docs/updating-amethyst.md).

### On the device

`Access/StorageAccess.swift` runs when the app opens:

1. Access is there (`isJailbroken`): go on to 3.
2. Otherwise the app shows **Storage access**: what will happen, and **Continue**. Nothing is
   triggered before that. Then the same page stays up with a spinner while Dopamine's
   `DOJailbreaker` runs (`runWithError:…`, then `finalize`, which restarts the screen). No
   package manager is installed: that is a choice of Dopamine's interface, which never runs. No
   terminal password is asked for (`NO_PASSWORD_PROMPT`, for the setup script of the files
   Dopamine unpacks on a first run), and those files hold no SSH server. They do give the
   user `mobile`, who may `sudo`, the well-known password `alpine`: the helper replaces that
   default by a random one when it starts (`TerminalPassword`), and leaves a password the user
   chose alone. Dopamine's logo for
   the screen restart is switched off (`bootlogoEnabled`).

   Some devices (an iPad (6th generation) on iPadOS 17.7 for one) first need their screen
   restarted once (Dopamine's "contiguous mapping workaround"). Nothing can open the app again
   after that restart, and Dopamine holds what the restart was for only about 20 seconds: the
   page's notice says to reopen the app within 20 seconds. The app leaves a note before that
   restart (`restarted` and the time); opened again within two minutes, it goes on by itself
   with the spinner page.

   An attempt that fails, that the device did not survive, or whose first screen restart was
   not used in time is remembered: the next launch shows **Couldn't get storage access**, the
   same notice and **Try again** instead of trying again by itself.
3. As root and outside the sandbox (`runAsRoot:` and `runUnsandboxed:`), the app puts the helper
   at `/var/jb/usr/libexec/resize-helper` and its launch daemon at
   `/var/jb/Library/LaunchDaemons/org.orchardlinux.resize-apfs.installed-helper.plist`, unless both are there
   unchanged. The helper must be inside the jailbreak root: launchd may not start programs
   from the data partition on iOS 15 and later. Right after obtaining access this happens
   before the screen restart, which then starts the daemon (Dopamine loads that folder's
   daemons with every screen restart).
4. The helper keeps opening the app until the app has connected: a device on its lock screen
   starts the app's process without showing it. Where access is there but no helper is serving
   (access from before the helper was in place), the app restarts the screen once to start it.
5. The app reads the helper's token and connects to its socket as root, then uses the open
   connection as usual. The helper runs with `--ipc-dir /private/var/ResizeAPFS/run --embedded
   IDENTIFIER PROCESS`: it accepts only root callers and opens the app by its bundle identifier.
   Not `/var/run`: the helper starts early in the screen restart, before iOS has set that up.

Rules the app keeps, each learned on an iPhone XR with iOS 18.3.2:

- **Privileged blocks run one at a time** and only read and write files or open the socket.
  Root is a state of the whole process; a second thread entering or leaving it ends it under
  the first. The app starts no program.
- **Nothing is kept in UserDefaults.** Obtaining access moves the process's home folder to
  root's. The last attempt (`attempt`) and a step log (`access.log`) are files in the app's
  `Library/Application Support/ResizeAPFS`, whose path is taken at launch. The log is the way
  to see what happened on a device: `xcrun devicectl device copy from --domain-type
  appDataContainer --domain-identifier IDENTIFIER --source "Library/Application Support/ResizeAPFS"`.

The helper travels in the bundle with `RESIZE-APFS-HELPER\n` in front of it: signing the app
with an Apple ID re-signs every program in it, which would cost the helper its entitlements.

### Signing and installing

The launcher signs and installs first, then asks the user to turn on Developer Mode, which iOS
lists only once a developer-signed app is installed. On a Mac whose Xcode is signed in,
`scripts/xcode_signing.py` signs the app with that account: Xcode builds a one-file stub app
with automatic signing for the connected device (registering it and making the profile), the
stub's profile, entitlements and certificate sign the app as `org.orchardlinux.resize-apfs.<team>`, and
`devicectl` installs it. Otherwise `scripts/sideload.py` signs and installs it with the pinned
xtool (2.0.0-beta.2; AppImage on Linux, notarized app on macOS, run with `XTL_CLI=1`):
`xtool auth login` once, in the user's terminal, then `xtool install --usb --udid`, which
registers the device, makes the App ID (`XTL-<account>.com.opa334.Dopamine`, the same on every
signing) and profile, signs and installs. Both identifiers are the ones earlier releases
signed the plain Dopamine with, so the app replaces that one in place. The expiry is kept in
Orchard's cache; a still-valid copy of the same app is not signed again (on a Mac, devicectl
also confirms it is still installed). Signing happens only on the user's computer with their
account; releases never contain anything team-signed.

### SSH for development

For developers who want a root shell on their own test device. Off unless asked for:

    ./resize-apfs boot --dopamine --ssh

`--ssh` adds to the app OpenSSH's `sshd` and `ssh-keygen` from Procursus's rootless packages
(pinned in `scripts/tools.py`; every library they load is already in the files Dopamine
unpacks) and your public key, the first of `~/.ssh/id_ed25519.pub`, `id_ecdsa.pub` and
`id_rsa.pub`. Without one the launcher refuses `--ssh`. Like the helper, each program travels
behind a prefix (`RESIZE-APFS-SSH\n`), so signing with an Apple ID leaves it alone.

The app installs them with the helper: `/var/jb/usr/libexec/resize-apfs-sshd` and
`resize-apfs-ssh-keygen`, the key as `/var/jb/etc/ssh/resize-apfs_authorized_keys` (root's
own `~/.ssh/authorized_keys` is left alone), and the launch daemon
`/var/jb/Library/LaunchDaemons/org.orchardlinux.resize-apfs.ssh.plist`. The server starts
with the next screen restart, makes its host key on its first start
(`/var/jb/etc/ssh/ssh_host_ed25519_key`) and runs as root. It takes keys only, no passwords,
and listens only on `127.0.0.1:22`, so it is reached over USB, not over Wi-Fi:

    iproxy 2222 22
    ssh -p 2222 root@localhost

There is no sftp server, so `scp` and `sftp` do not work. Copy a file through the shell
instead:

    ssh -p 2222 root@localhost 'cat > PATH' < FILE

To turn it off, install the app again without `--ssh`: when it opens, it removes the daemon,
the programs and the key file.
