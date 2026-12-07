#import "RBQuickControlsCard.h"
#import "RBTheme.h"

// 0.6.18: theme generation this card was last built for (one instance per card type).
static NSUInteger sRBThemeGen = 0;
#import "RBPrivacyCard.h"   // shared interaction suppression
#import <dlfcn.h>            // dlopen for private frameworks
#import <objc/runtime.h>     // objc_getClass / class_copyMethodList
#import <objc/message.h>     // objc_msgSend (explicit casts below need the decl)
#import <string.h>           // strstr in rbq_pick
#import <stdlib.h>           // free in rbq_responders
#import <math.h>             // isfinite in the brightness bar

static float rbq_brightnessGet(void);   // 0.6.28, defined in the brightness section
static void rbq_brightnessSet(float v);

// ─────────────────────────────────────────────────────────────────────────────
// Private-API helpers. Ported from the vcamx drawer's vcam_sys_* set, which was
// verified on device over several rounds (716/718/720/721/723). The whole point
// is FAIL-SAFE: a renamed class or selector must never take down SpringBoard.
// ─────────────────────────────────────────────────────────────────────────────

static BOOL rbq_streq(const char *a, const char *b) {
    if (!a || !b) return NO;
    while (*a && *b) { if (*a != *b) return NO; a++; b++; }
    return *a == *b;
}

// dlopen with a small cache. Called on SB main thread only => no locking needed.
// Deliberately no RTLD_GLOBAL: symbols come from this handle only.
static void *rbq_dl(const char *path) {
    static const char *s_p[12];
    static void *s_h[12];
    static int s_n = 0;
    if (!path) return NULL;
    for (int i = 0; i < s_n; i++) if (rbq_streq(s_p[i], path)) return s_h[i];
    void *h = dlopen(path, RTLD_NOW);
    if (s_n < 12) { s_p[s_n] = path; s_h[s_n] = h; s_n++; }
    return h;
}

// Resolve a class: try straight away, then dlopen its host framework.
static Class rbq_cls(const char *name, const char *fw) {
    Class c = objc_getClass(name);
    if (c) return c;
    if (fw) { rbq_dl(fw); c = objc_getClass(name); }
    return c;
}

static Class rbq_cls2(const char *name, const char *fwA, const char *fwB) {
    Class c = objc_getClass(name);
    if (c) return c;
    if (fwA) { rbq_dl(fwA); c = objc_getClass(name); if (c) return c; }
    if (fwB) { rbq_dl(fwB); c = objc_getClass(name); }
    return c;
}

static BOOL rbq_can(id o, SEL s) { return o != nil && [o respondsToSelector:s]; }

// Class-method respondsToSelector goes through the metaclass.
static BOOL rbq_cancls(Class c, SEL s) {
    if (!c) return NO;
    Class meta = object_getClass(c);
    return meta && class_respondsToSelector(meta, s);
}

// Call a no-arg class method to obtain a singleton, nil/selector safe.
static id rbq_get(Class c, SEL mk) {
    if (!c || ![(id)c respondsToSelector:mk]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)((id)c, mk);
}

// 0.6.3: cross-class responder scan (ported from vcamx vcam_sys_responders).
// 🔴 classSide=NO scans INSTANCE methods. The 0.6.1 lock path scanned class
//    methods (class_respondsToSelector on each class itself via objc_copyClassList)
//    then sent the selector to the Class object -- the real screen-off selector
//    is an instance method / C function, so that path could never fire.
// 🔴 Return the USABLE count (min(cnt,maxn)), never the raw hit count: vcamx 717
//    returned 115 for a 12-slot array -> out-of-bounds read -> SpringBoard Safe Mode.
static int rbq_responders(SEL sel, BOOL classSide, Class *out, int maxn) {
    int cnt = 0;
    unsigned int total = 0;
    Class *all = objc_copyClassList(&total);
    if (!all) {  return 0; }
    for (unsigned int i = 0; i < total; i++) {
        Class c = all[i];
        Class host = classSide ? object_getClass(c) : c;
        if (host && class_respondsToSelector(host, sel)) {
            if (out && cnt < maxn) out[cnt] = c;
            cnt++;
        }
    }
    free(all);
    return (out && cnt > maxn) ? maxn : cnt;
}

// 0.6.3: pick a responder class by whitelist substring (vcam_sys_pick).
// 🔴 Strict mode: no whitelist hit => nil. Returning arr[0] once picked a wholly
//    unrelated class (vcamx 718 Safe Mode); better to skip a tier than misfire.
static Class rbq_pick(Class *arr, int n, const char **prefer, int np) {
    if (n <= 0 || !arr) return nil;
    for (int j = 0; j < np; j++) {
        for (int i = 0; i < n; i++) {
            const char *nm = arr[i] ? class_getName(arr[i]) : NULL;
            if (nm && strstr(nm, prefer[j])) return arr[i];
        }
    }
    return nil;
}

// Get an instance via common singleton entry points (nil safe).
static id rbq_instance(Class c) {
    if (!c) return nil;
    static const char *mk[] = {"sharedInstance", "sharedApplication", "sharedController",
                               "sharedManager", "defaultInstance", NULL};
    for (int i = 0; mk[i]; i++) {
        SEL s = NSSelectorFromString([NSString stringWithUTF8String:mk[i]]);
        if (rbq_cancls(c, s)) return ((id (*)(id, SEL))objc_msgSend)((id)c, s);
    }
    return nil;
}

// ─────────────────────────────────────────────────────────────────────────────
// Toggle definitions. index order matches the tile grid.
// ─────────────────────────────────────────────────────────────────────────────
typedef NS_ENUM(NSUInteger, RBQuickToggle) {
    RBQFlashlight = 0,
    RBQRingerMute,
    RBQLowPower,
    RBQDarkMode,
    RBQOrientLock,
    RBQLockScreen,
    RBQScreenRecord,   // 0.6.4 — momentary (start/stop), vcamx RPScreenRecorder path
    RBQMediaMute,      // 0.6.4 — media volume mute/restore, vcamx SBVolumeControl path
    RBQLocation,       // 0.6.4 — CLLocationManager private toggle, read-back self-evident
    RBQCount
};
_Static_assert(RBQCount == 9, "names/icons/fallbacks arrays must match RBQCount");

// 0.6.26: stable ids for Settings (order + hidden list). Same order as the enum.
static NSString *const kRBQIds[] = {
    @"flashlight", @"ringer", @"lowpower", @"dark", @"orient", @"lock",
    @"record", @"mediamute", @"location"
};
static NSString *const kRBQNames[] = {
    @"手电筒", @"静音", @"低电量", @"深浅模式", @"方向锁", @"锁屏",
    @"录屏", @"媒体静音", @"定位"
};
static NSString *const kRBQIcons[] = {
    @"flashlight.on.fill", @"bell.slash.fill", @"battery.100.bolt",
    @"moon.fill", @"lock.rotation", @"power",
    @"record.circle", @"speaker.slash.fill", @"location.fill"
};
// iOS 16 is picky about some SF Symbol names (battery.bolt was not one of them).
// Every tile gets a plain glyph fallback so no slot is ever blank.
static NSString *const kRBQIconFallbacks[] = {
    @"flashlight.on.fill", @"bell.slash", @"bolt.fill",
    @"moon", @"lock", @"power",
    @"circle.fill", @"speaker.slash", @"location"
};

