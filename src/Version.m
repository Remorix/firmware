#import "Firmware.h"

// deb-version(7). Numeric runs have no machine-word length limit.
static BOOL Digit(char c) {
    return c >= '0' && c <= '9';
}

static int Weight(char c) {
    if (c == '~') return -1;
    if (!c || Digit(c)) return 0;
    if ((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z')) return c;
    return 256 + c;
}

static int Part(const char *a, const char *b) {
    while (*a || *b) {
        while ((*a && !Digit(*a)) || (*b && !Digit(*b))) {
            int diff = Weight(*a) - Weight(*b);
            if (diff) return diff;
            a++;
            b++;
        }
        while (*a == '0') a++;
        while (*b == '0') b++;
        size_t na = strspn(a, "0123456789");
        size_t nb = strspn(b, "0123456789");
        if (na != nb) return na < nb ? -1 : 1;
        int diff = memcmp(a, b, na);
        if (diff) return diff;
        a += na;
        b += nb;
    }
    return 0;
}

static unsigned long Split(NSString *version, NSString **upstream, NSString **revision) {
    NSRange colon = [version rangeOfString:@":"];
    unsigned long epoch = 0;
    if (colon.location != NSNotFound) {
        epoch = strtoul(version.UTF8String, NULL, 10);
        version = [version substringFromIndex:NSMaxRange(colon)];
    }
    NSRange hyphen = [version rangeOfString:@"-" options:NSBackwardsSearch];
    *upstream = hyphen.location == NSNotFound ? version : [version substringToIndex:hyphen.location];
    *revision = hyphen.location == NSNotFound ? @"0" : [version substringFromIndex:NSMaxRange(hyphen)];
    return epoch;
}

int CompareVersions(NSString *left, NSString *right) {
    NSString *a, *b, *ra, *rb;
    unsigned long ea = Split(left, &a, &ra);
    unsigned long eb = Split(right, &b, &rb);
    if (ea != eb) return ea < eb ? -1 : 1;
    int result = Part(a.UTF8String, b.UTF8String);
    return result ? result : Part(ra.UTF8String, rb.UTF8String);
}
