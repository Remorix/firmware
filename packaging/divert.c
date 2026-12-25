// Native dpkg maintainer entry points. Never run discovery inside dpkg.
#include <errno.h>
#include <limits.h>
#include <spawn.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

#define PACKAGE "remorix-firmware"
#define LIBEXEC BOOTSTRAP_PREFIX "/usr/libexec/"
#define CYDIA LIBEXEC "cydia/firmware.sh"
#define LINK "../" PACKAGE
#define SAVED ".remorix-distrib"

static const char *root, *admin;

static void fail(const char *message, const char *detail) {
    fprintf(stderr, PACKAGE ": %s: %s\n", message, detail);
    exit(1);
}

static const char *required(const char *name) {
    const char *value = getenv(name);
    if (!value) fail("Missing dpkg environment", name);
    return value;
}

static void physical(const char *name, char path[PATH_MAX]) {
    if (!realpath(name, path)) fail("Cannot resolve path", name);
}

static void join(char path[PATH_MAX], const char *base, const char *suffix) {
    if (snprintf(path, PATH_MAX, "%s%s", base, suffix) >= PATH_MAX)
        fail("Path too long", suffix);
}

// Keep the logical pathname in the diversion table, including the bootstrap
// prefix. Only direct filesystem operations include the installation root.
static void divert(const char *action, const char *name, char *answer) {
    char saved[PATH_MAX];
    join(saved, name, SAVED);
    char *args[] = {DPKG_BINDIR "/dpkg-divert", "--instdir", (char *)root,
        "--admindir", (char *)admin, "--package", PACKAGE, "--divert", saved,
        "--rename", (char *)action, (char *)name, NULL};
    char *env[] = {"LC_ALL=C", "PATH=" DPKG_BINDIR, NULL};
    int pipefd[2];
    posix_spawn_file_actions_t actions;
    if (answer && (pipe(pipefd) || posix_spawn_file_actions_init(&actions) ||
        posix_spawn_file_actions_addclose(&actions, pipefd[0]) ||
        posix_spawn_file_actions_adddup2(&actions, pipefd[1], STDOUT_FILENO) ||
        posix_spawn_file_actions_addclose(&actions, pipefd[1])))
        fail("Cannot capture dpkg-divert output", name);
    pid_t pid;
    int rc = posix_spawn(&pid, args[0], answer ? &actions : NULL, NULL, args, env);
    if (rc) fail("Cannot launch dpkg-divert", strerror(rc));
    if (answer) {
        posix_spawn_file_actions_destroy(&actions);
        close(pipefd[1]);
        FILE *input = fdopen(pipefd[0], "r");
        if (!input) fail("Cannot read dpkg-divert output", name);
        size_t count = fread(answer, 1, PATH_MAX, input);
        if (ferror(input) || count == PATH_MAX || (count && answer[count - 1] != '\n'))
            fail("Invalid dpkg-divert output", name);
        answer[count ? count - 1 : 0] = 0;
        fclose(input);
    }
    int status;
    while (waitpid(pid, &status, 0) < 0)
        if (errno != EINTR) fail("Cannot wait for dpkg-divert", name);
    if (!WIFEXITED(status) || WEXITSTATUS(status)) fail("dpkg-divert failed", name);
}

static bool linked(const char *path, const char *target) {
    char buf[PATH_MAX];
    ssize_t n = readlink(path, buf, sizeof(buf));
    return n == (ssize_t)strlen(target) && !memcmp(buf, target, n);
}

static bool exists(const char *path) {
    struct stat st;
    if (!lstat(path, &st)) return true;
    if (errno != ENOENT) fail("Cannot inspect entry point", path);
    return false;
}

static void check_directory(const char *base, const char *relative) {
    char path[PATH_MAX];
    struct stat st;
    join(path, base, relative);
    if (lstat(path, &st) == 0) {
        if (!S_ISDIR(st.st_mode)) fail("Expected a bootstrap directory", path);
    } else if (errno != ENOENT) fail("Cannot inspect directory", path);
}

