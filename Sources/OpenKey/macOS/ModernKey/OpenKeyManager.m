//
//  OpenKeyManager.m
//  OpenKey
//
//  Created by Tuyen on 1/27/19.
//  Copyright © 2019 Tuyen Mai. All rights reserved.
//

#import <Carbon/Carbon.h>
#import <IOKit/IOKitLib.h>
#include <libproc.h>
#import "OpenKeyManager.h"

extern void OpenKeyInit(void);

extern CGEventRef OpenKeyCallback(CGEventTapProxy proxy,
                                  CGEventType type,
                                  CGEventRef event,
                                  void *refcon);

extern NSString* ConvertUtil(NSString* str);

@interface OpenKeyManager ()

@end

@implementation OpenKeyManager {

}
static BOOL _isInited = NO;

static CFMachPortRef      eventTap;
static CGEventMask        eventMask;
static CFRunLoopSourceRef runLoopSource;

#pragma mark - Event tap health
// macOS can leave OpenKey in a state where Accessibility still looks granted
// (AXIsProcessTrusted() == true, the event tap is created and enabled) but the
// TCC grant is stale, e.g. after a macOS or OpenKey update. In that state every
// event OpenKey posts (backspaces + accented characters) is silently dropped, so
// Vietnamese typing stops working in every app. It also disables the tap when
// the callback is too slow. We detect both by posting a marked probe event and
// checking that our own tap receives it.

#define OPENKEY_SELFTEST_MARKER 0x4F4B5354 // 'OKST'
#define OPENKEY_SELFTEST_KEYCODE kVK_F20   // no physical key on Mac keyboards

static BOOL     _selfTestReceived = NO;
static BOOL     _healthCheckRunning = NO;
static BOOL     _permissionAlertShown = NO;
static NSTimer* _healthTimer = nil;

// Secure Event Input: while any app has it on, macOS hides every keystroke from
// event taps, so OpenKey (and every other input tool) stops working everywhere.
// Apps turn it on for password fields, but some (Chrome, terminals...) leave it
// on long after. We track who holds it and tell the user once it looks stuck.
static const NSTimeInterval kSecureInputStuckAfter = 60.0;
static const NSTimeInterval kSecureInputPollInterval = 10.0;
static pid_t          _secureInputHolder = 0;
static NSTimeInterval _secureInputSince = 0;
static pid_t          _secureInputAlertedHolder = 0;
static NSTimer*       _secureInputTimer = nil;

// Called at the top of OpenKeyCallback on the main run loop.
// Returns YES when the event belongs to OpenKey itself and must be swallowed.
BOOL OpenKeyHandleControlEvent(CGEventType type, CGEventRef event) {
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        if (eventTap) {
            CGEventTapEnable(eventTap, true);
        }
        return NO;
    }
    if (type == kCGEventKeyUp && event != NULL &&
        CGEventGetIntegerValueField(event, kCGEventSourceUserData) == OPENKEY_SELFTEST_MARKER) {
        _selfTestReceived = YES;
        return YES;
    }
    return NO;
}

+(BOOL)isInited {
    return _isInited;
}

+(BOOL)initEventTap {
    if (_isInited)
        return true;
    
    //init modernKey
    OpenKeyInit();
    
    // Create an event tap. We are interested in key presses.
    eventMask = ((1 << kCGEventKeyDown) |
                 (1 << kCGEventKeyUp) |
                 (1 << kCGEventFlagsChanged) |
                 (1 << kCGEventLeftMouseDown) |
                 (1 << kCGEventRightMouseDown) |
                 (1 << kCGEventLeftMouseDragged) |
                 (1 << kCGEventRightMouseDragged));
    
    eventTap = CGEventTapCreate(kCGSessionEventTap,
                                kCGHeadInsertEventTap,
                                0,
                                eventMask,
                                OpenKeyCallback,
                                NULL);
    
    if (!eventTap) {
        
        fprintf(stderr, "failed to create event tap\n");
        return NO;
    }
    
    _isInited = YES;
    
    // Create a run loop source.
    runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, eventTap, 0);
    
    // Add to the current run loop.
    CFRunLoopAddSource(CFRunLoopGetCurrent(), runLoopSource, kCFRunLoopCommonModes);
    
    // Enable the event tap.
    CGEventTapEnable(eventTap, true);
    
    return YES;
}

+(BOOL)stopEventTap {
    if (_isInited) { //release all object
        CFRunLoopRemoveSource(CFRunLoopGetCurrent(), runLoopSource, kCFRunLoopCommonModes);
        CFRelease(runLoopSource);
        runLoopSource = nil;
        
        CFMachPortInvalidate(eventTap);
        CFRelease(eventTap);
        eventTap = nil;
        
        _isInited = false;
    }
    return YES;
}

