#import "Firmware.h"

// CapabilityPreview v1 has three actions. Only export ordinary refresh plans.
static void Line(NSMutableString *output, NSArray<NSString *> *fields) {
    BOOL first = YES;
    for (NSString *field in fields) {
        if (!first) [output appendString:@"\t"];
        first = NO;
        NSString *value = [field stringByReplacingOccurrencesOfString:@"%" withString:@"%25"];
        value = [value stringByReplacingOccurrencesOfString:@"\t" withString:@"%09"];
        value = [value stringByReplacingOccurrencesOfString:@"\r" withString:@"%0D"];
        [output appendString:[value stringByReplacingOccurrencesOfString:@"\n" withString:@"%0A"]];
    }
    [output appendString:@"\n"];
}

NSString *CydiaPreview(Target *target, Database *db, Facts *facts,
                       NSDictionary *install, NSDictionary *issues) {
    if (facts.failure) Fail(@"Cannot complete Cydia discovery: %@", facts.failure);
    NSMutableString *text = [NSMutableString stringWithString:@"cydia-firmware-preview\t1\n"];
    Line(text, @[@"environment", target.arch, @BOOTSTRAP_PREFIX, target.admin, target.root]);
    for (NSString *tool in @[@"dpkg", @"dpkg-query", @"dpkg-deb"])
        Line(text, @[@"tool", tool, [@DPKG_BINDIR stringByAppendingPathComponent:tool]]);
    [text appendString:@"collector\tmobilegestalt\tcomplete\ncollector\tgssc\tunavailable\n"];

    NSMutableSet *names = [NSMutableSet setWithArray:facts.versions.allKeys];
    [names addObjectsFromArray:issues.allKeys];
    for (NSString *name in [names.allObjects sortedArrayUsingSelector:@selector(compare:)]) {
        NSArray *rows = db.packages[name] ?: @[];
        NSArray *offers = [db providerRecords:name];
        NSArray *providers = [rows arrayByAddingObjectsFromArray:offers];
        NSString *version = facts.versions[name];
        NSString *action = @"preserve", *reason = @"retained-provider";
        if (install[name]) {
            action = rows.count ? @"update" : @"create";
            reason = rows.count ? @"owned-update" : @"missing";
        } else if (!issues[name]) reason = @"current";
        else if (offers.count) reason = @"virtual-provider";
        else if (rows.count > 1) reason = @"multiple-providers";
        else if (rows.count && version) {
            Record row = rows.firstObject;
            if (![row[@"Status"] isEqual:@"install ok installed"]) reason = @"package-state";
            else if (![row[@"Architecture"] isEqual:@"all"] &&
                     ![row[@"Architecture"] isEqual:target.arch]) reason = @"foreign-architecture";
            else if (![[db source:row] isEqual:@"Remorix"]) reason = @"external-provider";
            else if (CompareVersions(row[@"Version"], version) > 0) reason = @"newer-provider";
        }
        for (Record row in providers.count ? providers : @[@{}]) {
            Line(text, @[@"candidate", name, version ?: row[@"Version"] ?: @"", action, reason,
                         row[@"Architecture"] ?: @"", row[@"Status"] ?: @"", row[@"Version"] ?: @"",
                         row[@"X-Remorix-Firmware-Owner"] ?: row[@"X-Cydia-Firmware-Owner"] ?: @"",
                         row[@"Package"] ?: @""]);
        }
    }
    return text;
}
