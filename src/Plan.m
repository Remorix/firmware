#import "Firmware.h"
#include <sysexits.h>

static NSArray *Sorted(NSArray *items) {
    return [items sortedArrayUsingSelector:@selector(compare:)];
}

static NSString *Source(Database *db, NSString *name) {
    NSArray *rows = db.packages[name];
    if (rows.count != 1 || [db providers:name].count) return nil;
    return [db source:rows.firstObject];
}

// Source has already checked the complete current or historical template.
static BOOL CurrentMetadata(Record row) {
    return [row[@"Section"] isEqual:CapabilitySection] && row[@"Name"] != nil;
}

static BOOL Installed(Database *db, NSString *name, NSString *version) {
    Record row = db.packages[name].firstObject;
    return [Source(db, name) isEqual:@"Remorix"] && CurrentMetadata(row) &&
        [row[@"Version"] isEqual:version];
}

static NSString *Describe(Database *db, NSString *name) {
    NSMutableArray *details = [NSMutableArray array];
    for (Record row in db.packages[name]) {
        [details addObject:[NSString stringWithFormat:@"%@ %@ %@ Essential=%@ %@",
            row[@"Version"] ?: @"?", row[@"Architecture"] ?: @"?", row[@"Status"],
            row[@"Essential"] ?: @"no", [db source:row] ?: @"unverified"]];
    }
    [details addObjectsFromArray:[db providers:name]];
    if (!details.count && [db hasFiles:name]) [details addObject:@"orphaned control files"];
    return [details componentsJoinedByString:@", "];
}

@interface Plan : NSObject
@property(nonatomic, readonly) NSMutableDictionary<NSString *, Record> *install;
@property(nonatomic, readonly) NSMutableSet<NSString *> *remove;
@property(nonatomic, readonly) NSMutableDictionary<NSString *, NSString *> *issues;
@property(nonatomic, readonly) NSString *review;
- (instancetype)initWithTarget:(Target *)target database:(Database *)db facts:(Facts *)facts
                  firmwareOnly:(BOOL)firmwareOnly migrate:(BOOL)migrate;
@end

@implementation Plan

- (void)selectPackages:(Database *)db facts:(Facts *)facts migrate:(BOOL)migrate {
    for (NSString *name in facts.versions) {
        NSString *version = facts.versions[name];
        Record row = db.packages[name].firstObject;
        NSString *source = Source(db, name);
        if ([db providers:name].count) {
            _issues[name] = @"virtual provider";
        } else if (!row) {
            if ([db hasFiles:name]) _issues[name] = @"control files without a package";
            else _install[name] = Package(name, facts);
        } else if (!source) {
            _issues[name] = @"check package state, architecture, fields and files";
        } else if (![source isEqual:@"Remorix"] && !migrate) {
            _issues[name] = @"requires generator switch";
        } else if (CompareVersions(row[@"Version"], version) > 0 && !migrate) {
            _issues[name] = @"newer than device, requires explicit migration";
        } else if (![source isEqual:@"Remorix"] || !CurrentMetadata(row) ||
                   CompareVersions(row[@"Version"], version)) {
            _install[name] = Package(name, facts);
        }
    }

    // Only the pinned underscore spelling is a legacy provider for its
    // canonical name. Do not treat arbitrary lookalike packages as aliases.
    for (NSString *old in facts.renames) {
        NSString *name = facts.renames[old];
        if (![old containsString:@"_"] || !_install[name]) continue;
        if ((db.packages[old] || [db providers:old].count || [db hasFiles:old]) &&
            (!migrate || !Source(db, old))) {
            [_install removeObjectForKey:name];
            _issues[name] = [NSString stringWithFormat:@"review legacy identity %@", old];
        }
    }

    NSDictionary *blocked = [db blockersFor:[NSSet set] installing:_install];
    for (NSString *name in blocked) {
        [_install removeObjectForKey:name];
        _issues[name] = [@"required by " stringByAppendingString:
                         [Sorted(blocked[name]) componentsJoinedByString:@", "]];
    }
}

