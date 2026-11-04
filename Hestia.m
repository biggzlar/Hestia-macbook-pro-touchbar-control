// Hestia: Touch Bar brightness control for the menu bar, modelled on the keyboard brightness controls.
// Copyright (C) 2026 Lennart Bramlage. SPDX-License-Identifier: GPL-3.0-or-later (see LICENSE).
// Brightness slider, "Adjust brightness in low light" (ambient auto-brightness), "Dim before turning off" (the idle dim
// stage, which sits in the flicker range), and "Turn off Touch Bar". Settings persist and are re-applied at launch and wake.
//
// Exit safety: whenever the app ends, the bar is handed back to macOS (panel on, normal dimming step, auto-brightness on)
// and every value is read back to verify it. Two layers:
//   1. the app itself, on Quit, logout, shutdown and SIGTERM/SIGINT/SIGHUP;
//   2. a guardian process (HestiaGuard, same source) that waits for the app to exit for any reason,
//      including a crash or force quit, and restores and verifies again.
// Log: ~/Library/Logs/Hestia.log, one file, only the last 5 minutes are kept.
// Uses Apple's private CoreBrightness (BrightnessSystemClient) and DFRBrightness (DFRBrightnessClient) classes. No sudo, SIP stays on.
//
// Build: ./build.sh  ->  Hestia.app
#import <Cocoa/Cocoa.h>
#import <ServiceManagement/ServiceManagement.h>
#include <dlfcn.h>
#include <libproc.h>
#include <signal.h>
#include <spawn.h>

extern char **environ;

@interface BrightnessSystemClient : NSObject
- (id)copyPropertyForKey:(id)key andDisplay:(unsigned long long)display;
- (BOOL)setProperty:(id)value withKey:(id)key andDisplay:(unsigned long long)display;
@end
@interface DFRBrightnessClient : NSObject
- (int)getDFRDisplayID;
- (long long)getDimmingStep;   // 1 normal, 2 dim, 4 off (idle)
- (long long)displayState;     // 2 on, 1 off
- (BOOL)turnOnWithPeriod:(float)p;
- (BOOL)turnOffWithPeriod:(float)p;
- (BOOL)dimToStep:(long long)step;
@end

static const double kFlickerNits = 200;  // test machine: flicker at ~100-155 nits, none at 219 or 357
static const double kMinLevel = 0.05, kMaxLevel = 1.0;
static const double kRiskDebounce = 1.0;  // ignore sub-second dips (fades when the bar turns on or off)
static const NSTimeInterval kLogWindow = 5 * 60;
static const CGFloat kWidth = 270;

static BrightnessSystemClient *B;
static DFRBrightnessClient *D;
static unsigned long long Disp;

typedef struct { long long step, state; BOOL autoOn; double level, nits, lux, systemNits; } TBState;

#pragma mark Shared by app and guardian

static BOOL Connect(void) {
  dlopen("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness", RTLD_NOW);
  dlopen("/System/Library/PrivateFrameworks/DFRBrightness.framework/DFRBrightness", RTLD_NOW);
  B = [NSClassFromString(@"BrightnessSystemClient") new];
  D = [NSClassFromString(@"DFRBrightnessClient") new];
  if (!B || !D) return NO;
  Disp = (unsigned long long)[D getDFRDisplayID];
  // Never touch a display that is not the Touch Bar (CBDisplayType 3; the main screen is 0).
  return [[B copyPropertyForKey:@"CBDisplayType" andDisplay:Disp] intValue] == 3;
}

static BOOL AutoOn(void) { return [[B copyPropertyForKey:@"DisplayBrightnessAuto" andDisplay:Disp] boolValue]; }

