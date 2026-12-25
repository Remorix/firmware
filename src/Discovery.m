#import "Firmware.h"
#import "GestaltKeys.h"
#include <dlfcn.h>
#include <mach/machine.h>
#include <sys/sysctl.h>
#include <sys/utsname.h>

@implementation Facts
- (instancetype)init {
    if ((self = [super init])) {
        _versions = [NSMutableDictionary dictionary];
        _absent = [NSMutableSet set];
        _unknown = [NSMutableSet set];
        _renames = [NSMutableDictionary dictionary];
    }
    return self;
}
@end

static NSString *CPU(cpu_type_t type, cpu_subtype_t subtype) {
    subtype &= ~CPU_SUBTYPE_MASK;
    if (type == CPU_TYPE_ARM64) {
        switch (subtype) {
            case CPU_SUBTYPE_ARM64_ALL: return @"arm64";
            case CPU_SUBTYPE_ARM64_V8: return @"arm64v8";
            case CPU_SUBTYPE_ARM64E: return @"arm64e";
        }
    } else if (type == CPU_TYPE_ARM) {
        switch (subtype) {
            case CPU_SUBTYPE_ARM_V7: return @"armv7";
            case CPU_SUBTYPE_ARM_V7S: return @"armv7s";
            case CPU_SUBTYPE_ARM_V7K: return @"armv7k";
        }
    }
    return nil;
}

static NSString *GestaltPackageName(NSString *key, BOOL legacy) {
    // Each ASCII letter in the built-in inventory expands to at most "-x".
    const char *bytes = key.UTF8String;
    size_t length = strlen(bytes);
    char name[4 + 2 * length];
    memcpy(name, "gsc.", 4);
    size_t used = 4;
    for (size_t i = 0; i < length; i++) {
        char c = bytes[i];
        if (c >= 'A' && c <= 'Z') {
            if (i) name[used++] = '-';
            c += 'a' - 'A';
        } else if (c == '_' && !legacy) {
            c = '-';
        }
        name[used++] = c;
    }
    return [[NSString alloc] initWithBytes:name length:used encoding:NSASCIIStringEncoding];
}

// Package names lose information such as the original underscores. Keep
// the exact key for both discovery and verification of installed metadata.
static NSDictionary<NSString *, NSString *> *GestaltInventory(void) {
    static NSDictionary *inventory;
    if (!inventory) {
        NSMutableDictionary *keys = [NSMutableDictionary dictionary];
        for (size_t i = 0; i < sizeof(GestaltKeys) / sizeof(*GestaltKeys); i++) {
            NSString *key = GestaltKeys[i];
            NSString *name = GestaltPackageName(key, NO);
            if (keys[name]) Fail(@"Conflicting MobileGestalt keys for %@", name);
            keys[name] = key;
        }
        inventory = keys;
    }
    return inventory;
}

NSString *GestaltKeyForPackage(NSString *name) {
    if ([name isEqual:@"gsc.ipad"] || [name isEqual:@"gsc.wildcat"]) return @"ipad";
    return GestaltInventory()[name];
}

static void CollectGestalt(Facts *facts) {
    void *lib = dlopen("/usr/lib/libMobileGestalt.dylib", RTLD_LOCAL | RTLD_LAZY);
    CFTypeRef (*copyAnswer)(CFStringRef) = lib ? dlsym(lib, "MGCopyAnswer") : NULL;
    if (!copyAnswer) {
        facts.failure = @"MobileGestalt is unavailable";
        if (lib) dlclose(lib);
        return;
    }
    NSDictionary *inventory = GestaltInventory();
    for (NSString *name in inventory) {
        NSString *key = inventory[name];
        if ([key containsString:@"_"]) facts.renames[GestaltPackageName(key, YES)] = name;

        id answer = CFBridgingRelease(copyAnswer((__bridge CFStringRef)key));
        BOOL number = [answer isKindOfClass:NSNumber.class];
        NSString *value = number ? [answer stringValue] :
            [answer isKindOfClass:NSString.class] ? answer : nil;
        if ((number && [answer isEqualToNumber:@0]) || [value isEqual:@"0"])
            [facts.absent addObject:name];
        else if (Matches(value, number ? @"[0-9]+([.][0-9]+)*" : @"[0-9]+"))
            facts.versions[name] = value;
        else
            [facts.unknown addObject:name];
    }

    // A false convenience API answer alone cannot establish absence.
    NSNumber *ipad = CFBridgingRelease(copyAnswer(CFSTR("ipad")));
    bool (*boolAnswer)(CFStringRef) = dlsym(lib, "MGGetBoolAnswer");
    BOOL known = [ipad isKindOfClass:NSNumber.class];
    BOOL tablet = known ? ipad.boolValue : (boolAnswer && boolAnswer(CFSTR("ipad")));
    for (NSString *name in @[@"gsc.ipad", @"gsc.wildcat"]) {
        if (tablet) facts.versions[name] = @"1";
        else if (known) [facts.absent addObject:name];
        else [facts.unknown addObject:name];
    }
    dlclose(lib);
    if (facts.unknown.count == inventory.count + 2)
        facts.failure = @"MobileGestalt returned no usable answers";
}

