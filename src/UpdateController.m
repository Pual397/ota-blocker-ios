#import "UpdateController.h"

#import <dirent.h>
#import <dlfcn.h>
#import <errno.h>
#import <grp.h>
#import <pwd.h>
#import <signal.h>
#import <sqlite3.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>
#import <sys/stat.h>
#import <sys/sysctl.h>
#import <unistd.h>

@protocol OTAFollowUpItemProtocol <NSObject>
@optional
- (NSString *)uniqueIdentifier;
- (NSString *)clientIdentifier;
- (NSString *)groupIdentifier;
- (NSString *)title;
@end

@protocol OTAFollowUpControllerProtocol <NSObject>
@optional
- (instancetype)initWithClientIdentifier:(NSString *)clientIdentifier;
- (NSArray<id<OTAFollowUpItemProtocol>> *)pendingFollowUpItems:(NSError **)error;
- (BOOL)clearPendingFollowUpItemsWithUniqueIdentifiers:(NSArray<NSString *> *)identifiers error:(NSError **)error;
@end

typedef int (*proc_pidpath_fn)(int pid, void *buffer, uint32_t buffersize);

static proc_pidpath_fn resolveProcPidPath(void) {
    static proc_pidpath_fn fn = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        fn = (proc_pidpath_fn)dlsym(RTLD_DEFAULT, "proc_pidpath");
    });
    return fn;
}

static const char *kMobileAssetDir = "/var/MobileSoftwareUpdate/MobileAsset";
static const char *kAssetsV2Dir = "/var/MobileSoftwareUpdate/MobileAsset/AssetsV2";

static void appendLog(NSMutableString *logOut, NSString *format, ...) {
    if (!logOut) return;
    va_list args;
    va_start(args, format);
    NSString *line = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    [logOut appendString:line];
    [logOut appendString:@"\n"];
}

static BOOL matchesTargetProcessName(const char *name, BOOL includeMobileAssetd) {
    if (!name || name[0] == '\0') return NO;
    static const char *kTargets[] = {
        "softwareupdateservicesd",
        "softwareupdated",
        "com.apple.MobileSoftwareUpdate.CleanupPreparePathService",
        "Preferences",
    };
    size_t count = sizeof(kTargets) / sizeof(kTargets[0]);
    for (size_t i = 0; i < count; i++) {
        if (strcmp(name, kTargets[i]) == 0) {
            return YES;
        }
    }
    if (includeMobileAssetd && (strcmp(name, "mobileassetd") == 0 || strcmp(name, "followupd") == 0)) {
        return YES;
    }
    return NO;
}

static void killTargetProcesses(NSMutableString *logOut, BOOL includeMobileAssetd) {
    int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0 };
    size_t size = 0;
    if (sysctl(mib, 4, NULL, &size, NULL, 0) != 0 || size == 0) {
        appendLog(logOut, @"[WARN] Failed to query process list (errno=%d)", errno);
        return;
    }

    size += sizeof(struct kinfo_proc) * 16;
    struct kinfo_proc *procs = (struct kinfo_proc *)malloc(size);
    if (!procs) {
        appendLog(logOut, @"[WARN] Out of memory querying processes");
        return;
    }

    if (sysctl(mib, 4, procs, &size, NULL, 0) != 0) {
        appendLog(logOut, @"[WARN] sysctl KERN_PROC_ALL failed (errno=%d)", errno);
        free(procs);
        return;
    }

    pid_t selfPid = getpid();
    size_t procCount = size / sizeof(struct kinfo_proc);
    int killedCount = 0;

    for (size_t i = 0; i < procCount; i++) {
        pid_t pid = procs[i].kp_proc.p_pid;
        if (pid <= 0 || pid == selfPid) continue;

        char pathBuf[4096];
        memset(pathBuf, 0, sizeof(pathBuf));
        const char *baseName = NULL;

        proc_pidpath_fn pidPathFn = resolveProcPidPath();
        if (pidPathFn && pidPathFn(pid, pathBuf, sizeof(pathBuf)) > 0) {
            const char *slash = strrchr(pathBuf, '/');
            baseName = slash ? (slash + 1) : pathBuf;
        } else {
            baseName = procs[i].kp_proc.p_comm;
        }

        if (matchesTargetProcessName(baseName, includeMobileAssetd)) {
            if (kill(pid, SIGKILL) == 0) {
                appendLog(logOut, @"[OK] Killed %s (pid=%d)", baseName, pid);
                killedCount++;
            } else if (errno != ESRCH) {
                appendLog(logOut, @"[WARN] Failed to kill %s (pid=%d, errno=%d)", baseName, pid, errno);
            }
        }
    }

    free(procs);
    if (killedCount == 0) {
        appendLog(logOut, @"[INFO] No target update processes were running");
    } else {
        usleep(150000);
    }
}

