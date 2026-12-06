#import <Foundation/Foundation.h>
#include <sys/stat.h>

static NSArray<NSString *> *YTVFindYouTubeApps(void) {
    NSMutableArray<NSString *> *found = [NSMutableArray array];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *roots = @[
        @"/private/var/containers/Bundle/Application",
        @"/var/mobile/Containers/Bundle/Application"
    ];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (NSString *root in roots) {
        NSArray<NSString *> *uuids = [fm contentsOfDirectoryAtPath:root error:nil];
        for (NSString *u in uuids) {
            NSString *appPath = [[root stringByAppendingPathComponent:u] stringByAppendingPathComponent:@"YouTube.app"];
            NSString *realPath = [appPath stringByResolvingSymlinksInPath] ?: appPath;
            if ([seen containsObject:realPath]) continue;
            NSString *infoPath = [appPath stringByAppendingPathComponent:@"Info.plist"];
            NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:infoPath];
            if ([info isKindOfClass:[NSDictionary class]] &&
                [info[@"CFBundleIdentifier"] isEqualToString:@"com.google.ios.youtube"]) {
                [seen addObject:realPath];
                [found addObject:appPath];
            }
        }
    }
    return found;
}

static BOOL YTVWriteBinaryPlist(NSDictionary *dict, NSString *path) {
    NSError *err = nil;
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:dict
                                                              format:NSPropertyListBinaryFormat_v1_0
                                                             options:0
                                                               error:&err];
    if (!data || err) return NO;
    return [data writeToFile:path atomically:YES];
}

static void YTVEnsureBackup(NSString *origPath, NSString *backupPath) {
    NSFileManager *fm = [NSFileManager defaultManager];
    if ([fm fileExistsAtPath:origPath] && ![fm fileExistsAtPath:backupPath]) {
        [fm copyItemAtPath:origPath toPath:backupPath error:nil];
    }
}
