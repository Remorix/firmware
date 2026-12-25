#import "Firmware.h"

static NSString *const Maintainer = @"Torrekie <me@torrekie.dev>";
static NSString *const Owner = @"remorix-firmware/v1";
static NSString *const CydiaOwner = @"cydia-refurbished.torrekie.dev/v1";
NSString *const CapabilitySection = @"Virtual_Package";

static NSMutableDictionary *LegacyFields(NSString *name, NSString *version) {
    NSString *description, *display = nil;
    if ([name isEqual:@"firmware"]) {
        description = @"almost impressive Apple frameworks";
        display = @"iOS Firmware";
    } else if ([name isEqual:@"gsc.ipad"] || [name isEqual:@"gsc.wildcat"]) {
        description = @"this device has a very large screen";
        display = @"iPad";
    } else if ([name hasPrefix:@"gsc."]) description = @"virtual GraphicsServices dependency";
    else if ([name hasPrefix:@"cy+os."]) description = @"virtual operating system dependency";
    else if ([name hasPrefix:@"cy+cpu."]) description = @"virtual CPU dependency";
    else if ([name hasPrefix:@"cy+model."]) description = @"virtual model dependency";
    else if ([name hasPrefix:@"cy+kernel."]) description = @"virtual kernel dependency";
    else if ([name isEqual:@"cy+lib.corefoundation"]) description = @"virtual corefoundation dependency";
    else return nil;

    NSMutableDictionary *fields = [@{@"Package":name, @"Version":version,
        @"Section":@"System", @"Installed-Size":@"0", @"Tag":@"role::cydia",
        @"Description":description, @"Maintainer":Maintainer,
        @"Priority":@"required", @"Essential":@"yes", @"Architecture":@"all"} mutableCopy];
    if (display) fields[@"Name"] = display;
    return fields;
}

static NSString *CyDisplayName(NSString *name, NSString *modelFamily) {
    static NSDictionary *fixed;
    if (!fixed) fixed = @{
        @"cy+os.iphoneos": @"iOS Platform",
        @"cy+kernel.darwin": @"Darwin Kernel",
        @"cy+lib.corefoundation": @"Core Foundation",
        @"cy+cpu.arm": @"32-bit ARM Support",
        @"cy+cpu.arm64": @"arm64 CPU Architecture",
        @"cy+model.iphone": @"iPhone Model",
        @"cy+model.ipad": @"iPad Model",
        @"cy+model.ipod": @"iPod touch Model"
    };
    NSString *display = fixed[name];
    if (display) return display;
    if ([name hasPrefix:@"cy+cpu."]) {
        NSString *subtype = [name substringFromIndex:@"cy+cpu.".length];
        return [subtype stringByAppendingString:@" CPU Subtype"];
    }
    if ([name hasPrefix:@"cy+model."] &&
        [modelFamily.lowercaseString isEqual:[name substringFromIndex:@"cy+model.".length]])
        return [modelFamily stringByAppendingString:@" Model"];
    return nil;
}

static BOOL RemorixFields(NSMutableDictionary *fields, BOOL legacy, NSString *modelFamily) {
    NSString *name = fields[@"Package"];
    if (![name isEqual:@"firmware"]) {
        [fields removeObjectForKey:@"Essential"];
        fields[@"Priority"] = @"optional";
    }
    fields[@"X-Remorix-Firmware-Owner"] = Owner;
    if (legacy) return YES;
    fields[@"Section"] = CapabilitySection;
    if ([name hasPrefix:@"gsc."]) fields[@"Name"] = GestaltKeyForPackage(name);
    if ([name hasPrefix:@"cy+"]) fields[@"Name"] = CyDisplayName(name, modelFamily);
    return fields[@"Name"] != nil;
}

Record Package(NSString *name, Facts *facts) {
    NSString *version = facts.versions[name];
    NSMutableDictionary *fields = LegacyFields(name, version);
    if (!fields || !Matches(name, @"[a-z0-9][a-z0-9.+-]+") ||
        !Matches(version, @"[0-9]+([.][0-9]+)*") || !RemorixFields(fields, NO, facts.modelFamily))
        Fail(@"Invalid generated package %@ %@", name, version);
    return fields;
}

// Compare the entire stanza, including the absence of other relationships,
// conffiles, protection flags and owner fields. The caller also checks info/.
NSString *TemplateSource(Record record, NSString *arch, NSString *modelFamily) {
    NSString *name = record[@"Package"], *version = record[@"Version"];
    if (![record[@"Status"] isEqual:@"install ok installed"] ||
        !Matches(version, @"[0-9]+([.][0-9]+)*")) return nil;
    if ([name hasPrefix:@"cy+cpu."]) {
        if (![version isEqual:@"0"]) return nil;
    } else if ([version isEqual:@"0"]) return nil;
    if (([name isEqual:@"firmware"] || [name hasPrefix:@"cy+os."]) &&
        !Matches(version, @"[0-9]+[.][0-9]+([.][0-9]+)?")) return nil;
    if ([name hasPrefix:@"cy+model."] && !Matches(version, @"[0-9]+[.][0-9]+")) return nil;
    if ([name isEqual:@"cy+lib.corefoundation"] && !Matches(version, @"[0-9]+[.][0-9]{2}"))
        return nil;
    NSMutableDictionary *fields = LegacyFields(name, version);
    if (!fields) return nil;
    fields[@"Status"] = @"install ok installed";

    if (record[@"X-Remorix-Firmware-Owner"]) {
        // The first Virtual_Package template lacked Name only for cy+ records.
        BOOL legacy = [record[@"Section"] isEqual:@"System"];
        if (!Matches(name, @"[a-z0-9][a-z0-9.+-]+") ||
            !RemorixFields(fields, legacy, modelFamily)) return nil;
        if (!legacy && [name hasPrefix:@"cy+"] && !record[@"Name"])
            [fields removeObjectForKey:@"Name"];
        return [record isEqual:fields] ? @"Remorix" : nil;
    }
    if ([record[@"Architecture"] isEqual:@"all"]) {
        if ([name isEqual:@"cy+os.ios"] || [name isEqual:@"gsc.external-power-source-connected"] ||
            ([name hasPrefix:@"gsc."] && !Matches(version, @"[0-9]+"))) return nil;
        if ([name isEqual:@"firmware"]) fields[@"Name"] = @"OS Firmware";
        fields[@"Maintainer"] = @"Procursus Team <support@procurs.us>";
        if ([record isEqual:fields]) return @"Procursus";
        fields[@"Maintainer"] = @"Zebra Team";
        if ([record isEqual:fields]) return @"Zebra";
    } else if ([record[@"Architecture"] isEqual:arch]) {
        fields[@"Architecture"] = arch;
        fields[@"X-Cydia-Firmware-Owner"] = CydiaOwner;
        if (![name containsString:@"_"] && ![name isEqual:@"cy+os.ios"] &&
            [record isEqual:fields]) return @"Cydia";
        // The pre-owner dpkg-deb scripts used both native architectures.
        if (![name isEqual:@"cy+os.iphoneos"]) {
            [fields removeObjectForKey:@"X-Cydia-Firmware-Owner"];
            if (![name containsString:@"_"] && [record isEqual:fields])
                return @"Cydia (transitional)";
            fields[@"Maintainer"] = @"Jay Freeman (saurik) <saurik@saurik.com>";
            if ([record isEqual:fields]) return @"Cydia (legacy)";
        }
    }
    return nil;
}