- (void)selectRemovals:(Database *)db facts:(Facts *)facts migrate:(BOOL)migrate {
    for (NSString *name in db.packages) {
        if (!CapabilityName(name) || facts.versions[name]) continue;
        NSString *replacement = facts.renames[name];
        NSString *version = facts.versions[replacement ?: name];
        BOOL absent = [facts.absent containsObject:replacement ?: name];
        if (facts.failure || (!version && !absent)) {
            _issues[name] = @"unknown or outside the active inventory";
        } else if (!Source(db, name)) {
            _issues[name] = @"unverified, review manually";
        } else if (!migrate) {
            _issues[name] = @"retired, requires generator switch";
        } else if (replacement && version && !_install[replacement] &&
                   !Installed(db, replacement, version)) {
            _issues[name] = [@"replacement unavailable, check " stringByAppendingString:replacement];
        } else {
            [_remove addObject:name];
        }
    }
    if (!_remove.count) return;
    NSDictionary *blocked = [db blockersFor:_remove installing:_install];
    for (NSString *name in blocked) {
        [_remove removeObject:name];
        _issues[name] = [@"required by " stringByAppendingString:
                         [Sorted(blocked[name]) componentsJoinedByString:@", "]];
    }
}

- (instancetype)initWithTarget:(Target *)target database:(Database *)db facts:(Facts *)facts
                  firmwareOnly:(BOOL)firmwareOnly migrate:(BOOL)migrate {
    if (!(self = [super init])) return nil;
    _install = [NSMutableDictionary dictionary];
    _remove = [NSMutableSet set];
    _issues = [NSMutableDictionary dictionary];
    [self selectPackages:db facts:facts migrate:migrate];
    if (!firmwareOnly) [self selectRemovals:db facts:facts migrate:migrate];

    NSMutableString *text = [NSMutableString stringWithFormat:
        @"remorix-firmware/v1 %@ %@\n%@snapshot=%@\n",
        firmwareOnly ? @"firmware-only" : @"full", migrate ? @"switch" : @"refresh",
        target.state, db.fingerprint];
    if (facts.failure) [text appendFormat:@"Incomplete discovery: %@\n", facts.failure];
    if (facts.unknown.count)
        [text appendFormat:@"Unknown answers (retained): %lu\n", (unsigned long)facts.unknown.count];
    if (db.hasMarker && _install[@"firmware"])
        [text appendString:@"dpkg may discard Zebra's info/firmware.ver during replacement.\n"];
    NSMutableSet *names = [NSMutableSet setWithArray:facts.versions.allKeys];
    [names addObjectsFromArray:_issues.allKeys];
    [names unionSet:_remove];
    for (NSString *name in Sorted(names.allObjects)) {
        Record row = db.packages[name].firstObject;
        NSString *old = Describe(db, name);
        NSString *action = @"current";
        if (_issues[name]) action = @"retain";
        else if ([_remove containsObject:name])
            action = [row[@"Essential"] isEqual:@"yes"] ? @"remove-essential" : @"remove";
        else if (_install[name])
            action = !row ? @"create" : [Source(db, name) isEqual:@"Remorix"] ? @"update" : @"take over";
        [text appendFormat:@"%-16s %@  %@", action.UTF8String, name, old];
        if (_install[name]) {
            Record proposed = _install[name];
            [text appendFormat:@" -> %@ all Essential=%@ Remorix Section=%@", facts.versions[name],
             proposed[@"Essential"] ?: @"no", proposed[@"Section"]];
            if (proposed[@"Name"]) [text appendFormat:@" Name=%@", proposed[@"Name"]];
            if (row && CompareVersions(row[@"Version"], facts.versions[name]) > 0)
                [text appendString:@" (downgrade)"];
        }
        if (facts.renames[name])
            [text appendFormat:@" (retired name for %@)", facts.renames[name]];
        if (_issues[name]) {
            if (facts.versions[name]) [text appendFormat:@" (detected %@)", facts.versions[name]];
            [text appendFormat:@" [%@]", _issues[name]];
        }
        [text appendString:@"\n"];
    }
    [text appendFormat:@"Install %lu, remove %lu, review %lu\n",
        (unsigned long)_install.count, (unsigned long)_remove.count,
        (unsigned long)(_issues.count + (facts.failure != nil))];
    _review = text;
    return self;
}
@end

static BOOL VerifyInstall(Database *db, NSDictionary<NSString *, Record> *packages) {
    NSUInteger count = 0;
    for (NSString *name in Sorted(packages.allKeys)) {
        if (Installed(db, name, packages[name][@"Version"])) count++;
        else fprintf(stderr, "Not verified: %s (%s)\n", name.UTF8String, Describe(db, name).UTF8String);
    }
    printf("Verified %lu of %lu installations.\n", (unsigned long)count, (unsigned long)packages.count);
    return count == packages.count;
}