Facts *Discover(NSString *architecture, BOOL firmwareOnly) {
    Facts *facts = [Facts new];
    NSOperatingSystemVersion os = NSProcessInfo.processInfo.operatingSystemVersion;
    if (os.majorVersion <= 0) Fail(@"Cannot determine the OS product version");
    NSString *version = [NSString stringWithFormat:@"%ld.%ld", (long)os.majorVersion,
                         (long)os.minorVersion];
    if (os.patchVersion) version = [version stringByAppendingFormat:@".%ld", (long)os.patchVersion];
    facts.versions[@"firmware"] = version;
    if (firmwareOnly) return facts;

    cpu_type_t type;
    cpu_subtype_t subtype;
    size_t size = sizeof(type);
    struct utsname identity;
    if (sysctlbyname("hw.cputype", &type, &size, NULL, 0) ||
        sysctlbyname("hw.cpusubtype", &subtype, &size, NULL, 0) || uname(&identity)) {
        facts.failure = @"Cannot read the hardware or kernel identity";
        return facts;
    }
    NSString *cpu = CPU(type, subtype);
    NSString *model = @(identity.machine);
    NSRegularExpression *pattern = [NSRegularExpression regularExpressionWithPattern:
        @"^([A-Za-z]+)([0-9]+),([0-9]+)$" options:0 error:NULL];
    NSTextCheckingResult *match = [pattern firstMatchInString:model options:0
                                                       range:NSMakeRange(0, model.length)];
    if (!cpu || !match || strcmp(identity.sysname, "Darwin") ||
        !Matches(@(identity.release), @"[0-9]+([.][0-9]+)*")) {
        facts.failure = @"Unsupported CPU, model, or kernel identity";
        return facts;
    }

    facts.versions[@"cy+os.iphoneos"] = version;
    facts.renames[@"cy+os.ios"] = @"cy+os.iphoneos";
    facts.versions[@"cy+kernel.darwin"] = @(identity.release);
    facts.versions[@"cy+lib.corefoundation"] =
        [NSString stringWithFormat:@"%.2f", kCFCoreFoundationVersionNumber];
    facts.modelFamily = [model substringWithRange:[match rangeAtIndex:1]];
    NSString *family = facts.modelFamily.lowercaseString;
    facts.versions[[@"cy+model." stringByAppendingString:family]] =
        [NSString stringWithFormat:@"%@.%@", [model substringWithRange:[match rangeAtIndex:2]],
         [model substringWithRange:[match rangeAtIndex:3]]];
    for (NSString *other in @[@"iphone", @"ipad", @"ipod"]) {
        if (![family isEqual:other])
            [facts.absent addObject:[@"cy+model." stringByAppendingString:other]];
    }

    facts.versions[type == CPU_TYPE_ARM64 ? @"cy+cpu.arm64" : @"cy+cpu.arm"] = @"0";
    facts.versions[[@"cy+cpu." stringByAppendingString:cpu]] = @"0";
    CollectGestalt(facts);
    if (facts.failure) return facts;

    // The rooted package architecture does not imply a usable 32-bit ABI.
    if (type == CPU_TYPE_ARM64) {
        if ([architecture isEqual:@"iphoneos-arm"] &&
            [facts.versions[@"gsc.armv7"] isEqual:@"1"] &&
            [facts.versions[@"gsc.allow32-bit-apps"] isEqual:@"1"])
            facts.versions[@"cy+cpu.arm"] = @"0";
        else if ([facts.absent containsObject:@"gsc.armv7"] ||
                 [facts.absent containsObject:@"gsc.allow32-bit-apps"])
            [facts.absent addObject:@"cy+cpu.arm"];
        else if ([architecture isEqual:@"iphoneos-arm"])
            [facts.unknown addObject:@"cy+cpu.arm"];
    }
    for (NSString *other in @[@"arm64v8", @"arm64e", @"armv7", @"armv7s", @"armv7k"]) {
        if (![cpu isEqual:other])
            [facts.absent addObject:[@"cy+cpu." stringByAppendingString:other]];
    }
    // This historical gssc value tracks the power source, not a capability.
    [facts.absent addObject:@"gsc.external-power-source-connected"];
    return facts;
}