static void entry(const char *name, bool remove, bool configure) {
    char path[PATH_MAX], owner[PATH_MAX], saved[PATH_MAX];
    join(path, root, name);
    join(saved, path, SAVED);
    bool cydia = !strcmp(name, CYDIA);
    divert("--listpackage", name, owner);
    if (remove) {
        if (strcmp(owner, PACKAGE)) return;
        if (cydia && exists(path)) {
            char actual[PATH_MAX];
            divert("--truename", name, actual);
            if (strcmp(actual, CYDIA SAVED) || !linked(path, LINK))
                fail("Cydia entry point changed, review before restoring it", path);
            if (unlink(path)) fail("Cannot remove the Cydia entry point", path);
        }
        divert("--remove", name, NULL);
        return;
    }
    if (cydia && !strcmp(owner, "darwintools")) {
        // A second diversion here would replace the original Cydia script
        // at .distrib. Intercept the verified link's destination instead.
        char actual[PATH_MAX];
        divert("--truename", name, actual);
        if (strcmp(actual, CYDIA ".distrib") ||
            !(linked(path, "../firmware") || linked(path, "../firmware.sh")))
            fail("Unexpected darwintools diversion", path);
        return;
    }
    if (*owner && strcmp(owner, PACKAGE)) fail("Another diversion owns this entry point", path);
    if (!*owner && exists(saved)) fail("Diversion destination already exists", saved);
    divert("--add", name, NULL);
    if (configure && !linked(path, LINK) && symlink(LINK, path))
        fail("Cannot install the Cydia entry point", path);
}

int main(int argc, char **argv) {
    if (argc < 2 || strcmp(required("DPKG_MAINTSCRIPT_PACKAGE"), PACKAGE) ||
        strcmp(required("DPKG_MAINTSCRIPT_ARCH"), PACKAGE_ARCH))
        fail("Expected the matching dpkg maintainer environment", PACKAGE_ARCH);
    const char *script = required("DPKG_MAINTSCRIPT_NAME"), *action = argv[1];
    bool install = !strcmp(script, "preinst") &&
        (!strcmp(action, "install") || !strcmp(action, "upgrade"));
    bool configure = !strcmp(script, "postinst") &&
        (!strcmp(action, "configure") || !strcmp(action, "triggered"));
    bool remove = !strcmp(script, "postrm") &&
        (!strcmp(action, "remove") || !strcmp(action, "abort-install") ||
         !strcmp(action, "disappear") || !strcmp(action, "purge"));
    if (!install && !configure && !remove) return 0;

    root = required("DPKG_ROOT");
    if (!*root) root = "/";
    admin = required("DPKG_ADMINDIR");
    if (*root != '/' || *admin != '/') fail("Expected absolute dpkg paths", admin);
    char base[PATH_MAX], db[PATH_MAX], prefix[PATH_MAX], dir[PATH_MAX];
    physical(root, base);
    root = base;
    physical(admin, db);
    admin = db;
    join(dir, root, BOOTSTRAP_PREFIX);
    physical(dir, prefix);
    size_t n = strlen(base);
    if (n > 1 && (strncmp(prefix, base, n) || (prefix[n] && prefix[n] != '/')))
        fail("Bootstrap is outside the installation root", prefix);
    n = strlen(prefix);
    if (n > 1 && (strncmp(db, prefix, n) || db[n] != '/'))
        fail("Database is outside the bootstrap", db);
    if (*BOOTSTRAP_PREFIX && !strcmp(prefix, base)) fail("Invalid bootstrap prefix", prefix);
    check_directory(prefix, "/usr");
    check_directory(prefix, "/usr/libexec");
    check_directory(prefix, "/usr/libexec/cydia");

    // dpkg owns both libexec links. Cydia's link is conditional on the
    // existing darwintools diversion, so install it only at configure time.
    entry(CYDIA, remove, configure);
    if (!configure) {
        entry(LIBEXEC "firmware", remove, false);
        entry(LIBEXEC "firmware.sh", remove, false);
    }
    return 0;
}