#pragma mark - Flashlight

// The Control Center flashlight is owned by SpringBoard's SBUIFlashlightController.
// Its -level is the ONLY read that reflects a light turned on from Control Center;
// AVCaptureDevice.torchActive always read back 0 inside SpringBoard (0.6.0 bug:
// the card could only ever turn the light ON, never OFF). This is the same class
// the open-source FlashlightSettings tweak (wrp1002, iOS 12-16) drives.
static id rbq_flashlightController(void) {
    Class c = objc_getClass("SBUIFlashlightController");
    if (!c) c = rbq_cls("SBUIFlashlightController",
                        "/System/Library/PrivateFrameworks/SpringBoardUI.framework/SpringBoardUI");
    id ctl = rbq_get(c, NSSelectorFromString(@"sharedInstance"));
    static BOOL logged = NO;
    if (!logged) {
        logged = YES;
    }
    return ctl;
}

static BOOL rbq_flashlightRead(void) {
    id ctl = rbq_flashlightController();
    SEL sLevel = NSSelectorFromString(@"level");
    if (rbq_can(ctl, sLevel)) {
        unsigned long long lv = ((unsigned long long (*)(id, SEL))objc_msgSend)(ctl, sLevel);
        return lv != 0;
    }
    // Last resort only: this reads 0 in SpringBoard, but keep it for completeness.
    Class c = rbq_cls("AVCaptureDevice", "/System/Library/Frameworks/AVFoundation.framework/AVFoundation");
    SEL sDev = NSSelectorFromString(@"defaultDeviceWithDeviceType:mediaType:position:");
    if (!rbq_cancls(c, sDev)) return NO;
    id dev = ((id (*)(id, SEL, id, id, NSInteger))objc_msgSend)(
        (id)c, sDev, @"AVCaptureDeviceTypeBuiltInWideAngleCamera", @"vide", 1);
    if (!dev || !rbq_can(dev, NSSelectorFromString(@"torchActive"))) return NO;
    return ((BOOL (*)(id, SEL))objc_msgSend)(dev, NSSelectorFromString(@"torchActive"));
}

static BOOL rbq_flashlightSet(BOOL on) {
    id ctl = rbq_flashlightController();
    SEL sAvail = NSSelectorFromString(@"isAvailable");
    SEL sOn = NSSelectorFromString(@"turnFlashlightOnForReason:");
    SEL sOff = NSSelectorFromString(@"turnFlashlightOffForReason:");
    if (rbq_can(ctl, sOn) && rbq_can(ctl, sOff)) {
        if (rbq_can(ctl, sAvail) && !((BOOL (*)(id, SEL))objc_msgSend)(ctl, sAvail)) {
            return NO;
        }
        if (on) {
            // Match the system: set a level first, then turn on for a reason.
            SEL sLoad = NSSelectorFromString(@"_loadFlashlightLevel");
            SEL sSet = NSSelectorFromString(@"setLevel:");
            unsigned long long lv = 4;
            if (rbq_can(ctl, sLoad)) lv = ((unsigned long long (*)(id, SEL))objc_msgSend)(ctl, sLoad);
            if (lv == 0) lv = 4;
            if (rbq_can(ctl, sSet)) ((void (*)(id, SEL, unsigned long long))objc_msgSend)(ctl, sSet, lv);
            ((void (*)(id, SEL, id))objc_msgSend)(ctl, sOn, @"ReachDeck");
        } else {
            ((void (*)(id, SEL, id))objc_msgSend)(ctl, sOff, @"ReachDeck");
        }
        return YES;
    }
    // Fallback: public AVCaptureDevice torch (works on iOS, but its state cannot
    // be read back from SpringBoard -- only used when the private controller is gone).
    Class c = rbq_cls("AVCaptureDevice", "/System/Library/Frameworks/AVFoundation.framework/AVFoundation");
    SEL sDev = NSSelectorFromString(@"defaultDeviceWithDeviceType:mediaType:position:");
    if (!rbq_cancls(c, sDev)) {  return NO; }
    id dev = ((id (*)(id, SEL, id, id, NSInteger))objc_msgSend)(
        (id)c, sDev, @"AVCaptureDeviceTypeBuiltInWideAngleCamera", @"vide", 1);
    if (!dev) {  return NO; }
    NSError *err = nil;
    SEL sLock = NSSelectorFromString(@"lockForConfiguration:");
    if (!rbq_can(dev, sLock)) {  return NO; }
    BOOL locked = ((BOOL (*)(id, SEL, id *))objc_msgSend)(dev, sLock, &err);
    if (!locked) {  return NO; }
    SEL sMode = NSSelectorFromString(@"setTorchMode:");
    if (rbq_can(dev, sMode)) {
        ((void (*)(id, SEL, NSInteger))objc_msgSend)(dev, sMode, on ? 1 : 0);
    } else if (on && rbq_can(dev, NSSelectorFromString(@"setTorchModeOnWithLevel:error:"))) {
        ((BOOL (*)(id, SEL, float, id *))objc_msgSend)(
            dev, NSSelectorFromString(@"setTorchModeOnWithLevel:error:"), 1.0f, &err);
    }
    ((void (*)(id, SEL))objc_msgSend)(dev, NSSelectorFromString(@"unlockForConfiguration"));

    return YES;
}

#pragma mark - Ringer mute (SBRingerControl — verified 716)

static id rbq_ringerControl(void) {
    Class cSB = objc_getClass("SpringBoard");
    id sb = rbq_get(cSB, NSSelectorFromString(@"sharedApplication"));
    SEL gRC = NSSelectorFromString(@"ringerControl");
    id rc = rbq_can(sb, gRC) ? ((id (*)(id, SEL))objc_msgSend)(sb, gRC) : nil;
    if (!rc) {
        id bp = rbq_get(objc_getClass("SBMediaController"), NSSelectorFromString(@"sharedInstance"));
        if (rbq_can(bp, gRC)) rc = ((id (*)(id, SEL))objc_msgSend)(bp, gRC);
    }
    return rc;
}

static BOOL rbq_ringerRead(id rc, id sb) {
    SEL sAcc = NSSelectorFromString(@"_accessibilityIsRingerMuted");
    if (rbq_can(sb, sAcc)) return ((BOOL (*)(id, SEL))objc_msgSend)(sb, sAcc);
    if (rbq_can(rc, NSSelectorFromString(@"isRingerMuted")))
        return ((BOOL (*)(id, SEL))objc_msgSend)(rc, NSSelectorFromString(@"isRingerMuted"));
    return NO;
}

