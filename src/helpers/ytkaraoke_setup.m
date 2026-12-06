#import "YTBundles.h"
#include <unistd.h>

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        NSString *action = (argc > 1) ? [NSString stringWithUTF8String:argv[1]] : @"install";
        BOOL restore = [action isEqualToString:@"remove"];
        NSFileManager *fm = [NSFileManager defaultManager];

        NSString *trPrefPath = @"/var/mobile/Library/Preferences/dev.preloading.tubereplacer.preferences.plist";
        NSString *trPrefBak  = @"/var/mobile/Library/Preferences/dev.preloading.tubereplacer.preferences.plist.ytkaraoke_bak";

        if (restore) {
            if ([fm fileExistsAtPath:trPrefBak]) {
                [fm removeItemAtPath:trPrefPath error:nil];
                [fm moveItemAtPath:trPrefBak toPath:trPrefPath error:nil];
            }
        } else {
            NSMutableDictionary *trp = ([fm fileExistsAtPath:trPrefPath])
                ? [[NSDictionary dictionaryWithContentsOfFile:trPrefPath] mutableCopy]
                : [NSMutableDictionary dictionary];
            if (!trp) trp = [NSMutableDictionary dictionary];
            YTVEnsureBackup(trPrefPath, trPrefBak);

            NSDictionary *preset = @{
                @"TrendingBrowseId": @"VLPLBVRK224cGkWH4UaFlDIjajXFwHMF0ywx",
                @"FilmBrowseId": @"VLPLTEJpkIU5lPgZBasNUgEiPBRvSK3QAMIX",
                @"FilmName": @"Karaoke Song Ca Bolero",
                @"AutosBrowseId": @"VLPLCxGU_RAoeCI_KurjqBUXxU7dTdPOX4Mp",
                @"AutosName": @"Karaoke Bolero Tone Nữ",
                @"MusicBrowseId": @"VLPLatEqDuFTs7I",
                @"MusicName": @"Karaoke Bolero Tone Nam",
                @"AnimalsBrowseId": @"VLPL7Lij3BaP0OfUFy3MmttUFT-WKLFXsMgJ",
                @"AnimalsName": @"Karaoke Bolero Remix",
                @"SportsBrowseId": @"VLPLBmi-8MN9KeJsuRwuOmzNIqV4Nh9K7UbE",
                @"SportsName": @"Karaoke Guitar Bolero",
                @"GamesBrowseId": @"VLPLBEddsd6PrBFhZXsqPQe7fvQi5h3BJ7Wh",
                @"GamesName": @"Karaoke Nhạc Trẻ",
                @"TravelBrowseId": @"",
                @"ComedyBrowseId": @"",
                @"PeopleBrowseId": @"",
                @"NewsBrowseId": @"",
                @"EntertainmentBrowseId": @"",
                @"EducationBrowseId": @"",
                @"HowtoBrowseId": @"",
                @"NonprofitBrowseId": @"",
                @"TechBrowseId": @"",
            };
            [trp addEntriesFromDictionary:preset];
            YTVWriteBinaryPlist(trp, trPrefPath);
            chown([trPrefPath fileSystemRepresentation], 501, 501);
            chmod([trPrefPath fileSystemRepresentation], 0600);
        }

        // Update Localizable.strings guide labels cleanly
        for (NSString *app in YTVFindYouTubeApps()) {
            NSString *locPath = [app stringByAppendingPathComponent:@"vi.lproj/Localizable.strings"];
            NSString *locBak  = [app stringByAppendingPathComponent:@"vi.lproj/Localizable.strings.ytkaraoke_bak"];
            if (restore) {
                if ([fm fileExistsAtPath:locBak]) {
                    [fm removeItemAtPath:locPath error:nil];
                    [fm moveItemAtPath:locBak toPath:locPath error:nil];
                }
                continue;
            }
            if ([fm fileExistsAtPath:locPath]) {
                YTVEnsureBackup(locPath, locBak);
                NSMutableDictionary *loc = [[NSDictionary dictionaryWithContentsOfFile:locPath] mutableCopy];
                if (loc) {
                    loc[@"guide.popular"] = @"Karaoke Bolero";
                    loc[@"guide_section.from_youtube"] = @"KARAOKE & NHẠC VIỆT";
                    loc[@"search.hint"] = @"Tìm bài hát Karaoke...";
                    YTVWriteBinaryPlist(loc, locPath);
                    chmod([locPath fileSystemRepresentation], 0644);
                }
            }
        }
        printf("YTKaraoke: %s Karaoke Bolero preset successfully.\n", restore ? "Restored" : "Applied");
    }
    return 0;
}
