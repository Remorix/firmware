#import "Firmware.h"

// One regular POSIX ustar member. The checksum field counts as eight spaces.
static NSData *ControlTar(NSData *control) {
    unsigned char header[512] = {0};
    memcpy(header, "./control", 9);
    memcpy(header + 100, "0000644\0000000000\0000000000", 24);
    snprintf((char *)header + 124, 12, "%011lo", (unsigned long)control.length);
    memcpy(header + 136, "00000000000", 11);
    memset(header + 148, ' ', 8);
    header[156] = '0';
    memcpy(header + 257, "ustar\0" "00", 8);
    memcpy(header + 265, "root", 4);
    memcpy(header + 297, "root", 4);
    memcpy(header + 329, "0000000\0000000000", 16);
    unsigned sum = 0;
    for (size_t i = 0; i < sizeof(header); i++)
        sum += header[i];
    snprintf((char *)header + 148, 7, "%06o", sum);

    NSMutableData *tar = [NSMutableData dataWithBytes:header length:sizeof(header)];
    [tar appendData:control];
    [tar setLength:((tar.length + 511) & ~(NSUInteger)511) + 1024];
    return tar;
}

static void AppendMember(NSMutableData *deb, const char *name, NSData *content) {
    char header[61];
    int length = snprintf(header, sizeof(header), "%-16s%-12u%-6u%-6u%-8o%-10lu%s",
                          name, 0, 0, 0, 0100644, (unsigned long)content.length, "\140\n");
    if (length != 60)
        Fail(@"Invalid archive member size for %s", name);
    [deb appendBytes:header length:60];
    [deb appendData:content];
    if (content.length % 2)
        [deb appendBytes:"\n" length:1];
}

NSData *Archive(Record fields) {
    NSMutableString *control = [NSMutableString string];
    for (NSString *key in [fields.allKeys sortedArrayUsingSelector:@selector(compare:)])
        [control appendFormat:@"%@: %@\n", key, fields[key]];

    NSMutableData *deb = [NSMutableData dataWithBytes:"!<arch>\n" length:8];
    AppendMember(deb, "debian-binary", [@"2.0\n" dataUsingEncoding:NSASCIIStringEncoding]);
    AppendMember(deb, "control.tar", ControlTar([control dataUsingEncoding:NSUTF8StringEncoding]));
    // An empty tar consists solely of the two end-of-archive records.
    AppendMember(deb, "data.tar", [NSMutableData dataWithLength:1024]);
    return deb;
}
