#import "YTBundles.h"

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        NSString *action = (argc > 1) ? [NSString stringWithUTF8String:argv[1]] : @"install";
        NSString *supportSpeech = @"/Library/Application Support/YTVoiceFix/vi.lproj/GIPSpeech.strings";
        NSFileManager *fm = [NSFileManager defaultManager];
        NSArray<NSString *> *apps = YTVFindYouTubeApps();

        if ([apps count] == 0) {
            printf("YTVoiceFix: YouTube.app not found yet (tweak is active for future installs).\n");
            return 0;
        }

        for (NSString *app in apps) {
            NSString *infoPath = [app stringByAppendingPathComponent:@"Info.plist"];
            NSString *infoOrig = [app stringByAppendingPathComponent:@"Info.plist.ytvf_orig"];
            NSString *viDir = [app stringByAppendingPathComponent:@"vi.lproj"];
            NSString *speechDst = [viDir stringByAppendingPathComponent:@"GIPSpeech.strings"];
            NSString *speechBak = [viDir stringByAppendingPathComponent:@"GIPSpeech.strings.ytvf_orig"];

            if ([action isEqualToString:@"remove"]) {
                if ([fm fileExistsAtPath:speechBak]) {
                    [fm removeItemAtPath:speechDst error:nil];
                    [fm moveItemAtPath:speechBak toPath:speechDst error:nil];
                }
                if ([fm fileExistsAtPath:infoOrig]) {
                    [fm removeItemAtPath:infoPath error:nil];
                    [fm moveItemAtPath:infoOrig toPath:infoPath error:nil];
                }
                continue;
            }

            YTVEnsureBackup(infoPath, infoOrig);
            NSMutableDictionary *info = [[NSDictionary dictionaryWithContentsOfFile:infoPath] mutableCopy];
            if (info) {
                if (!info[@"NSMicrophoneUsageDescription"]) {
                    info[@"NSMicrophoneUsageDescription"] = @"YouTube cần sử dụng micro để tìm kiếm video bằng giọng nói.";
                    YTVWriteBinaryPlist(info, infoPath);
                    chmod([infoPath fileSystemRepresentation], 0644);
                }
            }

            if ([fm fileExistsAtPath:supportSpeech]) {
                [fm createDirectoryAtPath:viDir withIntermediateDirectories:YES attributes:nil error:nil];
                YTVEnsureBackup(speechDst, speechBak);
                [fm removeItemAtPath:speechDst error:nil];
                if ([fm copyItemAtPath:supportSpeech toPath:speechDst error:nil]) {
                    chmod([speechDst fileSystemRepresentation], 0644);
                }
            }
            printf("YTVoiceFix: Patched Info.plist & voice strings at %s\n", [app fileSystemRepresentation]);
        }
    }
    return 0;
}