static BOOL rbq_ringerSet(BOOL muted) {
    id rc = rbq_ringerControl();
    Class cSB = objc_getClass("SpringBoard");
    id sb = rbq_get(cSB, NSSelectorFromString(@"sharedApplication"));
    // 716: the working selector on device is the single-argument one.
    SEL sSet = NSSelectorFromString(@"setRingerMuted:");
    if (rbq_can(rc, sSet)) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(rc, sSet, muted);

        return YES;
    }
    if (rbq_can(sb, sSet)) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(sb, sSet, muted);

        return YES;
    }
    if (rbq_can(rc, NSSelectorFromString(@"toggleRingerMute"))) {
        ((void (*)(id, SEL))objc_msgSend)(rc, NSSelectorFromString(@"toggleRingerMute"));

        return YES;
    }

    return NO;
}

#pragma mark - Low power (three-tier fallback — verified)

static BOOL rbq_lowPowerRead(void) {
    return [NSProcessInfo processInfo].isLowPowerModeEnabled;
}

static BOOL rbq_lowPowerSet(BOOL on) {
    NSInteger want = on ? 1 : 0;
    Class c = rbq_cls("_PMLowPowerMode", "/System/Library/PrivateFrameworks/LowPowerMode.framework/LowPowerMode");
    id pm = rbq_get(c, NSSelectorFromString(@"sharedInstance"));
    SEL s = NSSelectorFromString(@"setPowerMode:fromSource:");
    if (rbq_can(pm, s)) {
        ((void (*)(id, SEL, NSInteger, id))objc_msgSend)(pm, s, want, @"ReachDeck");

        return YES;
    }
    Class c2 = rbq_cls2("_CDBatterySaver",
                        "/System/Library/PrivateFrameworks/CoreDuet.framework/CoreDuet",
                        "/System/Library/PrivateFrameworks/PreferencesUI.framework/PreferencesUI");
    id bs = rbq_get(c2, NSSelectorFromString(@"sharedInstance"));
    SEL s2 = NSSelectorFromString(@"setMode:");
    if (rbq_can(bs, s2)) {
        ((void (*)(id, SEL, NSInteger))objc_msgSend)(bs, s2, want);

        return YES;
    }
    Class c3 = rbq_cls2("PSLowPowerModeSettingsDetail",
                        "/System/Library/PrivateFrameworks/PreferencesUI.framework/PreferencesUI",
                        "/System/Library/PrivateFrameworks/Preferences.framework/Preferences");
    id d3 = rbq_get(c3, NSSelectorFromString(@"sharedInstance"));
    SEL s3 = NSSelectorFromString(@"setEnabled:");
    if (rbq_can(d3, s3)) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(d3, s3, on);

        return YES;
    }

    return NO;
}

#pragma mark - Dark mode (UIUserInterfaceStyleArbiter — verified 718)

static Class rbq_arbiterClass(void) {
    Class c = rbq_cls2("UIUserInterfaceStyleArbiter",
                       "/System/Library/PrivateFrameworks/UIKitServices.framework/UIKitServices",
                       "/System/Library/Frameworks/UIKit.framework/UIKit");
    if (!c) c = objc_getClass("UIUserInterfaceStyleArbiter");
    return c;
}

static BOOL rbq_darkRead(void) {
    if (@available(iOS 13.0, *)) {
        return [UIScreen mainScreen].traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark;
    }
    return NO;
}

static BOOL rbq_darkSet(void) {
    // 718: the real method (dump-probed) is toggleCurrentStyle. NEVER call
    // setUserInterfaceStyle: on all responders — that crashed SB into Safe Mode.
    Class c = rbq_arbiterClass();
    id arb = rbq_instance(c);
    SEL sToggle = NSSelectorFromString(@"toggleCurrentStyle");
    if (rbq_can(arb, sToggle)) {
        ((void (*)(id, SEL))objc_msgSend)(arb, sToggle);

        return YES;
    }
    return NO;
}

#pragma mark - Orientation lock (SBOrientationLockManager — verified 721)

static id rbq_orientMgr(void) {
    Class c = objc_getClass("SBOrientationLockManager");
    if (!c) c = rbq_cls("SBOrientationLockManager",
                        "/System/Library/PrivateFrameworks/SpringBoard.framework/SpringBoard");
    return rbq_instance(c);
}

static BOOL rbq_orientRead(id mgr) {
    SEL s = NSSelectorFromString(@"isUserLocked");
    BOOL hasUser = rbq_can(mgr, s);
    SEL sEff = NSSelectorFromString(@"isEffectivelyLocked");
    if (hasUser) return ((BOOL (*)(id, SEL))objc_msgSend)(mgr, s);
    if (rbq_can(mgr, sEff)) return ((BOOL (*)(id, SEL))objc_msgSend)(mgr, sEff);
    return NO;
}

static BOOL rbq_orientSet(BOOL lock) {
    id mgr = rbq_orientMgr();
    SEL sLock = NSSelectorFromString(lock ? @"lock" : @"unlock");
    if (rbq_can(mgr, sLock)) {
        ((void (*)(id, SEL))objc_msgSend)(mgr, sLock);

        return YES;
    }
    return NO;
}

#pragma mark - Lock screen (vcamx 717 verified — screen-off, not light-only lock)

// 0.6.3 FIX: 0.6.1 sent _simulateLockButtonPress to a CLASS object found by
// scanning class methods -- but the real screen-off path is a C function in
// UIKitServices plus an INSTANCE method on SB classes. It therefore never fired
// (field report: "lock has no effect"). Port the full device-verified 6-tier
// ladder from the vcamx drawer (w2symtrace sys:lock, rounds 716/717/718):
//  ① C function dlsym ② instance responders Animated ③ lockAndDimDevice…
//  ⑥ light-only lockUIFromSource as the LAST fallback (that was 716's symptom).
// Every tier is guarded; the first tier that fires returns YES immediately.
static BOOL rbq_lockScreen(void) {
    SEL selSim  = NSSelectorFromString(@"_simulateLockButtonPress");
    SEL selSimA = NSSelectorFromString(@"_simulateLockButtonPressAnimated:");
    SEL selLD   = NSSelectorFromString(@"lockAndDimDevice");
    SEL selLDD  = NSSelectorFromString(@"lockAndDimDeviceDisconnectingCallIfNecessary:");

    Class rSim[12], rSimA[12], rLD[12], rLDD[12];
    int nSim  = rbq_responders(selSim, NO, rSim, 12);
    int nSimA = rbq_responders(selSimA, NO, rSimA, 12);
    int nLD   = rbq_responders(selLD, NO, rLD, 12);
    int nLDD  = rbq_responders(selLDD, NO, rLDD, 12);

    // ① SHELLX-verified screen-off path: the C function itself, not an ObjC method.
    void *wUI = rbq_dl("/System/Library/PrivateFrameworks/UIKitServices.framework/UIKitServices");
    void *fpSim = wUI ? dlsym(wUI, "_simulateLockButtonPress") : NULL;

    if (fpSim) {
        ((void (*)(void))fpSim)();

        return YES;
    }

    // ② responders: instance method on the host class (strict whitelist pick).
    const char *prefer[] = {"SBLockScreenManager", "SBUIController", "SpringBoard", "LockScreen"};
    if (nSim > 0) {
        Class c = rbq_pick(rSim, nSim, prefer, 4);
        id inst = rbq_instance(c);
        if (rbq_can(inst, selSim)) {
            ((void (*)(id, SEL))objc_msgSend)(inst, selSim);

            return YES;
        }
    }
    // ③ _simulateLockButtonPressAnimated:YES
    if (nSimA > 0) {
        Class c = rbq_pick(rSimA, nSimA, prefer, 3);
        id inst = rbq_instance(c);
        if (rbq_can(inst, selSimA)) {
            ((void (*)(id, SEL, BOOL))objc_msgSend)(inst, selSimA, YES);

            return YES;
        }
    }
    // ④/⑤ lockAndDimDevice family (lock + dim = screen off).
    if (nLD > 0) {
        Class c = rbq_pick(rLD, nLD, prefer, 3);
        id inst = rbq_instance(c);
        if (rbq_can(inst, selLD)) {
            ((void (*)(id, SEL))objc_msgSend)(inst, selLD);

            return YES;
        }
    }
    if (nLDD > 0) {
        Class c = rbq_pick(rLDD, nLDD, prefer, 3);
        id inst = rbq_instance(c);
        if (rbq_can(inst, selLDD)) {
            ((void (*)(id, SEL, BOOL))objc_msgSend)(inst, selLDD, YES);

            return YES;
        }
    }

    // ⑥ LAST resort: light-only lock (716's symptom — only usable if all off-paths failed).
    id mgr = rbq_instance(objc_getClass("SBLockScreenManager"));
    SEL lm3 = @selector(lockUIFromSource:withOptions:completion:);
    SEL lm2 = @selector(lockUIFromSource:withOptions:);
    if (rbq_can(mgr, lm3)) {
        ((void (*)(id, SEL, NSInteger, id, id))objc_msgSend)(mgr, lm3, 1, nil, nil);

        return YES;
    }
    if (rbq_can(mgr, lm2)) {
        ((void (*)(id, SEL, NSInteger, id))objc_msgSend)(mgr, lm2, 1, nil);

        return YES;
    }

    return NO;
}

