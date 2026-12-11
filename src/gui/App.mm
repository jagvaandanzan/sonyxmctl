// sonyxmctl menu bar app: global hotkeys for listening modes, plus EQ, ambient
// level, Focus on Voice and Cinema.
//
// The GUI never touches the RFCOMM link. It is a client of the same daemon the
// CLI uses (`sonyxmctl.app --args daemon MAC`, see main.cpp), which it starts on
// demand. So a running daemon, the CLI wrapper and the GUI all share one
// connection, and CLI hotkeys keep working alongside the app.
//
// Global hotkeys use Carbon's RegisterEventHotKey: it needs no Accessibility
// permission and swallows the key press so it never reaches the focused app.
#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#import <ServiceManagement/ServiceManagement.h>

#include <string>
#include <fcntl.h>
#include <sys/file.h>
#include <unistd.h>

#include <mdr-c/Connection.h>
#include <mdr-c/Platform/PlatformMacOS.h>

#include "../Client.h"

// ---- small helpers ----------------------------------------------------------

static NSString* const kDeviceKey = @"device";
static NSString* const kShowModeTextKey = @"showModeText";
static NSString* const kHotKeyPrefix = @"hotkey.";

static void activateApp()
{
    if (@available(macOS 14, *))
        [NSApp activate];
    else
        [NSApp activateIgnoringOtherApps:YES];
}

// Parse the daemon's `key=value` lines.
static NSDictionary<NSString*, NSString*>* parseStatus(const std::string& s)
{
    NSMutableDictionary* d = [NSMutableDictionary dictionary];
    for (NSString* line in [@(s.c_str()) componentsSeparatedByString:@"\n"])
    {
        NSRange eq = [line rangeOfString:@"="];
        if (eq.location != NSNotFound)
            d[[line substringToIndex:eq.location]] = [line substringFromIndex:eq.location + 1];
    }
    return d;
}

// Ask the daemon to exit and wait until it no longer answers, so a following
// request starts a fresh one instead of racing the old one's shutdown.
static void stopDaemonAndWait()
{
    std::string r;
    if (clientRequest("stop", r, 3) == 3)
        return;
    for (int i = 0; i < 30 && clientRequest("ping", r, 1) != 3; ++i)
        usleep(100 * 1000);
}

// ---- actions a hotkey can trigger ------------------------------------------

typedef struct
{
    NSString* ident;
    NSString* title;
} HotKeyAction;

static const HotKeyAction kActions[] = {
    {@"cycle", @"Switch Noise Cancelling ↔ Ambient"},
    {@"nc", @"Noise Cancelling"},
    {@"ambient", @"Ambient Sound"},
    {@"off", @"Off"},
    {@"voice", @"Toggle Focus on Voice"},
    {@"cinema", @"Toggle Cinema"},
    {@"eqnext", @"Next EQ Preset"},
};
static const int kNumActions = sizeof(kActions) / sizeof(kActions[0]);

// ---- EQ presets (EqPresetId in ProtocolV2T1.hpp) ----------------------------

typedef struct
{
    int ident;
    NSString* name;
} EqPreset;

static const EqPreset kEqPresets[] = {
    {0x00, @"Off"},       {0x10, @"Bright"},    {0x11, @"Excited"},   {0x12, @"Mellow"},
    {0x13, @"Relaxed"},   {0x14, @"Vocal"},     {0x15, @"Treble Boost"}, {0x16, @"Bass Boost"},
    {0x17, @"Speech"},    {0x01, @"Rock"},      {0x02, @"Pop"},       {0x03, @"Jazz"},
    {0x04, @"Dance"},     {0x05, @"EDM"},       {0x06, @"R&B/Hip-Hop"}, {0x07, @"Acoustic"},
    {0x30, @"Heavy"},     {0x31, @"Clear"},     {0x32, @"Hard"},      {0x33, @"Soft"},
    {0x20, @"Gaming"},    {0x21, @"FPS 1"},     {0x22, @"FPS 2"},     {0x23, @"FPS 3"},
    {0xA0, @"Manual"},    {0xA1, @"Custom 1"},  {0xA2, @"Custom 2"},  {0xA3, @"Custom 3"},
    {0xA4, @"Custom 4"},  {0xA5, @"Custom 5"},
};
static const int kNumEqPresets = sizeof(kEqPresets) / sizeof(kEqPresets[0]);
// The presets each generation accepts (others are silently refused), as the
// Sony app offers them; the menu, the window and "Next EQ Preset" use these.
// 10-band (WH-1000XM6): verified on-device. 5-band (XM5 era): the classic set.
static NSArray<NSNumber*>* eqPresetList(NSUInteger bandCount)
{
    if (bandCount == 10)
        return @[ @0x00, @0x30, @0x31, @0x32, @0x33, @0xA0, @0xA1, @0xA2 ];
    return @[ @0x00, @0x10, @0x11, @0x12, @0x13, @0x14, @0x15, @0x16, @0x17, @0xA0, @0xA1, @0xA2 ];
}

static NSUInteger bandCountOf(NSDictionary<NSString*, NSString*>* st)
{
    return st[@"eqbands"].length ? [st[@"eqbands"] componentsSeparatedByString:@","].count : 0;
}

static NSString* eqPresetName(int ident)
{
    for (int i = 0; i < kNumEqPresets; ++i)
        if (kEqPresets[i].ident == ident)
            return kEqPresets[i].name;
    return [NSString stringWithFormat:@"Preset 0x%02X", ident];
}

// ---- key combo naming -------------------------------------------------------

static NSString* keyName(UInt16 code)
{
    switch (code)
    {
    case kVK_Return: return @"↩";
    case kVK_Tab: return @"⇥";
    case kVK_Space: return @"Space";
    case kVK_Delete: return @"⌫";
    case kVK_ForwardDelete: return @"⌦";
    case kVK_Escape: return @"⎋";
    case kVK_LeftArrow: return @"←";
    case kVK_RightArrow: return @"→";
    case kVK_UpArrow: return @"↑";
    case kVK_DownArrow: return @"↓";
    case kVK_Home: return @"↖";
    case kVK_End: return @"↘";
    case kVK_PageUp: return @"⇞";
    case kVK_PageDown: return @"⇟";
    case kVK_F1: return @"F1";
    case kVK_F2: return @"F2";
    case kVK_F3: return @"F3";
    case kVK_F4: return @"F4";
    case kVK_F5: return @"F5";
    case kVK_F6: return @"F6";
    case kVK_F7: return @"F7";
    case kVK_F8: return @"F8";
    case kVK_F9: return @"F9";
    case kVK_F10: return @"F10";
    case kVK_F11: return @"F11";
    case kVK_F12: return @"F12";
    case kVK_F13: return @"F13";
    case kVK_F14: return @"F14";
    case kVK_F15: return @"F15";
    case kVK_F16: return @"F16";
    case kVK_F17: return @"F17";
    case kVK_F18: return @"F18";
    case kVK_F19: return @"F19";
    case kVK_F20: return @"F20";
    default: break;
    }
    // Ask the current keyboard layout what character the key produces.
    TISInputSourceRef src = TISCopyCurrentKeyboardLayoutInputSource();
    CFDataRef data = src ? (CFDataRef)TISGetInputSourceProperty(src, kTISPropertyUnicodeKeyLayoutData) : NULL;
    if (!data)
    {
        if (src)
            CFRelease(src);
        src = TISCopyCurrentASCIICapableKeyboardLayoutInputSource();
        data = src ? (CFDataRef)TISGetInputSourceProperty(src, kTISPropertyUnicodeKeyLayoutData) : NULL;
    }
    NSString* name = nil;
    if (data)
    {
        UInt32 dead = 0;
        UniChar chars[4];
        UniCharCount len = 0;
        if (UCKeyTranslate((const UCKeyboardLayout*)CFDataGetBytePtr(data), code, kUCKeyActionDisplay, 0,
                           LMGetKbdType(), kUCKeyTranslateNoDeadKeysBit, &dead, 4, &len, chars) == noErr &&
            len > 0)
            name = [[NSString stringWithCharacters:chars length:len] uppercaseString];
    }
    if (src)
        CFRelease(src);
    return name ?: [NSString stringWithFormat:@"Key %d", code];
}

