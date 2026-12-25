#import "Firmware.h"
#include <fcntl.h>
#include <spawn.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

static NSString *Physical(NSString *path) {
    char resolved[PATH_MAX];
    if (!path.isAbsolutePath || [path rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].length)
        Fail(@"Expected an absolute path, got %@", path);
    if (!realpath(path.fileSystemRepresentation, resolved))
        Fail(@"Cannot resolve %@ (%s)", path, strerror(errno));
    return @(resolved);
}

static NSString *Inside(NSString *base, NSString *path) {
    NSString *actual = Physical(path);
    if (![base isEqual:@"/"] && ![actual isEqual:base] &&
        ![actual hasPrefix:[base stringByAppendingString:@"/"]])
        Fail(@"%@ is outside %@", path, base);
    return actual;
}

static void CheckEntry(NSString *path, mode_t kind, BOOL optional) {
    struct stat st;
    if (lstat(path.fileSystemRepresentation, &st) == -1) {
        if (optional && errno == ENOENT) return;
        Fail(@"Cannot inspect %@ (%s)", path, strerror(errno));
    }
    if ((st.st_mode & S_IFMT) != kind || (kind == S_IFREG && st.st_nlink != 1))
        Fail(@"Unexpected link or file type at %@", path);
}

// dpkg reads its compiled-in configuration before processing command-line
// arguments, even with an alternate installation directory. Never inherit
// invoke hooks, status loggers, force flags or a user's private configuration.
static void CheckConfiguration(void) {
    NSString *config = @DPKG_CONFIGDIR "/dpkg.cfg";
    NSString *parts = [config stringByAppendingString:@".d"];
    NSMutableArray *paths = [NSMutableArray arrayWithObject:config];
    NSError *error;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSArray *files = [fm contentsOfDirectoryAtPath:parts error:&error];
    if (!files && error.code != NSFileReadNoSuchFileError && error.code != NSFileNoSuchFileError)
        Fail(@"Cannot inspect %@ (%@)", parts, error.localizedDescription);
    for (NSString *file in files)
        if (Matches(file, @"[A-Za-z0-9_-]+"))
            [paths addObject:[parts stringByAppendingPathComponent:file]];
    for (NSString *path in paths) {
        NSString *contents = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:&error];
        if (!contents && !([path isEqual:config] && error.code == NSFileReadNoSuchFileError))
            Fail(@"Cannot inspect %@ (%@)", path, error.localizedDescription);
        for (NSString *line in [contents componentsSeparatedByString:@"\n"]) {
            NSString *option = [line componentsSeparatedByCharactersInSet:
                [NSCharacterSet characterSetWithCharactersInString:@" \t="]].firstObject;
            if (!line.length || [line hasPrefix:@"#"] ||
                [@[@"log", @"path-include", @"path-exclude", @"no-debsig"] containsObject:option])
                continue;
            Fail(@"Review unsupported dpkg configuration option '%@' in %@", option, path);
        }
    }
}

static char **Strings(NSArray<NSString *> *strings) {
    char **result = calloc(strings.count + 1, sizeof(char *));
    if (!result) Fail(@"Cannot allocate process arguments");
    for (NSUInteger i = 0; i < strings.count; i++)
        result[i] = (char *)strings[i].UTF8String;
    return result;
}

static BOOL Execute(NSArray<NSString *> *args, NSArray<NSString *> *env, NSMutableData *output) {
    int fd[2];
    posix_spawn_file_actions_t actions;
    if (output) {
        if (pipe(fd) || posix_spawn_file_actions_init(&actions) ||
            posix_spawn_file_actions_addclose(&actions, fd[0]) ||
            posix_spawn_file_actions_adddup2(&actions, fd[1], STDOUT_FILENO) ||
            posix_spawn_file_actions_addclose(&actions, fd[1]))
            Fail(@"Cannot set up the dpkg output pipe");
    }
    pid_t pid;
    char **argv = Strings(args), **envp = Strings(env);
    int rc = posix_spawn(&pid, argv[0], output ? &actions : NULL, NULL, argv, envp);
    free(argv);
    free(envp);
    if (output) {
        posix_spawn_file_actions_destroy(&actions);
        close(fd[1]);
        if (rc) close(fd[0]);
    }
    if (rc) Fail(@"Cannot launch %@ (%s)", args.firstObject, strerror(rc));

    int readError = 0;
    if (output) {
        unsigned char buffer[16384];
        for (;;) {
            ssize_t n = read(fd[0], buffer, sizeof(buffer));
            if (n > 0) [output appendBytes:buffer length:n];
            else if (!n) break;
            else if (errno != EINTR) {
                readError = errno;
                break;
            }
        }
        close(fd[0]);
    }
    int status;
    while (waitpid(pid, &status, 0) == -1)
        if (errno != EINTR) Fail(@"Cannot wait for %@ (%s)", args.firstObject, strerror(errno));
    if (readError) Fail(@"Cannot read %@ (%s)", args.firstObject, strerror(readError));
    if (WIFEXITED(status) && WEXITSTATUS(status) == 0) return YES;
    fprintf(stderr, "%s failed (wait status %d)\n", args.firstObject.UTF8String, status);
    return NO;
}

