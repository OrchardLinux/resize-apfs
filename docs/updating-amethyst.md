# Updating Amethyst

The route without DFU on iOS 12 and 13 uses the official Amethyst release with one file
replaced: its executable, compiled from the same tag's source (Device/README.md, "Amethyst").
Both are pinned in `scripts/tools.py`.

1. Take the new release's `Amethyst.ipa`: put its URL, size and SHA-256 in `AMETHYST`.
2. Put the full commit of the same tag in `AMETHYST_SOURCE`. The executable must come from the
   source of the release whose other files it runs with: `basebins.tar` and the bootstraps talk
   to it.
3. Read what changed in the files `Access/AmethystInterface.h` names: `run_jailbreak` and its
   flags and error numbers (`jailbreak/jailbreak.h`), `jbserver_post_jailbreak` and
   `jbserver_heartbeat` (`jailbreak/handoff.c`), `run_jbutil`, `ProgressLog`/`FadeDisplay`
   and `get_install_options` (`ui/MainController.m`), `AmethystConfig` (`AppDelegate.h`) and
   `InstallAlert` (`ui/Utilities.h`). Update the header and `Access/AmethystBridge.m` where they
   changed; `AMETHYST_SYMBOLS` and `AMETHYST_NAMES` in `scripts/embed.py` follow them (a test
   checks the bridge and the build script name the same).
4. If the project's sources, frameworks or flags changed (`Amethyst/Amethyst.xcodeproj`),
   follow them in `scripts/build-amethyst.sh`.
5. Build the iOS 12 payload in CI and run the route once on a device on iOS 12 and one on
   iOS 13, from a device that never ran Amethyst (the first run restarts the device) and again
   from one that did.
