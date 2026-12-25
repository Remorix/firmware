#import "Firmware.h"
#include <CommonCrypto/CommonDigest.h>
#include <sysexits.h>

#define COMMAND BOOTSTRAP_PREFIX "/usr/libexec/remorix-firmware"

static NSString *const Failure = @"FirmwareError";

void Fail(NSString *format, ...) {
    va_list ap;
    va_start(ap, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:ap];
    va_end(ap);
    @throw [NSException exceptionWithName:Failure reason:message userInfo:nil];
}

BOOL Matches(NSString *value, NSString *pattern) {
    if (!value) return NO;
    static NSMutableDictionary<NSString *, NSRegularExpression *> *patterns;
    if (!patterns) patterns = [NSMutableDictionary dictionary];
    if (!patterns[pattern])
        patterns[pattern] = [NSRegularExpression regularExpressionWithPattern:
            [NSString stringWithFormat:@"\\A(?:%@)\\z", pattern] options:0 error:NULL];
    return [patterns[pattern] firstMatchInString:value options:0 range:NSMakeRange(0, value.length)] != nil;
}

NSString *Digest(NSData *data) {
    if (data.length > UINT32_MAX) Fail(@"Review input is too large");
    unsigned char bytes[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, bytes);
    NSMutableString *result = [NSMutableString string];
    for (size_t i = 0; i < sizeof(bytes); i++) [result appendFormat:@"%02x", bytes[i]];
    return result;
}

static int Usage(FILE *out) {
    fputs("Usage: " COMMAND " [--firmware-only] [--migrate]\n"
          "       [--apply TOKEN] [--root DIR [--admindir DIR]]\n"
          "Preview by default. Repeat the same options with --apply and the review token.\n"
          "--migrate includes verified takeovers, removals and downgrades in the review.\n"
          "Stop previous writers before previewing a switch. Use only on the target device.\n", out);
    return out == stdout ? 0 : EX_USAGE;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        NSString *entry = [@(argv[0]) lastPathComponent];
        if (argc == 1 && ([entry isEqual:@"firmware"] || [entry isEqual:@"firmware.sh"])) {
            fputs("Firmware changes require review. Run " COMMAND " to preview.\n", stderr);
            return 0;
        }
        BOOL firmwareOnly = NO, migrate = NO;
        NSString *root = nil, *admin = nil, *approval = nil;
        BOOL cydia = (argc == 2 && !strcmp(argv[1], "--preview")) ||
            (argc == 5 && !strcmp(argv[1], "--apply") &&
             !strcmp(argv[2], "--require-frontend-lock") && !strcmp(argv[3], "--review-token"));
        if (cydia) {
            NSDictionary *env = NSProcessInfo.processInfo.environment;
            root = env[@"CYDIA_FIRMWARE_ROOT"];
            admin = env[@"CYDIA_FIRMWARE_ADMINDIR"];
            if (!root.length || !admin.length) return Usage(stderr);
            if (argc == 5) {
                approval = [NSString stringWithUTF8String:argv[4]];
                if (!approval || ![env[@"DPKG_FRONTEND_LOCKED"] isEqual:@"1"]) return Usage(stderr);
            }
        }
        for (int i = 1; !cydia && i < argc; i++) {
            NSString *arg = @(argv[i]);
            if ([arg isEqual:@"--help"]) return Usage(stdout);
            if ([arg isEqual:@"--firmware-only"]) firmwareOnly = YES;
            else if ([arg isEqual:@"--migrate"]) migrate = YES;
            else {
                if (++i == argc) return Usage(stderr);
                NSString *value = [NSString stringWithUTF8String:argv[i]];
                if (!value.length) return Usage(stderr);
                if ([arg isEqual:@"--root"] && !root) root = value;
                else if ([arg isEqual:@"--admindir"] && !admin) admin = value;
                else if ([arg isEqual:@"--apply"] && !approval) approval = value;
                else return Usage(stderr);
            }
        }
        if (admin && !root) return Usage(stderr);
        const char *inheritedRoot = getenv("DPKG_ROOT");
        if (!root && (getenv("DPKG_ADMINDIR") ||
            (inheritedRoot && *inheritedRoot && strcmp(inheritedRoot, "/")))) {
            fputs("Specify --root and the intended database explicitly when using a dpkg environment.\n",
                  stderr);
            return EX_USAGE;
        }
        if (approval && !Matches(approval, @"[a-f0-9]{64}")) return Usage(stderr);
        @try {
            Target *target = [[Target alloc] initWithRoot:root ?: @"/" admin:admin
                                                 applying:approval != nil cydia:cydia];
            return Run(target, firmwareOnly, migrate, approval);
        } @catch (NSException *error) {
            if (![error.name isEqual:Failure]) @throw;
            fprintf(stderr, "remorix-firmware: %s\n", error.reason.UTF8String);
            return 1;
        }
    }
}