static int clearImmutableRecursive(const char *path, NSMutableString *logOut) {
    struct stat st;
    if (lstat(path, &st) != 0) {
        if (errno == ENOENT) {
            return 0;
        }
        appendLog(logOut, @"[ERR] lstat failed for %s: %s", path, strerror(errno));
        return -1;
    }

    if (!S_ISLNK(st.st_mode) && (st.st_flags & SF_IMMUTABLE) != 0) {
        uint32_t newFlags = st.st_flags & ~(uint32_t)SF_IMMUTABLE;
        if (chflags(path, newFlags) != 0) {
            appendLog(logOut, @"[ERR] chflags clear failed for %s: %s", path, strerror(errno));
            return -1;
        }
    }

    if (S_ISDIR(st.st_mode)) {
        DIR *dir = opendir(path);
        if (!dir) {
            appendLog(logOut, @"[ERR] opendir failed for %s: %s", path, strerror(errno));
            return -1;
        }

        int rc = 0;
        struct dirent *entry = NULL;
        while ((entry = readdir(dir)) != NULL) {
            if (strcmp(entry->d_name, ".") == 0 || strcmp(entry->d_name, "..") == 0) {
                continue;
            }
            size_t len = strlen(path) + 1 + strlen(entry->d_name) + 1;
            char *child = (char *)malloc(len);
            if (!child) {
                rc = -1;
                break;
            }
            snprintf(child, len, "%s/%s", path, entry->d_name);
            if (clearImmutableRecursive(child, logOut) != 0) {
                rc = -1;
            }
            free(child);
        }
        closedir(dir);
        return rc;
    }

    return 0;
}

static int mkdirP(const char *path, mode_t mode, NSMutableString *logOut) {
    char tmp[1024];
    size_t len = strlen(path);
    if (len == 0 || len >= sizeof(tmp)) {
        appendLog(logOut, @"[ERR] Invalid directory path");
        return -1;
    }

    memcpy(tmp, path, len + 1);
    while (len > 1 && tmp[len - 1] == '/') {
        tmp[len - 1] = '\0';
        len--;
    }

    for (char *p = tmp + 1; *p; p++) {
        if (*p == '/') {
            *p = '\0';
            if (mkdir(tmp, mode) != 0 && errno != EEXIST) {
                appendLog(logOut, @"[ERR] mkdir failed for %s: %s", tmp, strerror(errno));
                return -1;
            }
            *p = '/';
        }
    }

    if (mkdir(tmp, mode) != 0 && errno != EEXIST) {
        appendLog(logOut, @"[ERR] mkdir failed for %s: %s", tmp, strerror(errno));
        return -1;
    }
    return 0;
}

static int removeRecursive(const char *path, NSMutableString *logOut) {
    struct stat st;
    if (lstat(path, &st) != 0) {
        if (errno == ENOENT) {
            return 0;
        }
        appendLog(logOut, @"[ERR] lstat failed for %s: %s", path, strerror(errno));
        return -1;
    }

    if (!S_ISLNK(st.st_mode) && (st.st_flags & SF_IMMUTABLE) != 0) {
        chflags(path, st.st_flags & ~(uint32_t)SF_IMMUTABLE);
    }

    if (S_ISDIR(st.st_mode)) {
        DIR *dir = opendir(path);
        if (!dir) {
            appendLog(logOut, @"[ERR] opendir failed for %s: %s", path, strerror(errno));
            return -1;
        }

        int rc = 0;
        struct dirent *entry = NULL;
        while ((entry = readdir(dir)) != NULL) {
            if (strcmp(entry->d_name, ".") == 0 || strcmp(entry->d_name, "..") == 0) {
                continue;
            }
            size_t len = strlen(path) + 1 + strlen(entry->d_name) + 1;
            char *child = (char *)malloc(len);
            if (!child) {
                rc = -1;
                break;
            }
            snprintf(child, len, "%s/%s", path, entry->d_name);
            if (removeRecursive(child, logOut) != 0) {
                rc = -1;
            }
            free(child);
        }
        closedir(dir);

        if (rc != 0) return rc;

        if (rmdir(path) != 0) {
            appendLog(logOut, @"[ERR] rmdir failed for %s: %s", path, strerror(errno));
            return -1;
        }
        return 0;
    }

    if (unlink(path) != 0) {
        appendLog(logOut, @"[ERR] unlink failed for %s: %s", path, strerror(errno));
        return -1;
    }
    return 0;
}

static int chmodRecursive(const char *path, mode_t mode, NSMutableString *logOut) {
    struct stat st;
    if (lstat(path, &st) != 0) {
        appendLog(logOut, @"[ERR] lstat failed for %s: %s", path, strerror(errno));
        return -1;
    }

    if (!S_ISLNK(st.st_mode)) {
        if (chmod(path, mode) != 0) {
            appendLog(logOut, @"[ERR] chmod failed for %s: %s", path, strerror(errno));
            return -1;
        }
    }

    if (S_ISDIR(st.st_mode)) {
        DIR *dir = opendir(path);
        if (!dir) return -1;
        int rc = 0;
        struct dirent *entry = NULL;
        while ((entry = readdir(dir)) != NULL) {
            if (strcmp(entry->d_name, ".") == 0 || strcmp(entry->d_name, "..") == 0) continue;
            size_t len = strlen(path) + 1 + strlen(entry->d_name) + 1;
            char *child = (char *)malloc(len);
            if (!child) { rc = -1; break; }
            snprintf(child, len, "%s/%s", path, entry->d_name);
            if (chmodRecursive(child, mode, logOut) != 0) rc = -1;
            free(child);
        }
        closedir(dir);
        return rc;
    }

    return 0;
}

