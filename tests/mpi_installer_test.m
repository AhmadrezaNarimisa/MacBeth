// Automated checks for the generic MPI package installer (macos/FNVMpiInstaller.m).
#import <Foundation/Foundation.h>
#import "FNVMpiInstaller.h"
#include <stdio.h>
#include <stdlib.h>

static int g_pass = 0, g_fail = 0;

static void check(BOOL cond, const char *desc) {
    if (cond) {
        g_pass++;
        printf("PASS: %s\n", desc);
    } else {
        g_fail++;
        printf("FAIL: %s\n", desc);
    }
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        NSFileManager *fm = NSFileManager.defaultManager;
        NSString *root = [NSTemporaryDirectory() stringByAppendingPathComponent:
                          [NSString stringWithFormat:@"mpi-installer-test-%@", NSUUID.UUID.UUIDString]];
        [fm createDirectoryAtPath:root withIntermediateDirectories:YES attributes:nil error:NULL];

        // 1. detectMpiInDirectory: root, nested 1 level, case-insensitive, none
        NSString *dNone = [root stringByAppendingPathComponent:@"none"];
        [fm createDirectoryAtPath:dNone withIntermediateDirectories:YES attributes:nil error:NULL];
        [@"hello" writeToFile:[dNone stringByAppendingPathComponent:@"readme.txt"]
                   atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        check([FNVMpiInstaller detectMpiInDirectory:dNone] == nil, "detectMpiInDirectory returns nil when no .mpi");

        NSString *dRoot = [root stringByAppendingPathComponent:@"root"];
        [fm createDirectoryAtPath:dRoot withIntermediateDirectories:YES attributes:nil error:NULL];
        NSString *mpiRoot = [dRoot stringByAppendingPathComponent:@"Test.MPI"];
        [@"mpi" writeToFile:mpiRoot atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        check([[FNVMpiInstaller detectMpiInDirectory:dRoot] isEqualToString:mpiRoot],
              "detectMpiInDirectory finds top-level .MPI (case-insensitive)");

        NSString *dNested = [root stringByAppendingPathComponent:@"nested/SubFolder"];
        [fm createDirectoryAtPath:dNested withIntermediateDirectories:YES attributes:nil error:NULL];
        NSString *mpiNested = [dNested stringByAppendingPathComponent:@"Package.mpi"];
        [@"mpi" writeToFile:mpiNested atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        check([[FNVMpiInstaller detectMpiInDirectory:[root stringByAppendingPathComponent:@"nested"]] isEqualToString:mpiNested],
              "detectMpiInDirectory finds .mpi 1 level down");

        // 2. normalizeGameBundlePath:
        NSString *appValid = [root stringByAppendingPathComponent:@"Fallout 3.app"];
        NSString *gdValid = [appValid stringByAppendingPathComponent:@"Contents/Resources/GameData"];
        [fm createDirectoryAtPath:gdValid withIntermediateDirectories:YES attributes:nil error:NULL];
        check([[FNVMpiInstaller normalizeGameBundlePath:appValid] isEqualToString:gdValid],
              "normalizeGameBundlePath resolves .app to Contents/Resources/GameData");

        NSString *appEmpty = [root stringByAppendingPathComponent:@"Empty.app"];
        [fm createDirectoryAtPath:appEmpty withIntermediateDirectories:YES attributes:nil error:NULL];
        check([[FNVMpiInstaller normalizeGameBundlePath:appEmpty] isEqualToString:appEmpty],
              "normalizeGameBundlePath leaves .app unchanged when GameData is absent");

        check([[FNVMpiInstaller normalizeGameBundlePath:dNone] isEqualToString:dNone],
              "normalizeGameBundlePath leaves plain directory unchanged");

        // 3. parseProgressEventLine:
        NSDictionary *ev1 = [FNVMpiInstaller parseProgressEventLine:
                             @"{\"type\":\"progress\",\"current\":2500,\"total\":10000,\"message\":\"Assets\"}\n"];
        check(ev1 != nil && [ev1[@"type"] isEqualToString:@"progress"] && [ev1[@"current"] integerValue] == 2500,
              "parseProgressEventLine parses valid progress JSON");
        check([FNVMpiInstaller parseProgressEventLine:@"Opening MPI package: foo.mpi"] == nil,
              "parseProgressEventLine ignores non-JSON diagnostic lines");
        check([FNVMpiInstaller parseProgressEventLine:@"{broken json"] == nil,
              "parseProgressEventLine returns nil for malformed JSON");

        // 4. officialTtwLoadOrderWithAvailablePlugins:
        NSArray<NSString *> *shuffled = @[
            @"CustomMod.esp",
            @"FalloutNV_lang.esp",
            @"falloutnv_lang.ESP",
            @"YUPTTW.esm",
            @"Zeta.esm",
            @"TaleOfTwoWastelands.esm",
            @"TribalPack.esm",
            @"Fallout3.esm",
            @"FalloutNV.esm",
            @"CaravanPack.esm",
            @"DeadMoney.esm",
            @"HonestHearts.esm",
            @"OldWorldBlues.esm",
            @"LonesomeRoad.esm",
            @"GunRunnersArsenal.esm",
            @"Anchorage.esm",
            @"ThePitt.esm",
            @"BrokenSteel.esm",
            @"PointLookout.esm",
            @"ClassicPack.esm",
            @"MercenaryPack.esm",
        ];
        NSArray<NSString *> *ordered = [FNVMpiInstaller officialTtwLoadOrderWithAvailablePlugins:shuffled];
        NSArray<NSString *> *expected = @[
            @"FalloutNV.esm",
            @"DeadMoney.esm",
            @"HonestHearts.esm",
            @"OldWorldBlues.esm",
            @"LonesomeRoad.esm",
            @"GunRunnersArsenal.esm",
            @"Fallout3.esm",
            @"Anchorage.esm",
            @"ThePitt.esm",
            @"BrokenSteel.esm",
            @"PointLookout.esm",
            @"Zeta.esm",
            @"CaravanPack.esm",
            @"ClassicPack.esm",
            @"MercenaryPack.esm",
            @"TribalPack.esm",
            @"TaleOfTwoWastelands.esm",
            @"YUPTTW.esm",
            @"CustomMod.esp",
        ];
        check([ordered isEqualToArray:expected],
              "officialTtwLoadOrderWithAvailablePlugins produces exact official TTW 3.4 order + trailing extras");

        // 5. ttwFalloutCustomIniContents
        NSString *ini = [FNVMpiInstaller ttwFalloutCustomIniContents];
        check([ini containsString:@"SCharGenQuest=001FFFF8"] &&
              [ini containsString:@"sIntroMovie="] &&
              [ini containsString:@"bLoadFaceGenHeadEGTFiles=1"] &&
              [ini containsString:@"bPreemptivelyUnloadCells=1"] &&
              [ini containsString:@"[BackgroundLoad]"] &&
              [ini containsString:@"bBackgroundLoadLipFiles=1"] &&
              [ini containsString:@"bInvalidateOlderFiles=1"] &&
              [ini containsString:@"bUseArchives=1"],
              "ttwFalloutCustomIniContents includes all required TTW keys");

        // 6. extractOnlyMpiFromArchive: (synthetic zips passed via argv[1], argv[2])
        if (argc >= 3) {
            NSString *plainZip = [NSString stringWithUTF8String:argv[1]];
            NSString *mpiZip = [NSString stringWithUTF8String:argv[2]];

            BOOL matchedPlain = YES;
            NSString *outPlain = [root stringByAppendingPathComponent:@"out_plain"];
            NSString *resPlain = [FNVMpiInstaller extractOnlyMpiFromArchive:plainZip toDir:outPlain
                                                                 outMatched:&matchedPlain outError:NULL];
            check(!matchedPlain && resPlain == nil, "extractOnlyMpiFromArchive returns matched=NO for plain mod zip");

            BOOL matchedMpi = NO;
            NSString *outMpi = [root stringByAppendingPathComponent:@"out_mpi"];
            NSString *mpiErr = nil;
            NSString *resMpi = [FNVMpiInstaller extractOnlyMpiFromArchive:mpiZip toDir:outMpi
                                                               outMatched:&matchedMpi outError:&mpiErr];
            check(matchedMpi && resMpi.length > 0 && [fm fileExistsAtPath:resMpi],
                  "extractOnlyMpiFromArchive matches and extracts .mpi from archive");
            check(![fm fileExistsAtPath:[outMpi stringByAppendingPathComponent:@"TTW Install.exe"]],
                  "extractOnlyMpiFromArchive skips Windows .exe files");
        }

        [fm removeItemAtPath:root error:NULL];
        printf("\nTotal: %d passed, %d failed\n", g_pass, g_fail);
        return g_fail ? 1 : 0;
    }
}
