#import "YTBundles.h"
#include <unistd.h>

static void YTVICopyWithBackup(NSString *src, NSString *dst, BOOL restoreMode) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *bak = [dst stringByAppendingString:@".ytvi_bak"];
    if (restoreMode) {
        if ([fm fileExistsAtPath:bak]) {
            [fm removeItemAtPath:dst error:nil];
            [fm moveItemAtPath:bak toPath:dst error:nil];
        }
        return;
    }
    if (![fm fileExistsAtPath:src]) return;
    [fm createDirectoryAtPath:[dst stringByDeletingLastPathComponent] withIntermediateDirectories:YES attributes:nil error:nil];
    YTVEnsureBackup(dst, bak);
    [fm removeItemAtPath:dst error:nil];
    if ([fm copyItemAtPath:src toPath:dst error:nil]) {
        chmod([dst fileSystemRepresentation], 0644);
    }
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        NSString *action = (argc > 1) ? [NSString stringWithUTF8String:argv[1]] : @"install";
        BOOL restore = [action isEqualToString:@"remove"];
        NSString *resRoot = @"/Library/Application Support/YouTubeVI";
        NSString *viSrcDir = [resRoot stringByAppendingPathComponent:@"vi.lproj"];
        NSFileManager *fm = [NSFileManager defaultManager];

        NSArray<NSString *> *apps = YTVFindYouTubeApps();
        NSArray<NSString *> *stringsFiles = [fm contentsOfDirectoryAtPath:viSrcDir error:nil];
        for (NSString *app in apps) {
            NSString *viDstDir = [app stringByAppendingPathComponent:@"vi.lproj"];
            for (NSString *name in stringsFiles) {
                if (![name hasSuffix:@".strings"]) continue;
                YTVICopyWithBackup([viSrcDir stringByAppendingPathComponent:name],
                                   [viDstDir stringByAppendingPathComponent:name],
                                   restore);
            }
            printf("YouTubeVI: %s %lu localization files in %s\n",
                   restore ? "Restored" : "Installed",
                   (unsigned long)[stringsFiles count],
                   [app fileSystemRepresentation]);
        }

        // TubeReplacer in-app localization
        NSString *trLocaleDir = @"/Library/Application Support/TubeReplacer/locale";
        if ([fm fileExistsAtPath:trLocaleDir]) {
            NSString *vnStrings = [resRoot stringByAppendingPathComponent:@"tr_vn.strings"];
            YTVICopyWithBackup(vnStrings, [trLocaleDir stringByAppendingPathComponent:@"en.strings"], restore);
            YTVICopyWithBackup(vnStrings, [trLocaleDir stringByAppendingPathComponent:@"vn.strings"], restore);
        }

        // TubeReplacerPrefs Settings bundle localization
        NSString *prefsBundle = @"/Library/PreferenceBundles/TubeReplacerPrefs.bundle";
        if ([fm fileExistsAtPath:prefsBundle]) {
            for (NSString *lproj in @[@"vi.lproj", @"vn.lproj"]) {
                NSString *dstDir = [prefsBundle stringByAppendingPathComponent:lproj];
                YTVICopyWithBackup([resRoot stringByAppendingPathComponent:@"Root.strings"],
                                   [dstDir stringByAppendingPathComponent:@"Root.strings"],
                                   restore);
                YTVICopyWithBackup([resRoot stringByAppendingPathComponent:@"QualitySelector.strings"],
                                   [dstDir stringByAppendingPathComponent:@"QualitySelector.strings"],
                                   restore);
            }
        }

        // Apply Vietnamese category names in TubeReplacer prefs (preserve custom BrowseIds)
        NSString *trPrefPath = @"/var/mobile/Library/Preferences/dev.preloading.tubereplacer.preferences.plist";
        if (!restore && [fm fileExistsAtPath:trPrefPath]) {
            NSMutableDictionary *trp = [[NSDictionary dictionaryWithContentsOfFile:trPrefPath] mutableCopy];
            if (trp) {
                NSDictionary *defaults = @{
                    @"FilmName": @"Phim & hoạt hình",
                    @"AutosName": @"Phương tiện",
                    @"MusicName": @"Âm nhạc",
                    @"AnimalsName": @"Thú cưng & động vật",
                    @"SportsName": @"Thể thao",
                    @"GamesName": @"Game",
                    @"ComedyName": @"Phim hài",
                    @"PeopleName": @"Blogs",
                    @"NewsName": @"Tin tức",
                    @"EntertainmentName": @"Giải trí",
                    @"HowtoName": @"Hướng dẫn",
                    @"TechName": @"Khoa học & Công nghệ",
                };
                for (NSString *k in defaults) {
                    NSString *cur = trp[k];
                    if (!cur || [cur length] == 0) {
                        trp[k] = defaults[k];
                    }
                }
                YTVWriteBinaryPlist(trp, trPrefPath);
                chown([trPrefPath fileSystemRepresentation], 501, 501);
                chmod([trPrefPath fileSystemRepresentation], 0600);
            }
        }
    }
    return 0;
}