static BOOL isFunctionKey(UInt16 code)
{
    static const UInt16 fkeys[] = {kVK_F1,  kVK_F2,  kVK_F3,  kVK_F4,  kVK_F5,  kVK_F6,  kVK_F7,
                                   kVK_F8,  kVK_F9,  kVK_F10, kVK_F11, kVK_F12, kVK_F13, kVK_F14,
                                   kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20};
    for (UInt16 f : fkeys)
        if (f == code)
            return YES;
    return NO;
}

static const NSEventModifierFlags kModMask = NSEventModifierFlagControl | NSEventModifierFlagOption |
                                             NSEventModifierFlagShift | NSEventModifierFlagCommand;

static NSString* comboName(UInt16 code, NSEventModifierFlags mods)
{
    NSMutableString* s = [NSMutableString string];
    if (mods & NSEventModifierFlagControl) [s appendString:@"⌃"];
    if (mods & NSEventModifierFlagOption) [s appendString:@"⌥"];
    if (mods & NSEventModifierFlagShift) [s appendString:@"⇧"];
    if (mods & NSEventModifierFlagCommand) [s appendString:@"⌘"];
    [s appendString:keyName(code)];
    return s;
}

static UInt32 carbonMods(NSEventModifierFlags mods)
{
    UInt32 m = 0;
    if (mods & NSEventModifierFlagControl) m |= controlKey;
    if (mods & NSEventModifierFlagOption) m |= optionKey;
    if (mods & NSEventModifierFlagShift) m |= shiftKey;
    if (mods & NSEventModifierFlagCommand) m |= cmdKey;
    return m;
}

// ---- hotkey storage ----------------------------------------------------------

@interface HotKey : NSObject
@property UInt16 keyCode;
@property NSEventModifierFlags mods;
+ (instancetype)forAction:(NSString*)ident;
- (void)saveForAction:(NSString*)ident;
+ (void)clearForAction:(NSString*)ident;
- (NSString*)name;
@end

@implementation HotKey
+ (instancetype)forAction:(NSString*)ident
{
    NSDictionary* d = [NSUserDefaults.standardUserDefaults dictionaryForKey:[kHotKeyPrefix stringByAppendingString:ident]];
    if (!d[@"code"])
        return nil;
    HotKey* k = [HotKey new];
    k.keyCode = [d[@"code"] unsignedShortValue];
    k.mods = [d[@"mods"] unsignedIntegerValue] & kModMask;
    return k;
}
- (void)saveForAction:(NSString*)ident
{
    [NSUserDefaults.standardUserDefaults setObject:@{@"code" : @(self.keyCode), @"mods" : @(self.mods)}
                                            forKey:[kHotKeyPrefix stringByAppendingString:ident]];
}
+ (void)clearForAction:(NSString*)ident
{
    [NSUserDefaults.standardUserDefaults removeObjectForKey:[kHotKeyPrefix stringByAppendingString:ident]];
}
- (NSString*)name
{
    return comboName(self.keyCode, self.mods);
}
- (BOOL)isEqual:(id)o
{
    return [o isKindOfClass:HotKey.class] && ((HotKey*)o).keyCode == self.keyCode && ((HotKey*)o).mods == self.mods;
}
- (NSUInteger)hash
{
    return self.keyCode ^ (self.mods << 8);
}
@end

// ---- shortcut recorder control ----------------------------------------------

@class HotKeyRecorder;
@protocol HotKeyRecorderDelegate
- (void)recorderDidBeginRecording:(HotKeyRecorder*)r;
- (void)recorder:(HotKeyRecorder*)r didFinishWith:(HotKey*)key cleared:(BOOL)cleared;
@end

@interface HotKeyRecorder : NSButton
@property(copy) NSString* actionIdent;
@property(weak) id<HotKeyRecorderDelegate> recorderDelegate;
@property(nonatomic, strong) HotKey* hotKey;
- (void)cancelRecording;
@end

@implementation HotKeyRecorder
{
    id _monitor;
}
- (instancetype)initWithAction:(NSString*)ident
{
    if ((self = [super initWithFrame:NSMakeRect(0, 0, 150, 24)]))
    {
        _actionIdent = [ident copy];
        self.bezelStyle = NSBezelStyleRounded;
        self.target = self;
        self.action = @selector(toggleRecording:);
        [self.widthAnchor constraintEqualToConstant:150].active = YES;
        [self refreshTitle];
    }
    return self;
}
- (void)setHotKey:(HotKey*)hotKey
{
    _hotKey = hotKey;
    [self refreshTitle];
}
- (void)refreshTitle
{
    if (_monitor)
        self.title = @"Type shortcut…";
    else
        self.title = self.hotKey ? self.hotKey.name : @"Record Shortcut";
}
- (void)toggleRecording:(id)sender
{
    if (_monitor)
    {
        [self cancelRecording];
        return;
    }
    [self.recorderDelegate recorderDidBeginRecording:self];
    __weak HotKeyRecorder* weakSelf = self;
    _monitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown
                                                     handler:^NSEvent*(NSEvent* e) {
                                                         return [weakSelf handleKey:e] ? nil : e;
                                                     }];
    [self refreshTitle];
}
- (BOOL)handleKey:(NSEvent*)e
{
    NSEventModifierFlags mods = e.modifierFlags & kModMask;
    UInt16 code = e.keyCode;
    if (code == kVK_Escape && !mods)
    {
        [self cancelRecording];
        return YES;
    }
    if ((code == kVK_Delete || code == kVK_ForwardDelete) && !mods)
    {
        [self stopMonitor];
        self.hotKey = nil;
        [self.recorderDelegate recorder:self didFinishWith:nil cleared:YES];
        return YES;
    }
    // Plain keys would hijack typing everywhere: insist on ⌃/⌥/⌘, except F-keys.
    if (!(mods & (NSEventModifierFlagControl | NSEventModifierFlagOption | NSEventModifierFlagCommand)) &&
        !isFunctionKey(code))
    {
        NSBeep();
        return YES;
    }
    HotKey* k = [HotKey new];
    k.keyCode = code;
    k.mods = mods;
    [self stopMonitor];
    self.hotKey = k;
    [self.recorderDelegate recorder:self didFinishWith:k cleared:NO];
    return YES;
}
- (void)stopMonitor
{
    if (_monitor)
        [NSEvent removeMonitor:_monitor];
    _monitor = nil;
    [self refreshTitle];
}
- (void)cancelRecording
{
    if (!_monitor)
        return;
    [self stopMonitor];
    [self.recorderDelegate recorder:self didFinishWith:self.hotKey cleared:NO];
}
@end