static NSString *LogPath(void) { return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs/Hestia.log"]; }

// Rewrites the single log file with only the entries from the last kLogWindow, plus msg (nil = just prune).
static void LogLine(NSString *msg) {
  static NSDateFormatter *fmt;
  if (!fmt) {
    fmt = [NSDateFormatter new];
    fmt.dateFormat = @"yyyy-MM-dd HH:mm:ss";
  }
  NSDate *now = NSDate.date;
  NSArray *lines = [[NSString stringWithContentsOfFile:LogPath() encoding:NSUTF8StringEncoding error:nil] ?: @"" componentsSeparatedByString:@"\n"];
  NSMutableArray *keep = [NSMutableArray array];
  NSUInteger total = 0;
  for (NSString *line in lines) {
    if (!line.length) continue;
    total++;
    NSDate *t = line.length >= 19 ? [fmt dateFromString:[line substringToIndex:19]] : nil;
    if (t && [now timeIntervalSinceDate:t] <= kLogWindow) [keep addObject:line];
  }
  if (!msg && keep.count == total) return;  // nothing expired
  if (msg) [keep addObject:[NSString stringWithFormat:@"%@  %@", [fmt stringFromDate:now], msg]];
  NSString *text = keep.count ? [[keep componentsJoinedByString:@"\n"] stringByAppendingString:@"\n"] : @"";
  [text writeToFile:LogPath() atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

// Hand the bar back to macOS as it ships: panel on, normal dimming step, auto-brightness on. These are requests to system
// daemons, so read every value back and retry until all three hold.
static BOOL RestoreDefaults(NSString *who) {
  long long state = 0, step = 0;
  BOOL autoOn = NO;
  for (int attempt = 1; attempt <= 5; attempt++) {
    if ([D displayState] != 2) [D turnOnWithPeriod:0.2f];
    if ([D getDimmingStep] != 1) [D dimToStep:1];
    if (!AutoOn()) [B setProperty:@YES withKey:@"DisplayBrightnessAuto" andDisplay:Disp];
    usleep(300000);
    state = [D displayState], step = [D getDimmingStep], autoOn = AutoOn();
    if (state == 2 && step == 1 && autoOn) {
      LogLine([NSString stringWithFormat:@"%@: restored macOS defaults, verified (panel on, normal step, auto-brightness on; attempt %d)", who, attempt]);
      return YES;
    }
  }
  LogLine([NSString stringWithFormat:@"%@: restore FAILED after 5 attempts (panel %lld, step %lld, auto %d). Reopen and quit the app, or restart the Mac",
                                     who, state, step, autoOn]);
  return NO;
}

#pragma mark Guardian

// Runs as HestiaGuard --guard <app pid>. Waits for the app to exit for any reason, then restores and verifies.
// "pid" in the app's defaults says how it ended: our app's pid = it never cleaned up (crash/force quit), absent = clean
// exit, another pid = a new copy has already taken over, so leave its settings alone.
static void GuardRestore(pid_t app) {
  NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;  // the guardian runs from the app bundle: same domain
  pid_t recorded = (pid_t)[ud integerForKey:@"pid"];
  if (recorded && recorded != app && kill(recorded, 0) == 0) {
    LogLine(@"guardian: a new copy of the app is already running; leaving its settings alone");
    return;
  }
  if (recorded == app) {
    LogLine(@"guardian: app ended without cleanup (crash or force quit)");
    [ud removeObjectForKey:@"pid"];
  }
  RestoreDefaults(@"guardian");
}

static int GuardMain(pid_t app) {
  // Logout and `pkill` send these to us as well; the app is about to exit then, and we must outlive it.
  signal(SIGTERM, SIG_IGN);
  signal(SIGINT, SIG_IGN);
  signal(SIGHUP, SIG_IGN);
  if (!Connect()) return 1;
  dispatch_source_t src = dispatch_source_create(DISPATCH_SOURCE_TYPE_PROC, (uintptr_t)app, DISPATCH_PROC_EXIT, dispatch_get_main_queue());
  dispatch_source_set_event_handler(src, ^{
    GuardRestore(app);
    exit(0);
  });
  dispatch_resume(src);
  if (kill(app, 0) != 0) {  // already gone before we were watching
    GuardRestore(app);
    return 0;
  }
  dispatch_main();
}

#pragma mark App

@interface App : NSObject <NSApplicationDelegate, NSMenuDelegate>
@end

@implementation App {
  BOOL _active;  // connected and in control; only then is there anything to hand back on exit
  NSUserDefaults *_ud;
  NSStatusItem *_item;
  NSSlider *_slider;
  NSTextField *_nits, *_ambient;
  NSSwitch *_adaptive, *_dim, *_off;
  NSMenuItem *_login;
  NSArray *_signalSources;
  dispatch_source_t _guardWatch;
  CFAbsoluteTime _guardStarted;
  BOOL _menuOpen;
  unsigned _ticks;
  CFAbsoluteTime _riskSince;  // 0 = not in the flicker zone
  BOOL _riskLogged;
  double _riskMinNits;
  unsigned _rewakes;          // wake-ups suppressed by "Turn off Touch Bar", summarised once a minute
  CFAbsoluteTime _idleOffSince, _inputSinceIdle;
}

- (void)log:(NSString *)format, ... NS_FORMAT_FUNCTION(1, 2) {
  va_list args;
  va_start(args, format);
  LogLine([[NSString alloc] initWithFormat:format arguments:args]);
  va_end(args);
}

- (NSString *)describe:(TBState)s {
  static NSString *const steps[] = {@"?", @"normal", @"dim", @"?", @"idle-off"};
  return [NSString stringWithFormat:@"%.0f%% · %.0f nits, lux %.0f, system ≈ %.0f nits, adaptive %@, panel %@, %@", s.level * 100,
                                    s.nits, s.lux, s.systemNits,
                                    s.autoOn ? @"on" : @"off", s.state == 2 ? @"on" : @"off",
                                    s.step >= 0 && s.step <= 4 ? steps[s.step] : @"?"];
}

#pragma mark Touch Bar

- (TBState)read {
  NSDictionary *br = [B copyPropertyForKey:@"DisplayBrightness" andDisplay:Disp];
  double lux = [[B copyPropertyForKey:@"Lux" andDisplay:Disp] doubleValue];
  return (TBState){[D getDimmingStep], [D displayState], AutoOn(), [br[@"Brightness"] doubleValue], [br[@"Nits"] doubleValue], lux,
                   [self systemNitsForLux:lux]};
}

// What macOS auto-brightness would pick for this lux, from the Touch Bar's own curve (CoreBrightness ALSCurveInfo:
// points E -> L, lux -> nits, piecewise linear, clamped to the panel range). Matches the live value when adaptive is on,
// apart from macOS's sensor filtering and ramps.
- (double)systemNitsForLux:(double)lux {
  NSDictionary *c = [B copyPropertyForKey:@"ALSCurveInfo" andDisplay:Disp];
  NSMutableArray<NSValue *> *pts = [NSMutableArray array];
  for (NSString *k in @[ @"0a", @"0b", @"1", @"2" ]) {  // keep only points with rising lux (E1 is 0 = unused here)
    NSNumber *e = c[[@"E" stringByAppendingString:k]], *l = c[[@"L" stringByAppendingString:k]];
    if (e && l && (!pts.count || e.doubleValue > pts.lastObject.pointValue.x)) [pts addObject:[NSValue valueWithPoint:NSMakePoint(e.doubleValue, l.doubleValue)]];
  }
  if (pts.count < 2) return NAN;
  NSPoint a = pts[0].pointValue, b = pts[1].pointValue;
  for (NSUInteger i = 1; i < pts.count && lux > a.x; i++) {
    b = pts[i].pointValue;
    if (lux <= b.x || i == pts.count - 1) break;
    a = b;
  }
  double nits = a.y + (b.y - a.y) * (lux - a.x) / (b.x - a.x);
  NSDictionary *cap = [B copyPropertyForKey:@"BrightnessCapabilities" andDisplay:Disp];
  double lo = [cap[@"BrightnessCapabilitiesActiveMin"] doubleValue], hi = [cap[@"BrightnessCapabilitiesActiveHWMax"] doubleValue];
  return hi > lo ? MIN(MAX(nits, lo), hi) : nits;
}

// Lit at a level where the panel flickers. The dim stage counts regardless: it is ~15% of the level.
- (BOOL)atRisk:(TBState)s {
  return s.state == 2 && (s.step == 2 || (s.step == 1 && s.nits > 0.5 && s.nits < kFlickerNits));
}

- (double)level { return MIN(MAX([_ud doubleForKey:@"level"], kMinLevel), kMaxLevel); }  // defaults can be edited by hand

- (void)setLevel:(double)level {
  [B setProperty:@{@"Brightness" : @(level)} withKey:@"DisplayBrightness" andDisplay:Disp];
}

- (void)apply {
  [B setProperty:@([_ud boolForKey:@"adaptive"]) withKey:@"DisplayBrightnessAuto" andDisplay:Disp];
  if (![_ud boolForKey:@"adaptive"]) [self setLevel:[self level]];
  if ([_ud boolForKey:@"off"]) [D turnOffWithPeriod:0.2f];
}

// A dimming step forced from outside TouchBarServer's own idle cycle leaves it out of sync: it thinks the bar is awake,
// so key presses no longer wake it (seen during development). If there is input after idle-off and the bar stays off, wake it.
- (void)wakeIfStuck:(long long)step {
  CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
  if (step != 4 || [_ud boolForKey:@"off"]) { _idleOffSince = _inputSinceIdle = 0; return; }
  if (!_idleOffSince) _idleOffSince = now;
  CFAbsoluteTime lastInput = now - CGEventSourceSecondsSinceLastEventType(kCGEventSourceStateHIDSystemState, kCGAnyInputEventType);
  if (!_inputSinceIdle && lastInput > _idleOffSince + 0.2) _inputSinceIdle = now;
  if (_inputSinceIdle && now - _inputSinceIdle > 1.5) {
    [D dimToStep:1];
    [self log:@"Touch Bar stayed off despite input; woke it"];
    _idleOffSince = _inputSinceIdle = 0;
  }
}

// macOS keeps changing the bar on its own (idle dimming, waking it on input, ambient light), so watch and correct.
- (void)tick {
  if (!_active) return;
  long long step = [D getDimmingStep], state = [D displayState];
  if ([_ud boolForKey:@"off"]) {
    if (state == 2 && (step == 1 || step == 2)) { [D turnOffWithPeriod:0.1f]; _rewakes++; }
  } else if (step == 2 && ![_ud boolForKey:@"dimBeforeOff"]) {
    [D dimToStep:4];  // skip the dim stage and go straight to idle-off (approach from github.com/c0ldsheep/macbook-touch-bar-flicker-fix)
    [self log:@"skipped dim stage (idle)"];
  }
  [self wakeIfStuck:step];
  ++_ticks;
  if (_ticks % 5 == 0) [self trackRisk:[self read]];
  if (_ticks % 20 == 0 && ![_ud boolForKey:@"adaptive"] && AutoOn()) {
    [self log:@"macOS turned auto-brightness back on; re-applied fixed %.0f%%", [self level] * 100];
    [self apply];
  }
  if (_ticks % 100 == 0) LogLine(nil);  // drop entries older than kLogWindow even when nothing new is logged
  if (_ticks % 600 == 0 && _rewakes) {
    [self log:@"kept Touch Bar off: suppressed %u wake-ups in the last minute", _rewakes];
    _rewakes = 0;
  }
  if (_menuOpen) [self refresh];
}

// The flicker itself is invisible to software, so log the condition it happens in: lit below kFlickerNits.
- (void)trackRisk:(TBState)s {
  CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
  if ([self atRisk:s]) {
    if (!_riskSince) { _riskSince = now; _riskMinNits = s.nits; }
    _riskMinNits = MIN(_riskMinNits, s.nits);
    if (!_riskLogged && now - _riskSince >= kRiskDebounce) {
      _riskLogged = YES;
      [self log:@"RISK start: %@", [self describe:s]];
    }
  } else if (_riskSince) {
    if (_riskLogged) [self log:@"RISK end after %.0f s (lowest %.0f nits): %@", now - _riskSince, _riskMinNits, [self describe:s]];
    _riskSince = 0;
    _riskLogged = NO;
  }
}

#pragma mark Guardian process

- (BOOL)otherCopies {
  return [NSRunningApplication runningApplicationsWithBundleIdentifier:NSBundle.mainBundle.bundleIdentifier].count > 1;
}

// A guardian left over from a previous copy (we have not started ours yet when this is called).
- (BOOL)guardianRunning {
  pid_t pids[4096];
  int n = proc_listallpids(pids, sizeof pids);
  char name[2 * MAXCOMLEN];
  for (int i = 0; i < n; i++)
    if (proc_name(pids[i], name, sizeof name) > 0 && !strcmp(name, "HestiaGuard")) return YES;
  return NO;
}

- (void)startGuardian {
  NSString *exe = [NSBundle.mainBundle.executablePath stringByAppendingString:@"Guard"];
  char pid[16];
  snprintf(pid, sizeof pid, "%d", getpid());
  char *argv[] = {(char *)exe.fileSystemRepresentation, "--guard", pid, NULL};
  posix_spawnattr_t attr;
  posix_spawnattr_init(&attr);
  posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETSID);  // own session: not hit by Ctrl-C or hangup aimed at the app
  pid_t g;
  int err = posix_spawn(&g, argv[0], NULL, &attr, argv, environ);
  posix_spawnattr_destroy(&attr);
  if (err) {
    [self log:@"could not start guardian (%s); a crash would leave the bar as set", strerror(err)];
    return;
  }
  _guardStarted = CFAbsoluteTimeGetCurrent();
  _guardWatch = dispatch_source_create(DISPATCH_SOURCE_TYPE_PROC, (uintptr_t)g, DISPATCH_PROC_EXIT, dispatch_get_main_queue());
  dispatch_source_set_event_handler(_guardWatch, ^{
    waitpid(g, NULL, WNOHANG);
    dispatch_source_cancel(self->_guardWatch);
    if (!self->_active) return;
    BOOL retry = CFAbsoluteTimeGetCurrent() - self->_guardStarted > 10;  // don't respawn in a tight loop
    [self log:@"guardian exited unexpectedly%@", retry ? @"; restarting it" : @" twice quickly; not restarting"];
    if (retry) [self startGuardian];
  });
  dispatch_resume(_guardWatch);
}

#pragma mark Menu

- (NSTextField *)label:(NSString *)s frame:(NSRect)f {
  NSTextField *t = [NSTextField labelWithString:s];
  t.frame = f;
  t.lineBreakMode = NSLineBreakByTruncatingTail;
  return t;
}

- (NSMenuItem *)viewItem:(NSView *)v {
  NSMenuItem *i = [NSMenuItem new];
  i.view = v;
  return i;
}

- (NSSwitch *)switchRow:(NSString *)title menu:(NSMenu *)menu {
  NSView *v = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, kWidth, 28)];
  NSSwitch *s = [NSSwitch new];
  s.controlSize = NSControlSizeMini;
  [s sizeToFit];
  CGFloat sx = kWidth - 14 - s.frame.size.width;
  [s setFrameOrigin:NSMakePoint(sx, (28 - s.frame.size.height) / 2)];
  s.target = self;
  s.action = @selector(toggled:);
  [v addSubview:[self label:title frame:NSMakeRect(14, 5, sx - 14 - 8, 18)]];
  [v addSubview:s];
  [menu addItem:[self viewItem:v]];
  return s;
}

