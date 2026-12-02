//
//  OpenKeyManagerTests.m
//  Unit tests for the permission health check in OpenKeyManager.
//  Plain Objective-C so they build with clang alone (no Xcode / XCTest):
//      Sources/OpenKey/macOS/Tests/run_unit_tests.sh
//

#import <Cocoa/Cocoa.h>
#import <Carbon/Carbon.h>
#import <objc/runtime.h>
#import "OpenKeyManager.h"

BOOL OpenKeyHandleControlEvent(CGEventType type, CGEventRef event);

static int gFailures = 0;
static int gChecks = 0;

#define CHECK(cond, ...) do { \
    gChecks++; \
    if (!(cond)) { \
        gFailures++; \
        fprintf(stderr, "  FAIL %s:%d: %s — ", __FILE__, __LINE__, #cond); \
        fprintf(stderr, __VA_ARGS__); \
        fprintf(stderr, "\n"); \
    } \
} while (0)

#define CHECK_EQ_INT(a, b) CHECK((a) == (b), "expected %d, got %d", (int)(b), (int)(a))

static void runTest(const char *name, void (^body)(void)) {
    int before = gFailures;
    [OpenKeyManager resetHealthStateForTesting];
    body();
    printf("%s %s\n", gFailures == before ? "ok  " : "FAIL", name);
}

#pragma mark - Class method stubbing

static void stubClassMethod(SEL selector, id block, NSMutableDictionary *originals) {
    Class meta = object_getClass([OpenKeyManager class]);
    Method method = class_getClassMethod([OpenKeyManager class], selector);
    IMP original = method_setImplementation(method, imp_implementationWithBlock(block));
    originals[NSStringFromSelector(selector)] = [NSValue valueWithPointer:original];
    (void)meta;
}

static void restoreClassMethods(NSDictionary *originals) {
    for (NSString *name in originals) {
        Method method = class_getClassMethod([OpenKeyManager class], NSSelectorFromString(name));
        method_setImplementation(method, [originals[name] pointerValue]);
    }
}

// Health-check collaborators replaced by counters / scripted probe results.
typedef struct {
    int selfTests;
    int initTaps;
    int stopTaps;
    int alerts;
} HealthCalls;

static void withScriptedHealth(NSArray<NSNumber*> *probeResults, BOOL completeProbes,
                               void (^body)(HealthCalls *calls)) {
    __block HealthCalls calls = {0, 0, 0, 0};
    __block NSUInteger next = 0;
    NSMutableDictionary *originals = [NSMutableDictionary dictionary];
    stubClassMethod(@selector(runSelfTest:), ^(id cls, void (^completion)(BOOL)) {
        calls.selfTests++;
        BOOL ok = next < probeResults.count ? probeResults[next].boolValue : YES;
        next++;
        if (completeProbes) {
            completion(ok);
        }
    }, originals);
    stubClassMethod(@selector(initEventTap), ^BOOL(id cls) { calls.initTaps++; return YES; }, originals);
    stubClassMethod(@selector(stopEventTap), ^BOOL(id cls) { calls.stopTaps++; return YES; }, originals);
    stubClassMethod(@selector(showPermissionBrokenAlert), ^(id cls) { calls.alerts++; }, originals);
    body(&calls);
    restoreClassMethods(originals);
}

#pragma mark - Helpers

static CGEventRef keyEvent(CGKeyCode key, bool down, int64_t userData) {
    CGEventRef event = CGEventCreateKeyboardEvent(NULL, key, down);
    CGEventSetIntegerValueField(event, kCGEventSourceUserData, userData);
    return event;
}

static BOOL waitForFile(NSString *path, NSTimeInterval timeout) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
    while ([deadline timeIntervalSinceNow] > 0) {
        if ([[NSFileManager defaultManager] fileExistsAtPath:path]) {
            return YES;
        }
        [NSThread sleepForTimeInterval:0.05];
    }
    return [[NSFileManager defaultManager] fileExistsAtPath:path];
}

#pragma mark - Tests