// ---- the app ---------------------------------------------------------------

@interface AppController : NSObject <NSApplicationDelegate, NSMenuDelegate, HotKeyRecorderDelegate, NSWindowDelegate>
@property(class, readonly) AppController* shared;
- (void)hotKeyFired:(UInt32)index;
@end

static OSStatus onHotKey(EventHandlerCallRef, EventRef event, void*)
{
    EventHotKeyID hk;
    if (GetEventParameter(event, kEventParamDirectObject, typeEventHotKeyID, NULL, sizeof(hk), NULL, &hk) == noErr)
        [AppController.shared hotKeyFired:hk.id];
    return noErr;
}

@implementation AppController
{
    NSStatusItem* _statusItem;
    NSMenu* _menu;
    dispatch_queue_t _q; // all daemon traffic, serialized
    NSDictionary<NSString*, NSString*>* _status;
    BOOL _pollInFlight;
    BOOL _busy;          // a command is in flight
    NSString* _lastError;
    EventHotKeyRef _hotKeyRefs[kNumActions];
    NSMutableSet<NSString*>* _conflicts; // actions whose hotkey another app owns

    // Settings window
    NSWindow* _settings;
    NSPopUpButton* _devicePopup;
    NSMutableArray<HotKeyRecorder*>* _recorders;
    NSTextField* _conflictLabel;
    NSButton* _loginCheckbox;

    // Equalizer window
    NSWindow* _eqWindow;
    NSPopUpButton* _eqPresetPopup;
    NSStackView* _eqBandStack;
    NSMutableArray<NSSlider*>* _eqSliders; // [clear bass,] bands...
    NSMutableArray<NSTextField*>* _eqValueLabels;
    NSTextField* _eqMessage;
    BOOL _eqHasClearBass;
    NSUInteger _eqBandCount;
    NSDate* _eqEditedAt; // ignore status echoes right after a local edit
}

static AppController* gShared;
+ (AppController*)shared
{
    return gShared;
}

- (void)applicationDidFinishLaunching:(NSNotification*)n
{
    gShared = self;
    _q = dispatch_queue_create("sonyxmctl.daemon", DISPATCH_QUEUE_SERIAL);
    _conflicts = [NSMutableSet set];
    [NSUserDefaults.standardUserDefaults registerDefaults:@{kShowModeTextKey : @YES}];
    [self buildMainMenu];

    _statusItem = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
    _statusItem.button.imagePosition = NSImageLeading;
    _statusItem.behavior = NSStatusItemBehaviorTerminationOnRemoval;
    _menu = [NSMenu new];
    _menu.delegate = self;
    _statusItem.menu = _menu;
    [self updateStatusButton];

    EventTypeSpec spec = {kEventClassKeyboard, kEventHotKeyPressed};
    InstallApplicationEventHandler(&onHotKey, 1, &spec, NULL, NULL);
    [self registerHotKeys];

    if (![self device])
        [self showSettings:nil];
    else
        [self send:@"ping" refresh:YES];

    [NSTimer scheduledTimerWithTimeInterval:5 target:self selector:@selector(poll) userInfo:nil repeats:YES];
}

// Standard Edit menu so ⌘C/⌘V/⌘A work in the windows of this menu-less app.
- (void)buildMainMenu
{
    NSMenu* main = [NSMenu new];
    NSMenuItem* appItem = [main addItemWithTitle:@"" action:nil keyEquivalent:@""];
    NSMenu* appMenu = [NSMenu new];
    [appMenu addItemWithTitle:@"Close Window" action:@selector(performClose:) keyEquivalent:@"w"];
    [appMenu addItemWithTitle:@"Quit" action:@selector(quit:) keyEquivalent:@"q"];
    appItem.submenu = appMenu;
    NSMenuItem* editItem = [main addItemWithTitle:@"Edit" action:nil keyEquivalent:@""];
    NSMenu* edit = [[NSMenu alloc] initWithTitle:@"Edit"];
    [edit addItemWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@"c"];
    [edit addItemWithTitle:@"Paste" action:@selector(paste:) keyEquivalent:@"v"];
    [edit addItemWithTitle:@"Select All" action:@selector(selectAll:) keyEquivalent:@"a"];
    editItem.submenu = edit;
    NSApp.mainMenu = main;
}

- (NSString*)device
{
    NSString* d = [NSUserDefaults.standardUserDefaults stringForKey:kDeviceKey];
    return d.length ? d : nil;
}

// ---- daemon traffic ------------------------------------------------------

// Start the daemon through LaunchServices (classic Bluetooth on macOS 26 only
// works for LaunchServices-launched apps). The helper is sonyxmctl.app, embedded
// in this bundle; -n so a CLI-started copy can't swallow the launch. Called on _q.
- (BOOL)startDaemonForDevice:(NSString*)mac error:(NSString**)err
{
    NSString* log = [NSHomeDirectory() stringByAppendingPathComponent:@".sonyxmctl.log"];
    NSTask* t = [NSTask new];
    t.executableURL = [NSURL fileURLWithPath:@"/usr/bin/open"];
    NSString* helper = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"Contents/Helpers/sonyxmctl.app"];
    t.arguments = @[ @"-n", helper, @"--stderr", log, @"--args", @"daemon", mac ];
    NSError* e = nil;
    if (![t launchAndReturnError:&e])
    {
        *err = e.localizedDescription;
        return NO;
    }
    [t waitUntilExit];
    // It binds the socket before connecting Bluetooth.
    for (int i = 0; i < 50; ++i)
    {
        std::string resp;
        if (clientRequest("ping", resp, 2) != 3)
            return YES;
        usleep(100 * 1000);
    }
    *err = @"The background helper did not start. See ~/.sonyxmctl.log.";
    return NO;
}

// Run `cmd` against the daemon, starting it if needed. Called on _q.
- (int)request:(NSString*)cmd response:(std::string&)resp timeout:(int)timeout
{
    int rc = clientRequest(cmd.UTF8String, resp, timeout);
    if (rc != 3)
        return rc;
    NSString* mac = [self device];
    if (!mac)
    {
        resp = "error: choose your headphones in Settings";
        return 1;
    }
    NSString* err = nil;
    if (![self startDaemonForDevice:mac error:&err])
    {
        resp = std::string("error: ") + err.UTF8String;
        return 1;
    }
    return clientRequest(cmd.UTF8String, resp, timeout);
}