- (NSImageView *)symbol:(NSString *)name x:(CGFloat)x {
  NSImageView *iv = [NSImageView imageViewWithImage:[NSImage imageWithSystemSymbolName:name accessibilityDescription:nil]];
  iv.frame = NSMakeRect(x, 4, 18, 18);
  iv.contentTintColor = NSColor.secondaryLabelColor;
  return iv;
}

- (NSMenuItem *)addItem:(NSString *)title action:(SEL)action key:(NSString *)key to:(NSMenu *)menu {
  NSMenuItem *i = [menu addItemWithTitle:title action:action keyEquivalent:key];
  i.target = self;
  return i;
}

- (void)buildMenu {
  NSMenu *menu = [NSMenu new];
  menu.delegate = self;

  NSView *head = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, kWidth, 24)];
  NSTextField *title = [self label:@"Touch Bar Brightness" frame:NSMakeRect(14, 2, 150, 18)];
  title.font = [NSFont boldSystemFontOfSize:13];
  [head addSubview:title];
  _nits = [self label:@"" frame:NSMakeRect(kWidth - 14 - 100, 3, 100, 16)];
  _nits.alignment = NSTextAlignmentRight;
  _nits.font = [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightRegular];
  [head addSubview:_nits];
  [menu addItem:[self viewItem:head]];

  NSView *ambient = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, kWidth, 18)];
  _ambient = [self label:@"" frame:NSMakeRect(14, 1, kWidth - 28, 16)];
  _ambient.font = [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightRegular];
  _ambient.textColor = NSColor.secondaryLabelColor;
  [ambient addSubview:_ambient];
  [menu addItem:[self viewItem:ambient]];

  NSView *row = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, kWidth, 28)];
  [row addSubview:[self symbol:@"sun.min" x:12]];
  _slider = [NSSlider sliderWithValue:0.6 minValue:kMinLevel maxValue:kMaxLevel target:self action:@selector(slid:)];
  _slider.frame = NSMakeRect(36, 3, kWidth - 72, 22);
  _slider.continuous = YES;
  [row addSubview:_slider];
  [row addSubview:[self symbol:@"sun.max" x:kWidth - 30]];
  [menu addItem:[self viewItem:row]];

  [menu addItem:NSMenuItem.separatorItem];
  _adaptive = [self switchRow:@"Adjust brightness in low light" menu:menu];
  _dim = [self switchRow:@"Dim before turning off" menu:menu];
  _off = [self switchRow:@"Turn off Touch Bar" menu:menu];

  [menu addItem:NSMenuItem.separatorItem];
  [self addItem:@"Report a Flicker Now" action:@selector(reportFlicker:) key:@"" to:menu];
  [self addItem:@"Show Log (Last 5 Minutes)" action:@selector(showLog:) key:@"" to:menu];
  [menu addItem:NSMenuItem.separatorItem];
  _login = [self addItem:@"Open at Login" action:@selector(toggleLogin:) key:@"" to:menu];
  [self addItem:@"Quit and Restore macOS Defaults" action:@selector(quit:) key:@"q" to:menu];
  _item.menu = menu;
}