static int chownRecursive(const char *path, uid_t uid, gid_t gid, NSMutableString *logOut) {
    struct stat st;
    if (lstat(path, &st) != 0) {
        appendLog(logOut, @"[ERR] lstat failed for %s: %s", path, strerror(errno));
        return -1;
    }

    if (lchown(path, uid, gid) != 0) {
        appendLog(logOut, @"[ERR] lchown failed for %s: %s", path, strerror(errno));
        return -1;
    }

    if (S_ISDIR(st.st_mode)) {
        DIR *dir = opendir(path);
        if (!dir) return -1;
        int rc = 0;
        struct dirent *entry = NULL;
        while ((entry = readdir(dir)) != NULL) {
            if (strcmp(entry->d_name, ".") == 0 || strcmp(entry->d_name, "..") == 0) continue;
            size_t len = strlen(path) + 1 + strlen(entry->d_name) + 1;
            char *child = (char *)malloc(len);
            if (!child) { rc = -1; break; }
            snprintf(child, len, "%s/%s", path, entry->d_name);
            if (chownRecursive(child, uid, gid, logOut) != 0) rc = -1;
            free(child);
        }
        closedir(dir);
        return rc;
    }

    return 0;
}

@implementation UpdateController

+ (OTAUpdateState)currentUpdateState:(NSString * _Nullable * _Nullable)detailOut {
    struct stat st;
    if (lstat(kAssetsV2Dir, &st) != 0) {
        if (errno == ENOENT) {
            if (detailOut) {
                *detailOut = @"AssetsV2 目录不存在（未锁定）";
            }
            return OTAUpdateStateEnabled;
        }
        if (detailOut) {
            *detailOut = [NSString stringWithFormat:@"无法读取状态 (errno=%d: %s)", errno, strerror(errno)];
        }
        return OTAUpdateStateUnknown;
    }

    BOOL immutable = (st.st_flags & SF_IMMUTABLE) != 0;
    if (detailOut) {
        *detailOut = [NSString stringWithFormat:@"SF_IMMUTABLE: %@ | mode: %04o | uid: %u",
                      immutable ? @"ON (已锁定)" : @"OFF (未锁定)",
                      (unsigned int)(st.st_mode & 07777),
                      (unsigned int)st.st_uid];
    }
    return immutable ? OTAUpdateStateDisabled : OTAUpdateStateEnabled;
}

+ (int)executeDisableUpdates:(NSMutableString *)logOut {
    if (geteuid() != 0) {
        appendLog(logOut, @"[ERR] Root privileges required (euid=%u). Install via TrollStore or jailbreak.", (unsigned int)geteuid());
        return 1;
    }

    appendLog(logOut, @"[1/7] Terminating OTA update daemons and Preferences...");
    killTargetProcesses(logOut, NO);

    appendLog(logOut, @"[2/7] Clearing SF_IMMUTABLE flags on MobileAsset...");
    if (clearImmutableRecursive(kMobileAssetDir, logOut) != 0) {
        return 2;
    }

    appendLog(logOut, @"[3/7] Ensuring AssetsV2 directory exists...");
    if (mkdirP(kAssetsV2Dir, 0755, logOut) != 0) {
        return 3;
    }

    appendLog(logOut, @"[4/7] Removing AssetsV2 directory...");
    if (removeRecursive(kAssetsV2Dir, logOut) != 0) {
        return 4;
    }

    appendLog(logOut, @"[5/7] Recreating empty AssetsV2 directory...");
    if (mkdirP(kAssetsV2Dir, 0755, logOut) != 0) {
        return 5;
    }

    appendLog(logOut, @"[6/7] Setting permissions (0777) and owner (mobile:mobile)...");
    if (chmodRecursive(kAssetsV2Dir, 0777, logOut) != 0) {
        return 6;
    }

    uid_t mobileUid = 501;
    gid_t mobileGid = 501;
    struct passwd *pw = getpwnam("mobile");
    if (pw) {
        mobileUid = pw->pw_uid;
        mobileGid = pw->pw_gid;
    }
    struct group *gr = getgrnam("mobile");
    if (gr) {
        mobileGid = gr->gr_gid;
    }

    if (chownRecursive(kAssetsV2Dir, mobileUid, mobileGid, logOut) != 0) {
        return 7;
    }

    appendLog(logOut, @"[7/7] Setting SF_IMMUTABLE (schg/schange/simmutable) on AssetsV2...");
    struct stat st;
    if (lstat(kAssetsV2Dir, &st) != 0) {
        appendLog(logOut, @"[ERR] lstat failed on AssetsV2: %s", strerror(errno));
        return 8;
    }
    if (chflags(kAssetsV2Dir, st.st_flags | SF_IMMUTABLE) != 0) {
        appendLog(logOut, @"[ERR] chflags SF_IMMUTABLE failed: %s", strerror(errno));
        return 9;
    }

    if (lstat(kAssetsV2Dir, &st) != 0 || (st.st_flags & SF_IMMUTABLE) == 0) {
        appendLog(logOut, @"[ERR] Verification failed: SF_IMMUTABLE flag not present");
        return 10;
    }

    appendLog(logOut, @"[DONE] Updates disabled successfully.");
    return 0;
}

