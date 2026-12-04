// Everything Resize APFS uses from the Amethyst app it is loaded into (Amethyst 1.1, iOS 12 and
// 13): five functions and two objects of its own, declared as its source declares them
// (Amethyst/Amethyst/jailbreak/jailbreak.h, jailbreak/handoff.c, ui/MainController.m,
// AppDelegate.h and ui/Utilities.h). Nothing else of Amethyst is called.
//
// Amethyst's released executable is stripped, so these functions cannot be found in it. The
// release build compiles Amethyst's own source at the pinned tag, unchanged and unstripped
// (scripts/build-amethyst.sh); the functions are then looked up by name at run time, so this file
// needs no Amethyst source. scripts/embed.py refuses an executable that lacks one of the names
// (AMETHYST_INTERFACE there lists the same ones).
#import <Foundation/Foundation.h>

// jailbreak/jailbreak.h. Runs the whole jailbreak and, when it succeeds, ends with a restart of
// the screen (a userspace reboot) that the app does not survive: it returns only on failure, or
// with JB_ERROR_REMOUNT_REBOOT on a device's first run, after it has set iOS's system snapshot
// aside as orig-fs and before the device restarts. Blocks; any thread but main.
typedef int (*AmethystRunJailbreak)(uint32_t flags, char *generator);
#define AMETHYST_FLAG_EXPLOIT_HEMLOCK 0x1
#define AMETHYST_FLAG_EXPLOIT_TRIGON 0x2
#define AMETHYST_ERROR_SUCCESS 0
#define AMETHYST_ERROR_REMOUNT_REBOOT 9

// jailbreak/handoff.c. 0x1337 once the device is jailbroken (Amethyst's server answers).
typedef int (*AmethystHeartbeat)(void);
// jailbreak/handoff.c. Makes this process a platform process, outside the sandbox
// (`unsandbox`) and root (`root`), for the rest of its life.
typedef void (*AmethystPostJailbreak)(bool root, bool unsandbox);
// ui/MainController.m. Runs Amethyst's helper program; "--userspace-reboot" restarts the screen.
typedef int (*AmethystRunUtility)(char *command, char *argument, bool wait);

// The notification Amethyst's jailbreak posts, on the jailbreak's own thread, right before the
// screen restart that ends a successful run (ui/MainController.m, FadeDisplay). The process
// still has the jailbreak's root then.
#define AMETHYST_FADE @"fade"

// AppDelegate.h: the global `amethyst` (AmethystConfig *), its settings as Amethyst's app keeps
// them: `exploit` (0 Hemlock, 1 Trigon; set for the chip at its first launch) and `generator`.
// ui/MainController.m: the global `mainController`; its `installAlert` (ui/Utilities.h,
// InstallAlert) is the question Amethyst asks on a device's first run, whether to install Sileo
// and Zebra. The jailbreak waits for it to close, reading the two switches `installSileo` and
// `installZebra` (PopupOption, `setSwitchValue:`); `isOpen` and `closeAlert` close it.