@implementation Target {
    NSString *_base;
    NSString *_log;
    int _lock;
}

- (instancetype)initWithRoot:(NSString *)root admin:(NSString *)admin applying:(BOOL)applying
                       cydia:(BOOL)cydia {
    if (!(self = [super init])) return nil;
    _lock = -1;
    _cydia = cydia;
    _root = Physical(root);
    if (![root isEqual:_root]) Fail(@"Use the physical installation root %@", _root);
    _base = Inside(_root, [_root stringByAppendingPathComponent:@BOOTSTRAP_PREFIX]);
    if ([@BOOTSTRAP_PREFIX length] && [_base isEqual:_root])
        Fail(@"The bootstrap prefix resolves to the installation root");
    _admin = Inside(_base, admin ?: [_base stringByAppendingPathComponent:@"var/lib/dpkg"]);
    if ([_admin isEqual:_base]) Fail(@"Expected a separate dpkg administrative directory");
    CheckEntry([_admin stringByAppendingPathComponent:@"status"], S_IFREG, NO);
    for (NSString *dir in @[@"info", @"updates", @"triggers", @"parts"])
        CheckEntry([_admin stringByAppendingPathComponent:dir], S_IFDIR, NO);
    for (NSString *file in @[@"lock", @"lock-frontend", @"available", @"arch"])
        CheckEntry([_admin stringByAppendingPathComponent:file], S_IFREG, YES);
    NSString *logs = Inside(_base, [_base stringByAppendingPathComponent:@"var/log"]);
    _log = [logs stringByAppendingPathComponent:@"dpkg.log"];
    CheckEntry(_log, S_IFREG, YES);
    CheckConfiguration();
    if (cydia) {
        NSDictionary *env = NSProcessInfo.processInfo.environment;
        NSDictionary *tools = @{@"CYDIA_FIRMWARE_DPKG": @DPKG_BINDIR "/dpkg",
            @"CYDIA_FIRMWARE_DPKG_QUERY": @DPKG_BINDIR "/dpkg-query",
            @"CYDIA_FIRMWARE_DPKG_DEB": @DPKG_BINDIR "/dpkg-deb"};
        for (NSString *key in tools)
            if (![Physical(env[key]) isEqual:Physical(tools[key])])
                Fail(@"Cydia selected a different tool for %@", key);
    }
    if (applying) [self lock];
    NSData *output = [self read:NO action:@"--print-architecture"];
    NSString *arch = [[NSString alloc] initWithData:output encoding:NSUTF8StringEncoding];
    if (!arch) Fail(@"Invalid UTF-8 in --print-architecture");
    _arch = [arch stringByTrimmingCharactersInSet:NSCharacterSet.newlineCharacterSet];
    if (![_arch isEqual:@PACKAGE_ARCH])
        Fail(@"Expected dpkg architecture %s, got %@", PACKAGE_ARCH, _arch);
    _state = [NSString stringWithFormat:@"root=%@\nbootstrap=%@\nadmin=%@\nlog=%@\n"
              "tools=%s\narchitecture=%@\n", _root, _base, _admin, _log, DPKG_BINDIR, _arch];
    return self;
}

- (void)checkParentLock {
    struct flock lock = {.l_type = F_WRLCK, .l_whence = SEEK_SET};
    if (fcntl(_lock, F_GETLK, &lock) < 0 || lock.l_type != F_WRLCK ||
        lock.l_start != 0 || lock.l_len != 0 || lock.l_pid != getppid() || lock.l_pid <= 1)
        Fail(@"Cydia's parent process must hold the dpkg frontend lock");
}

- (void)lock {
    NSString *path = [_admin stringByAppendingPathComponent:@"lock-frontend"];
    _lock = open(path.fileSystemRepresentation, O_RDWR | (_cydia ? 0 : O_CREAT) | O_NOFOLLOW | O_CLOEXEC, 0660);
    if (_cydia) {
        [self checkParentLock];
        return;
    }
    struct flock lock = {.l_type = F_WRLCK, .l_whence = SEEK_SET};
    if (_lock < 0 || fcntl(_lock, F_SETLK, &lock) == -1)
        Fail(@"Cannot acquire %@ (%s)", path, strerror(errno));
}

- (void)dealloc {
    if (_lock >= 0) close(_lock);
}

