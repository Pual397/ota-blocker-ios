#import "UpdateController.h"

#import <dirent.h>
#import <dlfcn.h>
#import <errno.h>
#import <grp.h>
#import <pwd.h>
#import <signal.h>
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
- (NSString *)title;
@end

@protocol OTAFollowUpControllerProtocol <NSObject>
@optional
- (instancetype)initWithClientIdentifier:(NSString *)clientIdentifier;
- (NSArray<id<OTAFollowUpItemProtocol>> *)pendingFollowUpItems:(NSError **)error;
- (BOOL)clearPendingFollowUpItemsWithUniqueIdentifiers:(NSArray<NSString *> *)identifiers error:(NSError **)error;
@end

typedef int (*proc_pidpath_fn)(int pid, void *buffer, uint32_t buffersize);

static const char *kMobileAssetDir = "/var/MobileSoftwareUpdate/MobileAsset";
static const char *kAssetsV2Dir = "/var/MobileSoftwareUpdate/MobileAsset/AssetsV2";
static NSString *const kSUFollowUpClientID = @"com.apple.SoftwareUpdateServices.followup";

static proc_pidpath_fn resolveProcPidPath(void) {
    static proc_pidpath_fn fn = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        fn = (proc_pidpath_fn)dlsym(RTLD_DEFAULT, "proc_pidpath");
    });
    return fn;
}

static void appendLog(NSMutableString *logOut, NSString *format, ...) {
    if (!logOut) return;
    va_list args;
    va_start(args, format);
    NSString *line = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    [logOut appendString:line];
    [logOut appendString:@"\n"];
}

static void resolveMobileOwner(uid_t *uidOut, gid_t *gidOut) {
    uid_t uid = 501;
    gid_t gid = 501;
    struct passwd *pw = getpwnam("mobile");
    if (pw) {
        uid = pw->pw_uid;
        gid = pw->pw_gid;
    }
    struct group *gr = getgrnam("mobile");
    if (gr) {
        gid = gr->gr_gid;
    }
    if (uidOut) *uidOut = uid;
    if (gidOut) *gidOut = gid;
}

static BOOL matchesTargetProcessName(const char *name, BOOL includeCacheDaemons) {
    if (!name || name[0] == '\0') return NO;
    static const char *kBaseTargets[] = {
        "softwareupdateservicesd",
        "softwareupdated",
        "com.apple.MobileSoftwareUpdate.CleanupPreparePathService",
        "Preferences",
    };
    for (size_t i = 0; i < sizeof(kBaseTargets) / sizeof(kBaseTargets[0]); i++) {
        if (strcmp(name, kBaseTargets[i]) == 0) {
            return YES;
        }
    }
    if (includeCacheDaemons &&
        (strcmp(name, "mobileassetd") == 0 || strcmp(name, "followupd") == 0)) {
        return YES;
    }
    return NO;
}

