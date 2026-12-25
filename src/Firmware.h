#import <Foundation/Foundation.h>

typedef NSDictionary<NSString *, NSString *> *Record;

void Fail(NSString *format, ...) NS_FORMAT_FUNCTION(1,2) __attribute__((noreturn));
BOOL Matches(NSString *value, NSString *pattern);
NSString *Digest(NSData *data);

@interface Facts : NSObject
@property(nonatomic, readonly) NSMutableDictionary<NSString *, NSString *> *versions;
@property(nonatomic, readonly) NSMutableSet<NSString *> *absent;
@property(nonatomic, readonly) NSMutableSet<NSString *> *unknown;
@property(nonatomic, readonly) NSMutableDictionary<NSString *, NSString *> *renames;
@property(nonatomic, copy) NSString *modelFamily;
@property(nonatomic, copy) NSString *failure;
@end

Facts *Discover(NSString *architecture, BOOL firmwareOnly);
NSString *GestaltKeyForPackage(NSString *name);
extern NSString *const CapabilitySection;
Record Package(NSString *name, Facts *facts);
NSString *TemplateSource(Record record, NSString *arch, NSString *modelFamily);
BOOL CapabilityName(NSString *name);
NSData *Archive(Record fields);

@interface Target : NSObject
@property(nonatomic, readonly) NSString *root;
@property(nonatomic, readonly) NSString *admin;
@property(nonatomic, readonly) NSString *arch;
@property(nonatomic, readonly) NSString *state;
@property(nonatomic, readonly) BOOL cydia;
- (instancetype)initWithRoot:(NSString *)root admin:(NSString *)admin applying:(BOOL)applying
                       cydia:(BOOL)cydia;
- (NSData *)snapshot;
- (void)checkGeneratorLinks:(BOOL)installed;
- (BOOL)install:(NSArray<Record> *)packages;
- (BOOL)remove:(NSArray<NSString *> *)names essential:(BOOL)essential;
@end

@interface Database : NSObject
@property(nonatomic, readonly) NSDictionary<NSString *, NSArray<Record> *> *packages;
@property(nonatomic, readonly) NSString *fingerprint;
- (instancetype)initWithTarget:(Target *)target facts:(Facts *)facts firmwareOnly:(BOOL)firmwareOnly;
- (NSArray<NSString *> *)providers:(NSString *)name;
- (NSArray<Record> *)providerRecords:(NSString *)name;
- (NSString *)source:(Record)record;
- (BOOL)hasFiles:(NSString *)name;
- (BOOL)hasMarker;
- (NSDictionary<NSString *, NSArray<NSString *> *> *)blockersFor:(NSSet<NSString *> *)remove
                                                     installing:(NSDictionary<NSString *, Record> *)install;
@end

int CompareVersions(NSString *left, NSString *right);
NSString *CydiaPreview(Target *target, Database *db, Facts *facts,
                       NSDictionary *install, NSDictionary *issues);
int Run(Target *target, BOOL firmwareOnly, BOOL migrate, NSString *approval);