+ (int)executeRestoreUpdates:(NSMutableString *)logOut {
    if (geteuid() != 0) {
        appendLog(logOut, @"[ERR] Root privileges required (euid=%u). Install via TrollStore or jailbreak.", (unsigned int)geteuid());
        return 1;
    }

    appendLog(logOut, @"[1/2] Clearing SF_IMMUTABLE flags recursively on MobileAsset...");
    if (clearImmutableRecursive(kMobileAssetDir, logOut) != 0) {
        return 2;
    }

    appendLog(logOut, @"[2/2] Verifying AssetsV2 flags...");
    struct stat st;
    if (lstat(kAssetsV2Dir, &st) == 0 && (st.st_flags & SF_IMMUTABLE) != 0) {
        appendLog(logOut, @"[ERR] Verification failed: SF_IMMUTABLE flag is still set");
        return 3;
    }

    appendLog(logOut, @"[DONE] Updates restored successfully.");
    return 0;
}

static void clearCFPrefsDomain(CFStringRef domain, CFStringRef user, NSMutableString *logOut) {
    CFArrayRef keys = CFPreferencesCopyKeyList(domain, user, kCFPreferencesAnyHost);
    if (keys) {
        CFIndex count = CFArrayGetCount(keys);
        if (count > 0) {
            CFPreferencesSetMultiple(NULL, keys, domain, user, kCFPreferencesAnyHost);
            CFPreferencesSynchronize(domain, user, kCFPreferencesAnyHost);
            appendLog(logOut, @"[OK] Cleared %ld preference keys in %@ (%@)", (long)count, (__bridge NSString *)domain, (__bridge NSString *)user);
        }
        CFRelease(keys);
    }
}

static void disableAutoUpdatePreferences(uid_t mobileUid, gid_t mobileGid, NSMutableString *logOut) {
    NSArray<NSString *> *trueKeys = @[
        @"SUDisableAutoDownload",
    ];

    NSArray<NSString *> *falseKeys = @[
        @"AutoDownload",
        @"SUAutomaticDownloadEnabled",
        @"SUAutomaticUpdateV2Enabled",
        @"SUAutoUpdateEnabled",
        @"SUAutoDownload",
        @"SUAutoInstallSystemDataFiles",
        @"SUAutoInstallSecurityResponse",
        @"SUAutoInstallSystemDataFilesAndSecurityUpdates",
        @"AutoInstallSystemDataFiles",
        @"AutoInstallSecurityResponse",
        @"AutomaticUpdateV2Enabled",
        @"PreviousUserSpecifiedAutomaticUpdateV2Enabled",
        @"PreviousUserSpecifiedAutoInstallSecurityResponse",
        @"PreviousUserSpecifiedAutoInstallSystemDataFiles",
    ];

    CFStringRef domain = CFSTR("com.apple.softwareupdateservicesd");
    NSMutableDictionary *plistDict = [NSMutableDictionary dictionary];
    for (NSString *key in trueKeys) {
        CFStringRef cfKey = (__bridge CFStringRef)key;
        CFPreferencesSetValue(cfKey, kCFBooleanTrue, domain, CFSTR("mobile"), kCFPreferencesAnyHost);
        CFPreferencesSetValue(cfKey, kCFBooleanTrue, domain, CFSTR("root"), kCFPreferencesAnyHost);
        CFPreferencesSetValue(cfKey, kCFBooleanTrue, domain, kCFPreferencesAnyUser, kCFPreferencesAnyHost);
        plistDict[key] = @YES;
    }
    for (NSString *key in falseKeys) {
        CFStringRef cfKey = (__bridge CFStringRef)key;
        CFPreferencesSetValue(cfKey, kCFBooleanFalse, domain, CFSTR("mobile"), kCFPreferencesAnyHost);
        CFPreferencesSetValue(cfKey, kCFBooleanFalse, domain, CFSTR("root"), kCFPreferencesAnyHost);
        CFPreferencesSetValue(cfKey, kCFBooleanFalse, domain, kCFPreferencesAnyUser, kCFPreferencesAnyHost);
        plistDict[key] = @NO;
    }
    CFPreferencesSynchronize(domain, CFSTR("mobile"), kCFPreferencesAnyHost);
    CFPreferencesSynchronize(domain, CFSTR("root"), kCFPreferencesAnyHost);
    CFPreferencesSynchronize(domain, kCFPreferencesAnyUser, kCFPreferencesAnyHost);

    // Ensure on-disk plist for mobile user has explicit false values and proper ownership
    NSString *mobilePlistPath = @"/var/mobile/Library/Preferences/com.apple.softwareupdateservicesd.plist";
    NSData *plistData = [NSPropertyListSerialization dataWithPropertyList:plistDict
                                                                   format:NSPropertyListBinaryFormat_v1_0
                                                                  options:0
                                                                    error:nil];
    if (plistData && [plistData writeToFile:mobilePlistPath atomically:YES]) {
        chmod(mobilePlistPath.fileSystemRepresentation, 0600);
        chown(mobilePlistPath.fileSystemRepresentation, mobileUid, mobileGid);
    }

    appendLog(logOut, @"[OK] Automatic updates & security responses set to OFF");
}