// Fire a command; then (optionally) refresh state. Result shows in the menu.
- (void)send:(NSString*)cmd refresh:(BOOL)refresh
{
    _busy = YES;
    [self updateStatusButton];
    dispatch_async(_q, ^{
        std::string resp;
        int rc = [self request:cmd response:resp timeout:30];
        NSString* err = rc == 0 ? nil : @(resp.c_str());
        std::string st;
        BOOL haveStatus = refresh && clientRequest("status", st, 5) == 0;
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_busy = NO;
            if (![cmd isEqualToString:@"ping"])
                self->_lastError = err;
            if (haveStatus)
                [self applyStatus:parseStatus(st)];
            [self updateStatusButton];
        });
    });
}

- (void)poll
{
    if (_pollInFlight || _busy)
        return;
    _pollInFlight = YES;
    dispatch_async(_q, ^{
        std::string st;
        int rc = clientRequest("status", st, 3);
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_pollInFlight = NO;
            if (rc == 0)
                [self applyStatus:parseStatus(st)];
            else if (rc == 3)
                [self applyStatus:@{@"connected" : @"0", @"daemon" : @"0"}];
            // rc == 1 (no reply in time): the daemon is busy reconnecting; keep the old state.
        });
    });
}

- (void)applyStatus:(NSDictionary<NSString*, NSString*>*)st
{
    _status = st;
    // A daemon serving other headphones (e.g. started by the CLI): hand over.
    NSString* target = st[@"target"], *mac = [self device];
    if (target.length && mac && [target caseInsensitiveCompare:mac] != NSOrderedSame)
    {
        _status = @{@"connected" : @"0"};
        dispatch_async(_q, ^{
            stopDaemonAndWait();
        });
        [self send:@"ping" refresh:YES];
    }
    [self updateStatusButton];
    [self refreshEqWindow];
}

- (BOOL)connected
{
    return [_status[@"connected"] isEqualToString:@"1"];
}

// ---- status item -----------------------------------------------------------

- (void)updateStatusButton
{
    NSString* mode = [self connected] ? _status[@"mode"] : nil;
    NSString* symbol = @"headphones";
    NSString* text = @"";
    if ([mode isEqualToString:@"nc"])
        text = @"NC";
    else if ([mode isEqualToString:@"ambient"])
        text = @"AMB";
    else if ([mode isEqualToString:@"off"])
        text = @"OFF";
    NSImage* img = [NSImage imageWithSystemSymbolName:symbol accessibilityDescription:@"Headphones"];
    [img setTemplate:YES];
    NSStatusBarButton* b = _statusItem.button;
    b.image = img;
    b.appearsDisabled = !mode;
    BOOL showText = [NSUserDefaults.standardUserDefaults boolForKey:kShowModeTextKey];
    b.title = showText && text.length ? [@" " stringByAppendingString:text] : @"";
    b.font = [NSFont monospacedDigitSystemFontOfSize:NSFont.smallSystemFontSize weight:NSFontWeightMedium];
    b.toolTip = mode ? [NSString stringWithFormat:@"%@ · %@", _status[@"model"] ?: @"Headphones", text]
                     : @"Headphones not connected";
}

- (NSMenuItem*)item:(NSString*)title action:(SEL)sel
{
    NSMenuItem* it = [[NSMenuItem alloc] initWithTitle:title action:sel keyEquivalent:@""];
    it.target = self;
    return it;
}

// Show an action's hotkey next to its menu item (and let it fire while the menu is open).
- (void)attachHotKey:(NSString*)ident to:(NSMenuItem*)it
{
    HotKey* k = [HotKey forAction:ident];
    if (!k)
        return;
    NSString* ch = nil;
    if (isFunctionKey(k.keyCode))
    {
        static const UInt16 fkeys[] = {kVK_F1,  kVK_F2,  kVK_F3,  kVK_F4,  kVK_F5,  kVK_F6,  kVK_F7,
                                       kVK_F8,  kVK_F9,  kVK_F10, kVK_F11, kVK_F12, kVK_F13, kVK_F14,
                                       kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20};
        for (int i = 0; i < 20; ++i)
            if (fkeys[i] == k.keyCode)
            {
                unichar c = NSF1FunctionKey + i;
                ch = [NSString stringWithCharacters:&c length:1];
            }
    }
    else
    {
        NSString* name = keyName(k.keyCode);
        if (name.length == 1)
            ch = name.lowercaseString;
    }
    if (!ch)
        return;
    it.keyEquivalent = ch;
    it.keyEquivalentModifierMask = k.mods;
}