#pragma mark -Permission health check

// Post a marked, invisible key-up through the HID tap and report whether our
// own session tap saw it. If OpenKey can no longer post or listen to events
// the probe never arrives.
+(void)runSelfTest:(void (^)(BOOL ok))completion {
    if (!_isInited || !eventTap) {
        completion(NO);
        return;
    }
    // While Secure Event Input is on (password fields...), taps receive no key
    // events at all, so the probe proves nothing. Treat it as healthy.
    if (IsSecureEventInputEnabled()) {
        completion(YES);
        return;
    }
    if (!CGEventTapIsEnabled(eventTap)) {
        CGEventTapEnable(eventTap, true);
    }
    _selfTestReceived = NO;
    CGEventRef probe = CGEventCreateKeyboardEvent(NULL, OPENKEY_SELFTEST_KEYCODE, false);
    if (probe == NULL) {
        completion(YES);
        return;
    }
    CGEventSetIntegerValueField(probe, kCGEventSourceUserData, OPENKEY_SELFTEST_MARKER);
    CGEventPost(kCGHIDEventTap, probe);
    CFRelease(probe);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        completion(_selfTestReceived);
    });
}

+(void)checkHealth {
    if (_healthCheckRunning || _permissionAlertShown) {
        return;
    }
    _healthCheckRunning = YES;
    if (!_isInited) {
        [self initEventTap];
    }
    [self runSelfTest:^(BOOL ok) {
        if (ok) {
            _healthCheckRunning = NO;
            return;
        }
        // Second chance: recreate the tap, then probe again before bothering the user.
        [self stopEventTap];
        [self initEventTap];
        [self runSelfTest:^(BOOL okAfterRetry) {
            _healthCheckRunning = NO;
            if (!okAfterRetry) {
                _permissionAlertShown = YES; // ask once per run; the menu item stays available
                [self showPermissionBrokenAlert];
            }
        }];
    }];
}

+(void)scheduleHealthCheckAfter:(NSTimeInterval)delay {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self checkHealth];
    });
}

+(void)startHealthCheck {
    if (_healthTimer != nil) {
        return;
    }
    [self scheduleHealthCheckAfter:2.0];
    _healthTimer = [NSTimer scheduledTimerWithTimeInterval:120.0
                                                    target:self
                                                  selector:@selector(checkHealth)
                                                  userInfo:nil
                                                   repeats:YES];
    [[NSDistributedNotificationCenter defaultCenter] addObserverForName:@"com.apple.screenIsUnlocked"
                                                                 object:nil
                                                                  queue:[NSOperationQueue mainQueue]
                                                             usingBlock:^(NSNotification *note) {
        [self scheduleHealthCheckAfter:2.0];
    }];
    _secureInputTimer = [NSTimer scheduledTimerWithTimeInterval:kSecureInputPollInterval
                                                         target:self
                                                       selector:@selector(checkSecureInput)
                                                       userInfo:nil
                                                        repeats:YES];
}

#pragma mark -Secure Event Input watch

// The holder is published by WindowServer in the IOConsoleUsers registry
// property (what `ioreg -l | grep SecureInput` shows), one entry per session.
+(pid_t)secureInputHolderFromConsoleUsers:(NSArray*)users uid:(uid_t)uid {
    if (![users isKindOfClass:[NSArray class]]) {
        return 0;
    }
    for (NSDictionary *session in users) {
        if (![session isKindOfClass:[NSDictionary class]]) {
            continue;
        }
        NSNumber *sessionUid = session[@"kCGSSessionUserIDKey"];
        NSNumber *holder = session[@"kCGSSessionSecureInputPID"];
        if ([sessionUid isKindOfClass:[NSNumber class]] && sessionUid.unsignedIntValue == uid &&
            [holder isKindOfClass:[NSNumber class]] && holder.intValue > 0) {
            return holder.intValue;
        }
    }
    return 0;
}

+(pid_t)currentSecureInputHolder {
    if (!IsSecureEventInputEnabled()) {
        return 0;
    }
    io_registry_entry_t root = IORegistryGetRootEntry(MACH_PORT_NULL) /* default main port */;
    if (root == MACH_PORT_NULL) {
        return 0;
    }
    CFTypeRef users = IORegistryEntryCreateCFProperty(root, CFSTR("IOConsoleUsers"), kCFAllocatorDefault, 0);
    IOObjectRelease(root);
    if (users == NULL) {
        return 0;
    }
    pid_t holder = [self secureInputHolderFromConsoleUsers:(__bridge NSArray*)users uid:getuid()];
    CFRelease(users);
    return holder;
}