static BOOL isSoftwareUpdateFollowUpItem(id<OTAFollowUpItemProtocol> item) {
    NSString *clientId = ([item respondsToSelector:@selector(clientIdentifier)] ? [item clientIdentifier] : nil) ?: @"";
    NSString *uniqueId = ([item respondsToSelector:@selector(uniqueIdentifier)] ? [item uniqueIdentifier] : nil) ?: @"";
    NSString *groupId = ([item respondsToSelector:@selector(groupIdentifier)] ? [item groupIdentifier] : nil) ?: @"";
    NSString *title = ([item respondsToSelector:@selector(title)] ? [item title] : nil) ?: @"";

    NSString *combinedLower = [[NSString stringWithFormat:@"%@ %@ %@", clientId, uniqueId, groupId] lowercaseString];
    NSArray<NSString *> *idTokens = @[
        @"softwareupdate",
        @"com.apple.su.",
        @"com.apple.sus",
        @"osupdate",
        @"software_update",
        @"mobilesoftwareupdate",
    ];
    for (NSString *tok in idTokens) {
        if ([combinedLower containsString:tok]) {
            return YES;
        }
    }

    NSString *titleLower = [title lowercaseString];
    if ([title hasPrefix:@"更新到"] ||
        [title hasPrefix:@"升级到"] ||
        [title containsString:@"软件更新"] ||
        [titleLower containsString:@"software update"] ||
        [titleLower containsString:@"update to ios"] ||
        [titleLower containsString:@"update to ipados"]) {
        return YES;
    }

    return NO;
}

static void clearSoftwareUpdateFollowUpViaFramework(NSMutableString *logOut) {
    void *handle = dlopen("/System/Library/PrivateFrameworks/CoreFollowUp.framework/CoreFollowUp", RTLD_LAZY);
    if (!handle) {
        appendLog(logOut, @"[WARN] Could not load CoreFollowUp.framework: %s", dlerror() ?: "unknown");
        return;
    }

    Class ctrlClass = NSClassFromString(@"FLFollowUpController");
    if (!ctrlClass) {
        appendLog(logOut, @"[WARN] FLFollowUpController class not found");
        return;
    }

    NSMutableSet<NSString *> *seenUniqueIds = [NSMutableSet set];
    NSMutableArray<id<OTAFollowUpItemProtocol>> *allItems = [NSMutableArray array];

    NSArray *clientIdsToQuery = @[
        [NSNull null],
        @"com.apple.SoftwareUpdateServices",
        @"com.apple.softwareupdateservicesd",
        @"com.apple.softwareupdate",
        @"com.apple.SoftwareUpdate",
        @"com.apple.MobileSoftwareUpdate",
        @"com.apple.SoftwareUpdateSettings",
        @"com.apple.su.followup",
        @"com.apple.sus",
    ];

    for (id clientObj in clientIdsToQuery) {
        NSString *cid = (clientObj == [NSNull null]) ? nil : (NSString *)clientObj;
        id<OTAFollowUpControllerProtocol> ctrl = [[ctrlClass alloc] initWithClientIdentifier:cid];
        if (!ctrl || ![ctrl respondsToSelector:@selector(pendingFollowUpItems:)]) continue;

        NSError *err = nil;
        NSArray<id<OTAFollowUpItemProtocol>> *items = [ctrl pendingFollowUpItems:&err];
        if (err && cid == nil) {
            appendLog(logOut, @"[WARN] FLFollowUpController(nil) error: %@", err.localizedDescription);
        }
        for (id<OTAFollowUpItemProtocol> item in items) {
            NSString *uid = ([item respondsToSelector:@selector(uniqueIdentifier)] ? [item uniqueIdentifier] : nil) ?: @"";
            if (uid.length > 0 && ![seenUniqueIds containsObject:uid]) {
                [seenUniqueIds addObject:uid];
                [allItems addObject:item];
            }
        }
    }

    appendLog(logOut, @"[INFO] CoreFollowUp pending items found: %lu", (unsigned long)allItems.count);

    int clearedCount = 0;
    for (id<OTAFollowUpItemProtocol> item in allItems) {
        NSString *clientId = ([item respondsToSelector:@selector(clientIdentifier)] ? [item clientIdentifier] : nil) ?: @"";
        NSString *uniqueId = ([item respondsToSelector:@selector(uniqueIdentifier)] ? [item uniqueIdentifier] : nil) ?: @"";
        NSString *title = ([item respondsToSelector:@selector(title)] ? [item title] : nil) ?: @"";

        if (isSoftwareUpdateFollowUpItem(item)) {
            id<OTAFollowUpControllerProtocol> clearCtrl = [[ctrlClass alloc] initWithClientIdentifier:(clientId.length > 0 ? clientId : nil)];
            NSError *clearErr = nil;
            BOOL ok = [clearCtrl clearPendingFollowUpItemsWithUniqueIdentifiers:@[uniqueId] error:&clearErr];
            if (ok) {
                appendLog(logOut, @"[OK] Cleared FollowUp: %@ | %@ (%@)", clientId, title, uniqueId);
                clearedCount++;
            } else {
                appendLog(logOut, @"[WARN] Failed to clear FollowUp %@: %@", uniqueId, clearErr.localizedDescription ?: @"unknown");
            }
        } else {
            appendLog(logOut, @"[INFO] Kept non-OTA FollowUp: %@ | %@", clientId, title);
        }
    }

    if (clearedCount == 0 && allItems.count > 0) {
        appendLog(logOut, @"[INFO] No OTA FollowUp item matched among %lu pending item(s)", (unsigned long)allItems.count);
    }
}

