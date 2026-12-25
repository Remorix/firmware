#import "Firmware.h"
#include <sys/stat.h>

BOOL CapabilityName(NSString *name) {
    return [name isEqual:@"firmware"] || [name hasPrefix:@"gsc."] || [name hasPrefix:@"cy+"];
}

static void Index(NSMutableDictionary *table, NSString *key, id item) {
    if (!table[key]) table[key] = [NSMutableArray array];
    [table[key] addObject:item];
}

static const char *LineEnd(const char *start, const char *end) {
    const char *newline = memchr(start, '\n', end - start);
    return newline ?: end;
}

static NSString *FieldString(const char *start, const char *end) {
    NSString *text = CFBridgingRelease(CFStringCreateWithBytes(NULL, (const UInt8 *)start,
        end - start, kCFStringEncodingUTF8, false));
    if (!text) Fail(@"Invalid UTF-8 in --status");
    return text;
}

// Only the first line is trimmed. Keep every continuation byte, including
// indentation and anything that looks like a separate control field.
static Record ParseRecord(const char **cursor, const char *end) {
    NSMutableDictionary *fields = [NSMutableDictionary dictionary];
    const char *p = *cursor;
    while (p != end && *p != '\n') {
        const char *first = LineEnd(p, end);
        const char *colon = memchr(p, ':', first - p);
        if (!colon || colon == p || *p == ' ' || *p == '\t')
            Fail(@"Invalid field in dpkg-query output");
        NSString *key = FieldString(p, colon);
        if (fields[key]) Fail(@"Repeated field %@ in dpkg-query output", key);

        const char *last = first;
        while (end - last > 1 && (last[1] == ' ' || last[1] == '\t'))
            last = LineEnd(last + 1, end);
        const char *start = colon + 1;
        if (start != first && *start == ' ') start++; // Skip dpkg-query's field separator.
        NSString *value = [FieldString(start, first)
                           stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if (last != first) value = [value stringByAppendingString:FieldString(first, last)];
        fields[key] = value;
        p = last == end ? end : last + 1;
    }
    *cursor = p;
    if (!fields[@"Package"] || !fields[@"Status"]) Fail(@"Incomplete dpkg-query record");
    return fields;
}

// Ownership checks must see every field of a capability. Other packages
// participate only in dependency resolution and provider reporting.
static Record IndexedFields(Record row) {
    if (CapabilityName(row[@"Package"])) return row;
    static NSString *const keys[] = {
        @"Package", @"Status", @"Architecture", @"Version", @"Multi-Arch",
        @"Pre-Depends", @"Depends", @"X-Remorix-Firmware-Owner", @"X-Cydia-Firmware-Owner"
    };
    NSMutableDictionary *fields = [NSMutableDictionary dictionary];
    for (size_t i = 0; i < sizeof(keys) / sizeof(*keys); i++) {
        NSString *value = row[keys[i]];
        if (value) fields[keys[i]] = value;
    }
    return fields;
}

@interface Relation : NSObject
@property(nonatomic, copy) NSString *name, *arch, *op, *version;
@property(nonatomic, strong) Record provider;
@end

@implementation Relation
@end

static Relation *ParseRelation(NSString *text) {
    static NSRegularExpression *pattern;
    if (!pattern) pattern = [NSRegularExpression regularExpressionWithPattern:
        @"\\A\\s*([a-zA-Z0-9][a-zA-Z0-9+._-]*)(?::([a-zA-Z0-9-]+))?\\s*"
        "(?:\\((<<|<=|=|>=|>>)\\s*([^\\s()]+)\\))?\\s*\\z" options:0 error:NULL];
    NSTextCheckingResult *match = [pattern firstMatchInString:text options:0
                                                       range:NSMakeRange(0, text.length)];
    if (!match) Fail(@"Cannot interpret package relationship '%@'", text);
    Relation *item = [Relation new];
    item.name = [text substringWithRange:[match rangeAtIndex:1]].lowercaseString;
    if ([match rangeAtIndex:2].location != NSNotFound)
        item.arch = [text substringWithRange:[match rangeAtIndex:2]];
    if ([match rangeAtIndex:3].location != NSNotFound) {
        item.op = [text substringWithRange:[match rangeAtIndex:3]];
        item.version = [text substringWithRange:[match rangeAtIndex:4]];
    }
    return item;
}

static BOOL Satisfies(Relation *need, NSString *consumerArch, Record package,
                      NSString *providedArch, NSString *version, NSString *native) {
    NSString *arch = providedArch ?: package[@"Architecture"];
    if (!arch.length) return NO;
    if ([arch isEqual:@"all"] || [arch isEqual:@"native"]) arch = native;
    NSString *wanted = need.arch ?: consumerArch;
    if ([wanted isEqual:@"all"] || [wanted isEqual:@"native"]) wanted = native;
    if ([wanted isEqual:@"any"]) {
        if (![package[@"Multi-Arch"] isEqual:@"allowed"]) return NO;
    } else if (![arch isEqual:wanted] &&
               (need.arch || ![package[@"Multi-Arch"] isEqual:@"foreign"])) return NO;
    if (!need.op) return YES;
    if (!version) return NO; // An unversioned Provides has no package version.
    int order = CompareVersions(version, need.version);
    if ([need.op isEqual:@"="]) return order == 0;
    if ([need.op isEqual:@">="]) return order >= 0;
    if ([need.op isEqual:@"<="]) return order <= 0;
    if ([need.op isEqual:@">>"]) return order > 0;
    return order < 0;
}

// Only the historical root entry, zero-length lists/checksums and Zebra's
// version marker have recognized contents. Never follow a control symlink.
static NSString *Evidence(NSString *path) {
    struct stat st;
    if (lstat(path.fileSystemRepresentation, &st) != 0)
        Fail(@"Cannot inspect %@ (%s)", path, strerror(errno));
    if (!S_ISREG(st.st_mode) || st.st_nlink != 1 || st.st_size > 3) return @"other";
    NSData *bytes = [NSData dataWithContentsOfFile:path];
    if (!bytes) Fail(@"Cannot read %@", path);
    if (!bytes.length) return @"empty";
    if (bytes.length == 3 && !memcmp(bytes.bytes, "/.\n", 3)) return @"root";
    if (bytes.length == 2 && !memcmp(bytes.bytes, "7\n", 2)) return @"v7";
    return @"other";
}

@implementation Database {
    NSString *_arch;
    NSString *_modelFamily;
    NSMutableDictionary<NSString *, NSArray<Relation *> *> *_offers;
    NSMutableDictionary<NSString *, NSMutableDictionary *> *_info;
}

- (instancetype)initWithTarget:(Target *)target facts:(Facts *)facts firmwareOnly:(BOOL)firmwareOnly {
    if (!(self = [super init])) return nil;
    _arch = target.arch;
    _modelFamily = facts.modelFamily;
    NSData *snapshot = target.snapshot;
    const char *cursor = snapshot.bytes;
    const char *end = snapshot.length ? cursor + snapshot.length : cursor;
    NSMutableDictionary *packages = [NSMutableDictionary dictionary];
    _offers = [NSMutableDictionary dictionary];
    while (cursor != end) @autoreleasepool {
        while (cursor != end && *cursor == '\n') cursor++;
        if (cursor == end) break;
        Record record = ParseRecord(&cursor, end);
        Record row = IndexedFields(record);
        Index(packages, row[@"Package"], row);
        for (NSString *part in [record[@"Provides"] componentsSeparatedByString:@","]) {
            Relation *offer = ParseRelation(part);
            if (offer.op && ![offer.op isEqual:@"="]) Fail(@"Invalid Provides '%@'", part);
            offer.provider = row;
            Index(_offers, offer.name, offer);
        }
    }
    _packages = packages;

    // dpkg's control-list takes a single package. Index info/ once, matching
    // the final dot as dpkg does, and reject arch-qualified leftovers too.
    _info = [NSMutableDictionary dictionary];
    NSString *dir = [target.admin stringByAppendingPathComponent:@"info"];
    NSError *error;
    NSArray *files = [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:&error];
    if (!files) Fail(@"Cannot list %@ (%@)", dir, error.localizedDescription);
    if ([files containsObject:@"format-new"]) Fail(@"Unfinished dpkg info directory transition");
    NSString *format = @"legacy";
    if ([files containsObject:@"format"]) {
        NSString *path = [dir stringByAppendingPathComponent:@"format"];
        struct stat st;
        if (lstat(path.fileSystemRepresentation, &st) || !S_ISREG(st.st_mode))
            Fail(@"Cannot verify %@", path);
        format = [NSString stringWithContentsOfFile:path encoding:NSASCIIStringEncoding error:NULL];
        if (!Matches(format, @"[01]\\n?")) Fail(@"Unsupported dpkg info directory format");
    }
    NSMutableString *evidence = [NSMutableString stringWithString:Digest(snapshot)];
    [evidence appendFormat:@"\nformat=%@", format];
    for (NSString *file in [files sortedArrayUsingSelector:@selector(compare:)]) @autoreleasepool {
        NSRange dot = [file rangeOfString:@"." options:NSBackwardsSearch];
        if (dot.location == NSNotFound) continue;
        NSString *stem = [file substringToIndex:dot.location];
        NSString *name = [[stem componentsSeparatedByString:@":"] firstObject].lowercaseString;
        if (firmwareOnly ? ![name isEqual:@"firmware"] : !CapabilityName(name)) continue;
        NSString *suffix = [file substringFromIndex:NSMaxRange(dot)];
        NSString *kind = Evidence([dir stringByAppendingPathComponent:file]);
        if (!_info[name]) _info[name] = [NSMutableDictionary dictionary];
        if (![stem isEqual:name] || ![suffix isEqual:suffix.lowercaseString])
            kind = @"other";
        _info[name][file] = kind;
        [evidence appendFormat:@"\n%lu:%@=%@", (unsigned long)file.length, file, kind];
    }
    _fingerprint = Digest([evidence dataUsingEncoding:NSUTF8StringEncoding]);
    return self;
}

- (BOOL)hasFiles:(NSString *)name {
    return _info[name].count != 0;
}

- (BOOL)hasMarker {
    return [_info[@"firmware"][@"firmware.ver"] isEqual:@"v7"];
}

- (NSString *)source:(Record)record {
    NSString *source = TemplateSource(record, _arch, _modelFamily);
    if (!source) return nil;
    NSString *name = record[@"Package"];
    NSDictionary *files = _info[name];
    NSString *list = [name stringByAppendingString:@".list"];
    NSString *sums = [name stringByAppendingString:@".md5sums"];
    BOOL own = [source isEqual:@"Remorix"];
    if (![files[list] isEqual:own ? @"empty" : @"root"]) return nil;
    for (NSString *file in files) {
        if ([file isEqual:list]) continue;
        if ([file isEqual:sums] && [files[file] isEqual:@"empty"]) continue;
        if ([file isEqual:@"firmware.ver"] && self.hasMarker) continue;
        return nil;
    }
    return source;
}

- (NSArray<NSString *> *)providers:(NSString *)name {
    NSMutableArray *result = [NSMutableArray array];
    for (Relation *offer in _offers[name]) {
        Record p = offer.provider;
        [result addObject:[NSString stringWithFormat:@"%@:%@ (%@) provides %@:%@ %@",
            p[@"Package"], p[@"Architecture"], p[@"Status"], name,
            offer.arch ?: p[@"Architecture"], offer.version ?: @"unversioned"]];
    }
    return result;
}

- (NSArray<Record> *)providerRecords:(NSString *)name {
    NSMutableArray *result = [NSMutableArray array];
    for (Relation *offer in _offers[name]) [result addObject:offer.provider];
    return result;
}

// First check all version changes against existing alternatives. Then check
// removals together against the projected, fully installed replacements.
// Never count another removal candidate as the surviving alternative.
- (NSDictionary *)blockersFor:(NSSet *)remove installing:(NSDictionary<NSString *, Record> *)install {
    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    if (!remove.count) {
        BOOL versionChange = NO;
        for (NSString *name in install) {
            Record current = _packages[name].firstObject;
            if (current && CompareVersions(current[@"Version"], install[name][@"Version"])) {
                versionChange = YES;
                break;
            }
        }
        if (!versionChange) return result;
    }
    for (NSArray *rows in _packages.allValues) {
        for (Record consumer in rows) @autoreleasepool {
            NSString *status = consumer[@"Status"];
            if ([status hasSuffix:@" not-installed"] || [status hasSuffix:@" config-files"]) continue;
            for (NSString *field in @[@"Pre-Depends", @"Depends"]) {
                for (NSString *clause in [consumer[field] componentsSeparatedByString:@","]) {
                    NSMutableSet *lost = [NSMutableSet set];
                    BOOL covered = NO;
                    for (NSString *term in [clause componentsSeparatedByString:@"|"]) {
                        Relation *need = ParseRelation(term);
                        NSString *arch = consumer[@"Architecture"];
                        for (Record row in _packages[need.name]) {
                            if (![row[@"Status"] hasSuffix:@" ok installed"]) continue;
                            if (!Satisfies(need, arch, row, nil, row[@"Version"], _arch)) continue;
                            if ([remove containsObject:need.name] || install[need.name])
                                [lost addObject:need.name];
                            else covered = YES;
                        }
                        Record proposed = install[need.name];
                        if (proposed && (remove.count || [lost containsObject:need.name]) &&
                            Satisfies(need, arch, proposed, nil, proposed[@"Version"], _arch))
                            covered = YES;
                        for (Relation *offer in _offers[need.name]) {
                            Record p = offer.provider;
                            if ([p[@"Status"] hasSuffix:@" ok installed"] &&
                                Satisfies(need, arch, p, offer.arch, offer.version, _arch))
                                covered = YES;
                        }
                        if (covered) break;
                    }
                    if (covered) continue;
                    for (NSString *name in lost) {
                        if (remove.count && ![remove containsObject:name]) continue;
                        Index(result, name, [NSString stringWithFormat:@"%@:%@ %@ %@",
                            consumer[@"Package"], consumer[@"Architecture"], field, clause]);
                    }
                }
            }
        }
    }
    return result;
}
@end
