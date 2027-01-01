#import "RootSpawn.h"

#import <dlfcn.h>
#import <errno.h>
#import <spawn.h>
#import <stdlib.h>
#import <string.h>
#import <sys/wait.h>
#import <unistd.h>

#define POSIX_SPAWN_PERSONA_FLAGS_OVERRIDE 1
typedef int (*set_persona_np_fn)(const posix_spawnattr_t *__restrict, uid_t, uint32_t);
typedef int (*set_persona_uid_np_fn)(const posix_spawnattr_t *__restrict, uid_t);
typedef int (*set_persona_gid_np_fn)(const posix_spawnattr_t *__restrict, gid_t);

extern char **environ;

static NSString *readFDToString(int fd) {
    NSMutableData *data = [NSMutableData data];
    char buf[1024];
    ssize_t n = 0;
    while ((n = read(fd, buf, sizeof(buf))) > 0) {
        [data appendBytes:buf length:(NSUInteger)n];
    }
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"";
}

int spawnSelfAsRoot(NSArray<NSString *> *args, NSString * _Nullable * _Nullable stdOut, NSString * _Nullable * _Nullable stdErr) {
    NSString *execPath = [[NSBundle mainBundle] executablePath];
    if (!execPath || execPath.length == 0) {
        if (stdErr) *stdErr = @"Cannot locate executable path.";
        return -1;
    }

    NSUInteger argCount = args.count;
    char **argv = (char **)calloc(argCount + 2, sizeof(char *));
    if (!argv) {
        if (stdErr) *stdErr = @"Memory allocation failed.";
        return -1;
    }

    argv[0] = strdup(execPath.fileSystemRepresentation);
    for (NSUInteger i = 0; i < argCount; i++) {
        argv[i + 1] = strdup(args[i].UTF8String);
    }
    argv[argCount + 1] = NULL;

    int outPipe[2] = { -1, -1 };
    int errPipe[2] = { -1, -1 };
    if (pipe(outPipe) != 0 || pipe(errPipe) != 0) {
        if (stdErr) *stdErr = [NSString stringWithFormat:@"pipe() failed: %s", strerror(errno)];
        for (NSUInteger i = 0; i <= argCount; i++) free(argv[i]);
        free(argv);
        return -1;
    }

    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_addclose(&actions, outPipe[0]);
    posix_spawn_file_actions_addclose(&actions, errPipe[0]);
    posix_spawn_file_actions_adddup2(&actions, outPipe[1], STDOUT_FILENO);
    posix_spawn_file_actions_adddup2(&actions, errPipe[1], STDERR_FILENO);
    posix_spawn_file_actions_addclose(&actions, outPipe[1]);
    posix_spawn_file_actions_addclose(&actions, errPipe[1]);

    posix_spawnattr_t attr;
    posix_spawnattr_init(&attr);

    set_persona_np_fn setPersona = (set_persona_np_fn)dlsym(RTLD_DEFAULT, "posix_spawnattr_set_persona_np");
    set_persona_uid_np_fn setPersonaUid = (set_persona_uid_np_fn)dlsym(RTLD_DEFAULT, "posix_spawnattr_set_persona_uid_np");
    set_persona_gid_np_fn setPersonaGid = (set_persona_gid_np_fn)dlsym(RTLD_DEFAULT, "posix_spawnattr_set_persona_gid_np");

    if (setPersona && setPersonaUid && setPersonaGid) {
        setPersona(&attr, 99, POSIX_SPAWN_PERSONA_FLAGS_OVERRIDE);
        setPersonaUid(&attr, 0);
        setPersonaGid(&attr, 0);
    }

    pid_t pid = 0;
    int spawnRet = posix_spawn(&pid, execPath.fileSystemRepresentation, &actions, &attr, argv, environ);

    posix_spawnattr_destroy(&attr);
    posix_spawn_file_actions_destroy(&actions);
    close(outPipe[1]);
    close(errPipe[1]);

    for (NSUInteger i = 0; i <= argCount; i++) {
        free(argv[i]);
    }
    free(argv);

    if (spawnRet != 0) {
        close(outPipe[0]);
        close(errPipe[0]);
        if (stdErr) {
            *stdErr = [NSString stringWithFormat:@"posix_spawn failed (%d: %s). Ensure the app is installed via TrollStore or jailbreak.", spawnRet, strerror(spawnRet)];
        }
        return spawnRet;
    }

    NSString *outStr = readFDToString(outPipe[0]);
    NSString *errStr = readFDToString(errPipe[0]);
    close(outPipe[0]);
    close(errPipe[0]);

    int status = 0;
    while (waitpid(pid, &status, 0) == -1 && errno == EINTR) {}

    if (stdOut) *stdOut = outStr;
    if (stdErr) *stdErr = errStr;

    if (WIFEXITED(status)) {
        return WEXITSTATUS(status);
    }
    return -1;
}