+(NSString*)nameOfProcess:(pid_t)pid {
    NSString *name = [NSRunningApplication runningApplicationWithProcessIdentifier:pid].localizedName;
    if (name.length > 0) {
        return name;
    }
    char buffer[2 * MAXCOMLEN] = {0};
    if (proc_name(pid, buffer, sizeof(buffer)) > 0) {
        return [NSString stringWithUTF8String:buffer];
    }
    return nil;
}

// The lock screen and OpenKey itself hold Secure Input for good reasons.
+(BOOL)isExpectedSecureInputHolder:(pid_t)pid {
    if (pid == [[NSProcessInfo processInfo] processIdentifier]) {
        return YES;
    }
    NSString *name = [self nameOfProcess:pid];
    return [name isEqualToString:@"loginwindow"];
}

// Feed one observation of the holder (0 = nobody). Returns the pid to warn the
// user about once the same app has held Secure Input for kSecureInputStuckAfter
// seconds, at most once per holder until it lets go; otherwise 0.
+(pid_t)noteSecureInputHolder:(pid_t)holder at:(NSTimeInterval)now {
    if (holder <= 0) {
        _secureInputHolder = 0;
        _secureInputAlertedHolder = 0;
        return 0;
    }
    if (holder != _secureInputHolder) {
        _secureInputHolder = holder;
        _secureInputSince = now;
        _secureInputAlertedHolder = 0;
        return 0;
    }
    if (now - _secureInputSince < kSecureInputStuckAfter || _secureInputAlertedHolder == holder) {
        return 0;
    }
    if ([self isExpectedSecureInputHolder:holder]) {
        return 0;
    }
    _secureInputAlertedHolder = holder;
    return holder;
}

+(void)checkSecureInput {
    pid_t stuck = [self noteSecureInputHolder:[self currentSecureInputHolder]
                                           at:[NSDate timeIntervalSinceReferenceDate]];
    if (stuck > 0) {
        [self showSecureInputAlertForHolder:stuck];
    }
}

// The holder macOS reports is the app that was active when Secure Input was
// turned on. That is the culprit when an app forgets to turn it off after a
// password field (the usual case), but a background process turning it on is
// blamed on whatever app was in front. So we only name the app and leave the
// quitting to the user rather than offering to quit something innocent.
+(void)showSecureInputAlertForHolder:(pid_t)pid {
    NSString *name = [self nameOfProcess:pid] ?: [NSString stringWithFormat:@"tiến trình %d", pid];
    NSAlert *alert = [[NSAlert alloc] init];
    [alert setMessageText:[NSString stringWithFormat:@"%@ đang chặn bộ gõ nên không gõ được tiếng Việt", name]];
    [alert setInformativeText:[NSString stringWithFormat:@"macOS cho biết %@ đang bật chế độ nhập bảo mật (Secure Input) đã hơn 1 phút. Khi chế độ này bật, macOS giấu mọi phím bạn gõ khỏi các bộ gõ, ở tất cả các app chứ không riêng OpenKey.\n\nỨng dụng thường bật chế độ này khi bạn ở ô mật khẩu, nhưng đôi khi quên tắt. Hãy bấm ra khỏi ô mật khẩu, hoặc thoát hẳn %@ (Cmd+Q) rồi mở lại.", name, name]];
    [alert addButtonWithTitle:@"Đã hiểu"];
    [alert.window setLevel:NSStatusWindowLevel];
    [NSApp activateIgnoringOtherApps:YES];
    [alert runModal];
}

+(void)showPermissionBrokenAlert {
    NSAlert *alert = [[NSAlert alloc] init];
    [alert setMessageText:@"OpenKey đang bị macOS chặn quyền nên không gõ được tiếng Việt"];
    [alert setInformativeText:@"Lỗi này thường xảy ra sau khi cập nhật macOS hoặc OpenKey: trong Cài đặt vẫn thấy OpenKey được bật, nhưng quyền thực tế đã mất hiệu lực.\n\nBấm \"Sửa quyền\" để OpenKey xoá quyền cũ và khởi động lại, sau đó bật lại OpenKey trong Cài đặt hệ thống → Quyền riêng tư & Bảo mật → Trợ năng."];
    [alert addButtonWithTitle:@"Sửa quyền"];
    [alert addButtonWithTitle:@"Để sau"];
    [alert.window setLevel:NSStatusWindowLevel];
    [NSApp activateIgnoringOtherApps:YES];
    if ([alert runModal] == NSAlertFirstButtonReturn) {
        [self resetPermissionsAndRelaunch];
    }
}