- (void)menuNeedsUpdate:(NSMenu*)menu
{
    if (menu != _menu)
        return;
    [menu removeAllItems];
    [self poll];
    BOOL on = [self connected];
    NSDictionary<NSString*, NSString*>* st = _status;

    // Header
    NSString* header;
    if (on)
    {
        NSString* batt = st[@"battery"].length ? [NSString stringWithFormat:@"  ·  %@%%%@", st[@"battery"],
                                                                       [st[@"charging"] isEqualToString:@"1"] ? @" ⚡︎" : @""]
                                               : @"";
        header = [NSString stringWithFormat:@"%@%@", st[@"model"].length ? st[@"model"] : @"Headphones", batt];
    }
    else if (![self device])
        header = @"No headphones selected";
    else if ([st[@"daemon"] isEqualToString:@"0"])
        header = @"Not connected";
    else
        header = @"Connecting…";
    NSMenuItem* h = [[NSMenuItem alloc] initWithTitle:header action:nil keyEquivalent:@""];
    h.enabled = NO;
    [menu addItem:h];
    if (_lastError)
    {
        NSMenuItem* e = [[NSMenuItem alloc] initWithTitle:_lastError action:nil keyEquivalent:@""];
        e.enabled = NO;
        e.image = [NSImage imageWithSystemSymbolName:@"exclamationmark.triangle" accessibilityDescription:nil];
        [menu addItem:e];
    }
    [menu addItem:NSMenuItem.separatorItem];

    // Listening mode
    NSString* mode = on ? st[@"mode"] : nil;
    struct { NSString* ident; NSString* title; NSString* symbol; } modes[] = {
        {@"nc", @"Noise Cancelling", @"ear.and.waveform"},
        {@"ambient", @"Ambient Sound", @"waveform"},
        {@"off", @"Off", @"speaker"},
    };
    for (auto& m : modes)
    {
        NSMenuItem* it = [self item:m.title action:@selector(modeItem:)];
        it.representedObject = m.ident;
        it.state = [mode isEqualToString:m.ident] ? NSControlStateValueOn : NSControlStateValueOff;
        [self attachHotKey:m.ident to:it];
        [menu addItem:it];
    }
    NSMenuItem* cyc = [self item:@"Switch NC ↔ Ambient" action:@selector(modeItem:)];
    cyc.representedObject = @"cycle";
    [self attachHotKey:@"cycle" to:cyc];
    [menu addItem:cyc];

    // Ambient level slider
    if (on && [mode isEqualToString:@"ambient"])
    {
        NSMenuItem* lvl = [[NSMenuItem alloc] init];
        lvl.view = [self ambientSliderView:st[@"ambient"].intValue];
        [menu addItem:lvl];
        NSMenuItem* voice = [self item:@"Focus on Voice" action:@selector(toggleVoice:)];
        voice.state = [st[@"voice"] isEqualToString:@"1"] ? NSControlStateValueOn : NSControlStateValueOff;
        [self attachHotKey:@"voice" to:voice];
        [menu addItem:voice];
    }
    [menu addItem:NSMenuItem.separatorItem];

    // Sound
    NSMenuItem* cinema = [self item:@"Cinema (Spatial Upmix)" action:@selector(toggleCinema:)];
    cinema.state = [st[@"cinema"] isEqualToString:@"1"] ? NSControlStateValueOn : NSControlStateValueOff;
    [self attachHotKey:@"cinema" to:cinema];
    [menu addItem:cinema];

    NSMenuItem* eq = [self item:@"Equalizer" action:nil];
    NSMenu* eqMenu = [NSMenu new];
    int cur = on && st[@"eq"].length ? st[@"eq"].intValue : -1;
    NSArray<NSNumber*>* presets = eqPresetList(bandCountOf(st));
    for (NSNumber* num in presets)
    {
        int id = num.intValue;
        NSMenuItem* p = [self item:eqPresetName(id) action:@selector(eqPresetItem:)];
        p.tag = id;
        p.state = cur == id ? NSControlStateValueOn : NSControlStateValueOff;
        [eqMenu addItem:p];
    }
    BOOL listed = cur < 0;
    listed |= [presets containsObject:@(cur)];
    if (!listed) // e.g. a User preset chosen in the Sony app
    {
        NSMenuItem* p = [self item:eqPresetName(cur) action:@selector(eqPresetItem:)];
        p.tag = cur;
        p.state = NSControlStateValueOn;
        [eqMenu addItem:p];
    }
    [eqMenu addItem:NSMenuItem.separatorItem];
    NSMenuItem* next = [self item:@"Next Preset" action:@selector(eqNext:)];
    [self attachHotKey:@"eqnext" to:next];
    [eqMenu addItem:next];
    [eqMenu addItem:[self item:@"Customize…" action:@selector(showEqualizer:)]];
    eq.submenu = eqMenu;
    eq.title = cur >= 0 ? [NSString stringWithFormat:@"Equalizer: %@", eqPresetName(cur)] : @"Equalizer";
    [menu addItem:eq];

    if (!on)
        for (NSMenuItem* it in menu.itemArray)
            if (it.action == @selector(toggleCinema:) || it.submenu == eqMenu)
                it.enabled = NO;
    [menu addItem:NSMenuItem.separatorItem];

    NSMenuItem* settings = [self item:@"Settings…" action:@selector(showSettings:)];
    settings.keyEquivalent = @",";
    [menu addItem:settings];
    if ([st[@"daemon"] isEqualToString:@"0"] || !st)
        [menu addItem:[self item:@"Connect" action:@selector(connect:)]];
    else
    {
        NSMenuItem* rel = [self item:@"Disconnect" action:@selector(releaseHeadphones:)];
        rel.toolTip = @"Release the headphones so the Sony app or another computer can control them. "
                      @"The next shortcut press reconnects.";
        [menu addItem:rel];
    }
    NSMenuItem* quit = [self item:@"Quit" action:@selector(quit:)];
    quit.keyEquivalent = @"q";
    [menu addItem:quit];
}

- (NSView*)ambientSliderView:(int)level
{
    NSView* v = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 240, 30)];
    NSTextField* label = [NSTextField labelWithString:@"Level"];
    label.frame = NSMakeRect(20, 6, 40, 16);
    label.textColor = NSColor.secondaryLabelColor;
    NSSlider* s = [NSSlider sliderWithValue:level minValue:1 maxValue:20 target:self action:@selector(ambientSlider:)];
    s.frame = NSMakeRect(62, 4, 140, 22);
    s.numberOfTickMarks = 20;
    s.allowsTickMarkValuesOnly = YES;
    s.controlSize = NSControlSizeSmall;
    NSTextField* val = [NSTextField labelWithString:[NSString stringWithFormat:@"%d", level]];
    val.frame = NSMakeRect(206, 6, 26, 16);
    val.tag = 1;
    [v addSubview:label];
    [v addSubview:s];
    [v addSubview:val];
    return v;
}

// ---- menu actions ----------------------------------------------------------

- (void)modeItem:(NSMenuItem*)it
{
    [self runAction:it.representedObject];
}

- (void)toggleVoice:(id)sender
{
    [self runAction:@"voice"];
}

- (void)toggleCinema:(id)sender
{
    [self runAction:@"cinema"];
}

- (void)eqNext:(id)sender
{
    [self runAction:@"eqnext"];
}

- (void)eqPresetItem:(NSMenuItem*)it
{
    [self send:[NSString stringWithFormat:@"set eq %ld", (long)it.tag] refresh:YES];
}

- (void)ambientSlider:(NSSlider*)s
{
    for (NSView* sub in s.superview.subviews)
        if (sub.tag == 1 && [sub isKindOfClass:NSTextField.class])
            ((NSTextField*)sub).stringValue = [NSString stringWithFormat:@"%d", s.intValue];
    if (NSApp.currentEvent.type == NSEventTypeLeftMouseUp)
        [self send:[NSString stringWithFormat:@"set ambient %d", s.intValue] refresh:YES];
}

- (void)connect:(id)sender
{
    _lastError = nil;
    [self send:@"ping" refresh:YES];
}

- (void)releaseHeadphones:(id)sender
{
    dispatch_async(_q, ^{
        std::string r;
        clientRequest("stop", r, 3);
        dispatch_async(dispatch_get_main_queue(), ^{
            [self applyStatus:@{@"connected" : @"0", @"daemon" : @"0"}];
        });
    });
}

- (void)quit:(id)sender
{
    // Release the headphones on the way out, so they're free for the phone.
    std::string r;
    clientRequest("stop", r, 3);
    [NSApp terminate:nil];
}

// The single entry point for every action, from hotkeys and the menu alike.
- (void)runAction:(NSString*)ident
{
    _lastError = nil;
    if ([ident isEqualToString:@"voice"])
    {
        BOOL on = [_status[@"voice"] isEqualToString:@"1"];
        [self send:[NSString stringWithFormat:@"set voice %d", on ? 0 : 1] refresh:YES];
    }
    else if ([ident isEqualToString:@"eqnext"])
    {
        int cur = _status[@"eq"].length ? _status[@"eq"].intValue : -1;
        NSArray<NSNumber*>* list = eqPresetList(bandCountOf(_status));
        NSUInteger i = [list indexOfObject:@(cur)];
        int next = (i == NSNotFound ? list[0] : list[(i + 1) % list.count]).intValue;
        [self send:[NSString stringWithFormat:@"set eq %d", next] refresh:YES];
    }
    else
        [self send:ident refresh:YES];
}