#pragma mark - 0.6.4 new toggles (all ported from vcamx w2symtrace, device-verified)

// Screen recording. Momentary (start/stop), no persistent toggle state.
// vcamx sys:record: RPScreenRecorder.sharedRecorder, isRecording read-back,
// startSystemRecordingWithMicrophoneEnabled:handler: / stopSystemRecording:.
// RPScreenRecorder's singleton is +sharedRecorder (not in rbq_instance's list).
static id rbq_recorderInstance(void) {
    Class c = rbq_cls("RPScreenRecorder",
                      "/System/Library/Frameworks/ReplayKit.framework/ReplayKit");
    return rbq_get(c, NSSelectorFromString(@"sharedRecorder"));
}

static BOOL rbq_recordActive(void) {
    id rec = rbq_recorderInstance();
    SEL s = NSSelectorFromString(@"isRecording");
    if (!rbq_can(rec, s)) return NO;
    return ((BOOL (*)(id, SEL))objc_msgSend)(rec, s);
}

static void rbq_recordToggle(void) {
    id rec = rbq_recorderInstance();
    if (!rec) {  return; }
    SEL sIs = NSSelectorFromString(@"isRecording");
    BOOL on = rbq_can(rec, sIs) ? ((BOOL (*)(id, SEL))objc_msgSend)(rec, sIs) : NO;
    if (on) {
        SEL sStop = NSSelectorFromString(@"stopSystemRecording:");
        if (rbq_can(rec, sStop)) {
            ((void (*)(id, SEL, id))objc_msgSend)(rec, sStop, (id)^(NSError *e) { (void)e; });
        } else {
            SEL sStop2 = NSSelectorFromString(@"stopRecordingWithHandler:");
            if (rbq_can(rec, sStop2)) {
                ((void (*)(id, SEL, id))objc_msgSend)(rec, sStop2, (id)^(NSError *e) { (void)e; });
            }
        }
        return;
    }
    SEL sFull = NSSelectorFromString(@"startRecordingWithMicrophoneEnabled:windowToRecord:systemRecording:handler:");
    SEL sStart = NSSelectorFromString(@"startSystemRecordingWithMicrophoneEnabled:handler:");
    if (rbq_can(rec, sFull)) {
        ((void (*)(id, SEL, BOOL, id, BOOL, id))objc_msgSend)(rec, sFull, NO, nil, YES, (id)^(NSError *e) { (void)e; });
    } else if (rbq_can(rec, sStart)) {
        ((void (*)(id, SEL, BOOL, id))objc_msgSend)(rec, sStart, NO, (id)^(NSError *e) { (void)e; });
    }
}

// Media mute: vcamx sys:mediamute 717. 🔴 0.6.5 FIX of the 0.6.4 port:
//   (1) 0.6.4 kept only the three setActiveCategoryVolume: tiers — that selector
//       writes the CURRENTLY ACTIVE category (often ringtone/ambient when no
//       media is playing), so the media volume never moved -> "no response".
//       vcamx's tier ④ setVolumeTo:forCategory: is the ONE path that names
//       @"Audio/Video" explicitly. It was dropped in the port; now primary.
//   (2) 0.6.4 read its state from a private flag, so the tile/verify always
//       claimed success. State is now read from the REAL media volume.
static float s_qcMediaSaved = 0.5f;

// Real media volume from AVSystemController (the same object vcamx reads).
// -1.0f means unreadable; the caller degrades to "not muted".
static float rbq_mediaVolumeRead(void) {
    Class cAV = rbq_cls2("AVSystemController",
                         "/System/Library/PrivateFrameworks/Celestial.framework/Celestial",
                         "/System/Library/Frameworks/AVFoundation.framework/AVFoundation");
    id avc = rbq_get(cAV, NSSelectorFromString(@"sharedAVSystemController"));
    SEL gv = NSSelectorFromString(@"getVolume:forCategory:");
    float v = -1.0f;
    if (rbq_can(avc, gv)) {
        ((BOOL (*)(id, SEL, float *, id))objc_msgSend)(avc, gv, &v, @"Audio/Video");
    }
    return v;
}