// Remove OpenKey's stale TCC entries so macOS asks again with a fresh grant.
// tccutil may reset the calling app's own entries without admin rights.
+(NSArray<NSArray<NSString*>*>*)permissionResetArgumentsForBundleId:(NSString*)bundleId {
    NSMutableArray *commands = [NSMutableArray array];
    for (NSString *service in @[@"Accessibility", @"ListenEvent", @"PostEvent"]) {
        [commands addObject:@[@"reset", service, bundleId]];
    }
    return commands;
}

+(void)resetPermissionsAndRelaunch {
    NSString *bundleId = [[NSBundle mainBundle] bundleIdentifier];
    for (NSArray<NSString*> *arguments in [self permissionResetArgumentsForBundleId:bundleId]) {
        @try {
            NSTask *task = [[NSTask alloc] init];
            task.launchPath = @"/usr/bin/tccutil";
            task.arguments = arguments;
            [task launch];
            [task waitUntilExit];
        } @catch (NSException *exception) {
            NSLog(@"OpenKey: tccutil %@ failed: %@", arguments, exception);
        }
    }
    [self relaunch];
}

// /bin/sh arguments that wait for `pid` to exit, then run `opener bundlePath`.
// Values are passed as positional parameters, never spliced into the script.
+(NSArray<NSString*>*)relaunchArgumentsForBundlePath:(NSString*)bundlePath pid:(pid_t)pid opener:(NSString*)opener {
    return @[@"-c",
             @"while /bin/kill -0 \"$1\" 2>/dev/null; do /bin/sleep 0.2; done; \"$2\" \"$0\"",
             bundlePath,
             [NSString stringWithFormat:@"%d", pid],
             opener];
}

// Start a fresh copy once this process has exited (OpenKey allows one instance per user).
+(void)relaunch {
    NSTask *task = [[NSTask alloc] init];
    task.launchPath = @"/bin/sh";
    task.arguments = [self relaunchArgumentsForBundlePath:[[NSBundle mainBundle] bundlePath]
                                                      pid:[[NSProcessInfo processInfo] processIdentifier]
                                                   opener:@"/usr/bin/open"];
    [task launch];
    [NSApp terminate:nil];
}

+(void)resetHealthStateForTesting {
    _healthCheckRunning = NO;
    _permissionAlertShown = NO;
    _selfTestReceived = NO;
    _secureInputHolder = 0;
    _secureInputSince = 0;
    _secureInputAlertedHolder = 0;
}

+(NSArray*)getTableCodes {
    return [[NSArray alloc] initWithObjects:
            @"Unicode",
            @"TCVN3 (ABC)",
            @"VNI Windows",
            @"Unicode tổ hợp",
            @"Vietnamese Locale CP 1258", nil];
}

+(NSString*)getBuildDate {
    return [NSString stringWithUTF8String:__DATE__];
}

#pragma mark -Convert feature
+(BOOL)quickConvert {
    NSPasteboard *pasteboard = [NSPasteboard generalPasteboard];
    NSString *htmlString = [pasteboard stringForType:NSPasteboardTypeHTML];
    NSString *rawString = [pasteboard stringForType:NSPasteboardTypeString];
    bool converted = false;
    if (htmlString != nil) {
        htmlString = ConvertUtil(htmlString);
        converted = true;
    }
    if (rawString != nil) {
        rawString = ConvertUtil(rawString);
        converted = true;
    }
    if (converted) {
        [pasteboard clearContents];
        if (htmlString != nil)
            [pasteboard setString:htmlString forType:NSPasteboardTypeHTML];
        if (rawString != nil)
            [pasteboard setString:rawString forType:NSPasteboardTypeString];
        
        return YES;
    }
    return NO;
}

+(void)showMessage:(NSWindow*)window message:(NSString*)msg subMsg:(NSString*)subMsg {
    NSAlert *alert = [[NSAlert alloc] init];
    [alert setMessageText:msg];
    [alert setInformativeText:subMsg];
    [alert addButtonWithTitle:@"OK"];
    if (window) {
        [alert beginSheetModalForWindow:window completionHandler:^(NSModalResponse returnCode) {
        }];
    } else {
        [alert runModal];
    }
}

#pragma mark -AutoUpdate feature