- (void)refresh {
  TBState s = [self read];
  BOOL off = [_ud boolForKey:@"off"];
  _nits.stringValue = off ? @"Off" : [NSString stringWithFormat:@"%.0f%% · %.0f nits", s.level * 100, s.nits];
  _nits.textColor = !off && s.nits < kFlickerNits ? NSColor.systemOrangeColor : NSColor.secondaryLabelColor;
  _ambient.stringValue = [NSString stringWithFormat:@"Ambient %.0f lux · macOS auto: %.0f nits", s.lux, s.systemNits];
  // While adaptive, macOS sets the level: the slider is greyed out and just follows it.
  BOOL adaptive = [_ud boolForKey:@"adaptive"];
  if (adaptive && !off && s.level > 0) _slider.doubleValue = s.level;
  _slider.enabled = !off && !adaptive;
  _adaptive.enabled = _dim.enabled = !off;
}

- (void)syncControls {
  _slider.doubleValue = [self level];
  _adaptive.state = [_ud boolForKey:@"adaptive"] ? NSControlStateValueOn : NSControlStateValueOff;
  _dim.state = [_ud boolForKey:@"dimBeforeOff"] ? NSControlStateValueOn : NSControlStateValueOff;
  _off.state = [_ud boolForKey:@"off"] ? NSControlStateValueOn : NSControlStateValueOff;
  _login.state = SMAppService.mainAppService.status == SMAppServiceStatusEnabled ? NSControlStateValueOn : NSControlStateValueOff;
  [self refresh];
}

