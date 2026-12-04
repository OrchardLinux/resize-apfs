// Resize APFS inside the Amethyst app, for iOS 12 and 13 (scripts/embed.py adds this library to
// its executable). The counterpart of Access/AccessBridge.m for Dopamine, with the same class
// for Access/StorageAccess.swift: it reaches Amethyst only through what AmethystInterface.h lists.
//
// Amethyst's app delegate always makes its own window. This library hides it once the app has
// launched and puts up the Resize APFS window instead; Amethyst's screen stays loaded behind,
// because its jailbreak asks its first-run question there (answered here, see `obtain`).
#import <UIKit/UIKit.h>
#import <dlfcn.h>
#import <sys/mount.h>
#import <unistd.h>
#import "AmethystInterface.h"

@interface RAFAccessBridge : NSObject
@end

// libSystem's, as Amethyst's own screen calls it; the iOS SDK has no header for it.
extern int reboot(int howto);

static void *amethystSymbol(const char *name) {
    return dlsym(RTLD_MAIN_ONLY, name);
}

/// One of Amethyst's two global objects (`amethyst`, `mainController`), or nil.
static id amethystObject(const char *name) {
    void **global = amethystSymbol(name);
    return global ? (__bridge id)*global : nil;
}

static NSString *errorName(int error) {
    NSArray *names = @[@"success", @"exploit", @"permission", @"patchfinder", @"trustcache", @"PPL", @"remount",
                       @"restore", @"OTA", @"remount (restart needed)", @"restore (restart needed)", @"handoff", @"dyld",
                       @"bootstrap", @"Sileo", @"Zebra", @"libswift", @"unsupported install"];
    return error >= 0 && error < (int)names.count ? names[error] : @"unknown";
}

@implementation RAFAccessBridge {
    BOOL _elevated;
    uid_t _user;
    gid_t _group;
}

/// Storage access is there: the helper can be started and reached.
- (BOOL)isReady {
    AmethystHeartbeat heartbeat = amethystSymbol("jbserver_heartbeat");
    return heartbeat && heartbeat() == 0x1337;
}

/// Amethyst needs no screen restart before it runs.
- (BOOL)needsScreenRestart {
    return NO;
}

- (void)restartScreen {
}

/// The device restarts once during the first run: iOS still runs from its system snapshot,
/// which Amethyst sets aside as orig-fs (its remount_rootfs). A root mounted from a snapshot
/// names it in front of the device ("com.apple.os.update-…@/dev/disk0s1s1").
- (BOOL)needsDeviceRestart {
    struct statfs root;
    return statfs("/", &root) == 0 && strchr(root.f_mntfromname, '@') != NULL;
}

/// Amethyst's files live in the root of the system, not under /var/jb.
- (NSString *)jailbreakRoot {
    return @"";
}