static void rbq_mediaMuteToggle(void) {
    NSString *cat = @"Audio/Video";
    float cur = rbq_mediaVolumeRead();
    BOOL muted = (cur >= 0.0f && cur < 0.02f);   // real device state, not a flag
    BOOL wantMute = !muted;
    if (wantMute && cur > 0.01f) s_qcMediaSaved = cur;
    float target = wantMute ? 0.0f : (s_qcMediaSaved > 0.01f ? s_qcMediaSaved : 0.5f);

    // Primary: vcamx tier ④ — explicit category, writes MEDIA volume no matter
    // which category happens to be active. This is the path 0.6.4 was missing.
    Class cAV = rbq_cls2("AVSystemController",
                         "/System/Library/PrivateFrameworks/Celestial.framework/Celestial",
                         "/System/Library/Frameworks/AVFoundation.framework/AVFoundation");
    id avc = rbq_get(cAV, NSSelectorFromString(@"sharedAVSystemController"));
    SEL sv = NSSelectorFromString(@"setVolumeTo:forCategory:");
    if (rbq_can(avc, sv)) {
        ((void (*)(id, SEL, float, id))objc_msgSend)(avc, sv, target, cat);
        return;
    }
    // Fallbacks: vcamx tiers ①②③ — setActiveCategoryVolume: (active category).
    SEL sSetVol = NSSelectorFromString(@"setActiveCategoryVolume:");
    id bp = rbq_instance(objc_getClass("SBMediaController"));
    id vc = rbq_can(bp, NSSelectorFromString(@"volumeControl"))
          ? ((id (*)(id, SEL))objc_msgSend)(bp, NSSelectorFromString(@"volumeControl")) : nil;
    if (rbq_can(vc, sSetVol)) {
        ((void (*)(id, SEL, float))objc_msgSend)(vc, sSetVol, target);

        return;
    }
    id vc2 = rbq_instance(objc_getClass("SBVolumeControl"));
    if (rbq_can(vc2, sSetVol)) {
        ((void (*)(id, SEL, float))objc_msgSend)(vc2, sSetVol, target);

        return;
    }
    Class rVC[12];
    int nVC = rbq_responders(sSetVol, NO, rVC, 12);
    if (nVC > 0) {
        const char *prefer[] = {"SBVolumeControl", "SBMediaController", "Volume"};
        Class cc = rbq_pick(rVC, nVC, prefer, 3);
        id inst = rbq_instance(cc);
        if (rbq_can(inst, sSetVol)) {
            ((void (*)(id, SEL, float))objc_msgSend)(inst, sSetVol, target);

            return;
        }
    }

}

// Location: vcamx sys:location 720 — CLLocationManager class/instance setter.
// 🔴 Private API; on many iOS 16 builds the write is a no-op, so the 0.6s
// read-back in rbqTileUp is the only proof. Never crashes (all guarded).
static BOOL rbq_locationRead(void) {
    Class c = rbq_cls("CLLocationManager",
                      "/System/Library/Frameworks/CoreLocation.framework/CoreLocation");
    SEL sGet = NSSelectorFromString(@"locationServicesEnabled");
    if (rbq_cancls(c, sGet)) return ((BOOL (*)(id, SEL))objc_msgSend)((id)c, sGet);
    return NO;
}

static void rbq_locationToggle(void) {
    Class c = rbq_cls("CLLocationManager",
                      "/System/Library/Frameworks/CoreLocation.framework/CoreLocation");
    SEL sSet = NSSelectorFromString(@"setLocationServicesEnabled:");
    SEL sGet = NSSelectorFromString(@"locationServicesEnabled");
    BOOL before = rbq_cancls(c, sGet) ? ((BOOL (*)(id, SEL))objc_msgSend)((id)c, sGet) : NO;
    BOOL want = !before;
    if (rbq_cancls(c, sSet)) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)((id)c, sSet, want);
    } else {
        id inst = c ? [[c alloc] init] : nil;
        if (rbq_can(inst, sSet)) {
            ((void (*)(id, SEL, BOOL))objc_msgSend)(inst, sSet, want);
        }
    }
}

#pragma mark - state / action dispatch

static BOOL rbq_readState(NSUInteger idx) {
    switch (idx) {
        case RBQFlashlight: return rbq_flashlightRead();
        case RBQRingerMute: {
            id rc = rbq_ringerControl();
            id sb = rbq_get(objc_getClass("SpringBoard"), NSSelectorFromString(@"sharedApplication"));
            return rbq_ringerRead(rc, sb);
        }
        case RBQLowPower:   return rbq_lowPowerRead();
        case RBQDarkMode:   return rbq_darkRead();
        case RBQOrientLock: return rbq_orientRead(rbq_orientMgr());
        case RBQLockScreen: return NO;   // momentary action, no persistent state
        case RBQScreenRecord: return rbq_recordActive();
        // 0.6.5: read the REAL media volume, not a private flag — a fake flag
        // made the tile/verify claim success while the device stayed loud.
        case RBQMediaMute: { float v = rbq_mediaVolumeRead(); return v >= 0.0f && v < 0.02f; }
        case RBQLocation:    return rbq_locationRead();
        default: return NO;
    }
}

// Returns NO for momentary actions (lock screen, screen recording).
static BOOL rbq_hasPersistentState(NSUInteger idx) {
    return idx != RBQLockScreen && idx != RBQScreenRecord;
}

static void rbq_perform(NSUInteger idx) {
    switch (idx) {
        case RBQFlashlight: rbq_flashlightSet(!rbq_flashlightRead()); break;
        case RBQRingerMute: rbq_ringerSet(!rbq_readState(idx)); break;
        case RBQLowPower:   rbq_lowPowerSet(!rbq_lowPowerRead()); break;
        case RBQDarkMode:   rbq_darkSet(); break;   // toggle semantics
        case RBQOrientLock: rbq_orientSet(!rbq_readState(idx)); break;
        case RBQLockScreen: rbq_lockScreen(); break;
        case RBQScreenRecord: rbq_recordToggle(); break;
        case RBQMediaMute:   rbq_mediaMuteToggle(); break;
        case RBQLocation:    rbq_locationToggle(); break;
        default: break;
    }
}

// ─────────────────────────────────────────────────────────────────────────────
// View
// ─────────────────────────────────────────────────────────────────────────────
static NSInteger const kRBQRootTag = 0x5244424C;   // 'RDBL'
static NSInteger const kRBQTileTag = 0x5244424D;   // 'RDBM' + index (0..5)
static NSUInteger const kRBQTilesPerRow = 3;

// 0.6.27: brightness bar. UISlider did not move on device: on iOS 16 it drags
// through its own gesture recognizer, and recognizers never start in the
// Reachability window. Plain UIControl touch tracking (like the now-playing
// scrubber) claims the touch directly. Tagged 'RDB7' so the deck's swipe
// tracker leaves it alone, like the scrubber.
@interface RBQBrightnessBar : UIControl
@property (nonatomic, assign) CGFloat value;   // 0..1
@property (nonatomic, assign, readonly) BOOL rbTracking;
@end

@implementation RBQBrightnessBar {
    UIView *_track;
    UIView *_fill;
    UIView *_knob;
    BOOL _tracking;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.tag = 0x52444237;
        self.backgroundColor = [UIColor clearColor];
        _track = [[UIView alloc] initWithFrame:CGRectZero];
        _track.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.22];
        _track.userInteractionEnabled = NO;
        [self addSubview:_track];
        _fill = [[UIView alloc] initWithFrame:CGRectZero];
        _fill.backgroundColor = [UIColor systemOrangeColor];
        _fill.userInteractionEnabled = NO;
        [self addSubview:_fill];
        _knob = [[UIView alloc] initWithFrame:CGRectZero];
        _knob.backgroundColor = [UIColor whiteColor];
        _knob.userInteractionEnabled = NO;
        _knob.layer.shadowColor = [UIColor blackColor].CGColor;
        _knob.layer.shadowOpacity = 0.25;
        _knob.layer.shadowRadius = 2.0;
        _knob.layer.shadowOffset = CGSizeMake(0, 1);
        [self addSubview:_knob];
    }
    return self;
}

- (BOOL)rbTracking { return _tracking; }

- (CGSize)intrinsicContentSize { return CGSizeMake(UIViewNoIntrinsicMetric, 30.0); }

