//
//  TestStubs.m
//  Stand-ins for the engine symbols OpenKeyManager.m links against, so the
//  manager can be compiled and tested without the Xcode project.
//

#import <Cocoa/Cocoa.h>

BOOL OpenKeyHandleControlEvent(CGEventType type, CGEventRef event);

int OpenKeyInitCallCount = 0;

void OpenKeyInit(void) {
    OpenKeyInitCallCount++;
}

// Same prologue as the real OpenKeyCallback in OpenKey.mm; the engine part is
// irrelevant to the permission health check.
CGEventRef OpenKeyCallback(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *refcon) {
    if (OpenKeyHandleControlEvent(type, event)) {
        return NULL;
    }
    return event;
}

NSString* ConvertUtil(NSString* str) {
    return str;
}
