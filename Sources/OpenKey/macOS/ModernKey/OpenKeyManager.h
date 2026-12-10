//
//  OpenKeyManager.h
//  ModernKey
//
//  Created by Tuyen on 1/27/19.
//  Copyright © 2019 Tuyen Mai. All rights reserved.
//

#ifndef OpenKeyManager_h
#define OpenKeyManager_h

#import <Cocoa/Cocoa.h>

typedef void (^CheckNewVersionCallback)(void);

@interface OpenKeyManager : NSObject
+(BOOL)isInited;
+(BOOL)initEventTap;
+(BOOL)stopEventTap;

// Permission / event tap health
+(void)startHealthCheck;
+(void)scheduleHealthCheckAfter:(NSTimeInterval)delay;
+(void)resetPermissionsAndRelaunch;
+(void)relaunch;

// Exposed for tests
+(void)checkHealth;
+(void)runSelfTest:(void (^)(BOOL ok))completion;
+(void)showPermissionBrokenAlert;
+(NSArray<NSArray<NSString*>*>*)permissionResetArgumentsForBundleId:(NSString*)bundleId;
+(NSArray<NSString*>*)relaunchArgumentsForBundlePath:(NSString*)bundlePath pid:(pid_t)pid opener:(NSString*)opener;
+(void)resetHealthStateForTesting;
+(void)checkSecureInput;
+(pid_t)secureInputHolderFromConsoleUsers:(NSArray*)users uid:(uid_t)uid;
+(pid_t)currentSecureInputHolder;
+(BOOL)isExpectedSecureInputHolder:(pid_t)pid;
+(pid_t)noteSecureInputHolder:(pid_t)holder at:(NSTimeInterval)now;
+(void)showSecureInputAlertForHolder:(pid_t)pid;

+(NSArray*)getTableCodes;

+(NSString*)getBuildDate;
+(void)showMessage:(NSWindow*)window message:(NSString*)msg subMsg:(NSString*)subMsg;

+(BOOL)quickConvert;

+(void)checkNewVersion:(NSWindow*)parent callbackFunc:(CheckNewVersionCallback) callback;
@end

#endif /* OpenKeyManager_h */