+(void)checkNewVersion:(NSWindow*)parent callbackFunc:(CheckNewVersionCallback) callback {
    //load new version config
    NSURLSession *aSession = [NSURLSession sessionWithConfiguration:[NSURLSessionConfiguration defaultSessionConfiguration]];
    [[aSession dataTaskWithURL:[NSURL URLWithString:@"https://raw.githubusercontent.com/tuyenvm/OpenKey/master/version.json"] completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        if (((NSHTTPURLResponse *)response).statusCode == 200) {
            if (data) {
                if(NSClassFromString(@"NSJSONSerialization")) {
                    NSError *error = nil;
                    id object = [NSJSONSerialization
                                 JSONObjectWithData:data
                                 options:0
                                 error:&error];
                    
                    if(error) {  }
                    if([object isKindOfClass:[NSDictionary class]]) {
                        NSDictionary *results = object;
                        NSDictionary *ver = [results valueForKey:@"latestVersion"];
                        NSString* versionCodeString = [ver valueForKey:@"versionCode"];
                        int versionCode = (int)[versionCodeString integerValue];
                        int currentVersionCode = (int)[((NSString*)[[NSBundle mainBundle] objectForInfoDictionaryKey: @"CFBundleVersion"]) integerValue];
                        
                        dispatch_async(dispatch_get_main_queue(), ^{
                            if (callback != nil) {
                                callback();
                            }
                            if (versionCode > currentVersionCode || callback != nil) {
                                [self showUpdateMessage:parent needUpdating:versionCode > currentVersionCode newVersion:[ver valueForKey:@"versionName"]];
                            }
                        });
                    }
                    else {
                        //oh my god
                    }
                }
                else {
                    //can not parse json
                }
            }
        }
    }] resume];
}

+(void)showUpdateMessage:(NSWindow*)parent needUpdating:(BOOL)needUpdating newVersion:(NSString*)versionString {
    NSAlert *alert = [[NSAlert alloc] init];
    [alert setMessageText:(needUpdating ? [NSString stringWithFormat:@"OpenKey Có phiên bản mới (%@), bạn có muốn cập nhật không?", versionString] : @"Bạn đang dùng phiên bản mới nhất!")];
    [alert setInformativeText:(needUpdating ? @"Bấm 'Có' để cập nhật OpenKey." : @"")];
    
    if (!needUpdating) {
        [alert addButtonWithTitle:@"OK"];
    } else {
        [alert addButtonWithTitle:@"Có"];
        [alert addButtonWithTitle:@"Không"];
    }
    if (parent == nil) {
        [alert.window makeKeyAndOrderFront:nil];
        [alert.window setLevel:NSStatusWindowLevel];
        NSModalResponse res = [alert runModal];
        if (res == 1000 && needUpdating) {
            [self launchUpdateHelper];
        }
    } else {
        [alert beginSheetModalForWindow:parent completionHandler:^(NSModalResponse returnCode) {
            if (returnCode == 1000 && needUpdating) {
                [self launchUpdateHelper];
            }
        }];
    }
}

+(void)launchUpdateHelper {
    //check update app has exist or not
    NSError *copyError = nil;
    NSString* target = [NSString stringWithFormat:@"%@/OpenKeyUpdate.app", [self getApplicationSupportFolder]];
    [[NSFileManager defaultManager] removeItemAtPath:target error:&copyError];
    if (![[NSFileManager defaultManager] fileExistsAtPath:target]) {
        [[NSFileManager defaultManager] createDirectoryAtPath:[self getApplicationSupportFolder] withIntermediateDirectories:YES attributes:nil error:nil];
        
        if (![[NSFileManager defaultManager] copyItemAtPath:[self getUpdateBundlePath] toPath:target error:&copyError]) {
            NSLog(@"Error on copy");
        }
    }
    
    NSWorkspace *workspace = [NSWorkspace sharedWorkspace];
    NSURL *url = [NSURL fileURLWithPath:[workspace fullPathForApplication:target]];
    NSError *error = nil;
    NSArray *arguments = [NSArray arrayWithObjects: @"yeah", nil];
    [workspace launchApplicationAtURL:url options:0 configuration:[NSDictionary dictionaryWithObject:arguments forKey:NSWorkspaceLaunchConfigurationArguments] error:&error];
    
    [NSApp terminate:0]; //exit main app
}

+(NSString*)getApplicationSupportFolder {
    NSArray *paths = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES);
    NSString *applicationSupportDirectory = [paths firstObject];
    return [NSString stringWithFormat:@"%@/OpenKey", applicationSupportDirectory];
}

+(NSString*)getUpdateBundlePath {
    NSString *currentpath = [[NSBundle mainBundle] bundlePath];
    return [NSString stringWithFormat:@"%@/Contents/Library/LoginItems/OpenKeyUpdate.app", currentpath];
}
@end