// ---- hotkeys ---------------------------------------------------------------

- (void)unregisterHotKeys
{
    for (int i = 0; i < kNumActions; ++i)
        if (_hotKeyRefs[i])
        {
            UnregisterEventHotKey(_hotKeyRefs[i]);
            _hotKeyRefs[i] = NULL;
        }
}

- (void)registerHotKeys
{
    [self unregisterHotKeys];
    [_conflicts removeAllObjects];
    for (int i = 0; i < kNumActions; ++i)
    {
        HotKey* k = [HotKey forAction:kActions[i].ident];
        if (!k)
            continue;
        EventHotKeyID hkid = {'sxmc', (UInt32)i};
        if (RegisterEventHotKey(k.keyCode, carbonMods(k.mods), hkid, GetApplicationEventTarget(), 0,
                                &_hotKeyRefs[i]) != noErr)
        {
            _hotKeyRefs[i] = NULL;
            [_conflicts addObject:kActions[i].ident];
        }
    }
    [self refreshConflictLabel];
}

- (void)hotKeyFired:(UInt32)index
{
    if (index < (UInt32)kNumActions)
        [self runAction:kActions[index].ident];
}

- (void)recorderDidBeginRecording:(HotKeyRecorder*)r
{
    // Let the combo reach the recorder even if it's already bound.
    for (HotKeyRecorder* other in _recorders)
        if (other != r)
            [other cancelRecording];
    [self unregisterHotKeys];
}

- (void)recorder:(HotKeyRecorder*)r didFinishWith:(HotKey*)key cleared:(BOOL)cleared
{
    if (cleared)
        [HotKey clearForAction:r.actionIdent];
    else if (key)
    {
        // One combo, one action: steal it from any other action.
        for (HotKeyRecorder* other in _recorders)
            if (other != r && [other.hotKey isEqual:key])
            {
                [HotKey clearForAction:other.actionIdent];
                other.hotKey = nil;
            }
        [key saveForAction:r.actionIdent];
    }
    [self registerHotKeys];
}

- (void)refreshConflictLabel
{
    if (!_conflictLabel)
        return;
    NSMutableArray* names = [NSMutableArray array];
    for (int i = 0; i < kNumActions; ++i)
        if ([_conflicts containsObject:kActions[i].ident])
            [names addObject:[HotKey forAction:kActions[i].ident].name];
    _conflictLabel.stringValue =
        names.count ? [NSString stringWithFormat:@"⚠︎ Already used by another app: %@",
                                                 [names componentsJoinedByString:@", "]]
                    : @"";
    _conflictLabel.hidden = names.count == 0;
}

// ---- settings window -------------------------------------------------------

- (void)showSettings:(id)sender
{
    if (!_settings)
        [self buildSettings];
    [self reloadDevices:nil];
    _loginCheckbox.state = SMAppService.mainAppService.status == SMAppServiceStatusEnabled ? NSControlStateValueOn
                                                                                           : NSControlStateValueOff;
    [_settings center];
    [_settings makeKeyAndOrderFront:nil];
    activateApp();
}

- (void)buildSettings
{
    _settings = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 460, 400)
                                            styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
                                              backing:NSBackingStoreBuffered
                                                defer:NO];
    _settings.title = @"XMControl Settings";
    _settings.releasedWhenClosed = NO;
    _settings.delegate = self;

    NSTextField* (^section)(NSString*) = ^(NSString* t) {
        NSTextField* f = [NSTextField labelWithString:t];
        f.font = [NSFont boldSystemFontOfSize:NSFont.systemFontSize];
        return f;
    };

    // Device
    _devicePopup = [NSPopUpButton new];
    _devicePopup.target = self;
    _devicePopup.action = @selector(deviceChosen:);
    [_devicePopup.widthAnchor constraintGreaterThanOrEqualToConstant:260].active = YES;
    NSButton* refresh = [NSButton buttonWithImage:[NSImage imageWithSystemSymbolName:@"arrow.clockwise"
                                                            accessibilityDescription:@"Refresh"]
                                           target:self
                                           action:@selector(reloadDevices:)];
    refresh.bezelStyle = NSBezelStyleRounded;
    NSStackView* devRow = [NSStackView stackViewWithViews:@[ [NSTextField labelWithString:@"Headphones:"], _devicePopup, refresh ]];

    // Shortcuts
    _recorders = [NSMutableArray array];
    NSMutableArray* rows = [NSMutableArray array];
    for (int i = 0; i < kNumActions; ++i)
    {
        HotKeyRecorder* r = [[HotKeyRecorder alloc] initWithAction:kActions[i].ident];
        r.hotKey = [HotKey forAction:kActions[i].ident];
        r.recorderDelegate = self;
        [_recorders addObject:r];
        NSTextField* label = [NSTextField labelWithString:kActions[i].title];
        [rows addObject:@[ label, r ]];
    }
    NSGridView* grid = [NSGridView gridViewWithViews:rows];
    grid.rowSpacing = 6;
    grid.columnSpacing = 12;
    [grid columnAtIndex:0].xPlacement = NSGridCellPlacementTrailing;
    for (NSInteger i = 0; i < grid.numberOfRows; ++i)
        [grid rowAtIndex:i].yPlacement = NSGridCellPlacementCenter;

    NSTextField* hint = [NSTextField wrappingLabelWithString:
        @"Click a button, then press the keys. Use at least one of ⌃ ⌥ ⌘ (or an F-key). "
        @"Press ⌫ while recording to remove a shortcut, ⎋ to cancel."];
    hint.textColor = NSColor.secondaryLabelColor;
    hint.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    [hint.widthAnchor constraintEqualToConstant:400].active = YES;

    _conflictLabel = [NSTextField wrappingLabelWithString:@""];
    _conflictLabel.textColor = NSColor.systemOrangeColor;
    [_conflictLabel.widthAnchor constraintEqualToConstant:400].active = YES;
    [self refreshConflictLabel];

    // General
    _loginCheckbox = [NSButton checkboxWithTitle:@"Open at login" target:self action:@selector(toggleLogin:)];
    NSButton* modeText = [NSButton checkboxWithTitle:@"Show listening mode in the menu bar"
                                              target:self
                                              action:@selector(toggleModeText:)];
    modeText.state = [NSUserDefaults.standardUserDefaults boolForKey:kShowModeTextKey] ? NSControlStateValueOn
                                                                                       : NSControlStateValueOff;

    // Footer: version, beta status, and the not-affiliated notice.
    NSString* version = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"dev";
    NSTextField* about = [NSTextField wrappingLabelWithString:[NSString stringWithFormat:
        @"XMControl %@ (beta). Tested on WH-1000XM6 with macOS 26.\n"
        @"An independent open-source project, not affiliated with or endorsed by Sony. "
        @"Sony and WH-1000XM are trademarks of Sony Group Corporation.", version]];
    about.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    about.textColor = NSColor.secondaryLabelColor;
    [about.widthAnchor constraintEqualToConstant:400].active = YES;
    NSButton* report = [NSButton buttonWithTitle:@"Report a Problem…" target:self action:@selector(reportProblem:)];
    report.controlSize = NSControlSizeSmall;
    report.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];

    NSStackView* stack = [NSStackView stackViewWithViews:@[
        section(@"Headphones"), devRow, section(@"Keyboard Shortcuts"), grid, hint, _conflictLabel,
        section(@"General"), _loginCheckbox, modeText, about, report
    ]];
    [stack setCustomSpacing:22 afterView:modeText];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeLeading;
    stack.spacing = 10;
    [stack setCustomSpacing:18 afterView:devRow];
    [stack setCustomSpacing:18 afterView:_conflictLabel];
    stack.edgeInsets = NSEdgeInsetsMake(20, 24, 20, 24);
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    _settings.contentView = [NSView new];
    [_settings.contentView addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:_settings.contentView.leadingAnchor],
        [stack.trailingAnchor constraintEqualToAnchor:_settings.contentView.trailingAnchor],
        [stack.topAnchor constraintEqualToAnchor:_settings.contentView.topAnchor],
        [stack.bottomAnchor constraintEqualToAnchor:_settings.contentView.bottomAnchor],
    ]];
}