static BOOL Apply(Target *target, Database *before, Facts *facts, Plan *plan, BOOL firmwareOnly) {
    Database *current = before;
    if (plan.install.count) {
        NSMutableArray *packages = [NSMutableArray arrayWithCapacity:plan.install.count];
        for (NSString *name in Sorted(plan.install.allKeys))
            [packages addObject:plan.install[name]];
        BOOL ok = [target install:packages];
        current = [[Database alloc] initWithTarget:target facts:facts firmwareOnly:firmwareOnly];
        if (!VerifyInstall(current, plan.install) || !ok) return NO;
    }

    NSMutableSet *remaining = plan.remove.mutableCopy;
    for (int essential = 0; essential <= 1 && remaining.count; essential++) {
        NSMutableArray *batch = [NSMutableArray array];
        for (NSString *name in Sorted(remaining.allObjects)) {
            Record original = before.packages[name].firstObject;
            if (![original isEqual:current.packages[name].firstObject] || !Source(current, name))
                Fail(@"Removal candidate %@ changed, review a fresh preview", name);
            NSString *newName = facts.renames[name];
            if (newName && facts.versions[newName] && !Installed(current, newName, facts.versions[newName]))
                Fail(@"Replacement %@ is not installed", newName);
            if ([original[@"Essential"] isEqual:@"yes"] == essential) [batch addObject:name];
        }
        if (!batch.count) continue;
        NSDictionary *blocked = [current blockersFor:remaining installing:@{}];
        if (blocked.count) Fail(@"Dependencies changed for %@", Sorted(blocked.allKeys));
        BOOL ok = [target remove:batch essential:essential];
        current = [[Database alloc] initWithTarget:target facts:facts firmwareOnly:NO];
        for (NSString *name in batch) {
            if (current.packages[name] || [current hasFiles:name]) {
                fprintf(stderr, "Removal incomplete: %s (%s)\n", name.UTF8String,
                        Describe(current, name).UTF8String);
                ok = NO;
            } else {
                printf("Verified removal of %s.\n", name.UTF8String);
                [remaining removeObject:name];
            }
        }
        if (!ok) return NO;
    }
    return YES;
}

int Run(Target *target, BOOL firmwareOnly, BOOL migrate, NSString *approval) {
    Facts *facts = Discover(target.arch, firmwareOnly);
    Database *db = [[Database alloc] initWithTarget:target facts:facts firmwareOnly:firmwareOnly];
    if (approval || target.cydia) {
        NSArray *providers = [db providerRecords:@"firmware-generator"];
        for (Record row in [providers arrayByAddingObjectsFromArray:db.packages[@"firmware-generator"] ?: @[]]) {
            NSString *status = row[@"Status"];
            if ([status hasSuffix:@" config-files"] || [status hasSuffix:@" not-installed"]) continue;
            if (![row[@"Package"] isEqual:@"remorix-firmware"])
                Fail(@"Another firmware generator is installed: %@", row[@"Package"]);
        }
        NSString *state = db.packages[@"remorix-firmware"].firstObject[@"Status"];
        [target checkGeneratorLinks:state && ![state hasSuffix:@" config-files"] &&
                                    ![state hasSuffix:@" not-installed"]];
    }
    Plan *plan = [[Plan alloc] initWithTarget:target database:db facts:facts
                                firmwareOnly:firmwareOnly migrate:migrate];
    NSMutableString *input = [NSMutableString stringWithFormat:@"%@absent=%@\nunknown=%@\n",
        plan.review, Sorted(facts.absent.allObjects), Sorted(facts.unknown.allObjects)];
    for (NSString *name in Sorted(facts.versions.allKeys))
        [input appendFormat:@"%@=%@\n", name, facts.versions[name]];
    NSString *preview = nil;
    if (target.cydia) {
        preview = CydiaPreview(target, db, facts, plan.install, plan.issues);
        [input appendString:preview];
    }
    NSString *token = Digest([input dataUsingEncoding:NSUTF8StringEncoding]);
    if (approval && ![approval isEqual:token]) {
        if (target.cydia) {
            fputs("The firmware plan changed. Refresh the preview.\n", stderr);
            return EX_TEMPFAIL;
        }
        Fail(@"Device facts, package state or options changed. Review a new preview.");
    }
    if (target.cydia && !approval)
        printf("%sreview\t%s\n", preview.UTF8String, token.UTF8String);
    else {
        fputs(plan.review.UTF8String, stdout);
        if (!approval) printf("Review token: %s\n", token.UTF8String);
    }
    if (fflush(stdout) || ferror(stdout)) Fail(@"Cannot write the plan");
    if (approval && !Apply(target, db, facts, plan, firmwareOnly)) {
        fprintf(stderr, "Transaction incomplete. Review current state before retrying.\n");
        return 1;
    }
    // Cydia shows preserved rows separately and rejects nonzero previews.
    if (target.cydia) return 0;
    return plan.issues.count || facts.failure ? 2 : 0;
}