static void findFollowUpDBsInDir(const char *dirPath, int maxDepth, NSMutableArray<NSString *> *found) {
    if (maxDepth < 0) return;
    DIR *dir = opendir(dirPath);
    if (!dir) return;

    struct dirent *entry = NULL;
    while ((entry = readdir(dir)) != NULL) {
        if (strcmp(entry->d_name, ".") == 0 || strcmp(entry->d_name, "..") == 0) continue;
        size_t len = strlen(dirPath) + 1 + strlen(entry->d_name) + 1;
        char *child = (char *)malloc(len);
        if (!child) break;
        snprintf(child, len, "%s/%s", dirPath, entry->d_name);

        struct stat st;
        if (lstat(child, &st) == 0) {
            if (S_ISREG(st.st_mode)) {
                if (strcmp(entry->d_name, "items.db") == 0 ||
                    strcmp(entry->d_name, "items.sqlite") == 0 ||
                    strcmp(entry->d_name, "items.sqlite3") == 0 ||
                    strstr(entry->d_name, "followup") != NULL ||
                    strstr(entry->d_name, "FollowUp") != NULL) {
                    NSString *p = [NSString stringWithUTF8String:child];
                    if (p && ([p hasSuffix:@".db"] || [p hasSuffix:@".sqlite"] || [p hasSuffix:@".sqlite3"])) {
                        [found addObject:p];
                    }
                }
            } else if (S_ISDIR(st.st_mode) && maxDepth > 0) {
                findFollowUpDBsInDir(child, maxDepth - 1, found);
            }
        }
        free(child);
    }
    closedir(dir);
}

static void cleanSingleFollowUpDB(const char *dbPath, uid_t mobileUid, gid_t mobileGid, NSMutableString *logOut) {
    appendLog(logOut, @"[INFO] Inspecting FollowUp DB: %s", dbPath);
    sqlite3 *db = NULL;
    if (sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READWRITE, NULL) != SQLITE_OK) {
        appendLog(logOut, @"[WARN] Failed to open CoreFollowUp DB: %s", db ? sqlite3_errmsg(db) : "unknown");
        if (db) sqlite3_close(db);
        return;
    }

    // Inspect columns in 'items' table dynamically for iOS version compatibility
    NSMutableArray<NSString *> *idCols = [NSMutableArray array];
    BOOL hasIdCol = NO;
    BOOL hasTitleCol = NO;
    sqlite3_stmt *pragmaStmt = NULL;
    if (sqlite3_prepare_v2(db, "PRAGMA table_info(items);", -1, &pragmaStmt, NULL) == SQLITE_OK) {
        NSSet<NSString *> *candidateIdCols = [NSSet setWithArray:@[
            @"client_identifier",
            @"uuid",
            @"unique_identifier",
            @"group_identifier",
            @"bundle_icon_name",
            @"target_bundle_identifier",
            @"domain_identifier",
        ]];
        while (sqlite3_step(pragmaStmt) == SQLITE_ROW) {
            const unsigned char *colName = sqlite3_column_text(pragmaStmt, 1);
            if (!colName) continue;
            NSString *name = [NSString stringWithUTF8String:(const char *)colName];
            if ([name isEqualToString:@"id"]) {
                hasIdCol = YES;
            }
            if ([name isEqualToString:@"title"]) {
                hasTitleCol = YES;
            }
            if ([candidateIdCols containsObject:name]) {
                [idCols addObject:name];
            }
        }
        sqlite3_finalize(pragmaStmt);
    }

    if (idCols.count == 0 && !hasTitleCol) {
        appendLog(logOut, @"[INFO] No 'items' table in %s (skipped)", dbPath);
        sqlite3_close(db);
        return;
    }

    NSMutableArray<NSString *> *clauses = [NSMutableArray array];
    for (NSString *col in idCols) {
        [clauses addObject:[NSString stringWithFormat:@"LOWER(IFNULL(%@, '')) LIKE '%%softwareupdate%%'", col]];
        [clauses addObject:[NSString stringWithFormat:@"LOWER(IFNULL(%@, '')) LIKE '%%com.apple.su.%%'", col]];
        [clauses addObject:[NSString stringWithFormat:@"LOWER(IFNULL(%@, '')) LIKE '%%com.apple.sus%%'", col]];
        [clauses addObject:[NSString stringWithFormat:@"LOWER(IFNULL(%@, '')) LIKE '%%osupdate%%'", col]];
        [clauses addObject:[NSString stringWithFormat:@"LOWER(IFNULL(%@, '')) LIKE '%%software_update%%'", col]];
    }
    if (hasTitleCol) {
        [clauses addObject:@"IFNULL(title, '') LIKE '更新到%'"];
        [clauses addObject:@"IFNULL(title, '') LIKE '升级到%'"];
        [clauses addObject:@"LOWER(IFNULL(title, '')) LIKE 'software update%'"];
        [clauses addObject:@"LOWER(IFNULL(title, '')) LIKE 'update to ios%'"];
        [clauses addObject:@"LOWER(IFNULL(title, '')) LIKE 'ios % update%'"];
    }
    NSString *whereClause = [clauses componentsJoinedByString:@" OR "];

    if (hasTitleCol && idCols.count > 0) {
        NSString *selSql = [NSString stringWithFormat:@"SELECT %@, title FROM items WHERE %@;", idCols[0], whereClause];
        sqlite3_stmt *selStmt = NULL;
        if (sqlite3_prepare_v2(db, selSql.UTF8String, -1, &selStmt, NULL) == SQLITE_OK) {
            while (sqlite3_step(selStmt) == SQLITE_ROW) {
                const unsigned char *c0 = sqlite3_column_text(selStmt, 0);
                const unsigned char *c1 = sqlite3_column_text(selStmt, 1);
                appendLog(logOut, @"[INFO] Matched FollowUp DB row: %s | %s",
                          c0 ? (const char *)c0 : "(null)",
                          c1 ? (const char *)c1 : "(null)");
            }
            sqlite3_finalize(selStmt);
        }
    }

    if (hasIdCol) {
        NSString *delActions = [NSString stringWithFormat:@"DELETE FROM actions WHERE item_id IN (SELECT id FROM items WHERE %@);", whereClause];
        sqlite3_exec(db, delActions.UTF8String, NULL, NULL, NULL);

        NSString *delNotifs = [NSString stringWithFormat:@"DELETE FROM notifications WHERE item_id IN (SELECT id FROM items WHERE %@);", whereClause];
        sqlite3_exec(db, delNotifs.UTF8String, NULL, NULL, NULL);
    }

    NSString *delItems = [NSString stringWithFormat:@"DELETE FROM items WHERE %@;", whereClause];
    char *errMsg = NULL;
    int removed = 0;
    if (sqlite3_exec(db, delItems.UTF8String, NULL, NULL, &errMsg) == SQLITE_OK) {
        removed = sqlite3_changes(db);
        appendLog(logOut, @"[OK] Removed %d FollowUp DB item(s) from %s", removed, dbPath);
    } else {
        appendLog(logOut, @"[WARN] CoreFollowUp delete failed: %s", errMsg ? errMsg : "unknown");
        if (errMsg) sqlite3_free(errMsg);
    }

    if (removed == 0 && hasTitleCol && idCols.count > 0) {
        NSString *remSql = [NSString stringWithFormat:@"SELECT %@, title FROM items LIMIT 10;", idCols[0]];
        sqlite3_stmt *remStmt = NULL;
        if (sqlite3_prepare_v2(db, remSql.UTF8String, -1, &remStmt, NULL) == SQLITE_OK) {
            while (sqlite3_step(remStmt) == SQLITE_ROW) {
                const unsigned char *c0 = sqlite3_column_text(remStmt, 0);
                const unsigned char *c1 = sqlite3_column_text(remStmt, 1);
                appendLog(logOut, @"[DEBUG] Remaining DB FollowUp: %s | %s",
                          c0 ? (const char *)c0 : "(null)",
                          c1 ? (const char *)c1 : "(null)");
            }
            sqlite3_finalize(remStmt);
        }
    }

    sqlite3_exec(db, "PRAGMA wal_checkpoint(TRUNCATE);", NULL, NULL, NULL);
    sqlite3_close(db);

    NSString *base = [NSString stringWithUTF8String:dbPath];
    NSArray<NSString *> *dbFiles = @[
        base,
        [base stringByAppendingString:@"-wal"],
        [base stringByAppendingString:@"-shm"],
    ];
    struct stat st;
    for (NSString *f in dbFiles) {
        if (lstat(f.fileSystemRepresentation, &st) == 0) {
            chown(f.fileSystemRepresentation, mobileUid, mobileGid);
        }
    }
}