- (void)menuWillOpen:(NSMenu *)menu {
  _menuOpen = YES;
  [self syncControls];
}
- (void)menuDidClose:(NSMenu *)menu { _menuOpen = NO; }

#pragma mark Actions

- (void)slid:(NSSlider *)s {
  if ([_ud boolForKey:@"adaptive"]) {  // a manual level means manual control (normally unreachable: the slider is disabled)
    [_ud setBool:NO forKey:@"adaptive"];
    _adaptive.state = NSControlStateValueOff;
    [B setProperty:@NO withKey:@"DisplayBrightnessAuto" andDisplay:Disp];
    [self log:@"adjust brightness in low light: off (slider used)"];
  }
  [_ud setDouble:s.doubleValue forKey:@"level"];
  [self setLevel:s.doubleValue];
  if (NSApp.currentEvent.type == NSEventTypeLeftMouseUp) [self log:@"set brightness to %.0f%%", s.doubleValue * 100];
}

- (void)toggled:(NSSwitch *)s {
  BOOL on = s.state == NSControlStateValueOn;
  if (s == _adaptive) {
    [_ud setBool:on forKey:@"adaptive"];
    [self apply];
    if (!on) _slider.doubleValue = [self level];  // back to your own level
    [self log:@"adjust brightness in low light: %@", on ? @"on" : @"off"];
  } else if (s == _dim) {
    [_ud setBool:on forKey:@"dimBeforeOff"];
    [self log:@"dim before turning off: %@", on ? @"on" : @"off"];
  } else if (s == _off) {
    [_ud setBool:on forKey:@"off"];
    if (on) [D turnOffWithPeriod:0.2f];
    else { [D turnOnWithPeriod:0.2f]; [self apply]; }
    [self log:@"turn off Touch Bar: %@", on ? @"on" : @"off"];
  }
  [self refresh];
}