- (void)reportProblem:(id)sender
{
    [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:@"https://github.com/jagvaandanzan/sonyxmctl/issues"]];
}

- (void)windowWillClose:(NSNotification*)n
{
    if (n.object == _settings)
        for (HotKeyRecorder* r in _recorders)
            [r cancelRecording];
}

// Paired Bluetooth devices, read directly (no connection needed).
- (void)reloadDevices:(id)sender
{
    [_devicePopup removeAllItems];
    MDRConnectionMacOS* c = mdrConnectionMacOSCreate();
    MDRConnection* conn = mdrConnectionMacOSGet(c);
    MDRDeviceInfo* list = nullptr;
    int count = 0;
    mdrConnectionGetDevicesList(conn, &list, &count);
    NSString* saved = [self device];
    BOOL found = NO;
    for (int i = 0; i < count; ++i)
    {
        NSString* mac = @(list[i].szDeviceMacAddress);
        NSString* name = @(list[i].szDeviceName);
        [_devicePopup addItemWithTitle:[NSString stringWithFormat:@"%@  (%@)", name, mac]];
        _devicePopup.lastItem.representedObject = mac;
        if ([mac caseInsensitiveCompare:saved ?: @""] == NSOrderedSame)
        {
            [_devicePopup selectItem:_devicePopup.lastItem];
            found = YES;
        }
    }
    if (list)
        mdrConnectionFreeDevicesList(conn, &list);
    mdrConnectionMacOSDestroy(c);

    if (saved && !found)
    {
        [_devicePopup addItemWithTitle:saved];
        _devicePopup.lastItem.representedObject = saved;
        [_devicePopup selectItem:_devicePopup.lastItem];
    }
    if (!saved)
    {
        [_devicePopup insertItemWithTitle:@"Choose…" atIndex:0];
        [_devicePopup selectItemAtIndex:0];
    }
    if (count == 0 && !saved)
        [_devicePopup insertItemWithTitle:@"No paired Bluetooth devices" atIndex:0];
}

- (void)deviceChosen:(NSPopUpButton*)p
{
    NSString* mac = p.selectedItem.representedObject;
    if (!mac || [mac isEqualToString:[self device] ?: @""])
        return;
    [NSUserDefaults.standardUserDefaults setObject:mac forKey:kDeviceKey];
    // Switch the daemon over to the new headphones.
    _status = @{@"connected" : @"0"};
    dispatch_async(_q, ^{
        stopDaemonAndWait();
    });
    _lastError = nil;
    [self send:@"ping" refresh:YES];
}

- (void)toggleLogin:(NSButton*)b
{
    NSError* e = nil;
    BOOL ok = b.state == NSControlStateValueOn ? [SMAppService.mainAppService registerAndReturnError:&e]
                                               : [SMAppService.mainAppService unregisterAndReturnError:&e];
    if (!ok)
    {
        b.state = b.state == NSControlStateValueOn ? NSControlStateValueOff : NSControlStateValueOn;
        NSAlert* a = [NSAlert alertWithError:e];
        [a beginSheetModalForWindow:_settings completionHandler:nil];
    }
}

- (void)toggleModeText:(NSButton*)b
{
    [NSUserDefaults.standardUserDefaults setBool:b.state == NSControlStateValueOn forKey:kShowModeTextKey];
    [self updateStatusButton];
}

// ---- equalizer window ------------------------------------------------------

- (void)showEqualizer:(id)sender
{
    if (!_eqWindow)
        [self buildEqualizer];
    [self refreshEqWindow];
    [_eqWindow center];
    [_eqWindow makeKeyAndOrderFront:nil];
    activateApp();
    [self poll];
}

- (void)buildEqualizer
{
    _eqWindow = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 420, 320)
                                            styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
                                              backing:NSBackingStoreBuffered
                                                defer:NO];
    _eqWindow.title = @"Equalizer";
    _eqWindow.releasedWhenClosed = NO;

    _eqPresetPopup = [NSPopUpButton new];
    _eqPresetPopup.target = self;
    _eqPresetPopup.action = @selector(eqPresetChosen:);
    NSButton* flat = [NSButton buttonWithTitle:@"Flat" target:self action:@selector(eqFlat:)];
    NSStackView* top = [NSStackView stackViewWithViews:@[ [NSTextField labelWithString:@"Preset:"], _eqPresetPopup, flat ]];

    _eqBandStack = [NSStackView new];
    _eqBandStack.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    _eqBandStack.distribution = NSStackViewDistributionFillEqually;
    _eqBandStack.spacing = 4;

    _eqMessage = [NSTextField wrappingLabelWithString:@""];
    _eqMessage.textColor = NSColor.secondaryLabelColor;

    NSStackView* stack = [NSStackView stackViewWithViews:@[ top, _eqBandStack, _eqMessage ]];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeCenterX;
    stack.spacing = 14;
    stack.edgeInsets = NSEdgeInsetsMake(20, 20, 20, 20);
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    _eqWindow.contentView = [NSView new];
    [_eqWindow.contentView addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:_eqWindow.contentView.leadingAnchor],
        [stack.trailingAnchor constraintEqualToAnchor:_eqWindow.contentView.trailingAnchor],
        [stack.topAnchor constraintEqualToAnchor:_eqWindow.contentView.topAnchor],
        [stack.bottomAnchor constraintEqualToAnchor:_eqWindow.contentView.bottomAnchor],
        [_eqBandStack.heightAnchor constraintEqualToConstant:200],
    ]];
}

