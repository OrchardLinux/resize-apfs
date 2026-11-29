"""Resize APFS without DFU: one app, installed with the user's Apple ID.

The app is the pinned Dopamine (A8 to A13 on iOS 15.0-18.7.1 and 26.0-26.0.1, A14 and later on
iOS 15.0-17.3.1) with Resize APFS in it (embed.py). Opened on the device, it shows only Resize
APFS, obtains storage access through Dopamine by itself, installs its storage helper as a
launch daemon and talks to it as root (Access/StorageAccess.swift). Nothing is copied to the
device from here afterwards: no SSH, no password, nothing to remove at the end. Only a
developer who asks for it (--ssh) gets an SSH server in the app, reachable over USB with
their own key.

The launcher signs the app with the user's Apple ID and installs it, after one confirmation
(sideload.py); where xtool has no release, it leaves the prepared app for the user to sign and
install themselves. Then the user turns on Developer Mode: iOS shows that setting only once an
app signed this way is on the device.
"""
import pathlib

import embed
import sideload
import usbmux
from image_format import require

ROOT = pathlib.Path(__file__).resolve().parents[1]

DEVELOPER_MODE = ('Turn on Developer Mode on the device: Settings > Privacy & Security > Developer Mode '
                  '(it appears now that {app} is installed), then restart it and confirm "Turn On". '
                  'If it is already on, skip this.\n'
                  'Then trust your Apple ID: Settings > General > VPN & Device Management.\n'
                  'Press Enter when both are done. ')
# Where xtool has no release: the user signs and installs it with a tool of their own.
SIGN = ('Sign {app} with your Apple ID and install it on the device, with Xcode, Sideloadly, '
        'AltStore or another sideloading tool. The app:\n'
        '  {path}\n'
        'A free Apple ID signs it for 7 days; sign it again when it stops opening.\n'
        'Press Enter when {app} is on the device. ')
OPEN = ('Open {app} on the device and tap Continue. The screen restarts; unlock the device when it '
        'comes back. If {app} does not open again by itself, open it within 20 seconds.')


def device(devices=usbmux.devices):
    """The UDID of the one iOS device connected over USB."""
    found = devices()
    require(found, 'No iOS device is connected over USB. Connect the device, unlock it and trust this computer.')
    require(len(found) == 1, 'More than one iOS device is connected. Connect only the device to resize.')
    return found[0][1]


def run(ipa, ask=input, signer=sideload, devices=usbmux.devices, work=None, payload=None, ssh=None):
    """Install the app on the connected device; the user confirms each step. `ssh`: the SSH
    server's files (embed.ssh_resources) when the user asked for it."""
    payload = sideload.PAYLOAD if payload is None else payload
    sideload.payload_key(payload)
    if signer.available():
        signer.install(ipa, device(devices), ask, payload=payload, ssh=ssh)
    else:
        work = pathlib.Path(work or ROOT / '.work/sideload')
        work.mkdir(parents=True, exist_ok=True)
        ask(SIGN.format(app=sideload.APP, path=embed.prepared_ipa(ipa, work, payload, ssh, name=sideload.APP.replace(' ', ''))))
    # iOS lists Developer Mode only once a developer-signed app is installed.
    ask(DEVELOPER_MODE.format(app=sideload.APP))
    print(OPEN.format(app=sideload.APP), flush=True)