- (void)reportFlicker:(id)sender {
  [self log:@"FLICKER reported: %@", [self describe:[self read]]];
}

- (void)showLog:(id)sender {
  LogLine(nil);
  [NSWorkspace.sharedWorkspace openURL:[NSURL fileURLWithPath:LogPath()]];
}

- (void)toggleLogin:(NSMenuItem *)i {
  SMAppService *svc = SMAppService.mainAppService;
  NSError *err = nil;
  BOOL enabled = svc.status == SMAppServiceStatusEnabled;
  if (!(enabled ? [svc unregisterAndReturnError:&err] : [svc registerAndReturnError:&err])) [[NSAlert alertWithError:err] runModal];
  [self syncControls];
}

- (void)quit:(id)sender { [NSApp terminate:nil]; }  // restore happens in applicationWillTerminate

#pragma mark Lifecycle

- (void)applicationDidFinishLaunching:(NSNotification *)n {
  // Two copies would fight over the bar, and a second copy quitting would undo the first one's settings. A copy that is
  // still quitting (and its guardian, which restores macOS defaults after it) gets up to 5 s to finish before we take over.
  for (int i = 0; i < 50 && ([self otherCopies] || [self guardianRunning]); i++) usleep(100000);
  if ([self otherCopies]) {
    [self log:@"another copy is already running; exiting"];
    [NSApp terminate:nil];
    return;
  }
  if (!Connect()) {
    [self log:@"no Touch Bar display found; exiting"];
    NSAlert *a = [NSAlert new];
    a.messageText = @"No Touch Bar found";
    a.informativeText = @"This Mac has no Touch Bar, or this macOS version no longer provides the brightness controls this app uses.";
    [a runModal];
    [NSApp terminate:nil];
    return;
  }
  // Defaults from testing: no flicker at a fixed 60% (~219 nits); ambient auto-brightness and the dim stage sit in the flicker range.
  _ud = NSUserDefaults.standardUserDefaults;
  [_ud registerDefaults:@{@"level" : @0.6, @"adaptive" : @NO, @"dimBeforeOff" : @NO, @"off" : @NO}];
  pid_t previous = (pid_t)[_ud integerForKey:@"pid"];
  if (previous && kill(previous, 0) != 0) [self log:@"previous run ended without cleanup and the guardian did not run"];
  [_ud setInteger:getpid() forKey:@"pid"];
  [_ud synchronize];
  _active = YES;
  [self startGuardian];

  _item = [NSStatusBar.systemStatusBar statusItemWithLength:NSSquareStatusItemLength];
  _item.button.image = [NSImage imageWithSystemSymbolName:@"light.max" accessibilityDescription:@"Hestia: Touch Bar Brightness"];
  [self buildMenu];
  [self apply];
  [self log:@"started: %@", [self describe:[self read]]];

  // kill/Ctrl-C/hangup go through the normal quit path. SIGKILL and crashes cannot be caught here; the guardian covers them.
  NSMutableArray *sources = [NSMutableArray array];
  for (NSNumber *sig in @[ @SIGTERM, @SIGINT, @SIGHUP ]) {
    signal(sig.intValue, SIG_IGN);
    dispatch_source_t src = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, sig.intValue, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(src, ^{ [NSApp terminate:nil]; });
    dispatch_resume(src);
    [sources addObject:src];
  }
  _signalSources = sources;

  NSNotificationCenter *wc = NSWorkspace.sharedWorkspace.notificationCenter;
  for (NSNotificationName name in @[ NSWorkspaceDidWakeNotification, NSWorkspaceScreensDidWakeNotification, NSWorkspaceSessionDidBecomeActiveNotification ])
    [wc addObserver:self selector:@selector(woke:) name:name object:nil];

  NSTimer *t = [NSTimer timerWithTimeInterval:0.1 target:self selector:@selector(tick) userInfo:nil repeats:YES];
  [NSRunLoop.mainRunLoop addTimer:t forMode:NSRunLoopCommonModes];  // keep running while the menu is open
}

- (void)woke:(NSNotification *)n { if (_active) [self apply]; }

// Quit, logout, restart, shutdown and the signals above all end up here. The guardian then verifies once more.
- (void)applicationWillTerminate:(NSNotification *)n {
  if (!_active) return;
  _active = NO;
  if (_riskLogged) [self log:@"RISK end (app quitting) after %.0f s", CFAbsoluteTimeGetCurrent() - _riskSince];
  RestoreDefaults(@"app");
  [_ud removeObjectForKey:@"pid"];
  [_ud synchronize];
  [self log:@"stopped"];
}

@end

int main(int argc, const char **argv) {
  @autoreleasepool {
    if (argc == 3 && !strcmp(argv[1], "--guard")) return GuardMain((pid_t)atoi(argv[2]));
    NSApplication *app = NSApplication.sharedApplication;
    App *delegate = [App new];
    app.delegate = delegate;
    [app run];
  }
  return 0;
}