- (void)rebuildBands:(NSUInteger)count clearBass:(BOOL)clearBass
{
    for (NSView* v in [_eqBandStack.arrangedSubviews copy])
        [v removeFromSuperview];
    _eqSliders = [NSMutableArray array];
    _eqValueLabels = [NSMutableArray array];
    _eqBandCount = count;
    _eqHasClearBass = clearBass;
    if (count == 0)
        return;

    NSArray* names5 = @[ @"400", @"1k", @"2.5k", @"6.3k", @"16k" ];
    NSArray* names10 = @[ @"31", @"63", @"125", @"250", @"500", @"1k", @"2k", @"4k", @"8k", @"16k" ];
    NSMutableArray* names = [NSMutableArray array];
    if (clearBass)
        [names addObject:@"Clear\nBass"];
    [names addObjectsFromArray:count == 5 ? names5 : names10];
    int lim = count == 5 ? 10 : 6;

    for (NSString* name in names)
    {
        NSTextField* val = [NSTextField labelWithString:@"0"];
        val.font = [NSFont monospacedDigitSystemFontOfSize:NSFont.smallSystemFontSize weight:NSFontWeightRegular];
        val.alignment = NSTextAlignmentCenter;
        NSSlider* s = [NSSlider sliderWithValue:0 minValue:-lim maxValue:lim target:self action:@selector(eqSlider:)];
        s.vertical = YES;
        s.numberOfTickMarks = 2 * lim + 1;
        s.allowsTickMarkValuesOnly = YES;
        NSTextField* label = [NSTextField labelWithString:name];
        label.alignment = NSTextAlignmentCenter;
        label.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
        label.textColor = NSColor.secondaryLabelColor;
        NSStackView* col = [NSStackView stackViewWithViews:@[ val, s, label ]];
        col.orientation = NSUserInterfaceLayoutOrientationVertical;
        col.spacing = 4;
        [s.heightAnchor constraintGreaterThanOrEqualToConstant:140].active = YES;
        [col.widthAnchor constraintGreaterThanOrEqualToConstant:36].active = YES;
        [_eqBandStack addArrangedSubview:col];
        [_eqSliders addObject:s];
        [_eqValueLabels addObject:val];
    }
}

- (void)refreshEqWindow
{
    if (!_eqWindow || !_eqWindow.visible)
        return;
    // Don't fight the user's slider with a status echo from just before their edit.
    if (_eqEditedAt && -_eqEditedAt.timeIntervalSinceNow < 3)
        return;
    NSDictionary<NSString*, NSString*>* st = _status;
    BOOL on = [self connected];
    NSArray* bands = on && st[@"eqbands"].length ? [st[@"eqbands"] componentsSeparatedByString:@","] : @[];
    BOOL usable = on && (bands.count == 5 || bands.count == 10);

    if (!on)
        _eqMessage.stringValue = @"Headphones not connected.";
    else if (!usable)
        _eqMessage.stringValue = @"This device doesn't report an adjustable equalizer.";
    else if ([st[@"eqavail"] isEqualToString:@"0"])
        _eqMessage.stringValue = @"The headphones report the equalizer as unavailable right now "
                                 @"(e.g. while a sound mode that bypasses it is on).";
    else
        _eqMessage.stringValue = @"";
    _eqMessage.hidden = _eqMessage.stringValue.length == 0;

    _eqPresetPopup.enabled = on;
    [_eqPresetPopup removeAllItems];
    for (NSNumber* num in eqPresetList(bands.count))
    {
        [_eqPresetPopup addItemWithTitle:eqPresetName(num.intValue)];
        _eqPresetPopup.lastItem.tag = num.intValue;
    }
    if (on && st[@"eq"].length)
    {
        int cur = st[@"eq"].intValue;
        if (![_eqPresetPopup selectItemWithTag:cur])
        {
            [_eqPresetPopup addItemWithTitle:eqPresetName(cur)];
            _eqPresetPopup.lastItem.tag = cur;
            [_eqPresetPopup selectItem:_eqPresetPopup.lastItem];
        }
    }

    NSUInteger count = usable ? bands.count : 0;
    BOOL clearBass = count == 5;
    if (count != _eqBandCount || clearBass != _eqHasClearBass)
        [self rebuildBands:count clearBass:clearBass];
    NSMutableArray* values = [NSMutableArray array];
    if (clearBass)
        [values addObject:st[@"clearbass"] ?: @"0"];
    [values addObjectsFromArray:bands];
    for (NSUInteger i = 0; i < _eqSliders.count && i < values.count; ++i)
    {
        _eqSliders[i].intValue = [values[i] intValue];
        _eqValueLabels[i].stringValue = [self signed:[values[i] intValue]];
    }
}

- (NSString*)signed:(int)v
{
    return v > 0 ? [NSString stringWithFormat:@"+%d", v] : [NSString stringWithFormat:@"%d", v];
}

- (void)eqPresetChosen:(NSPopUpButton*)p
{
    _eqEditedAt = nil;
    [self send:[NSString stringWithFormat:@"set eq %ld", (long)p.selectedItem.tag] refresh:YES];
}

- (void)eqSlider:(NSSlider*)s
{
    NSUInteger i = [_eqSliders indexOfObject:s];
    if (i != NSNotFound)
        _eqValueLabels[i].stringValue = [self signed:s.intValue];
    _eqEditedAt = [NSDate date];
    // Debounce: send once the slider settles.
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(sendEqBands) object:nil];
    [self performSelector:@selector(sendEqBands) withObject:nil afterDelay:0.25];
}

- (void)eqFlat:(id)sender
{
    for (NSUInteger i = 0; i < _eqSliders.count; ++i)
    {
        _eqSliders[i].intValue = 0;
        _eqValueLabels[i].stringValue = @"0";
    }
    _eqEditedAt = [NSDate date];
    [self sendEqBands];
}

- (void)sendEqBands
{
    if (!_eqBandCount)
        return;
    NSUInteger first = _eqHasClearBass ? 1 : 0;
    NSMutableArray* vals = [NSMutableArray array];
    for (NSUInteger i = first; i < _eqSliders.count; ++i)
        [vals addObject:[NSString stringWithFormat:@"%d", _eqSliders[i].intValue]];
    [self send:[@"set eqbands " stringByAppendingString:[vals componentsJoinedByString:@","]] refresh:NO];
    if (_eqHasClearBass)
        [self send:[NSString stringWithFormat:@"set clearbass %d", _eqSliders[0].intValue] refresh:YES];
    else
        [self poll];
}

@end

int main(int, char**)
{
    @autoreleasepool
    {
        // Only one menu bar instance. (Daemon instances of this bundle are
        // separate processes and don't take this lock.)
        NSString* lock = [NSHomeDirectory() stringByAppendingPathComponent:@".sonyxmctl.gui.lock"];
        int lfd = open(lock.fileSystemRepresentation, O_CREAT | O_RDWR, 0600);
        if (lfd >= 0 && flock(lfd, LOCK_EX | LOCK_NB) != 0)
            return 0; // already running; held for the process lifetime otherwise

        NSApplication* app = NSApplication.sharedApplication;
        app.activationPolicy = NSApplicationActivationPolicyAccessory;
        AppController* c = [AppController new];
        app.delegate = c;
        [app run];
    }
    return 0;
}