static void killTargetProcesses(NSMutableString *logOut, BOOL includeCacheDaemons) {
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
    proc_pidpath_fn pidPathFn = resolveProcPidPath();

    for (size_t i = 0; i < procCount; i++) {
        pid_t pid = procs[i].kp_proc.p_pid;
        if (pid <= 0 || pid == selfPid) continue;

        char pathBuf[4096];
        memset(pathBuf, 0, sizeof(pathBuf));
        const char *baseName = NULL;

        if (pidPathFn && pidPathFn(pid, pathBuf, sizeof(pathBuf)) > 0) {
            const char *slash = strrchr(pathBuf, '/');
            baseName = slash ? (slash + 1) : pathBuf;
        } else {
            baseName = procs[i].kp_proc.p_comm;
        }

        if (matchesTargetProcessName(baseName, includeCacheDaemons)) {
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

static void clearCFPrefsDomain(CFStringRef domain, CFStringRef user, NSMutableString *logOut) {
    CFArrayRef keys = CFPreferencesCopyKeyList(domain, user, kCFPreferencesAnyHost);
    if (keys) {
        CFIndex count = CFArrayGetCount(keys);
        if (count > 0) {
            CFPreferencesSetMultiple(NULL, keys, domain, user, kCFPreferencesAnyHost);
            CFPreferencesSynchronize(domain, user, kCFPreferencesAnyHost);
            appendLog(logOut, @"[OK] Cleared %ld preference keys in %@ (%@)",
                      (long)count, (__bridge NSString *)domain, (__bridge NSString *)user);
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

static void clearSoftwareUpdateFollowUpBanner(NSMutableString *logOut) {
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

    id<OTAFollowUpControllerProtocol> suCtrl = [[ctrlClass alloc] initWithClientIdentifier:kSUFollowUpClientID];
    if (!suCtrl || ![suCtrl respondsToSelector:@selector(pendingFollowUpItems:)]) {
        appendLog(logOut, @"[WARN] FLFollowUpController unavailable");
        return;
    }

    NSError *err = nil;
    NSArray<id<OTAFollowUpItemProtocol>> *items = [suCtrl pendingFollowUpItems:&err];
    if (err) {
        appendLog(logOut, @"[WARN] Query FollowUp failed: %@", err.localizedDescription);
        return;
    }

    if (items.count == 0) {
        appendLog(logOut, @"[INFO] No Software Update FollowUp banner pending");
        return;
    }

    NSMutableArray<NSString *> *uniqueIds = [NSMutableArray array];
    for (id<OTAFollowUpItemProtocol> item in items) {
        NSString *uid = ([item respondsToSelector:@selector(uniqueIdentifier)] ? [item uniqueIdentifier] : nil);
        NSString *title = ([item respondsToSelector:@selector(title)] ? [item title] : nil) ?: @"";
        if (uid.length > 0) {
            [uniqueIds addObject:uid];
            appendLog(logOut, @"[INFO] Found FollowUp: %@ (%@)", title, uid);
        }
    }

    if (uniqueIds.count > 0) {
        NSError *clearErr = nil;
        if ([suCtrl clearPendingFollowUpItemsWithUniqueIdentifiers:uniqueIds error:&clearErr]) {
            appendLog(logOut, @"[OK] Cleared %lu Software Update FollowUp banner item(s)", (unsigned long)uniqueIds.count);
        } else {
            appendLog(logOut, @"[WARN] Failed to clear FollowUp: %@", clearErr.localizedDescription ?: @"unknown");
        }
    }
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
    resolveMobileOwner(&mobileUid, &mobileGid);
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

+ (int)executeClearUpdateInfo:(NSMutableString *)logOut {
    if (geteuid() != 0) {
        appendLog(logOut, @"[ERR] Root privileges required (euid=%u). Install via TrollStore or jailbreak.", (unsigned int)geteuid());
        return 1;
    }

    uid_t mobileUid = 501;
    gid_t mobileGid = 501;
    resolveMobileOwner(&mobileUid, &mobileGid);

    struct stat preSt;
    BOOL wasLocked = (lstat(kAssetsV2Dir, &preSt) == 0 && (preSt.st_flags & SF_IMMUTABLE) != 0);
    appendLog(logOut, @"[INFO] Current AssetsV2 lock state: %@", wasLocked ? @"LOCKED (will preserve)" : @"UNLOCKED");

    appendLog(logOut, @"[1/5] Terminating update daemons, mobileassetd, followupd, and Preferences...");
    killTargetProcesses(logOut, YES);

    appendLog(logOut, @"[2/5] Clearing software update preferences, badge, and keeping Auto-Update OFF...");
    CFPreferencesSetValue(CFSTR("kBadgedForSoftwareUpdateKey"), NULL, CFSTR("com.apple.Preferences"), CFSTR("mobile"), kCFPreferencesAnyHost);
    CFPreferencesSetValue(CFSTR("kBadgedForSoftwareUpdateJumpOnceKey"), NULL, CFSTR("com.apple.Preferences"), CFSTR("mobile"), kCFPreferencesAnyHost);
    CFPreferencesSynchronize(CFSTR("com.apple.Preferences"), CFSTR("mobile"), kCFPreferencesAnyHost);

    clearCFPrefsDomain(CFSTR("com.apple.softwareupdateservicesd"), CFSTR("mobile"), logOut);
    clearCFPrefsDomain(CFSTR("com.apple.softwareupdateservicesd"), CFSTR("root"), logOut);
    clearCFPrefsDomain(CFSTR("com.apple.softwareupdateservicesd"), kCFPreferencesAnyUser, logOut);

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

    disableAutoUpdatePreferences(mobileUid, mobileGid, logOut);

    appendLog(logOut, @"[3/5] Removing Settings home page Software Update FollowUp banner...");
    clearSoftwareUpdateFollowUpBanner(logOut);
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

static BOOL isHostPresentInEtcHosts(NSString *host) {
    NSString *content = [NSString stringWithContentsOfFile:@"/etc/hosts" encoding:NSUTF8StringEncoding error:nil];
    if (content.length == 0) return NO;
    NSArray<NSString *> *lines = [content componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]];
    for (NSString *rawLine in lines) {
        NSString *line = [rawLine stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if (line.length == 0 || [line hasPrefix:@"#"]) continue;
        NSRange hashRange = [line rangeOfString:@"#"];
        if (hashRange.location != NSNotFound) {
            line = [line substringToIndex:hashRange.location];
        }
        NSArray<NSString *> *tokens = [line componentsSeparatedByCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        for (NSString *tok in tokens) {
            if ([tok caseInsensitiveCompare:host] == NSOrderedSame) {
                return YES;
            }
        }
    }
    return NO;
}

static void probeUpdateHost(NSString *host, NSString *urlString, void (^completion)(NSString *statusText, BOOL blocked)) {
    BOOL inHosts = isHostPresentInEtcHosts(host);

    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    cfg.timeoutIntervalForRequest = 5.0;
    cfg.timeoutIntervalForResource = 6.0;
    cfg.requestCachePolicy = NSURLRequestReloadIgnoringLocalAndRemoteCacheData;

    NSURLSession *session = [NSURLSession sessionWithConfiguration:cfg];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:urlString]];
    req.HTTPMethod = @"HEAD";
    req.cachePolicy = NSURLRequestReloadIgnoringLocalAndRemoteCacheData;
    req.timeoutInterval = 5.0;

    NSURLSessionDataTask *task = [session dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        [session finishTasksAndInvalidate];
        if (error) {
            NSString *reason = inHosts ? @"hosts屏蔽" : @"无法连接/已屏蔽";
            if (!inHosts) {
                switch (error.code) {
                    case NSURLErrorCannotFindHost:
                    case NSURLErrorDNSLookupFailed:
                        reason = @"DNS已屏蔽/无法解析";
                        break;
                    case NSURLErrorCannotConnectToHost:
                    case NSURLErrorNetworkConnectionLost:
                        reason = @"连接被拒绝/已屏蔽";
                        break;
                    case NSURLErrorTimedOut:
                        reason = @"连接超时/已屏蔽";
                        break;
                    case NSURLErrorSecureConnectionFailed:
                    case NSURLErrorServerCertificateUntrusted:
                    case NSURLErrorServerCertificateHasUnknownRoot:
                        reason = @"TLS拦截/已屏蔽";
                        break;
                    default:
                        reason = [NSString stringWithFormat:@"无法连接 (code=%ld)", (long)error.code];
                        break;
                }
            }
            completion([NSString stringWithFormat:@"已屏蔽 (%@)", reason], YES);
        } else if ([response isKindOfClass:[NSHTTPURLResponse class]]) {
            NSInteger code = ((NSHTTPURLResponse *)response).statusCode;
            if (code == 502 || code == 503 || code == 521) {
                completion([NSString stringWithFormat:@"可能已屏蔽 (HTTP %ld)", (long)code], YES);
            } else {
                completion([NSString stringWithFormat:@"可连通 (HTTP %ld，未屏蔽)", (long)code], NO);
            }
        } else {
            completion(@"可连通 (未屏蔽)", NO);
        }
    }];
    [task resume];
}

+ (void)checkUpdateServersWithCompletion:(void (^)(NSString *mesuStatus, BOOL mesuBlocked, NSString *gdmfStatus, BOOL gdmfBlocked))completion {
    if (!completion) return;

    dispatch_group_t group = dispatch_group_create();
    __block NSString *mesuStatus = @"检测失败";
    __block BOOL mesuBlocked = NO;
    __block NSString *gdmfStatus = @"检测失败";
    __block BOOL gdmfBlocked = NO;

    dispatch_group_enter(group);
    probeUpdateHost(@"mesu.apple.com", @"https://mesu.apple.com/assets/com_apple_MobileAsset_SoftwareUpdate/com_apple_MobileAsset_SoftwareUpdate.xml", ^(NSString *statusText, BOOL blocked) {
        mesuStatus = statusText;
        mesuBlocked = blocked;
        dispatch_group_leave(group);
    });

    dispatch_group_enter(group);
    probeUpdateHost(@"gdmf.apple.com", @"https://gdmf.apple.com/", ^(NSString *statusText, BOOL blocked) {
        gdmfStatus = statusText;
        gdmfBlocked = blocked;
        dispatch_group_leave(group);
    });

    dispatch_group_notify(group, dispatch_get_main_queue(), ^{
        completion(mesuStatus, mesuBlocked, gdmfStatus, gdmfBlocked);
    });
}

@end
