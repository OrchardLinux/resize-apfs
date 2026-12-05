"""Resize APFS without DFU on iOS 12 and 13: one app, installed with the user's Apple ID.

The Dopamine route (dopamine_route.py) for the devices Dopamine does not reach: the app is the
pinned Amethyst (every device on iOS 12.0 to 13.7) with Resize APFS in it (embed.py), and
Amethyst's executable built from its own source (scripts/build-amethyst.sh). Opened on the
device, it shows only Resize APFS, obtains storage access through Amethyst by itself, installs
its storage helper as a launch daemon and talks to it as root (Access/StorageAccess.swift,
Access/AmethystBridge.m). On a device's first run the whole device restarts once, while
Amethyst sets iOS's system snapshot aside; the user opens the app again afterwards.

Amethyst's executable brings no Swift runtime, so the payload brings the app's back-deployment
runtime (scripts/build-device-ios12.sh): iOS 12.0 and 12.1 load it from the app's Frameworks.

xtool signs the app with the user's Apple ID and installs it, after one confirmation
(sideload.py); where xtool has no release, the prepared app is left for the user to sign and
install themselves. iOS 12 and 13 have no Developer Mode.
"""
import pathlib

import dopamine_route
import embed
import sideload
import usbmux

ROOT = pathlib.Path(__file__).resolve().parents[1]

OPEN = ('Open {app} on the device and tap Continue. The first time, the device restarts once: open {app} '
        'again when it is back and tap Continue again. Then the screen restarts; unlock the device when it '
        'comes back. If {app} does not open again by itself, open it within 20 seconds.')


def run(ipa, ask=input, signer=sideload, devices=usbmux.devices, work=None, payload=None):
    """Install the app on the connected device; the user confirms each step."""
    payload = sideload.HOSTS['amethyst']['payload'] if payload is None else payload
    sideload.payload_key(payload)
    if signer.available():
        signer.install(ipa, dopamine_route.device(devices), ask, payload=payload, host='amethyst')
    else:
        work = pathlib.Path(work or ROOT / '.work/sideload')
        work.mkdir(parents=True, exist_ok=True)
        prepared = embed.prepared_ipa(ipa, work, payload, name=sideload.APP.replace(' ', ''))
        ask(dopamine_route.SIGN.format(app=sideload.APP, path=prepared))
    print(OPEN.format(app=sideload.APP), flush=True)