- (void)setValue:(CGFloat)value {
    if (!isfinite(value)) value = 0;
    _value = MAX(0.0, MIN(1.0, value));
    [self setNeedsLayout];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = CGRectGetWidth(self.bounds), h = CGRectGetHeight(self.bounds);
    CGFloat knob = 18.0, barH = 6.0;
    CGFloat usable = MAX(w - knob, 1.0);
    CGFloat x = knob * 0.5 + usable * _value;
    _track.frame = CGRectMake(knob * 0.5, (h - barH) * 0.5, usable, barH);
    _track.layer.cornerRadius = barH * 0.5;
    _fill.frame = CGRectMake(knob * 0.5, (h - barH) * 0.5, x - knob * 0.5, barH);
    _fill.layer.cornerRadius = barH * 0.5;
    _knob.frame = CGRectMake(x - knob * 0.5, (h - knob) * 0.5, knob, knob);
    _knob.layer.cornerRadius = knob * 0.5;
}

- (CGFloat)rbValueAtTouch:(UITouch *)touch {
    CGFloat knob = 18.0;
    CGFloat usable = MAX(CGRectGetWidth(self.bounds) - knob, 1.0);
    return MAX(0.0, MIN(1.0, ([touch locationInView:self].x - knob * 0.5) / usable));
}

- (BOOL)beginTrackingWithTouch:(UITouch *)touch withEvent:(UIEvent *)event {
    (void)event;
    _tracking = YES;
    self.value = [self rbValueAtTouch:touch];
    // Sent by hand, like the scrubber: it arms the dismiss suppression.
    [self sendActionsForControlEvents:UIControlEventTouchDown];
    [self sendActionsForControlEvents:UIControlEventValueChanged];
    return YES;
}

- (BOOL)continueTrackingWithTouch:(UITouch *)touch withEvent:(UIEvent *)event {
    (void)event;
    self.value = [self rbValueAtTouch:touch];
    [self sendActionsForControlEvents:UIControlEventValueChanged];
    return YES;
}

- (void)endTrackingWithTouch:(UITouch *)touch withEvent:(UIEvent *)event {
    if (touch) {
        self.value = [self rbValueAtTouch:touch];
        [self sendActionsForControlEvents:UIControlEventValueChanged];
    }
    _tracking = NO;
    [self sendActionsForControlEvents:UIControlEventTouchUpInside];
    [super endTrackingWithTouch:touch withEvent:event];
}

- (void)cancelTrackingWithEvent:(UIEvent *)event {
    _tracking = NO;
    [self sendActionsForControlEvents:UIControlEventTouchCancel];
    [super cancelTrackingWithEvent:event];
}

@end

@interface RBQuickControlsCard ()
@property (nonatomic, strong) UIView *view;
@property (nonatomic, assign) CGFloat styleOpacity;
@property (nonatomic, assign) CGFloat styleCorner;
@property (nonatomic, assign) CGFloat styleBorder;
@property (nonatomic, assign) BOOL styleCompact;
@property (nonatomic, strong) NSMutableArray<UIControl *> *tiles;
@property (nonatomic, strong) NSMutableArray<UILabel *> *stateLabels;
// 0.6.26
@property (nonatomic, copy) NSArray<NSNumber *> *visible;   // enum indices, in order
@property (nonatomic, assign) BOOL showBrightness;
@property (nonatomic, strong) RBQBrightnessBar *brightnessSlider;
@end

@implementation RBQuickControlsCard

- (NSInteger)rbPriority { return 75; }   // right after dock apps (50), before privacy (100)
- (NSString *)rbIdentifier { return @"quickcontrols"; }
- (NSString *)rbRailImageName { return @"slider.horizontal.3"; }
- (NSString *)rbRailTitle { return @"快捷开关"; }

- (UIView *)rbView {
    if (!self.view) {
        [self buildView];
        [self refreshStates];
    }
    return self.view;
}

- (void)rbRefresh { [self refreshStates]; }

- (void)rbSetTileOrder:(NSArray<NSString *> *)order
                hidden:(NSArray<NSString *> *)hidden
            brightness:(BOOL)brightness {
    NSMutableArray<NSNumber *> *vis = [NSMutableArray array];
    NSMutableSet<NSNumber *> *seen = [NSMutableSet set];
    NSSet *hide = [hidden isKindOfClass:[NSArray class]] ? [NSSet setWithArray:hidden] : [NSSet set];
    NSMutableArray *ids = [NSMutableArray array];
    if ([order isKindOfClass:[NSArray class]]) [ids addObjectsFromArray:order];
    for (NSUInteger i = 0; i < RBQCount; i++) [ids addObject:kRBQIds[i]];  // anything missing
    for (id ident in ids) {
        if (![ident isKindOfClass:[NSString class]]) continue;
        for (NSUInteger i = 0; i < RBQCount; i++) {
            if (![kRBQIds[i] isEqualToString:ident]) continue;
            if ([seen containsObject:@(i)] || [hide containsObject:ident]) break;
            [seen addObject:@(i)];
            [vis addObject:@(i)];
            break;
        }
    }
    if ([vis isEqualToArray:(self.visible ?: @[])] && brightness == self.showBrightness && self.visible) return;
    self.visible = vis;
    self.showBrightness = brightness;
    // Rebuild on the next mount.
    self.view = nil;
    self.tiles = nil;
    self.stateLabels = nil;
    self.brightnessSlider = nil;
}

- (void)setStyleOpacity:(CGFloat)opacity corner:(CGFloat)corner border:(CGFloat)border compact:(BOOL)compact {
    if (opacity < 0.2) opacity = 0.2;
    if (opacity > 1.0) opacity = 1.0;
    if (corner < 0) corner = 0;
    if (corner > 24) corner = 24;
    if (border < 0) border = 0;
    if (border > 3) border = 3;
    if (_styleOpacity == opacity && _styleCorner == corner &&
        _styleBorder == border && _styleCompact == compact &&
        sRBThemeGen == RBThemeGeneration()) return;
    sRBThemeGen = RBThemeGeneration();
    _styleOpacity = opacity;
    _styleCorner = corner;
    _styleBorder = border;
    _styleCompact = compact;

    self.view = nil;
    self.tiles = nil;
    self.stateLabels = nil;
    self.brightnessSlider = nil;
}