/// Obtains access. `prepare` runs as root right before the screen restart that ends a
/// successful run, which the app does not survive; nil is returned only if Amethyst returns
/// after success all the same. On a device's first run the device restarts instead (see
/// needsDeviceRestart). Blocks for the whole run; call it off the main thread.
- (NSString *)obtain:(void (^)(void))prepare {
    AmethystRunJailbreak run = amethystSymbol("run_jailbreak");
    id config = amethystObject("amethyst");
    id controller = amethystObject("mainController");
    if (!run || !config || !controller) return @"This copy of the app lacks its access component.";
    NSInteger exploit = [[config valueForKey:@"exploit"] integerValue];
    uint32_t flags = exploit == 1 ? AMETHYST_FLAG_EXPLOIT_TRIGON : AMETHYST_FLAG_EXPLOIT_HEMLOCK;
    char *generator = strdup([[config valueForKey:@"generator"] UTF8String] ?: "0x1111111111111111");

    // The first run asks whether to install Sileo and Zebra, on Amethyst's hidden screen, and
    // waits for the answer: no to both, and the question closed as soon as it opens.
    id question = [controller valueForKey:@"installAlert"];
    dispatch_sync(dispatch_get_main_queue(), ^{
        for (NSString *option in @[@"installSileo", @"installZebra"]) {
            id control = [question valueForKey:option];
            if ([control respondsToSelector:@selector(setSwitchValue:)]) {
                ((void (*)(id, SEL, BOOL))[control methodForSelector:@selector(setSwitchValue:)])(control, @selector(setSwitchValue:), NO);
            }
        }
    });
    dispatch_source_t answer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(answer, DISPATCH_TIME_NOW, 200 * NSEC_PER_MSEC, 50 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(answer, ^{
        if ([question respondsToSelector:@selector(isOpen)] && ((BOOL (*)(id, SEL))[question methodForSelector:@selector(isOpen)])(question, @selector(isOpen))) {
            NSLog(@"Resize APFS: answering Amethyst's first-run question (no Sileo, no Zebra)");
            [question performSelector:@selector(closeAlert)];
        }
    });
    dispatch_resume(answer);

    __block BOOL prepared = NO;
    id observer = [NSNotificationCenter.defaultCenter addObserverForName:AMETHYST_FADE object:nil queue:nil usingBlock:^(NSNotification *note) {
        if (prepared) return;
        prepared = YES;
        NSLog(@"Resize APFS: access obtained, uid %d; preparing before the screen restart", geteuid());
        prepare();
    }];
    int error = run(flags, generator);
    [NSNotificationCenter.defaultCenter removeObserver:observer];
    dispatch_source_cancel(answer);
    free(generator);

    if (error == AMETHYST_ERROR_REMOUNT_REBOOT) {
        // As Amethyst's own screen does after this answer: restart the whole device. The
        // process still has the jailbreak's root here.
        NSLog(@"Resize APFS: the system snapshot was set aside; restarting the device");
        sync();
        reboot(0);
        return @"The device must restart now: restart it, then open Resize APFS again.";
    }
    if (error != AMETHYST_ERROR_SUCCESS) return [NSString stringWithFormat:@"Amethyst stopped at step %@ (error %d).", errorName(error), error];
    return prepared ? nil : @"Amethyst finished without the moment to put the helper in place.";
}

/// Restarts the screen; the app ends with it.
- (void)finish {
    AmethystPostJailbreak post = amethystSymbol("jbserver_post_jailbreak");
    AmethystRunUtility utility = amethystSymbol("run_jbutil");
    if (!post || !utility) return;
    post(false, true);
    utility("--userspace-reboot", NULL, true);
}

/// Runs `block` as root and outside the app sandbox, when access is there. Amethyst makes the
/// whole process root for good; between blocks it acts as the app's own user again.
- (void)privileged:(void (^)(void))block {
    if (!_elevated) {
        AmethystPostJailbreak post = amethystSymbol("jbserver_post_jailbreak");
        if (!post) return;
        uid_t user = getuid();
        gid_t group = getgid();
        post(true, true);
        if (getuid() != 0) return;
        _elevated = YES;
        _user = user;
        _group = group;
    }
    seteuid(0);
    setegid(0);
    block();
    setegid(_group);
    seteuid(_user);
}

@end

__attribute__((constructor)) static void RAFAccessLoad(void) {
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidFinishLaunchingNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
        // Amethyst's window, made by its app delegate before this notification.
        id<UIApplicationDelegate> delegate = UIApplication.sharedApplication.delegate;
        if ([delegate respondsToSelector:@selector(window)]) delegate.window.hidden = YES;
        Class app = NSClassFromString(@"RAFEmbeddedApp");
        SEL start = NSSelectorFromString(@"startWithBridge:");
        if ([app respondsToSelector:start]) {
            #pragma clang diagnostic push
            #pragma clang diagnostic ignored "-Warc-performSelector-leaks"
            [app performSelector:start withObject:[RAFAccessBridge new]];
            #pragma clang diagnostic pop
        }
    }];
}
