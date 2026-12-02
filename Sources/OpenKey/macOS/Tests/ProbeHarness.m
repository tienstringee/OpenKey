//
//  ProbeHarness.m
//  Integration check for the permission health probe: creates the real event
//  tap through OpenKeyManager, posts the real probe and reports whether it came
//  back. Packaged as ProbeHarness.app by run_probe_integration.sh so macOS
//  attributes TCC permissions to it the same way it does for OpenKey.app.
//
//  Output (one line): trusted=<0|1> tap=<0|1> probe=<healthy|broken>
//

#import <Cocoa/Cocoa.h>
#import "OpenKeyManager.h"

int main(int argc, const char * argv[]) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];

        NSString *outPath = nil;
        NSArray<NSString*> *args = [[NSProcessInfo processInfo] arguments];
        NSUInteger outIndex = [args indexOfObject:@"--out"];
        if (outIndex != NSNotFound && outIndex + 1 < args.count) {
            outPath = args[outIndex + 1];
        }

        BOOL trusted = AXIsProcessTrusted();
        BOOL tap = [OpenKeyManager initEventTap];

        __block NSString *probe = nil;
        [OpenKeyManager runSelfTest:^(BOOL ok) {
            probe = ok ? @"healthy" : @"broken";
        }];
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:10];
        while (probe == nil && [deadline timeIntervalSinceNow] > 0) {
            [[NSRunLoop mainRunLoop] runMode:NSDefaultRunLoopMode
                                  beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
        }

        NSString *line = [NSString stringWithFormat:@"trusted=%d tap=%d probe=%@\n",
                          trusted, tap, probe ?: @"timeout"];
        if (outPath) {
            [line writeToFile:outPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
        } else {
            printf("%s", line.UTF8String);
        }
        return 0;
    }
}