- (UIControl *)rbMakeTileAtIndex:(NSUInteger)idx side:(CGFloat)side {
    UIControl *tile = [[UIControl alloc] initWithFrame:CGRectZero];
    tile.tag = kRBQTileTag + (NSInteger)idx;
    tile.translatesAutoresizingMaskIntoConstraints = NO;
    tile.userInteractionEnabled = YES;
    [tile addTarget:self action:@selector(rbTileDown:) forControlEvents:UIControlEventTouchDown];
    [tile addTarget:self action:@selector(rbTileUp:) forControlEvents:UIControlEventTouchUpInside];
    [tile addTarget:self action:@selector(rbTileCancel:) forControlEvents:UIControlEventTouchCancel];
    [tile addTarget:self action:@selector(rbTileDown:) forControlEvents:UIControlEventTouchDragEnter];

    UIImageView *iconView = [[UIImageView alloc] initWithFrame:CGRectZero];
    iconView.tag = 1001;
    iconView.translatesAutoresizingMaskIntoConstraints = NO;
    iconView.userInteractionEnabled = NO;
    iconView.contentMode = UIViewContentModeScaleAspectFit;
    iconView.tintColor = [UIColor whiteColor];
    UIImage *img = [UIImage systemImageNamed:kRBQIcons[idx]];
    if (!img) img = [UIImage systemImageNamed:kRBQIconFallbacks[idx]];
    iconView.image = img;
    [tile addSubview:iconView];

    UILabel *name = [[UILabel alloc] initWithFrame:CGRectZero];
    name.tag = 1002;
    name.text = kRBQNames[idx];
    name.font = [UIFont systemFontOfSize:(self.styleCompact ? 9.0 : 10.0) weight:UIFontWeightRegular];
    name.textColor = [[UIColor whiteColor] colorWithAlphaComponent:0.9];
    name.textAlignment = NSTextAlignmentCenter;
    name.translatesAutoresizingMaskIntoConstraints = NO;
    name.userInteractionEnabled = NO;
    [tile addSubview:name];

    UILabel *state = [[UILabel alloc] initWithFrame:CGRectZero];
    state.tag = 1003;
    state.text = @"—";
    state.font = [UIFont systemFontOfSize:(self.styleCompact ? 8.0 : 9.0) weight:UIFontWeightSemibold];
    state.textColor = [[UIColor whiteColor] colorWithAlphaComponent:0.55];
    state.textAlignment = NSTextAlignmentCenter;
    state.translatesAutoresizingMaskIntoConstraints = NO;
    state.userInteractionEnabled = NO;
    [tile addSubview:state];

    [NSLayoutConstraint activateConstraints:@[
        [iconView.topAnchor constraintEqualToAnchor:tile.topAnchor],
        [iconView.centerXAnchor constraintEqualToAnchor:tile.centerXAnchor],
        [iconView.widthAnchor constraintEqualToConstant:22.0],
        [iconView.heightAnchor constraintEqualToConstant:22.0],
        [name.topAnchor constraintEqualToAnchor:iconView.bottomAnchor constant:3.0],
        [name.leadingAnchor constraintEqualToAnchor:tile.leadingAnchor],
        [name.trailingAnchor constraintEqualToAnchor:tile.trailingAnchor],
        [state.topAnchor constraintEqualToAnchor:name.bottomAnchor constant:1.0],
        [state.leadingAnchor constraintEqualToAnchor:tile.leadingAnchor],
        [state.trailingAnchor constraintEqualToAnchor:tile.trailingAnchor],
        [state.bottomAnchor constraintEqualToAnchor:tile.bottomAnchor],
    ]];
    (void)side;
    return tile;
}

- (UIStackView *)rbMakeRow {
    UIStackView *row = [[UIStackView alloc] initWithFrame:CGRectZero];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.distribution = UIStackViewDistributionFillEqually;
    row.alignment = UIStackViewAlignmentCenter;
    row.spacing = self.styleCompact ? 6.0 : 8.0;
    row.translatesAutoresizingMaskIntoConstraints = NO;
    return row;
}

- (void)buildView {
    CGFloat pad = self.styleCompact ? 8.0 : 11.0;
    CGFloat rowGap = self.styleCompact ? 10.0 : 13.0;

    UIControl *root = [[UIControl alloc] initWithFrame:CGRectZero];
    root.translatesAutoresizingMaskIntoConstraints = NO;
    // 0.6.18: surface comes from the shared theme (glass or flat).
    RBThemeStyleCardRoot(root, self.styleOpacity, self.styleCorner, self.styleBorder);
    root.tag = kRBQRootTag;
    root.userInteractionEnabled = YES;

    UILabel *header = [[UILabel alloc] initWithFrame:CGRectZero];
    RBThemeStyleHeader(header, @"快捷开关", @"switch.2", [UIColor systemOrangeColor], self.styleCompact);
    header.translatesAutoresizingMaskIntoConstraints = NO;

    self.tiles = [NSMutableArray arrayWithCapacity:RBQCount];
    self.stateLabels = [NSMutableArray arrayWithCapacity:RBQCount];

    // 0.6.4: 9 tiles = 3 rows of 3. Built generically so adding a tile only
    // means extending the enum/tables, not rewriting row wiring again.
    // 0.6.26: only the tiles chosen in Settings, in that order; a short last
    // row is padded with empty slots so every tile keeps the same width.
    NSArray<NSNumber *> *vis = self.visible;
    if (!vis) {
        NSMutableArray *all = [NSMutableArray array];
        for (NSUInteger i = 0; i < RBQCount; i++) [all addObject:@(i)];
        vis = all;
    }
    NSUInteger rowCount = (vis.count + kRBQTilesPerRow - 1) / kRBQTilesPerRow;
    NSMutableArray<UIView *> *rows = [NSMutableArray arrayWithCapacity:rowCount + 1];
    for (NSUInteger r = 0; r < rowCount; r++) {
        UIStackView *row = [self rbMakeRow];
        [rows addObject:row];
        [root addSubview:row];
    }
    for (NSUInteger k = 0; k < vis.count; k++) {
        NSUInteger i = vis[k].unsignedIntegerValue;
        UIControl *tile = [self rbMakeTileAtIndex:i side:38.0];
        [(UIStackView *)rows[k / kRBQTilesPerRow] addArrangedSubview:tile];
        [self.tiles addObject:tile];
        [self.stateLabels addObject:[tile viewWithTag:1003]];
    }
    if (rowCount > 0) {
        UIStackView *last = (UIStackView *)rows.lastObject;
        while (last.arrangedSubviews.count < kRBQTilesPerRow) {
            UIView *gap = [[UIView alloc] initWithFrame:CGRectZero];
            gap.userInteractionEnabled = NO;
            [last addArrangedSubview:gap];
        }
    }
    if (self.showBrightness) {
        UIView *bRow = [self rbMakeBrightnessRow];
        [rows addObject:bRow];
        [root addSubview:bRow];
    }
    if (rows.count == 0) {
        UILabel *hint = [[UILabel alloc] initWithFrame:CGRectZero];
        hint.text = @"在设置里选择要显示的开关";
        hint.font = [UIFont systemFontOfSize:12];
        hint.textColor = [[UIColor whiteColor] colorWithAlphaComponent:0.55];
        hint.translatesAutoresizingMaskIntoConstraints = NO;
        [rows addObject:hint];
        [root addSubview:hint];
    }

    [root addSubview:header];
    NSMutableArray<NSLayoutConstraint *> *cs = [NSMutableArray arrayWithObjects:
        [header.topAnchor constraintEqualToAnchor:root.topAnchor constant:pad],
        [header.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:pad + 1.0],
        [header.trailingAnchor constraintLessThanOrEqualToAnchor:root.trailingAnchor constant:-(pad + 1.0)],
        nil];
    UIView *prev = nil;
    for (NSUInteger r = 0; r < rows.count; r++) {
        UIView *row = rows[r];
        [cs addObject:[row.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:pad]];
        [cs addObject:[row.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-pad]];
        [cs addObject:[row.topAnchor constraintEqualToAnchor:(prev ? prev.bottomAnchor : header.bottomAnchor)
                                                   constant:(r == 0 ? (self.styleCompact ? 5.0 : 7.0) : rowGap)]];
        prev = row;
    }
    [cs addObject:[prev.bottomAnchor constraintEqualToAnchor:root.bottomAnchor constant:-pad]];
    [NSLayoutConstraint activateConstraints:cs];
    self.view = root;
}