- (BOOL)execute:(NSArray *)arguments query:(BOOL)query output:(NSMutableData *)output {
    NSString *tool = query ? @DPKG_BINDIR "/dpkg-query" : @DPKG_BINDIR "/dpkg";
    NSMutableArray *args = [NSMutableArray arrayWithObjects:tool,
        [(query ? @"--root=" : @"--instdir=") stringByAppendingString:_root],
        [@"--admindir=" stringByAppendingString:_admin], nil];
    if (!query) [args addObject:[@"--log=" stringByAppendingString:_log]];
    [args addObjectsFromArray:arguments];
    NSMutableArray *env = [NSMutableArray arrayWithObjects:@"LC_ALL=C",
        @"PATH=" DPKG_BINDIR ":" BOOTSTRAP_PREFIX "/usr/bin:" BOOTSTRAP_PREFIX "/bin:" BOOTSTRAP_PREFIX
         "/usr/sbin:" BOOTSTRAP_PREFIX "/sbin",
        [@"DPKG_ROOT=" stringByAppendingString:_root],
        [@"DPKG_ADMINDIR=" stringByAppendingString:_admin],
        [@"TMPDIR=" stringByAppendingString:_log.stringByDeletingLastPathComponent], nil];
    if (_lock >= 0) {
        if (_cydia) [self checkParentLock];
        [env addObject:@"DPKG_FRONTEND_LOCKED=1"];
    }
    return Execute(args, env, output);
}

- (NSData *)read:(BOOL)query action:(NSString *)action {
    NSMutableData *output = [NSMutableData data];
    if (![self execute:@[action] query:query output:output])
        Fail(@"Cannot obtain %@ for %@", action, _admin);
    return output;
}

- (NSData *)snapshot {
    return [self read:YES action:@"--status"];
}

// A standalone build can bootstrap an empty root. Once packaged, all three
// entry points must reach the same implementation, even after other upgrades.
- (void)checkGeneratorLinks:(BOOL)installed {
    NSString *libexec = [_base stringByAppendingPathComponent:@"usr/libexec"];
    NSUInteger found = 0;
    for (NSString *name in @[@"firmware", @"firmware.sh", @"cydia/firmware.sh"]) {
        NSString *path = [libexec stringByAppendingPathComponent:name];
        char buf[PATH_MAX];
        ssize_t size = readlink(path.fileSystemRepresentation, buf, sizeof(buf));
        if (size < 0 && errno == ENOENT) continue;
        if (size < 0 || size == sizeof(buf))
            Fail(@"Another generator or an unreadable entry point remains at %@", path);
        buf[size] = 0;
        BOOL valid = [name hasPrefix:@"cydia/"] ?
            (!strcmp(buf, "../remorix-firmware") || !strcmp(buf, "../firmware") ||
             !strcmp(buf, "../firmware.sh")) : !strcmp(buf, "remorix-firmware");
        if (!valid) Fail(@"Unexpected generator link at %@", path);
        found++;
    }
    if (installed || found) {
        if (found != 3) Fail(@"Incomplete firmware entry points. Reconfigure remorix-firmware.");
        NSString *command = [libexec stringByAppendingPathComponent:@"remorix-firmware"];
        CheckEntry(command, S_IFREG, NO);
    }
}

- (BOOL)install:(NSArray<Record> *)packages {
    NSString *pattern = [_log.stringByDeletingLastPathComponent
        stringByAppendingPathComponent:@".remorix-firmware.XXXXXX"];
    char *buf = strdup(pattern.fileSystemRepresentation);
    if (!buf || !mkdtemp(buf)) Fail(@"Cannot stage packages (%s)", strerror(errno));
    NSString *dir = @(buf);
    free(buf);
    BOOL ok;
    @try {
        NSMutableArray *args = [NSMutableArray arrayWithObjects:@"--no-triggers", @"--install", nil];
        for (Record fields in packages) {
            NSString *path = [dir stringByAppendingPathComponent:
                              [fields[@"Package"] stringByAppendingString:@".deb"]];
            NSError *error;
            if (![Archive(fields) writeToFile:path options:NSDataWritingWithoutOverwriting error:&error])
                Fail(@"Cannot write %@ (%@)", path, error.localizedDescription);
            [args addObject:path];
        }
        ok = [self execute:args query:NO output:nil];
    } @finally {
        NSError *error;
        if (![NSFileManager.defaultManager removeItemAtPath:dir error:&error])
            fprintf(stderr, "Cannot clean %s (%s)\n", dir.UTF8String, error.localizedDescription.UTF8String);
    }
    return ok;
}

- (BOOL)remove:(NSArray<NSString *> *)names essential:(BOOL)essential {
    NSMutableArray *args = [NSMutableArray arrayWithObject:@"--no-triggers"];
    if (essential) [args addObject:@"--force-remove-essential"];
    [args addObject:@"--remove"];
    [args addObjectsFromArray:names];
    return [self execute:args query:NO output:nil];
}
@end