int main(int argc, const char * argv[]) {
    @autoreleasepool {
        [NSApplication sharedApplication];

        printf("OpenKeyHandleControlEvent\n");

        runTest("probe key-up with marker is swallowed", ^{
            CGEventRef probe = keyEvent(kVK_F20, false, 0x4F4B5354);
            CHECK(OpenKeyHandleControlEvent(kCGEventKeyUp, probe) == YES, "probe must be swallowed");
            CFRelease(probe);
        });

        runTest("ordinary key-up passes through", ^{
            CGEventRef event = keyEvent(kVK_ANSI_A, false, 0);
            CHECK(OpenKeyHandleControlEvent(kCGEventKeyUp, event) == NO, "normal key must pass");
            CFRelease(event);
        });

        runTest("key-up with another app's user data passes through", ^{
            CGEventRef event = keyEvent(kVK_F20, false, 42);
            CHECK(OpenKeyHandleControlEvent(kCGEventKeyUp, event) == NO, "foreign user data must pass");
            CFRelease(event);
        });

        runTest("key-down carrying the marker passes through", ^{
            CGEventRef event = keyEvent(kVK_F20, true, 0x4F4B5354);
            CHECK(OpenKeyHandleControlEvent(kCGEventKeyDown, event) == NO, "only the key-up is a probe");
            CFRelease(event);
        });

        runTest("tap-disabled notifications are passed on, not swallowed", ^{
            CHECK(OpenKeyHandleControlEvent(kCGEventTapDisabledByTimeout, NULL) == NO, "timeout");
            CHECK(OpenKeyHandleControlEvent(kCGEventTapDisabledByUserInput, NULL) == NO, "user input");
        });

        printf("runSelfTest\n");

        runTest("reports broken when no event tap could be created", ^{
            __block int calls = 0;
            __block BOOL result = YES;
            [OpenKeyManager runSelfTest:^(BOOL ok) { calls++; result = ok; }];
            CHECK_EQ_INT(calls, 1);
            CHECK(result == NO, "no tap means permission is missing");
        });

        printf("checkHealth\n");

        runTest("healthy probe: no tap restart, no alert", ^{
            withScriptedHealth(@[@YES], YES, ^(HealthCalls *c) {
                [OpenKeyManager checkHealth];
                CHECK_EQ_INT(c->selfTests, 1);
                CHECK_EQ_INT(c->stopTaps, 0);
                CHECK_EQ_INT(c->alerts, 0);
            });
        });

        runTest("one failed probe: tap is recreated, retry passes, no alert", ^{
            withScriptedHealth(@[@NO, @YES], YES, ^(HealthCalls *c) {
                [OpenKeyManager checkHealth];
                CHECK_EQ_INT(c->selfTests, 2);
                CHECK_EQ_INT(c->stopTaps, 1);
                CHECK(c->initTaps >= 1, "tap must be recreated");
                CHECK_EQ_INT(c->alerts, 0);
            });
        });

        runTest("two failed probes: user is alerted once", ^{
            withScriptedHealth(@[@NO, @NO], YES, ^(HealthCalls *c) {
                [OpenKeyManager checkHealth];
                CHECK_EQ_INT(c->selfTests, 2);
                CHECK_EQ_INT(c->alerts, 1);
            });
        });

        runTest("after the alert, later checks don't probe or alert again", ^{
            withScriptedHealth(@[@NO, @NO, @NO, @NO], YES, ^(HealthCalls *c) {
                [OpenKeyManager checkHealth];
                [OpenKeyManager checkHealth];
                [OpenKeyManager checkHealth];
                CHECK_EQ_INT(c->selfTests, 2);
                CHECK_EQ_INT(c->alerts, 1);
            });
        });

        runTest("a check already in flight blocks overlapping checks", ^{
            withScriptedHealth(@[@YES], NO, ^(HealthCalls *c) {
                [OpenKeyManager checkHealth];
                [OpenKeyManager checkHealth];
                CHECK_EQ_INT(c->selfTests, 1);
            });
        });

        runTest("checks keep running while healthy", ^{
            withScriptedHealth(@[@YES, @YES, @YES], YES, ^(HealthCalls *c) {
                [OpenKeyManager checkHealth];
                [OpenKeyManager checkHealth];
                [OpenKeyManager checkHealth];
                CHECK_EQ_INT(c->selfTests, 3);
                CHECK_EQ_INT(c->alerts, 0);
            });
        });

        printf("permission reset\n");

        runTest("resets Accessibility, ListenEvent and PostEvent for the bundle", ^{
            NSArray *commands = [OpenKeyManager permissionResetArgumentsForBundleId:@"com.tuyenmai.openkey"];
            NSArray *expected = @[@[@"reset", @"Accessibility", @"com.tuyenmai.openkey"],
                                  @[@"reset", @"ListenEvent", @"com.tuyenmai.openkey"],
                                  @[@"reset", @"PostEvent", @"com.tuyenmai.openkey"]];
            CHECK([commands isEqualToArray:expected], "got %s", [[commands description] UTF8String]);
        });

        printf("relaunch\n");

        runTest("opener runs only after the old process exits, with the exact bundle path", ^{
            NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:
                             [NSString stringWithFormat:@"openkey-relaunch-%d", getpid()]];
            [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
            NSString *marker = [dir stringByAppendingPathComponent:@"opened.txt"];
            NSString *opener = [dir stringByAppendingPathComponent:@"fake-open.sh"];
            NSString *script = [NSString stringWithFormat:@"#!/bin/sh\nprintf '%%s' \"$1\" > '%@'\n", marker];
            [script writeToFile:opener atomically:YES encoding:NSUTF8StringEncoding error:nil];
            [[NSFileManager defaultManager] setAttributes:@{NSFilePosixPermissions: @0755} ofItemAtPath:opener error:nil];

            // stands in for the OpenKey process that is quitting
            NSTask *oldApp = [NSTask launchedTaskWithLaunchPath:@"/bin/sleep" arguments:@[@"30"]];
            NSString *injected = [dir stringByAppendingPathComponent:@"injected"];
            NSString *bundlePath = [NSString stringWithFormat:@"/Applications/Open Key \"beta\" $(touch '%@').app", injected];

            NSTask *relauncher = [[NSTask alloc] init];
            relauncher.launchPath = @"/bin/sh";
            relauncher.arguments = [OpenKeyManager relaunchArgumentsForBundlePath:bundlePath
                                                                              pid:oldApp.processIdentifier
                                                                           opener:opener];
            [relauncher launch];

            CHECK(!waitForFile(marker, 1.0), "opener must wait while the old process is alive");
            [oldApp terminate];
            CHECK(waitForFile(marker, 3.0), "opener must run once the old process is gone");
            NSString *opened = [NSString stringWithContentsOfFile:marker encoding:NSUTF8StringEncoding error:nil];
            CHECK([opened isEqualToString:bundlePath], "opened %s", opened.UTF8String);
            [relauncher waitUntilExit];
            CHECK(![[NSFileManager defaultManager] fileExistsAtPath:injected], "bundle path must not be executed by the shell");
            [[NSFileManager defaultManager] removeItemAtPath:dir error:nil];
        });

        printf("\n%d checks, %d failed\n", gChecks, gFailures);
        return gFailures == 0 ? 0 : 1;
    }
}