- (void)refreshStates {
    if (!self.tiles) return;
    if (self.brightnessSlider && !self.brightnessSlider.rbTracking) {
        self.brightnessSlider.value = rbq_brightnessGet();
    }
    for (NSUInteger k = 0; k < self.tiles.count && k < self.stateLabels.count; k++) {
        UILabel *lab = self.stateLabels[k];
        NSUInteger i = (NSUInteger)(self.tiles[k].tag - kRBQTileTag);
        if (i >= RBQCount) continue;
        if (!rbq_hasPersistentState(i)) { lab.text = @"点按"; continue; }
        BOOL on = rbq_readState(i);
        lab.text = on ? @"开" : @"关";
        lab.textColor = on ? [[UIColor colorWithRed:0.35 green:0.9 blue:0.55 alpha:1.0] colorWithAlphaComponent:0.95]
                           : [[UIColor whiteColor] colorWithAlphaComponent:0.55];
    }
}

#pragma mark brightness (0.6.26)

// 0.6.28: [UIScreen mainScreen].brightness = x does nothing inside SpringBoard
// on iOS 16 (the bar moved, the screen did not). Set it the way SpringBoard's
// own brightness code does: SBBrightnessController when it answers, and
// BackBoardServices' BKSDisplayBrightnessSet inside a brightness transaction,
// both resolved at run time. UIScreen stays only as the last fallback.
typedef void *(*RBQBKSTxnCreate)(CFAllocatorRef);
typedef void (*RBQBKSSet)(float, int);
typedef float (*RBQBKSGet)(void);

static void *rbq_bks(const char *sym) {
    static void *h;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        h = dlopen("/System/Library/PrivateFrameworks/BackBoardServices.framework/BackBoardServices", RTLD_LAZY);
    });
    return h ? dlsym(h, sym) : NULL;
}

static float rbq_brightnessGet(void) {
    RBQBKSGet get = (RBQBKSGet)rbq_bks("BKSDisplayBrightnessGetCurrent");
    if (get) {
        float v = get();
        if (isfinite(v) && v >= 0.0f && v <= 1.0f) return v;
    }
    return (float)[UIScreen mainScreen].brightness;
}

static void rbq_brightnessSet(float v) {
    v = MAX(0.0f, MIN(1.0f, v));
    BOOL done = NO;
    Class sbc = objc_getClass("SBBrightnessController");
    SEL shared = sel_registerName("sharedBrightnessController");
    if (sbc && [sbc respondsToSelector:shared]) {
        id ctl = ((id (*)(id, SEL))objc_msgSend)((id)sbc, shared);
        SEL set1 = sel_registerName("setBrightnessLevel:");
        SEL set2 = sel_registerName("_setBrightnessLevel:showHUD:");
        if ([ctl respondsToSelector:set1]) {
            ((void (*)(id, SEL, float))objc_msgSend)(ctl, set1, v);
            done = YES;
        } else if ([ctl respondsToSelector:set2]) {
            ((void (*)(id, SEL, float, BOOL))objc_msgSend)(ctl, set2, v, NO);
            done = YES;
        }
    }
    RBQBKSSet set = (RBQBKSSet)rbq_bks("BKSDisplayBrightnessSet");
    if (set) {
        RBQBKSTxnCreate mk = (RBQBKSTxnCreate)rbq_bks("BKSDisplayBrightnessTransactionCreate");
        void *txn = mk ? mk(kCFAllocatorDefault) : NULL;
        set(v, 1);
        if (txn) CFRelease((CFTypeRef)txn);
        done = YES;
    }
    if (!done) [UIScreen mainScreen].brightness = v;
}

- (UIView *)rbMakeBrightnessRow {
    UIStackView *row = [[UIStackView alloc] initWithFrame:CGRectZero];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.alignment = UIStackViewAlignmentCenter;
    row.spacing = 8.0;
    row.translatesAutoresizingMaskIntoConstraints = NO;
    UIImageSymbolConfiguration *cfg =
        [UIImageSymbolConfiguration configurationWithPointSize:13 weight:UIFontWeightSemibold];
    UIImageView *lo = [[UIImageView alloc] initWithImage:
                       [UIImage systemImageNamed:@"sun.min.fill" withConfiguration:cfg]];
    UIImageView *hi = [[UIImageView alloc] initWithImage:
                       [UIImage systemImageNamed:@"sun.max.fill" withConfiguration:cfg]];
    lo.tintColor = [[UIColor whiteColor] colorWithAlphaComponent:0.7];
    hi.tintColor = [UIColor whiteColor];
    for (UIImageView *iv in @[lo, hi]) {
        iv.contentMode = UIViewContentModeCenter;
        [iv setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    }
    RBQBrightnessBar *slider = [[RBQBrightnessBar alloc] initWithFrame:CGRectZero];
    slider.value = rbq_brightnessGet();
    [slider.heightAnchor constraintEqualToConstant:30.0].active = YES;
    [slider addTarget:self action:@selector(rbTileDown:) forControlEvents:UIControlEventTouchDown];
    [slider addTarget:self action:@selector(rbBrightnessChanged:) forControlEvents:UIControlEventValueChanged];
    [slider addTarget:self action:@selector(rbTileCancel:)
     forControlEvents:(UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel)];
    self.brightnessSlider = slider;
    [row addArrangedSubview:lo];
    [row addArrangedSubview:slider];
    [row addArrangedSubview:hi];
    return row;
}

- (void)rbBrightnessChanged:(RBQBrightnessBar *)slider {
    RBPrivacyArmInteraction();
    rbq_brightnessSet((float)slider.value);
}

#pragma mark touch — arm interaction so Reachability doesn't collapse mid-tap

- (void)rbTileDown:(UIControl *)sender {
    (void)sender;
    RBPrivacyArmInteraction();
}

- (void)rbTileUp:(UIControl *)sender {
    NSInteger idx = sender.tag - kRBQTileTag;
    if (idx < 0 || idx >= (NSInteger)RBQCount) { [self rbDisarm]; return; }

    UIImpactFeedbackGenerator *haptic =
        [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [haptic impactOccurred];
    NSUInteger k = (NSUInteger)idx;
    rbq_perform(k);
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        __strong typeof(self) strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf refreshStates];
    });
    [self rbDisarm];
}

- (void)rbTileCancel:(UIControl *)sender {
    (void)sender;
    [self rbDisarm];
}

- (void)rbDisarm {
    __weak typeof(self) weakSelf = self;
    NSUInteger gen = RBPrivacyInteractionGeneration();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        __strong typeof(self) strongSelf = weakSelf;
        if (strongSelf) RBPrivacyCancelInteractionIfCurrent(gen);
    });
}

@end