static void clearSoftwareUpdateFollowUpItems(uid_t mobileUid, gid_t mobileGid, NSMutableString *logOut) {
    NSMutableArray<NSString *> *foundDBs = [NSMutableArray array];
    const char *searchRoots[] = {
        "/var/mobile/Library/CoreFollowUp",
        "/var/root/Library/CoreFollowUp",
        "/var/mobile/Containers/Data/InternalDaemon",
    };
    for (size_t i = 0; i < sizeof(searchRoots) / sizeof(searchRoots[0]); i++) {
        findFollowUpDBsInDir(searchRoots[i], 3, foundDBs);
    }

    if (foundDBs.count == 0) {
        appendLog(logOut, @"[INFO] No CoreFollowUp SQLite DB found in standard/container paths");
        return;
    }

    for (NSString *dbPath in foundDBs) {
        cleanSingleFollowUpDB(dbPath.fileSystemRepresentation, mobileUid, mobileGid, logOut);
    }
}

+ (int)executeClearUpdateInfo:(NSMutableString *)logOut {
    if (geteuid() != 0) {
        appendLog(logOut, @"[ERR] Root privileges required (euid=%u). Install via TrollStore or jailbreak.", (unsigned int)geteuid());
        return 1;
    }

    uid_t mobileUid = 501;
    gid_t mobileGid = 501;
    struct passwd *pw = getpwnam("mobile");
    if (pw) {
        mobileUid = pw->pw_uid;
        mobileGid = pw->pw_gid;
    }
    struct group *gr = getgrnam("mobile");
    if (gr) {
        mobileGid = gr->gr_gid;
    }

    struct stat preSt;
    BOOL wasLocked = (lstat(kAssetsV2Dir, &preSt) == 0 && (preSt.st_flags & SF_IMMUTABLE) != 0);
    appendLog(logOut, @"[INFO] Current AssetsV2 lock state: %@", wasLocked ? @"LOCKED (will preserve)" : @"UNLOCKED");

    appendLog(logOut, @"[1/5] Terminating update daemons, mobileassetd, followupd, and Preferences...");
    killTargetProcesses(logOut, YES);

    appendLog(logOut, @"[2/5] Clearing software update preferences, badge, and keeping Auto-Update OFF...");
    // Clear Settings red badge keys only (preserve all other user Settings preferences)
    CFPreferencesSetValue(CFSTR("kBadgedForSoftwareUpdateKey"), NULL, CFSTR("com.apple.Preferences"), CFSTR("mobile"), kCFPreferencesAnyHost);
    CFPreferencesSetValue(CFSTR("kBadgedForSoftwareUpdateJumpOnceKey"), NULL, CFSTR("com.apple.Preferences"), CFSTR("mobile"), kCFPreferencesAnyHost);
    CFPreferencesSynchronize(CFSTR("com.apple.Preferences"), CFSTR("mobile"), kCFPreferencesAnyHost);

    // Clear softwareupdateservicesd cached scan/descriptor keys
    clearCFPrefsDomain(CFSTR("com.apple.softwareupdateservicesd"), CFSTR("mobile"), logOut);
    clearCFPrefsDomain(CFSTR("com.apple.softwareupdateservicesd"), CFSTR("root"), logOut);
    clearCFPrefsDomain(CFSTR("com.apple.softwareupdateservicesd"), kCFPreferencesAnyUser, logOut);

    // Remove old softwareupdateservicesd plist files before writing clean OFF defaults
    static const char *kPlistPaths[] = {
        "/var/mobile/Library/Preferences/com.apple.softwareupdateservicesd.plist",
        "/var/root/Library/Preferences/com.apple.softwareupdateservicesd.plist",
        "/var/Preferences/com.apple.softwareupdateservicesd.plist",
    };
    for (size_t i = 0; i < sizeof(kPlistPaths) / sizeof(kPlistPaths[0]); i++) {
        if (unlink(kPlistPaths[i]) == 0) {
            appendLog(logOut, @"[OK] Removed %s", kPlistPaths[i]);
        } else if (errno != ENOENT) {
            appendLog(logOut, @"[WARN] Could not remove %s: %s", kPlistPaths[i], strerror(errno));
        }
    }

    // Explicitly set all Automatic Update & Security Response toggles to OFF
    disableAutoUpdatePreferences(mobileUid, mobileGid, logOut);

    appendLog(logOut, @"[3/5] Removing Settings home page FollowUp update banner...");
    clearSoftwareUpdateFollowUpViaFramework(logOut);
    clearSoftwareUpdateFollowUpItems(mobileUid, mobileGid, logOut);
    // Restart followupd/Preferences after FollowUp cleanup so Settings immediately reflects changes
    killTargetProcesses(logOut, YES);

    appendLog(logOut, @"[4/5] Clearing cached OTA descriptors and assets...");
    static const char *kCacheDirs[] = {
        "/var/mobile/Library/Caches/com.apple.softwareupdateservicesd",
        "/var/mobile/Library/SoftwareUpdate",
        "/var/mobile/Library/MobileSoftwareUpdate",
        "/var/MobileAsset/AssetsV2/com_apple_MobileAsset_SoftwareUpdate",
        "/var/MobileAsset/AssetsV2/com_apple_MobileAsset_SoftwareUpdateDocumentation",
        "/var/MobileAsset/AssetsV2/com_apple_MobileAsset_MacSoftwareUpdate",
        "/var/MobileAsset/Assets/com_apple_MobileAsset_SoftwareUpdate",
        "/var/MobileAsset/Assets/com_apple_MobileAsset_SoftwareUpdateDocumentation",
        "/var/mobile/Library/AssetsV2/com_apple_MobileAsset_SoftwareUpdate",
        "/var/mobile/Library/AssetsV2/com_apple_MobileAsset_SoftwareUpdateDocumentation",
        "/var/MobileSoftwareUpdate/SoftwareUpdate",
    };
    int cleanedDirs = 0;
    for (size_t i = 0; i < sizeof(kCacheDirs) / sizeof(kCacheDirs[0]); i++) {
        struct stat st;
        if (lstat(kCacheDirs[i], &st) == 0) {
            if (removeRecursive(kCacheDirs[i], logOut) == 0) {
                appendLog(logOut, @"[OK] Cleared %s", kCacheDirs[i]);
                cleanedDirs++;
            }
        }
    }
    if (cleanedDirs == 0) {
        appendLog(logOut, @"[INFO] No extra OTA cache directories found");
    }

    appendLog(logOut, @"[5/5] Cleaning MobileSoftwareUpdate AssetsV2...");
    if (clearImmutableRecursive(kMobileAssetDir, logOut) != 0) {
        return 2;
    }
    if (removeRecursive(kAssetsV2Dir, logOut) != 0) {
        return 3;
    }
    if (mkdirP(kAssetsV2Dir, 0755, logOut) != 0) {
        return 4;
    }
    if (chmodRecursive(kAssetsV2Dir, 0777, logOut) != 0) {
        return 5;
    }
    if (chownRecursive(kAssetsV2Dir, mobileUid, mobileGid, logOut) != 0) {
        return 6;
    }

    if (wasLocked) {
        struct stat postSt;
        if (lstat(kAssetsV2Dir, &postSt) != 0 || chflags(kAssetsV2Dir, postSt.st_flags | SF_IMMUTABLE) != 0) {
            appendLog(logOut, @"[ERR] Failed to restore SF_IMMUTABLE lock on AssetsV2: %s", strerror(errno));
            return 7;
        }
        appendLog(logOut, @"[OK] Preserved SF_IMMUTABLE lock on AssetsV2");
    }

    appendLog(logOut, @"[DONE] Cached update info cleared successfully.");
    return 0;
}

@end
