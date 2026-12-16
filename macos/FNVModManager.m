#import "FNVModManager.h"
#import "FNVFomodInstaller.h"
#import "FNVMpiInstaller.h"
#import "FNVModlistIO.h"
#import "FNVOptions.h"
#import "FNVPluginSorter.h"
#import "FNVNexusClient.h"
#import "FNVReShade.h"
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

#include "shims.h"
#include "fme_macbeth_shim.h"   // in-process FME script-compatibility scanner (FNV FME builds)

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// ---------------------------------------------------------------------------------------------
// Stage 2 of the native mod manager: archive install, modlist persistence, conflict reporting,
// plugin (load order) management and the runtime VFS configuration handed to the game host.
// Stage 1 (host side) is shims_files.c: an ascending-priority read overlay over Data/ plus a
// copy-on-write redirect for writes into the manager's overwrite directory.
// ---------------------------------------------------------------------------------------------

static NSString *const kFNVModRowDragType = @"com.macbeth.modmanager.modrow";
static NSString *const kFNVPluginRowDragType = @"com.macbeth.modmanager.pluginrow";

#pragma mark - Paths & constants

static NSArray<NSString *> *FNVKnownDataDirNames(void) {
    static NSArray<NSString *> *names;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // "fme" is the native extension's folder (Data/FME/Plugins/*.dylib), so an archive whose
        // only content is a native FME plugin still normalises to a Data root and installs.
        names = @[@"textures", @"meshes", @"sound", @"music", @"menus", @"scripts", @"shaders",
                  @"video", @"strings", @"interface", @"lodsettings", @"distantlod", @"facegen",
                  @"config", @"nvse", @"fose", @"obse", @"skse", @"trees", @"grass", @"lsdata",
                  @"seq", @"dialogueviews", @"fme"];
    });
    return names;
}

static NSArray<NSString *> *FNVKnownDataExtensions(void) {
    static NSArray<NSString *> *exts;
    static dispatch_once_t once;
    // "dylib" is FME's native plugin form (Data/FME/Plugins/*.dylib): an archive that ships only
    // those is still a mod with usable Data content, not an empty folder.
    dispatch_once(&once, ^{ exts = @[@"esm", @"esp", @"bsa", @"bsl", @"dylib"]; });
    return exts;
}

static NSArray<NSString *> *FNVArchiveExtensions(void) {
    // "fomod" is a plain zip/7z archive that FOMOD installers ship as: classic FNV/FO3 packages
    // ("The Mod Configuration Menu-42507-1-5.7z") are a double-packed archive whose inner file is
    // exactly that, so a standalone .fomod has to be installable too.
    return @[@"zip", @"7z", @"rar", @"tar", @"gz", @"tgz", @"xz", @"bz2", @"fomod", @"mpi"];
}

static BOOL FNVIsSkyrim(NSString *gameDir) {
    return gameDir.length > 0 && [gameDir caseInsensitiveCompare:@"Skyrim"] == NSOrderedSame;
}

static BOOL FNVIsOblivion(NSString *gameDir) {
    return gameDir.length > 0 && [gameDir caseInsensitiveCompare:@"Oblivion"] == NSOrderedSame;
}

static BOOL FNVIsFallout3(NSString *gameDir) {
    return gameDir.length > 0 && [gameDir caseInsensitiveCompare:@"Fallout3"] == NSOrderedSame;
}

// Archive invalidation defaults on for the Gamebryo titles, off for Skyrim's more modern pipeline.
static BOOL FNVDefaultArchiveInvalidation(NSString *gameDir) {
    return !FNVIsSkyrim(gameDir);
}

static NSString *FNVMasterPluginForGameDir(NSString *gameDir) {
    if (FNVIsOblivion(gameDir)) return @"Oblivion.esm";
    if (FNVIsSkyrim(gameDir)) return @"Skyrim.esm";
    if (FNVIsFallout3(gameDir)) return @"Fallout3.esm";
    return @"FalloutNV.esm";
}

// plugins.txt locations. Oblivion is read from the first existing file and written to all three.
static NSArray<NSString *> *FNVPluginFilePaths(NSString *gameDir, NSURL *userDir) {
    NSString *base = userDir.path ?: @"";
    if (FNVIsOblivion(gameDir)) {
        return @[
            [base stringByAppendingPathComponent:@"LocalAppData/Oblivion/Plugins.txt"],
            [base stringByAppendingPathComponent:@"My Games/Oblivion/Plugins.txt"],
            [base stringByAppendingPathComponent:@"Oblivion/Plugins.txt"],
        ];
    }
    NSString *dir = [base stringByAppendingPathComponent:
                        [NSString stringWithFormat:@"LocalAppData/%@", gameDir ?: @"FalloutNV"]];
    return @[[dir stringByAppendingPathComponent:@"plugins.txt"]];
}

static NSString *FNVExistingPluginFilePath(NSString *gameDir, NSURL *userDir) {
    NSArray<NSString *> *paths = FNVPluginFilePaths(gameDir, userDir);
    for (NSString *path in paths) {
        if ([NSFileManager.defaultManager fileExistsAtPath:path]) return path;
    }
    return paths.firstObject;
}

static NSString *FNVMainIniPath(NSString *gameDir, NSURL *userDir) {
    NSString *leaf = FNVIsOblivion(gameDir) ? @"Oblivion.ini" : @"FALLOUT.INI";
    NSString *dir = [(userDir.path ?: @"") stringByAppendingPathComponent:
                        [NSString stringWithFormat:@"My Games/%@", gameDir ?: @"FalloutNV"]];
    for (NSString *candidate in [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:NULL]) {
        if ([candidate caseInsensitiveCompare:leaf] == NSOrderedSame) {
            return [dir stringByAppendingPathComponent:candidate];
        }
    }
    return [dir stringByAppendingPathComponent:leaf];
}

static BOOL FNVIsDirectory(NSString *path) {
    BOOL isDir = NO;
    if (path.length == 0) return NO;
    return [NSFileManager.defaultManager fileExistsAtPath:path isDirectory:&isDir] && isDir;
}

static BOOL FNVFileExists(NSString *path) {
    return path.length > 0 && [NSFileManager.defaultManager fileExistsAtPath:path];
}

static BOOL FNVArrayContainsCaseInsensitive(NSArray<NSString *> *array, NSString *value) {
    for (NSString *item in array) {
        if ([item caseInsensitiveCompare:value] == NSOrderedSame) return YES;
    }
    return NO;
}

static NSString *FNVSanitizeIdentifier(NSString *raw) {
    NSMutableString *out = [NSMutableString string];
    for (NSUInteger i = 0; i < raw.length; i++) {
        unichar c = [raw characterAtIndex:i];
        if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') ||
            c == '.' || c == '_' || c == '-') {
            [out appendFormat:@"%C", c];
        } else {
            [out appendString:@"_"];
        }
    }
    while ([out hasPrefix:@"."]) [out deleteCharactersInRange:NSMakeRange(0, 1)];
    return out.length ? out : @"mod";
}

#pragma mark - modlist.json

static NSDictionary *FNVLoadModlist(NSString *path) {
    NSData *data = path.length ? [NSData dataWithContentsOfFile:path] : nil;
    if (data.length == 0) return nil;
    id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    return [json isKindOfClass:NSDictionary.class] ? json : nil;
}

static NSArray<NSDictionary *> *FNVJSONModArray(NSDictionary *json) {
    id mods = json[@"mods"];
    if (![mods isKindOfClass:NSArray.class]) return @[];
    NSMutableArray<NSDictionary *> *out = [NSMutableArray array];
    for (id item in (NSArray *)mods) {
        if ([item isKindOfClass:NSDictionary.class]) [out addObject:item];
    }
    return out;
}

static NSArray<NSString *> *FNVJSONStringArray(NSDictionary *json, NSString *key) {
    id list = json[key];
    if (![list isKindOfClass:NSArray.class]) return @[];
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (id item in (NSArray *)list) {
        if ([item isKindOfClass:NSString.class] && [item length] > 0) [out addObject:item];
    }
    return out;
}

static BOOL FNVModlistArchiveInvalidation(NSDictionary *json, NSString *gameDir) {
    id value = json[@"archiveInvalidation"];
    if ([value isKindOfClass:NSNumber.class]) return [value boolValue];
    return FNVDefaultArchiveInvalidation(gameDir);
}

#pragma mark - plugins.txt

// Plain or "*"-prefixed plugin names, one per line, comments ignored. Order preserved.
static NSArray<NSString *> *FNVReadPluginNames(NSString *path) {
    NSString *text = path.length ? [NSString stringWithContentsOfFile:path
                                                            encoding:NSISOLatin1StringEncoding
                                                               error:NULL]
                                 : nil;
    if (text.length == 0) return @[];
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (NSString *raw in [text componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
        NSString *line = [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (line.length == 0 || [line hasPrefix:@"#"]) continue;
        if ([line hasPrefix:@"*"]) line = [line substringFromIndex:1];
        line = line.lastPathComponent;
        if (line.length == 0) continue;
        if (FNVArrayContainsCaseInsensitive(out, line)) continue;
        [out addObject:line];
    }
    return out;
}

// Writes a single plugins.txt (a live game path or a per-profile snapshot).
static void FNVWritePluginNamesToFile(NSString *path, NSArray<NSString *> *names) {
    if (path.length == 0) return;
    NSArray<NSString *> *list = names ?: @[];
    NSString *body = [[list componentsJoinedByString:@"\r\n"] stringByAppendingString:@"\r\n"];
    [NSFileManager.defaultManager createDirectoryAtPath:path.stringByDeletingLastPathComponent
                            withIntermediateDirectories:YES
                                             attributes:nil
                                                  error:NULL];
    NSData *data = [body dataUsingEncoding:NSISOLatin1StringEncoding];
    if (![data writeToFile:path atomically:YES]) {
        // Fall back to UTF-8 for exotic host filesystems.
        [body writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    }
}

static void FNVWritePluginNames(NSString *gameDir, NSURL *userDir, NSArray<NSString *> *names) {
    for (NSString *path in FNVPluginFilePaths(gameDir, userDir)) {
        FNVWritePluginNamesToFile(path, names);
    }
}

#pragma mark - Profiles

// Profiles share one mods/ directory; only the per-profile modlist.json / plugins.txt differ.
static NSString *const kFNVDefaultProfileName = @"Default";

static NSString *FNVTrimmed(NSString *raw) {
    return [(raw ?: @"") stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

// Trims, strips path separators (/ : \), rejects "." / ".." and empty names.
static NSString *FNVSanitizeProfileName(NSString *raw) {
    NSString *trimmed = FNVTrimmed(raw);
    if (trimmed.length == 0) return nil;
    NSMutableString *out = [NSMutableString stringWithCapacity:trimmed.length];
    for (NSUInteger i = 0; i < trimmed.length; i++) {
        unichar c = [trimmed characterAtIndex:i];
        if (c == '/' || c == ':' || c == '\\' || c == 0) continue;
        [out appendFormat:@"%C", c];
    }
    NSString *name = FNVTrimmed(out);
    if (name.length == 0) return nil;
    if ([name isEqualToString:@"."] || [name isEqualToString:@".."]) return nil;
    return name;
}

static NSString *FNVActiveProfileFile(NSString *storageRoot) {
    return [storageRoot stringByAppendingPathComponent:@"active_profile.txt"];
}

static NSString *FNVProfilesDir(NSString *storageRoot) {
    return [storageRoot stringByAppendingPathComponent:@"profiles"];
}

static NSString *FNVProfileDir(NSString *storageRoot, NSString *profileName) {
    NSString *name = FNVSanitizeProfileName(profileName) ?: kFNVDefaultProfileName;
    return [FNVProfilesDir(storageRoot) stringByAppendingPathComponent:name];
}

static NSString *FNVProfileModlistPath(NSString *storageRoot, NSString *profileName) {
    return [FNVProfileDir(storageRoot, profileName) stringByAppendingPathComponent:@"modlist.json"];
}

static NSString *FNVProfilePluginsPath(NSString *storageRoot, NSString *profileName) {
    return [FNVProfileDir(storageRoot, profileName) stringByAppendingPathComponent:@"plugins.txt"];
}

static NSString *FNVActiveProfileName(NSString *storageRoot) {
    if (storageRoot.length == 0) return kFNVDefaultProfileName;
    NSString *text = [NSString stringWithContentsOfFile:FNVActiveProfileFile(storageRoot)
                                              encoding:NSUTF8StringEncoding
                                                 error:NULL];
    for (NSString *line in [text componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
        NSString *name = FNVSanitizeProfileName(line);
        if (name.length) return name;
    }
    return kFNVDefaultProfileName;
}

static void FNVSetActiveProfileName(NSString *storageRoot, NSString *name) {
    if (storageRoot.length == 0) return;
    NSString *profile = FNVSanitizeProfileName(name) ?: kFNVDefaultProfileName;
    [NSFileManager.defaultManager createDirectoryAtPath:storageRoot
                            withIntermediateDirectories:YES
                                             attributes:nil
                                                  error:NULL];
    NSString *body = [profile stringByAppendingString:@"\n"];
    if (![body writeToFile:FNVActiveProfileFile(storageRoot) atomically:YES
                  encoding:NSUTF8StringEncoding error:NULL]) {
        fprintf(stderr, "[modmgr] could not write %s\n", FNVActiveProfileFile(storageRoot).UTF8String);
    }
}

#pragma mark - ReShade preset persistence (per profile)

// The "reshadePreset" value of a modlist.json: nil when the key is absent (never configured).
static NSString *FNVStoredReShadeValue(NSDictionary *json) {
    id value = json[@"reshadePreset"];
    if (!value) return nil;
    return [value isKindOfClass:NSString.class] ? value : @"";
}

// Stored form: the bare .ini name when the preset lives in presetsDirectoryForGameDir:, the full
// path when it lives elsewhere, or @"" for Off.
static NSString *FNVStoredReShadePreset(NSString *value, NSString *gameDir) {
    NSString *trimmed = FNVTrimmed(value);
    if (trimmed.length == 0) return @"";
    if (![trimmed hasPrefix:@"/"]) return trimmed.lastPathComponent;
    NSString *full = trimmed.stringByStandardizingPath;
    NSString *presets = [FNVReShade presetsDirectoryForGameDir:gameDir].path.stringByStandardizingPath;
    if ([full.stringByDeletingLastPathComponent isEqualToString:presets]) return full.lastPathComponent;
    return full;
}

// Absolute preset path handed to the runtime; @"" for Off.
static NSString *FNVResolvedReShadePreset(NSString *stored, NSString *gameDir) {
    if (stored.length == 0) return @"";
    if ([stored hasPrefix:@"/"]) return stored;
    return [[FNVReShade presetsDirectoryForGameDir:gameDir] URLByAppendingPathComponent:stored.lastPathComponent].path;
}

static NSDictionary *FNVActiveModlistJSONForGameDir(NSString *gameDir, NSString **outPath) {
    NSString *storage = [FNVModManager modsStorageRootForGameDir:gameDir].path;
    NSString *path = FNVProfileModlistPath(storage, FNVActiveProfileName(storage));
    if (outPath) *outPath = path;
    return FNVLoadModlist(path) ?: @{};
}

static BOOL FNVWriteModlistJSON(NSString *path, NSDictionary *json) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:json
                                                   options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys
                                                     error:NULL];
    if (!data) return NO;
    [NSFileManager.defaultManager createDirectoryAtPath:path.stringByDeletingLastPathComponent
                            withIntermediateDirectories:YES attributes:nil error:NULL];
    return [data writeToFile:path atomically:YES];
}

static NSArray<NSString *> *FNVListProfiles(NSString *storageRoot) {
    if (storageRoot.length == 0) return @[kFNVDefaultProfileName];
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *profilesDir = FNVProfilesDir(storageRoot);
    [fm createDirectoryAtPath:profilesDir withIntermediateDirectories:YES attributes:nil error:NULL];

    NSMutableArray<NSString *> *names = [NSMutableArray array];
    BOOL hasDefault = NO;
    NSArray<NSString *> *entries = [fm contentsOfDirectoryAtPath:profilesDir error:NULL];
    entries = [(entries ?: @[]) sortedArrayUsingSelector:@selector(caseInsensitiveCompare:)];
    for (NSString *leaf in entries) {
        NSString *full = [profilesDir stringByAppendingPathComponent:leaf];
        if (!FNVIsDirectory(full)) continue;
        NSString *name = FNVSanitizeProfileName(leaf);
        if (name.length == 0) continue;
        if ([name caseInsensitiveCompare:kFNVDefaultProfileName] == NSOrderedSame) {
            hasDefault = YES;
            continue;   // inserted first below
        }
        [names addObject:name];
    }
    if (!hasDefault) {
        [fm createDirectoryAtPath:FNVProfileDir(storageRoot, kFNVDefaultProfileName)
      withIntermediateDirectories:YES
                       attributes:nil
                            error:NULL];
    }
    return [@[kFNVDefaultProfileName] arrayByAddingObjectsFromArray:names];
}

// Creates mods/, overwrite/ and profiles/, migrates the legacy top-level modlist.json into
// profiles/Default/ once and seeds the active profile's plugins.txt from the live game file.
static void FNVEnsureProfileLayout(NSString *storageRoot, NSString *gameDir, NSURL *userDir) {
    if (storageRoot.length == 0) return;
    NSFileManager *fm = NSFileManager.defaultManager;

    [fm createDirectoryAtPath:[storageRoot stringByAppendingPathComponent:@"mods"]
  withIntermediateDirectories:YES
                   attributes:nil
                        error:NULL];
    [fm createDirectoryAtPath:[storageRoot stringByAppendingPathComponent:@"overwrite"]
  withIntermediateDirectories:YES
                   attributes:nil
                        error:NULL];
    [fm createDirectoryAtPath:FNVProfilesDir(storageRoot)
  withIntermediateDirectories:YES
                   attributes:nil
                        error:NULL];

    NSString *active = FNVActiveProfileName(storageRoot);
    [fm createDirectoryAtPath:FNVProfileDir(storageRoot, active)
  withIntermediateDirectories:YES
                   attributes:nil
                        error:NULL];

    // One-shot legacy migration: <storage>/modlist.json -> profiles/Default/modlist.json.
    NSString *legacyModlist = [storageRoot stringByAppendingPathComponent:@"modlist.json"];
    NSString *defaultModlist = FNVProfileModlistPath(storageRoot, kFNVDefaultProfileName);
    if (!FNVFileExists(defaultModlist) && FNVFileExists(legacyModlist)) {
        [fm createDirectoryAtPath:defaultModlist.stringByDeletingLastPathComponent
      withIntermediateDirectories:YES
                       attributes:nil
                            error:NULL];
        if (![fm moveItemAtPath:legacyModlist toPath:defaultModlist error:NULL] &&
            [fm copyItemAtPath:legacyModlist toPath:defaultModlist error:NULL]) {
            // Move can fail across volumes; a successful copy removes the legacy file cleanly.
            [fm removeItemAtPath:legacyModlist error:NULL];
        }
    }

    // Seed the active profile's plugin snapshot from the live game file on first use.
    NSString *profilePlugins = FNVProfilePluginsPath(storageRoot, active);
    if (!FNVFileExists(profilePlugins)) {
        NSString *livePath = FNVExistingPluginFilePath(gameDir, userDir);
        BOOL copied = FNVFileExists(livePath) && [fm copyItemAtPath:livePath toPath:profilePlugins error:NULL];
        if (!copied) {
            NSArray<NSString *> *live = FNVReadPluginNames(livePath);
            if (live.count) FNVWritePluginNamesToFile(profilePlugins, live);
        }
    }

    if (!FNVFileExists(FNVActiveProfileFile(storageRoot))) {
        FNVSetActiveProfileName(storageRoot, active);
    }
}

#pragma mark - File enumeration helpers

// A file hidden with MO2's convention: "<name>.mohidden". The game's VFS skips these, so conflict
// resolution, DLL scanning and plugin discovery must skip them as well; only the file browser and
// the hide/unhide action look at both spellings.
static BOOL FNVIsHiddenFileName(NSString *path) {
    return [[path ?: @"" pathExtension] caseInsensitiveCompare:@"mohidden"] == NSOrderedSame;
}

static NSString *FNVVisibleRelativePath(NSString *relPath) {
    if (!FNVIsHiddenFileName(relPath)) return relPath;
    return [relPath stringByDeletingPathExtension];
}

// includeHidden = YES lists both "<name>" and "<name>.mohidden" (file browser); NO is the game view.
static void FNVEnumerateFilesEx(NSString *root,
                                BOOL includeHidden,
                                void (^block)(NSString *relPath, NSString *fullPath)) {
    if (!FNVIsDirectory(root) || !block) return;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSDirectoryEnumerator<NSString *> *en = [fm enumeratorAtPath:root];
    for (NSString *rel in en) {
        if ([[rel lastPathComponent] isEqualToString:@".DS_Store"]) continue;
        if ([[rel pathComponents] containsObject:@"__MACOSX"]) {
            [en skipDescendants];
            continue;
        }
        if (!includeHidden && FNVIsHiddenFileName(rel)) continue;
        BOOL isDir = NO;
        NSString *full = [root stringByAppendingPathComponent:rel];
        if ([fm fileExistsAtPath:full isDirectory:&isDir] && !isDir) block(rel, full);
    }
}

static void FNVEnumerateFiles(NSString *root, void (^block)(NSString *relPath, NSString *fullPath)) {
    FNVEnumerateFilesEx(root, NO, block);
}

// ---- Phase 3: the native code a mod ships ---------------------------------------------------------
// A Gamebryo mod can carry three kinds of native code:
//   * a Windows x86 DLL/EXE plugin, loader or injector - cannot load on ARM64 macOS at all;
//   * an extender DLL the FNV-Mac-Extension already supplies natively (xNVSE's loader, JIP LN,
//     JohnnyGuitar, MCM, UIO), so shipping it costs nothing: FME registers those commands itself;
//   * a native ARM64 FME plugin, Data/FME/Plugins/*.dylib, which is exactly what FME loads.
// Classifying them apart is what lets the mod list warn only about what really will not run.

// The extender DLLs FME stands in for: lowercase leaf -> the component it replaces. Callers only
// consult this when fme_macbeth_compat_available() is set, so Fallout 3, Oblivion, Skyrim and
// --legacy-script-ext builds keep treating every .dll as an x86 binary.
static NSDictionary<NSString *, NSString *> *FNVFmeProvidedDlls(void) {
    static NSDictionary<NSString *, NSString *> *table;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        table = @{
            @"nvse_1_4.dll": @"xNVSE",
            @"nvse_steam_loader.dll": @"xNVSE",
            @"nvse_loader.exe": @"xNVSE",
            @"nvse_editor_1_4.dll": @"xNVSE",
            @"jip_nvse.dll": @"JIP LN NVSE (partial)",
            @"johnnyguitar.dll": @"JohnnyGuitar NVSE (partial)",
            @"mcm.dll": @"The Mod Configuration Menu",
            @"ui_organizer.dll": @"UI Organizer (menu extensions)",
        };
    });
    return table;
}

// Walks one mod (or an archive's normalised Data root) once. `outUnprovided` collects the DLL/ASI/EXE
// paths that cannot run here, `outProvided` the ones FME supplies natively (annotated with the
// component), and *outHasNativeFmeDylib reports Data/FME/Plugins/*.dylib plugins. Hidden (.mohidden)
// files are skipped, exactly as the game's VFS skips them.
static void FNVClassifyModBinaries(NSString *root,
                                   NSArray<NSString *> **outProvided,
                                   NSArray<NSString *> **outUnprovided,
                                   BOOL *outHasNativeFmeDylib) {
    NSMutableArray<NSString *> *provided = [NSMutableArray array];
    NSMutableArray<NSString *> *unprovided = [NSMutableArray array];
    __block BOOL hasNativeDylib = NO;
    BOOL fmeAvailable = fme_macbeth_compat_available() != 0;
    NSDictionary<NSString *, NSString *> *fmeProvided = fmeAvailable ? FNVFmeProvidedDlls() : @{};

    if (FNVIsDirectory(root)) {
        FNVEnumerateFiles(root, ^(NSString *relPath, NSString *fullPath) {
            (void)fullPath;
            NSString *lowerRel = relPath.lowercaseString;
            NSString *lowerLeaf = lowerRel.lastPathComponent;
            NSString *ext = lowerLeaf.pathExtension;
            if ([ext isEqualToString:@"dylib"]) {
                // Only the extension's own plugin folder is loaded from .dylib files, and only when
                // FME itself is compiled into this build.
                if (!fmeAvailable || ![lowerRel hasPrefix:@"fme/plugins/"]) return;
                hasNativeDylib = YES;
                return;
            }
            BOOL isBinary = [ext isEqualToString:@"dll"] || [ext isEqualToString:@"asi"] ||
                            [ext isEqualToString:@"exe"];
            if (!isBinary) return;
            NSString *component = fmeProvided[lowerLeaf];
            if (component.length) {
                // nvse_loader.exe sits in the same table: FME starts the game itself.
                [provided addObject:[NSString stringWithFormat:@"%@  (%@)", relPath.lastPathComponent,
                                                               component]];
                return;
            }
            // Anything else that is not a DLL/ASI is an unrelated tool (a patcher, an installer);
            // it never loads into the game, so it is not an incompatible plugin either.
            if ([ext isEqualToString:@"exe"]) return;
            [unprovided addObject:relPath];
        });
    }
    if (outProvided) *outProvided = provided;
    if (outUnprovided) *outUnprovided = unprovided;
    if (outHasNativeFmeDylib) *outHasNativeFmeDylib = hasNativeDylib;
}

// The single boolean the modlist persists: "this mod ships native Windows code that cannot run here".
static BOOL FNVTreeContainsDLL(NSString *root) {
    NSArray<NSString *> *unprovided = nil;
    FNVClassifyModBinaries(root, nil, &unprovided, NULL);
    return unprovided.count > 0;
}

// Counts tracked files under a directory (overwrite/), skipping macOS metadata noise.
static NSUInteger FNVCountFilesInDirectory(NSString *dir) {
    __block NSUInteger count = 0;
    FNVEnumerateFiles(dir, ^(NSString *relPath, NSString *fullPath) {
        (void)relPath;
        (void)fullPath;
        count++;
    });
    return count;
}

static NSMutableArray<NSString *> *FNVContentEntries(NSString *dir) {
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (NSString *leaf in [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:NULL]) {
        if ([leaf isEqualToString:@".DS_Store"] || [leaf isEqualToString:@"__MACOSX"]) continue;
        [out addObject:leaf];
    }
    return out;
}

static BOOL FNVDirHasKnownDataContent(NSString *dir) {
    for (NSString *leaf in FNVContentEntries(dir)) {
        NSString *full = [dir stringByAppendingPathComponent:leaf];
        if (FNVIsDirectory(full)) {
            if ([FNVKnownDataDirNames() containsObject:leaf.lowercaseString]) return YES;
        } else if ([FNVKnownDataExtensions() containsObject:leaf.pathExtension.lowercaseString]) {
            return YES;
        }
    }
    return NO;
}

// MO2-style smart root: unwrap Data/ and single wrapper folders (up to 3 levels) until known
// Data content sits at the root of what we install.
static NSString *FNVNormalizeDataRoot(NSString *root) {
    NSString *cur = root;
    for (int level = 0; level < 3; level++) {
        NSArray<NSString *> *entries = FNVContentEntries(cur);
        NSString *dataDir = nil;
        for (NSString *leaf in entries) {
            NSString *full = [cur stringByAppendingPathComponent:leaf];
            if ([leaf.lowercaseString isEqualToString:@"data"] && FNVIsDirectory(full)) {
                dataDir = full;
                break;
            }
        }
        if (dataDir) {
            cur = dataDir;
            continue;
        }
        if (!FNVDirHasKnownDataContent(cur) && entries.count == 1) {
            NSString *only = [cur stringByAppendingPathComponent:entries[0]];
            if (FNVIsDirectory(only)) {
                cur = only;
                continue;
            }
        }
        break;
    }
    return cur;
}

#pragma mark - FOMOD detection

static NSString *FNVFindCaseInsensitiveChild(NSString *dir, NSString *name) {
    for (NSString *leaf in [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:NULL]) {
        if ([leaf caseInsensitiveCompare:name] == NSOrderedSame) {
            return [dir stringByAppendingPathComponent:leaf];
        }
    }
    return nil;
}

static NSString *FNVFomodConfigInDirectory(NSString *dir) {
    NSString *fomod = FNVFindCaseInsensitiveChild(dir, @"fomod");
    if (!FNVIsDirectory(fomod)) return nil;
    NSString *config = FNVFindCaseInsensitiveChild(fomod, @"ModuleConfig.xml");
    return FNVFileExists(config) ? config : nil;
}

// fomod/ModuleConfig.xml at the top level, or inside a single wrapper directory.
static NSString *FNVDetectFomod(NSString *root) {
    NSString *config = FNVFomodConfigInDirectory(root);
    if (config) return config;
    NSArray<NSString *> *entries = FNVContentEntries(root);
    if (entries.count == 1 && FNVIsDirectory([root stringByAppendingPathComponent:entries[0]])) {
        return FNVFomodConfigInDirectory([root stringByAppendingPathComponent:entries[0]]);
    }
    return nil;
}

#pragma mark - Archive extraction

static BOOL FNVRunTask(NSString *launchPath, NSArray<NSString *> *args, NSString **output) {
    if (!FNVFileExists(launchPath)) {
        if (output) *output = [NSString stringWithFormat:@"%@ not found", launchPath];
        return NO;
    }
    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:launchPath];
    task.arguments = args;
    NSPipe *pipe = [NSPipe pipe];
    task.standardOutput = pipe;
    task.standardError = pipe;
    NSError *error = nil;
    if (![task launchAndReturnError:&error]) {
        if (output) *output = error.localizedDescription ?: @"launch failed";
        return NO;
    }
    NSData *data = [pipe.fileHandleForReading readDataToEndOfFile];
    [task waitUntilExit];
    if (output) {
        NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        *output = text.length ? text : @"";
    }
    return task.terminationStatus == 0;
}

static NSArray<NSString *> *FNVExtractorSearchDirs(void) {
    return @[@"/opt/homebrew/bin", @"/opt/local/bin", @"/usr/local/bin", @"/usr/bin"];
}

static NSString *FNVFindTool(NSString *name) {
    for (NSString *dir in FNVExtractorSearchDirs()) {
        NSString *candidate = [dir stringByAppendingPathComponent:name];
        if (FNVFileExists(candidate)) return candidate;
    }
    return nil;
}

static BOOL FNVDirectoryIsEmpty(NSString *dir) {
    return [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:NULL].count == 0;
}

static BOOL FNVExtractArchive(NSString *archive, NSString *destination, NSString **failure) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableArray<NSString *> *errors = [NSMutableArray array];

    // 1. libarchive: handles zip, tar, tar.gz, tar.xz, tar.bz2 and most plain archives.
    NSString *bsdtar = @"/usr/bin/bsdtar";
    NSString *output = nil;
    if (FNVRunTask(bsdtar, @[@"-xf", archive, @"-C", destination], &output) &&
        !FNVDirectoryIsEmpty(destination)) {
        return YES;
    }
    if (output.length) [errors addObject:[NSString stringWithFormat:@"bsdtar: %@", output]];

    // 2. 7-Zip / unar for RAR5 and solid archives.
    for (NSString *name in @[@"7zz", @"7z"]) {
        NSString *tool = FNVFindTool(name);
        if (!tool) continue;
        [fm removeItemAtPath:destination error:NULL];
        [fm createDirectoryAtPath:destination withIntermediateDirectories:YES attributes:nil error:NULL];
        NSString *outArg = [@"-o" stringByAppendingString:destination];
        if (FNVRunTask(tool, @[@"x", @"-y", outArg, archive], &output) &&
            !FNVDirectoryIsEmpty(destination)) {
            return YES;
        }
        if (output.length) [errors addObject:[NSString stringWithFormat:@"%@: %@", name, output]];
    }
    NSString *unar = FNVFindTool(@"unar");
    if (unar) {
        [fm removeItemAtPath:destination error:NULL];
        [fm createDirectoryAtPath:destination withIntermediateDirectories:YES attributes:nil error:NULL];
        if (FNVRunTask(unar, @[@"-q", @"-o", destination, archive], &output) &&
            !FNVDirectoryIsEmpty(destination)) {
            return YES;
        }
        if (output.length) [errors addObject:[NSString stringWithFormat:@"unar: %@", output]];
    }
    if (failure) {
        NSString *detail = errors.count ? [errors componentsJoinedByString:@"\n\n"] : @"no extractor produced any files";
        *failure = detail;
    }
    return NO;
}

#pragma mark - Nested (.fomod) archives

// Files an outer wrapper may carry next to a single inner .fomod: documentation and images only.
static NSArray<NSString *> *FNVDocumentationExtensions(void) {
    return @[@"txt", @"md", @"rtf", @"pdf", @"url", @"html", @"htm", @"jpg", @"jpeg", @"png", @"nfo"];
}

// Classic FNV/FO3 Nexus packages are double-packed: the outer archive holds a readme plus a single
// .fomod, and that .fomod (itself a zip or 7z) is what contains the Data/ content. "The Mod
// Configuration Menu-42507-1-5.7z" is the canonical example: Readme.txt + "The Mod Configuration
// Menu.fomod" (MCM.esp, menus/, textures/, Config/, NVSE/, fomod/script.cs inside). Unwrap the inner
// archive in place so the caller's normalisation and FOMOD detection see the real package.
// Returns YES when there was nothing to unwrap (or the unwrap succeeded), NO on a failed extraction.
static BOOL FNVUnwrapNestedFomodIfNeeded(NSString *extractDir, NSString **failure) {
    if (extractDir.length == 0) return YES;
    NSString *norm = FNVNormalizeDataRoot(extractDir);
    if (FNVDirHasKnownDataContent(norm) || FNVDetectFomod(extractDir) != nil) return YES;

    // A double-packed archive is a single top-level file with a .fomod extension, every other entry
    // being documentation or images. Any real folder or another kind of file means "not this shape".
    NSString *inner = nil;
    for (NSString *leaf in FNVContentEntries(norm)) {
        NSString *full = [norm stringByAppendingPathComponent:leaf];
        if (FNVIsDirectory(full)) return YES;
        if ([leaf.pathExtension.lowercaseString isEqualToString:@"fomod"]) {
            if (inner) return YES;   // more than one: ambiguous, install it as it came
            inner = full;
            continue;
        }
        if (![FNVDocumentationExtensions() containsObject:leaf.pathExtension.lowercaseString]) return YES;
    }
    if (!inner) return YES;

    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *unpacked = [extractDir.stringByDeletingLastPathComponent
        stringByAppendingPathComponent:[NSString stringWithFormat:@"macbeth-fomod-%@", NSUUID.UUID.UUIDString]];
    [fm createDirectoryAtPath:unpacked withIntermediateDirectories:YES attributes:nil error:NULL];
    NSString *detail = nil;
    if (!FNVExtractArchive(inner, unpacked, &detail)) {
        if (failure) *failure = detail.length ? detail
                                              : [NSString stringWithFormat:@"could not unpack %@",
                                                                           inner.lastPathComponent];
        [fm removeItemAtPath:unpacked error:NULL];
        return NO;
    }

    // Replace the wrapper's content with the inner archive's. The inner fomod/ metadata is kept so
    // FNVDetectFomod can still drive the wizard.
    for (NSString *leaf in FNVContentEntries(extractDir)) {
        [fm removeItemAtPath:[extractDir stringByAppendingPathComponent:leaf] error:NULL];
    }
    BOOL moved = YES;
    for (NSString *leaf in FNVContentEntries(unpacked)) {
        NSString *to = [extractDir stringByAppendingPathComponent:leaf];
        [fm removeItemAtPath:to error:NULL];
        if (![fm moveItemAtPath:[unpacked stringByAppendingPathComponent:leaf] toPath:to error:NULL]) moved = NO;
    }
    [fm removeItemAtPath:unpacked error:NULL];
    if (!moved) {
        if (failure) *failure = [NSString stringWithFormat:@"could not unpack %@", inner.lastPathComponent];
        return NO;
    }
    return YES;
}

#pragma mark - TES4 plugin header parsing

typedef struct {
    int valid;
    int isMaster;
    char author[256];
    char description[1024];
    char **masters;
    int masterCount;
    int masterCapacity;
} FNVTes4Meta;

static uint32_t FNVReadU32(const unsigned char *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static uint16_t FNVReadU16(const unsigned char *p) {
    return (uint16_t)((uint16_t)p[0] | ((uint16_t)p[1] << 8));
}

static void FNVFreeTes4Meta(FNVTes4Meta *meta) {
    if (!meta) return;
    for (int i = 0; i < meta->masterCount; i++) free(meta->masters[i]);
    free(meta->masters);
    memset(meta, 0, sizeof *meta);
}

static void FNVAppendMaster(FNVTes4Meta *meta, const char *src, size_t len) {
    if (meta->masterCount == meta->masterCapacity) {
        int next = meta->masterCapacity ? meta->masterCapacity * 2 : 8;
        char **grown = realloc(meta->masters, (size_t)next * sizeof *grown);
        if (!grown) return;
        meta->masters = grown;
        meta->masterCapacity = next;
    }
    size_t copy = strnlen(src, len);
    char *name = malloc(copy + 1);
    if (!name) return;
    memcpy(name, src, copy);
    name[copy] = 0;
    meta->masters[meta->masterCount++] = name;
}

// Parses the first TES4 record of an .esm/.esp: master flag, MAST list, CNAM author, SNAM
// description. `oblivionHeader` selects the 20-byte record header fallback when the HEDR probe
// is inconclusive (24 bytes for Fallout 3 / New Vegas / Skyrim).
static int FNVParseTes4(const char *path, int oblivionHeader, FNVTes4Meta *meta) {
    if (!path || !meta) return 0;
    memset(meta, 0, sizeof *meta);
    FILE *file = fopen(path, "rb");
    if (!file) return 0;
    unsigned char header[32] = {0};
    size_t got = fread(header, 1, sizeof header, file);
    if (got < 24 || memcmp(header, "TES4", 4) != 0) {
        fclose(file);
        return 0;
    }
    uint32_t dataSize = FNVReadU32(header + 4);
    uint32_t flags = FNVReadU32(header + 8);
    meta->isMaster = (flags & 0x01u) ? 1 : 0;

    int headerSize = oblivionHeader ? 20 : 24;
    if (got >= 28 && memcmp(header + 20, "HEDR", 4) == 0) headerSize = 20;
    else if (got >= 32 && memcmp(header + 24, "HEDR", 4) == 0) headerSize = 24;

    const size_t cap = 8u * 1024u * 1024u;
    size_t want = dataSize < cap ? dataSize : cap;
    unsigned char *buf = malloc(want ? want : 1);
    if (!buf) {
        fclose(file);
        return 0;
    }
    if (fseek(file, headerSize, SEEK_SET) != 0 ||
        fread(buf, 1, want, file) != want) {
        // Truncated or unreadable subrecord stream: keep what the header told us.
        free(buf);
        fclose(file);
        meta->valid = 1;
        return 1;
    }
    fclose(file);

    long long pos = 0;
    const long long end = (long long)want;
    uint32_t pendingLen = 0;
    while (pos + 6 <= end) {
        const unsigned char *sub = buf + pos;
        char type[5] = {(char)sub[0], (char)sub[1], (char)sub[2], (char)sub[3], 0};
        uint32_t subLen = FNVReadU16(sub + 4);
        pos += 6;
        if (memcmp(type, "XXXX", 4) == 0) {
            if (pos + 4 <= end) {
                pendingLen = FNVReadU32(buf + pos);
                pos += 4;
            }
            continue;
        }
        if (pendingLen) {
            subLen = pendingLen;
            pendingLen = 0;
        }
        if (pos + (long long)subLen > end) subLen = (uint32_t)(end - pos);
        const unsigned char *data = buf + pos;
        if (memcmp(type, "MAST", 4) == 0 && subLen > 0) {
            FNVAppendMaster(meta, (const char *)data, subLen);
        } else if (memcmp(type, "CNAM", 4) == 0 && subLen > 0) {
            size_t copy = strnlen((const char *)data, subLen);
            if (copy >= sizeof meta->author) copy = sizeof meta->author - 1;
            memcpy(meta->author, data, copy);
            meta->author[copy] = 0;
        } else if (memcmp(type, "SNAM", 4) == 0 && subLen > 0) {
            size_t copy = strnlen((const char *)data, subLen);
            if (copy >= sizeof meta->description) copy = sizeof meta->description - 1;
            memcpy(meta->description, data, copy);
            meta->description[copy] = 0;
        }
        pos += subLen;
        if (pendingLen == 0 && subLen == 0) {
            // Zero-length subrecord: keep walking, the loop guard handles the end of the block.
            continue;
        }
    }
    free(buf);
    meta->valid = 1;
    return 1;
}

#pragma mark - Model objects

@interface FNVTes4Info : NSObject
@property (nonatomic) BOOL isMaster;
@property (nonatomic, copy) NSArray<NSString *> *masters;
@property (nonatomic, copy) NSString *author;
@property (nonatomic, copy) NSString *summary;
@end

@implementation FNVTes4Info
@end

static FNVTes4Info *FNVReadPluginInfo(NSString *path, BOOL oblivionHeader) {
    FNVTes4Info *info = [[FNVTes4Info alloc] init];
    FNVTes4Meta meta;
    if (!FNVParseTes4(path.fileSystemRepresentation, oblivionHeader ? 1 : 0, &meta)) {
        info.masters = @[];
        return info;
    }
    info.isMaster = meta.isMaster != 0;
    NSMutableArray<NSString *> *masters = [NSMutableArray array];
    for (int i = 0; i < meta.masterCount; i++) {
        NSString *name = @(meta.masters[i]).lastPathComponent;
        if (name.length) [masters addObject:name];
    }
    info.masters = masters;
    info.author = meta.author[0] ? @(meta.author) : @"";
    info.summary = meta.description[0] ? @(meta.description) : @"";
    FNVFreeTes4Meta(&meta);
    return info;
}

@interface FNVModEntry : NSObject
@property (nonatomic, copy) NSString *identifier;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *archive;
@property (nonatomic, copy) NSString *installedAt;
@property (nonatomic) BOOL enabled;
@property (nonatomic) BOOL hasX86Dll;
// Phase 3A Nexus metadata. Serialized in modlist.json (older files simply lack the keys).
@property (nonatomic, copy) NSString *archivePath;   // cached archive under Downloads/<Game>/
@property (nonatomic) NSInteger nexusModId;
@property (nonatomic) NSInteger nexusFileId;
@property (nonatomic, copy) NSString *version;
@property (nonatomic, copy) NSString *author;
// Transient: newest version reported by "Check for Updates" (never persisted).
@property (nonatomic, copy) NSString *latestVersion;
// Phase 3B: recorded FOMOD wizard selection (serialized only when non-empty).
@property (nonatomic, strong) NSDictionary *fomodChoices;
// Phase 3C: a cosmetic category separator that sits in the priority list but is never installed,
// enabled, hashed for conflicts or fed to the VFS.
@property (nonatomic) BOOL isSeparator;
// Transient conflict counters (recomputed on every refresh).
@property (nonatomic) NSInteger overwriteCount;
@property (nonatomic) NSInteger overwrittenCount;
@end

@implementation FNVModEntry
@end

@interface FNVPluginRow : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *origin;
@property (nonatomic) BOOL enabled;
@property (nonatomic) BOOL pinned;      // base master: always enabled, cannot move/uncheck
@property (nonatomic) BOOL manual;
@property (nonatomic) BOOL missing;     // listed in plugins.txt but not provided by any source
@property (nonatomic, copy) NSString *note;      // validation tooltip
@property (nonatomic, copy) NSString *path;      // absolute resolve path (empty: not found)
// Phase 3: FME script compatibility (only ever populated when fme_macbeth_compat_available()).
@property (nonatomic) NSInteger compatStatus;    // FME_MACBETH_COMPAT_* (UNAVAILABLE until scanned)
@property (nonatomic) NSInteger compatScripts;
@property (nonatomic) NSInteger compatCommands;
@property (nonatomic) NSInteger compatCalls;
@property (nonatomic) NSInteger compatMissing;
@property (nonatomic) NSInteger compatMissingCalls;
@property (nonatomic, copy) NSString *compatReport;   // the scanner's text report
@property (nonatomic, copy) NSString *compatLastRun;  // fme_missing.tsv lines for this plugin
@property (nonatomic) BOOL compatScanned;
@end

@implementation FNVPluginRow
- (instancetype)init {
    self = [super init];
    if (self) _compatStatus = FME_MACBETH_COMPAT_UNAVAILABLE;
    return self;
}
@end

#pragma mark - Phase 3C: file browser source

// Self-contained data source/delegate for the modal "Browse & Hide Files…" table. It owns no state
// beyond the row dictionaries, so the browser needs no extra window controller subclass.
@interface FNVFileBrowserSource : NSObject <NSTableViewDataSource, NSTableViewDelegate>
@property (nonatomic, strong) NSArray<NSDictionary<NSString *, NSString *> *> *rows;
@property (nonatomic, weak) NSTableView *table;
@property (nonatomic, weak) NSWindow *window;
@property (nonatomic, copy) void (^actionHandler)(NSString *relPath);
@property (nonatomic, copy) void (^refreshHandler)(void);
@end

@implementation FNVFileBrowserSource
- (instancetype)initWithRows:(NSArray<NSDictionary<NSString *, NSString *> *> *)rows {
    self = [super init];
    if (self) _rows = rows;
    return self;
}
- (NSInteger)numberOfRowsInTableView:(NSTableView *)tableView {
    (void)tableView;
    return (NSInteger)self.rows.count;
}
- (NSView *)tableView:(NSTableView *)tableView
   viewForTableColumn:(NSTableColumn *)tableColumn
                  row:(NSInteger)row {
    (void)tableView;
    if (row < 0 || row >= (NSInteger)self.rows.count) return [NSTextField labelWithString:@""];
    NSDictionary<NSString *, NSString *> *item = self.rows[(NSUInteger)row];
    BOOL isState = [tableColumn.identifier isEqualToString:@"state"];
    NSTextField *label = [NSTextField labelWithString:isState ? (item[@"state"] ?: @"")
                                                              : (item[@"path"] ?: @"")];
    label.lineBreakMode = NSLineBreakByTruncatingMiddle;
    if (isState) {
        NSString *state = item[@"state"] ?: @"";
        label.font = [NSFont systemFontOfSize:11];
        if ([state isEqualToString:@"Hidden"]) label.textColor = NSColor.tertiaryLabelColor;
        else if ([state hasPrefix:@"Overwritten"] || [state hasPrefix:@"Overridden"]) {
            label.textColor = NSColor.systemOrangeColor;
        } else {
            label.textColor = NSColor.secondaryLabelColor;
        }
    }
    return label;
}
- (void)toggleClicked:(id)sender {
    (void)sender;
    NSInteger row = self.table.selectedRow;
    if (row < 0 || row >= (NSInteger)self.rows.count) return;
    NSString *path = self.rows[(NSUInteger)row][@"path"];
    if (path.length && self.actionHandler) self.actionHandler(path);
}
- (void)closeClicked:(id)sender {
    (void)sender;
    [NSApp stopModal];
    [self.window orderOut:nil];
}
@end

#pragma mark - Manager window controller

// Subclasses NSWindowController so the controller sits in the modal window's responder chain: a
// plain NSObject cannot receive menu/target actions while [NSApp runModalForWindow:] gates events.
@interface FNVModManagerWindow : NSWindowController <NSWindowDelegate, NSMenuDelegate, NSDraggingDestination,
                                                  NSTableViewDataSource, NSTableViewDelegate>
@end

@interface FNVModManagerWindow ()
@property (nonatomic, copy) NSString *gameDir;
@property (nonatomic, strong) NSURL *gameRoot;
@property (nonatomic, strong) NSURL *userDir;
@property (nonatomic, copy) NSString *storageRoot;
@property (nonatomic, copy) NSString *modsDir;
@property (nonatomic, copy) NSString *overwriteDir;
@property (nonatomic, copy) NSString *modlistPath;
@property (nonatomic, copy) NSString *activeProfile;
@property (nonatomic, strong) NSMutableArray<FNVModEntry *> *mods;
@property (nonatomic, strong) NSMutableArray<NSString *> *manualPlugins;
@property (nonatomic, strong) NSMutableArray<FNVPluginRow *> *plugins;
@property (nonatomic) BOOL archiveInvalidation;
@property (nonatomic, strong) NSTableView *modsTable;
@property (nonatomic, strong) NSTableView *pluginsTable;
@property (nonatomic, strong) NSTextField *summaryLabel;
@property (nonatomic, strong) NSButton *archiveInvalidationCheck;
@property (nonatomic, strong) NSPopUpButton *overwritePopup;
@property (nonatomic, strong) NSPopUpButton *profilesActionPopup;
@property (nonatomic, strong) NSPopUpButton *profilePopup;
@property (nonatomic, strong) NSPopUpButton *nexusPopup;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSArray<NSNumber *> *> *conflictOwners;
@property (nonatomic, strong) NSMutableDictionary<NSString *, FNVModEntry *> *modsById;
@property (nonatomic, strong) NSMutableArray<NSArray<NSString *> *> *modFileLists;
@property (nonatomic, strong) NSMutableDictionary<NSString *, FNVTes4Info *> *pluginInfoCache;
// Phase 3: FME script-compatibility scans. Keyed by plugin path + file size + mtime, so reordering
// or toggling plugins never re-reads an unchanged .esp/.esm; scanned on a serial background queue
// with a generation counter so a slow scan cannot overwrite a newer refresh. Each entry is a plain
// dictionary (status/scripts/commands/calls/missing/report/lastRun), so the cache holds Foundation
// objects only.
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSDictionary *> *compatCache;
@property (nonatomic) dispatch_queue_t compatQueue;
@property (nonatomic) NSUInteger compatGeneration;
@property (nonatomic) BOOL compatColumnAdded;
// Phase 3: mod identifier -> native-binary classification, so painting a status row does not walk
// the mod's tree again. Dropped whenever the mod set or a mod's files change (reloadMods).
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSDictionary *> *binaryReportCache;
@property (nonatomic, copy) NSDictionary<NSString *, NSString *> *lootNotes;  // lowercase plugin -> LOOT notes
@property (nonatomic, copy) NSDictionary<NSString *, NSDictionary *> *lootUserRules;  // userlist.json cache
@property (nonatomic) NSInteger renameRow;
// Phase 3C: instant search. Each array maps a visible table row to a real index into self.mods /
// self.plugins; an empty search field means "identity" (see rebuildFilteredIndices).
@property (nonatomic, strong) NSArray<NSNumber *> *filteredModIndices;
@property (nonatomic, strong) NSArray<NSNumber *> *filteredPluginIndices;
@property (nonatomic, copy) NSString *modFilter;
@property (nonatomic, copy) NSString *pluginFilter;
@property (nonatomic, strong) NSSearchField *modsSearchField;
@property (nonatomic, strong) NSSearchField *pluginsSearchField;
// Phase 3C: per-profile saves & INI isolation, persisted in the active profile's modlist.json.
@property (nonatomic) BOOL profileSpecificSaves;
@property (nonatomic) BOOL profileSpecificIni;
// ReShade strip: per-profile preset, persisted as "reshadePreset" in the profile's modlist.json.
@property (nonatomic, copy) NSString *reshadePreset;          // stored form (see FNVStoredReShadePreset)
@property (nonatomic) BOOL reshadePresetKeyPresent;           // the modlist.json carries the key
@property (nonatomic, strong) NSPopUpButton *reshadePopup;
@property (nonatomic, strong) NSPopUpButton *reshadeActionsPopup;
@property (nonatomic, strong) NSTextField *reshadeHintLabel;
@property (nonatomic) BOOL busy;         // a Nexus download / update check is running
@property (nonatomic) BOOL closed;
@end

@implementation FNVModManagerWindow

#pragma mark Lifecycle

- (instancetype)initWithGameDir:(NSString *)gameDir gameRoot:(NSURL *)gameRoot userDir:(NSURL *)userDir {
    self = [super init];
    if (!self) return nil;
    _gameDir = [gameDir copy] ?: @"FalloutNV";
    _gameRoot = gameRoot ?: [FNVModManager defaultGameRootForGameDir:_gameDir];
    _userDir = userDir ?: [FNVModManager defaultUserDirForGameDir:_gameDir];
    NSURL *storage = [FNVModManager modsStorageRootForGameDir:_gameDir];
    _storageRoot = storage.path;
    _modsDir = [_storageRoot stringByAppendingPathComponent:@"mods"];
    _overwriteDir = [_storageRoot stringByAppendingPathComponent:@"overwrite"];
    FNVEnsureProfileLayout(_storageRoot, _gameDir, _userDir);
    _activeProfile = FNVActiveProfileName(_storageRoot);
    _modlistPath = FNVProfileModlistPath(_storageRoot, _activeProfile);
    _mods = [NSMutableArray array];
    _manualPlugins = [NSMutableArray array];
    _plugins = [NSMutableArray array];
    _conflictOwners = [NSMutableDictionary dictionary];
    _modsById = [NSMutableDictionary dictionary];
    _modFileLists = [NSMutableArray array];
    _pluginInfoCache = [NSMutableDictionary dictionary];
    // Phase 3: one serial queue for compatibility scans, so the extension's lazily built command
    // registry is only ever walked by one thread (fme_macbeth_compat_scan_plugin serialises too).
    _compatCache = [NSMutableDictionary dictionary];
    _binaryReportCache = [NSMutableDictionary dictionary];
    _compatQueue = dispatch_queue_create("com.macbeth.modmanager.fme-compat",
                                         DISPATCH_QUEUE_SERIAL);
    _renameRow = -1;
    _filteredModIndices = @[];
    _filteredPluginIndices = @[];
    _modFilter = @"";
    _pluginFilter = @"";
    _archiveInvalidation = FNVDefaultArchiveInvalidation(_gameDir);
    [self loadState];
    return self;
}

- (NSWindow *)makeWindow {
    NSRect frame = NSMakeRect(0, 0, 900, 560);
    NSWindow *window = [[NSWindow alloc] initWithContentRect:frame
                                                   styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                                              NSWindowStyleMaskResizable | NSWindowStyleMaskMiniaturizable)
                                                     backing:NSBackingStoreBuffered
                                                       defer:NO];
    window.title = [NSString stringWithFormat:@"%@ — Mods", self.gameDir];
    window.minSize = NSMakeSize(760, 460);
    window.releasedWhenClosed = NO;
    window.delegate = self;
    self.window = window;
    // Accept archives dropped anywhere on the manager window, not just on the mods table.
    [window registerForDraggedTypes:@[NSPasteboardTypeFileURL]];
    // An nxm:// link opened while this window is up is handled live (see +handleNxmURL:...).
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(nxmURLNotification:)
                                               name:FNVModManagerNxmURLNotification
                                             object:nil];

    NSView *content = window.contentView;
    content.autoresizesSubviews = YES;

    // --- top bar ------------------------------------------------------------------------------
    NSView *topBar = [[NSView alloc] initWithFrame:NSMakeRect(0, frame.size.height - 44, frame.size.width, 44)];
    topBar.autoresizingMask = NSViewWidthSizable | NSViewMinYMargin;
    [content addSubview:topBar];

    NSButton *installButton = [NSButton buttonWithTitle:@"+ Install…" target:self action:@selector(installArchiveClicked:)];
    installButton.frame = NSMakeRect(12, 7, 96, 30);
    installButton.toolTip = @"Install a mod archive (.zip, .7z, .rar, .tar, .tar.gz, .tar.xz, .tar.bz2, .mpi)";
    [topBar addSubview:installButton];

    NSButton *removeButton = [NSButton buttonWithTitle:@"Remove" target:self action:@selector(removeModClicked:)];
    removeButton.frame = NSMakeRect(112, 7, 66, 30);
    [topBar addSubview:removeButton];

    NSButton *refreshButton = [NSButton buttonWithTitle:@"Refresh" target:self action:@selector(refreshClicked:)];
    refreshButton.frame = NSMakeRect(182, 7, 64, 30);
    [topBar addSubview:refreshButton];

    // Nexus actions live in a pull-down NSPopUpButton for the same reason as Profiles… below: only
    // a real NSControl inside the modal window fires reliably under [NSApp runModalForWindow:].
    self.nexusPopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(250, 8, 84, 26) pullsDown:YES];
    self.nexusPopup.toolTip = @"Download from an nxm:// link or URL, check installed mods for updates, "
                              @"open the downloads folder, or store your Nexus API key.";
    NSMenu *nexusMenu = self.nexusPopup.menu;
    nexusMenu.autoenablesItems = NO;
    [self.nexusPopup addItemWithTitle:@"Nexus…"];   // item 0: the pull-down title
    NSMenuItem *nxmItem = [nexusMenu addItemWithTitle:@"Download from NXM / URL..."
                                               action:NULL
                                        keyEquivalent:@""];
    nxmItem.tag = 1;
    NSMenuItem *updateItem = [nexusMenu addItemWithTitle:@"Check for Updates"
                                                  action:NULL
                                           keyEquivalent:@""];
    updateItem.tag = 2;
    NSMenuItem *downloadsItem = [nexusMenu addItemWithTitle:@"Open Downloads Folder"
                                                     action:NULL
                                              keyEquivalent:@""];
    downloadsItem.tag = 3;
    [nexusMenu addItem:[NSMenuItem separatorItem]];
    NSMenuItem *settingsItem = [nexusMenu addItemWithTitle:@"Nexus Settings (API Key)..."
                                                    action:NULL
                                             keyEquivalent:@""];
    settingsItem.tag = 4;
    self.nexusPopup.target = self;
    self.nexusPopup.action = @selector(nexusPopupAction:);
    [topBar addSubview:self.nexusPopup];

    NSTextField *profileLabel = [NSTextField labelWithString:@"Profile:"];
    profileLabel.frame = NSMakeRect(340, 13, 46, 16);
    profileLabel.font = [NSFont systemFontOfSize:12];
    profileLabel.textColor = NSColor.secondaryLabelColor;
    [topBar addSubview:profileLabel];

    self.profilePopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(388, 8, 122, 26) pullsDown:NO];
    self.profilePopup.target = self;
    self.profilePopup.action = @selector(profilePopupChanged:);
    self.profilePopup.toolTip = @"Active mod profile. Profiles share the mods folder but keep their own "
                                @"modlist.json and plugins.txt.";
    [topBar addSubview:self.profilePopup];
    [self refreshProfilePopup];

    // A pull-down NSPopUpButton is a real NSControl inside the modal window, so its items always
    // fire under [NSApp runModalForWindow:] (a detached popUpMenuPositioningItem: menu does not).
    self.profilesActionPopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(514, 8, 86, 26)
                                                          pullsDown:YES];
    self.profilesActionPopup.toolTip = @"Create, clone, rename or delete mod profiles";
    NSMenu *profilesMenu = self.profilesActionPopup.menu;
    profilesMenu.autoenablesItems = NO;
    [self.profilesActionPopup addItemWithTitle:@"Profiles…"];   // item 0: the pull-down title
    NSMenuItem *newProfileItem =
        [profilesMenu addItemWithTitle:@"New Profile..." action:NULL keyEquivalent:@""];
    newProfileItem.tag = 1;
    NSMenuItem *cloneProfileItem =
        [profilesMenu addItemWithTitle:@"Clone Current Profile..." action:NULL keyEquivalent:@""];
    cloneProfileItem.tag = 2;
    NSMenuItem *renameProfileItem =
        [profilesMenu addItemWithTitle:@"Rename Profile..." action:NULL keyEquivalent:@""];
    renameProfileItem.tag = 3;
    renameProfileItem.enabled = NO;
    [profilesMenu addItem:[NSMenuItem separatorItem]];
    NSMenuItem *deleteProfileItem =
        [profilesMenu addItemWithTitle:@"Delete Profile..." action:NULL keyEquivalent:@""];
    deleteProfileItem.tag = 4;
    deleteProfileItem.enabled = NO;
    // Phase 3B: portable modlist interchange and third-party list inspection.
    [profilesMenu addItem:[NSMenuItem separatorItem]];
    NSMenuItem *exportModlistItem =
        [profilesMenu addItemWithTitle:@"Export Modlist (.macbethlist)..." action:NULL keyEquivalent:@""];
    exportModlistItem.tag = 10;
    NSMenuItem *importModlistItem =
        [profilesMenu addItemWithTitle:@"Import Modlist (.macbethlist)..." action:NULL keyEquivalent:@""];
    importModlistItem.tag = 11;
    NSMenuItem *inspectModlistItem =
        [profilesMenu addItemWithTitle:@"Inspect Wabbajack / Collection..." action:NULL keyEquivalent:@""];
    inspectModlistItem.tag = 12;
    // Phase 3C: per-profile save-game and INI isolation.
    [profilesMenu addItem:[NSMenuItem separatorItem]];
    NSMenuItem *profileSettingsItem =
        [profilesMenu addItemWithTitle:@"Profile Settings..." action:NULL keyEquivalent:@""];
    profileSettingsItem.tag = 5;
    self.profilesActionPopup.target = self;
    self.profilesActionPopup.action = @selector(profilesPopupAction:);
    [topBar addSubview:self.profilesActionPopup];

    NSTextField *summary = [NSTextField labelWithString:@""];
    summary.frame = NSMakeRect(606, 13, frame.size.width - 606 - 14, 18);
    summary.alignment = NSTextAlignmentRight;
    summary.textColor = NSColor.secondaryLabelColor;
    summary.font = [NSFont systemFontOfSize:12];
    summary.autoresizingMask = NSViewWidthSizable | NSViewMinXMargin;
    [topBar addSubview:summary];
    self.summaryLabel = summary;
    [self refreshProfilePopup];   // syncs the Profiles… pull-down's enabled states

    NSBox *topSeparator = [[NSBox alloc] initWithFrame:NSMakeRect(0, 0, frame.size.width, 1)];
    topSeparator.boxType = NSBoxSeparator;
    topSeparator.autoresizingMask = NSViewWidthSizable | NSViewMaxYMargin;
    [topBar addSubview:topSeparator];

    // --- ReShade strip: 36pt, full width, directly beneath the top bar -------------------------
    NSView *reshadeStrip = [[NSView alloc] initWithFrame:NSMakeRect(0, frame.size.height - 44 - 36, frame.size.width, 36)];
    reshadeStrip.autoresizingMask = NSViewWidthSizable | NSViewMinYMargin;
    [content addSubview:reshadeStrip];

    NSTextField *reshadeLabel = [NSTextField labelWithString:@"ReShade:"];
    reshadeLabel.frame = NSMakeRect(12, 10, 60, 16);
    reshadeLabel.font = [NSFont systemFontOfSize:12];
    [reshadeStrip addSubview:reshadeLabel];

    self.reshadePopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(72, 5, 210, 26) pullsDown:NO];
    self.reshadePopup.target = self;
    self.reshadePopup.action = @selector(reshadePresetPopupChanged:);
    [reshadeStrip addSubview:self.reshadePopup];

    // Pull-down (see the Profiles… popup): item 0 is the title, the rest are the actions.
    self.reshadeActionsPopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(290, 5, 106, 26) pullsDown:YES];
    self.reshadeActionsPopup.toolTip = @"Import presets and shader packs, open the ReShade folders, "
                                       @"or download a shader pack.";
    NSMenu *reshadeMenu = self.reshadeActionsPopup.menu;
    reshadeMenu.autoenablesItems = NO;
    [self.reshadeActionsPopup addItemWithTitle:@"ReShade…"];
    NSArray<NSArray *> *reshadeActions = @[
        @[@"Import Preset / Shader Pack (.ini, .zip)…", @1],
        @[@"Open Shaders Folder", @2],
        @[@"Open Presets Folder", @3],
        @[@"Refresh Presets", @4],
        @[@"-", @0],
        @[@"Download Standard Shaders (crosire)…", @10],
        @[@"Download SweetFX Shaders…", @11],
        @[@"Download qUINT Shaders…", @12],
    ];
    for (NSArray *spec in reshadeActions) {
        if ([spec[0] isEqualToString:@"-"]) {
            [reshadeMenu addItem:[NSMenuItem separatorItem]];
            continue;
        }
        NSMenuItem *item = [reshadeMenu addItemWithTitle:spec[0] action:NULL keyEquivalent:@""];
        item.tag = [spec[1] integerValue];
    }
    self.reshadeActionsPopup.target = self;
    self.reshadeActionsPopup.action = @selector(reshadeActionsPopupAction:);
    [reshadeStrip addSubview:self.reshadeActionsPopup];

    self.reshadeHintLabel = [NSTextField labelWithString:@""];
    self.reshadeHintLabel.frame = NSMakeRect(406, 10, frame.size.width - 406 - 14, 16);
    self.reshadeHintLabel.alignment = NSTextAlignmentRight;
    self.reshadeHintLabel.font = [NSFont systemFontOfSize:11];
    self.reshadeHintLabel.textColor = NSColor.secondaryLabelColor;
    self.reshadeHintLabel.autoresizingMask = NSViewWidthSizable;
    [reshadeStrip addSubview:self.reshadeHintLabel];

    NSBox *reshadeSeparator = [[NSBox alloc] initWithFrame:NSMakeRect(0, 0, frame.size.width, 1)];
    reshadeSeparator.boxType = NSBoxSeparator;
    reshadeSeparator.autoresizingMask = NSViewWidthSizable | NSViewMaxYMargin;
    [reshadeStrip addSubview:reshadeSeparator];
    [self refreshReShadePopup];

    // --- bottom bar ---------------------------------------------------------------------------
    NSView *bottomBar = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, frame.size.width, 44)];
    bottomBar.autoresizingMask = NSViewWidthSizable | NSViewMaxYMargin;
    [content addSubview:bottomBar];

    NSBox *bottomSeparator = [[NSBox alloc] initWithFrame:NSMakeRect(0, 43, frame.size.width, 1)];
    bottomSeparator.boxType = NSBoxSeparator;
    bottomSeparator.autoresizingMask = NSViewWidthSizable | NSViewMinYMargin;
    [bottomBar addSubview:bottomSeparator];

    NSButton *archiveCheck = [NSButton checkboxWithTitle:@"Auto Archive Invalidation" target:self action:@selector(archiveInvalidationToggled:)];
    archiveCheck.frame = NSMakeRect(14, 12, 186, 20);
    archiveCheck.state = self.archiveInvalidation ? NSControlStateValueOn : NSControlStateValueOff;
    archiveCheck.toolTip = @"Loose mod files override vanilla BSAs and older archive entries (bInvalidateOlderFiles).";
    [bottomBar addSubview:archiveCheck];
    self.archiveInvalidationCheck = archiveCheck;

    // Right-aligned action cluster. Positions are laid out for the 900pt default width and
    // shift left with NSViewMinXMargin; at the 760pt minimum the overwrite button starts at
    // x=242, safely right of the 200pt-wide archive checkbox.
    // Pull-down NSPopUpButton (see the Profiles… popup above): item 0 is the title, the rest are
    // the actions. Enabled states are refreshed in updateSummary via updateOverwriteButton.
    self.overwritePopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(374, 8, 124, 26)
                                                     pullsDown:YES];
    self.overwritePopup.toolTip = @"Files the game wrote into Data/ at runtime (copy-on-write). Open the folder, "
                                  @"turn it into a mod, or clear it.";
    self.overwritePopup.autoresizingMask = NSViewMinXMargin;
    NSMenu *overwriteMenu = self.overwritePopup.menu;
    overwriteMenu.autoenablesItems = NO;
    [self.overwritePopup addItemWithTitle:@"Overwrite"];   // item 0: the pull-down title
    NSMenuItem *openOverwriteItem =
        [overwriteMenu addItemWithTitle:@"Open Overwrite Folder" action:NULL keyEquivalent:@""];
    openOverwriteItem.tag = 1;
    [overwriteMenu addItem:[NSMenuItem separatorItem]];
    NSMenuItem *createOverwriteItem =
        [overwriteMenu addItemWithTitle:@"Create Mod from Overwrite..." action:NULL keyEquivalent:@""];
    createOverwriteItem.tag = 2;
    createOverwriteItem.enabled = NO;
    NSMenuItem *clearOverwriteItem =
        [overwriteMenu addItemWithTitle:@"Clear Overwrite..." action:NULL keyEquivalent:@""];
    clearOverwriteItem.tag = 3;
    clearOverwriteItem.enabled = NO;
    self.overwritePopup.target = self;
    self.overwritePopup.action = @selector(overwritePopupAction:);
    [bottomBar addSubview:self.overwritePopup];

    NSButton *exploreButton = [NSButton buttonWithTitle:@"Explore Game Data" target:self action:@selector(exploreGameDataClicked:)];
    exploreButton.frame = NSMakeRect(506, 7, 140, 30);
    exploreButton.autoresizingMask = NSViewMinXMargin;
    [bottomBar addSubview:exploreButton];

    NSButton *openModsButton = [NSButton buttonWithTitle:@"Open Mods Folder" target:self action:@selector(openModsFolderClicked:)];
    openModsButton.frame = NSMakeRect(654, 7, 138, 30);
    openModsButton.autoresizingMask = NSViewMinXMargin;
    [bottomBar addSubview:openModsButton];

    NSButton *doneButton = [NSButton buttonWithTitle:@"Done" target:self action:@selector(doneClicked:)];
    doneButton.frame = NSMakeRect(frame.size.width - 14 - 86, 7, 86, 30);
    doneButton.keyEquivalent = @"\r";
    doneButton.autoresizingMask = NSViewMinXMargin;
    [bottomBar addSubview:doneButton];

    // --- split view ---------------------------------------------------------------------------
    CGFloat splitHeight = frame.size.height - 44 - 44 - 36;   // 36pt ReShade strip above the bottom bar
    NSSplitView *split = [[NSSplitView alloc] initWithFrame:NSMakeRect(0, 44, frame.size.width, splitHeight)];
    split.vertical = YES;
    split.dividerStyle = NSSplitViewDividerStyleThin;
    split.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [content addSubview:split];

    NSView *leftPane = [self makeModsPane:NSMakeRect(0, 0, 470, splitHeight)];
    NSView *rightPane = [self makePluginsPane:NSMakeRect(0, 0, frame.size.width - 470 - 1, splitHeight)];
    [split addSubview:leftPane];
    [split addSubview:rightPane];
    [split setHoldingPriority:260 forSubviewAtIndex:0];
    [split adjustSubviews];

    [self reloadMods];
    [self reloadPlugins];
    [window center];
    return window;
}

- (NSView *)makeModsPane:(NSRect)frame {
    NSView *pane = [[NSView alloc] initWithFrame:frame];
    pane.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;

    NSTextField *title = [NSTextField labelWithString:@"Mods — Priority Order (bottom / higher # wins)"];
    title.frame = NSMakeRect(12, frame.size.height - 26, frame.size.width - 24 - 162, 18);
    title.font = [NSFont systemFontOfSize:11 weight:NSFontWeightSemibold];
    title.textColor = NSColor.secondaryLabelColor;
    title.autoresizingMask = NSViewWidthSizable | NSViewMinYMargin;
    title.lineBreakMode = NSLineBreakByTruncatingTail;
    [pane addSubview:title];

    // Phase 3C: instant search. It filters the *view*; the real priority order is untouched.
    NSSearchField *search = [[NSSearchField alloc] initWithFrame:
        NSMakeRect(frame.size.width - 162, frame.size.height - 28, 150, 22)];
    search.placeholderString = @"Filter mods...";
    search.toolTip = @"Filter the mod list by name or folder id (reordering is disabled while filtering)";
    search.target = self;
    search.action = @selector(modSearchChanged:);
    search.autoresizingMask = NSViewMinXMargin | NSViewMinYMargin;
    [pane addSubview:search];
    self.modsSearchField = search;

    NSTableView *table = [self makeTableWithColumns:@[
        @[@"check", @"✓", @34.0],
        @[@"index", @"#", @34.0],
        @[@"name", @"Mod Name", @250.0],
        @[@"status", @"Status", @100.0],
    ]];
    table.tag = 1;
    table.allowsMultipleSelection = NO;
    [table registerForDraggedTypes:@[kFNVModRowDragType, NSPasteboardTypeFileURL]];
    [table setDraggingSourceOperationMask:NSDragOperationMove forLocal:YES];
    [table setDraggingSourceOperationMask:NSDragOperationCopy forLocal:NO];
    self.modsTable = table;

    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(12, 40, frame.size.width - 24, frame.size.height - 26 - 40 - 6)];
    scroll.hasVerticalScroller = YES;
    scroll.autohidesScrollers = YES;
    scroll.borderType = NSBezelBorder;
    scroll.documentView = table;
    table.autoresizingMask = NSViewWidthSizable;
    scroll.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [pane addSubview:scroll];

    NSButton *up = [NSButton buttonWithTitle:@"Move Up" target:self action:@selector(moveModUpClicked:)];
    up.frame = NSMakeRect(12, 6, 100, 28);
    up.autoresizingMask = NSViewMaxYMargin;
    [pane addSubview:up];

    NSButton *down = [NSButton buttonWithTitle:@"Move Down" target:self action:@selector(moveModDownClicked:)];
    down.frame = NSMakeRect(118, 6, 110, 28);
    down.autoresizingMask = NSViewMaxYMargin;
    [pane addSubview:down];

    NSTextField *hint = [NSTextField labelWithString:@"Drag to reorder · drop an archive to install"];
    hint.frame = NSMakeRect(238, 12, frame.size.width - 250, 16);
    hint.font = [NSFont systemFontOfSize:10];
    hint.textColor = NSColor.tertiaryLabelColor;
    hint.autoresizingMask = NSViewWidthSizable | NSViewMaxYMargin;
    [pane addSubview:hint];

    [table setMenu:[self makeModsMenu]];
    return pane;
}

- (NSView *)makePluginsPane:(NSRect)frame {
    NSView *pane = [[NSView alloc] initWithFrame:frame];
    pane.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;

    NSTextField *title = [NSTextField labelWithString:@"Plugins — Load Order (plugins.txt)"];
    title.frame = NSMakeRect(12, frame.size.height - 26, frame.size.width - 24 - 162, 18);
    title.font = [NSFont systemFontOfSize:11 weight:NSFontWeightSemibold];
    title.textColor = NSColor.secondaryLabelColor;
    title.autoresizingMask = NSViewWidthSizable | NSViewMinYMargin;
    title.lineBreakMode = NSLineBreakByTruncatingTail;
    [pane addSubview:title];

    // Phase 3C: instant search over plugin name and origin.
    NSSearchField *search = [[NSSearchField alloc] initWithFrame:
        NSMakeRect(frame.size.width - 162, frame.size.height - 28, 150, 22)];
    search.placeholderString = @"Filter plugins...";
    search.toolTip = @"Filter the load order by plugin name (reordering is disabled while filtering)";
    search.target = self;
    search.action = @selector(pluginSearchChanged:);
    search.autoresizingMask = NSViewMinXMargin | NSViewMinYMargin;
    [pane addSubview:search];
    self.pluginsSearchField = search;

    // Phase 3: the script-compatibility column only exists in a build that can actually scan plugins
    // (Fallout: New Vegas without --legacy-script-ext). Every other game keeps this table exactly as
    // it was: same columns, same widths, same behaviour.
    BOOL hasCompat = fme_macbeth_compat_available() != 0;
    NSMutableArray<NSArray *> *pluginColumns = [@[
        @[@"check", @"✓", @30.0],
        @[@"index", @"Index", @42.0],
        @[@"name", @"Plugin", hasCompat ? @136.0 : @190.0],
        @[@"origin", @"Origin", hasCompat ? @84.0 : @120.0],
    ] mutableCopy];
    if (hasCompat) {
        [pluginColumns addObject:@[@"compat", @"Scripts", @64.0]];
        self.compatColumnAdded = YES;
    }
    NSTableView *table = [self makeTableWithColumns:pluginColumns];
    table.tag = 2;
    table.allowsMultipleSelection = NO;
    [table registerForDraggedTypes:@[kFNVPluginRowDragType]];
    [table setDraggingSourceOperationMask:NSDragOperationMove forLocal:YES];
    self.pluginsTable = table;

    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(12, 54, frame.size.width - 24, frame.size.height - 26 - 54 - 6)];
    scroll.hasVerticalScroller = YES;
    scroll.hasHorizontalScroller = YES;
    scroll.autohidesScrollers = YES;
    scroll.borderType = NSBezelBorder;
    scroll.documentView = table;
    table.autoresizingMask = NSViewWidthSizable;
    scroll.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [table sizeToFit];
    [pane addSubview:scroll];

    // Two compact rows: everything fits at the 760pt minimum window width (right pane ~289pt).
    NSButton *up = [NSButton buttonWithTitle:@"↑" target:self action:@selector(movePluginUpClicked:)];
    up.frame = NSMakeRect(12, 26, 30, 24);
    up.autoresizingMask = NSViewMaxYMargin;
    up.toolTip = @"Move the selected plugin up one position";
    [pane addSubview:up];

    NSButton *down = [NSButton buttonWithTitle:@"↓" target:self action:@selector(movePluginDownClicked:)];
    down.frame = NSMakeRect(46, 26, 30, 24);
    down.autoresizingMask = NSViewMaxYMargin;
    down.toolTip = @"Move the selected plugin down one position";
    [pane addSubview:down];

    NSButton *sortButton = [NSButton buttonWithTitle:@"Sort Plugins" target:self action:@selector(sortPluginsClicked:)];
    sortButton.frame = NSMakeRect(80, 26, 96, 24);
    sortButton.autoresizingMask = NSViewMaxYMargin;
    sortButton.toolTip = @"Sort automatically: LOOT masterlist (when cached) + TES4 master dependencies + official DLC order";
    [pane addSubview:sortButton];

    NSButton *updateButton = [NSButton buttonWithTitle:@"Update LOOT" target:self action:@selector(updateLootClicked:)];
    updateButton.frame = NSMakeRect(180, 26, 96, 24);
    updateButton.autoresizingMask = NSViewMaxYMargin;
    updateButton.toolTip = @"Download the latest LOOT v0.26 masterlist for this game";
    [pane addSubview:updateButton];

    NSButton *addManual = [NSButton buttonWithTitle:@"+ Manual..." target:self action:@selector(addManualPluginClicked:)];
    addManual.frame = NSMakeRect(12, 2, 90, 22);
    addManual.autoresizingMask = NSViewMaxXMargin | NSViewMaxYMargin;
    addManual.toolTip = @"Add a plugin filename (for example CustomMod.esp) that is not part of a managed archive.";
    [pane addSubview:addManual];

    NSTextField *hint = [NSTextField labelWithString:@"Drag to reorder · ↑↓ move one row"];
    hint.frame = NSMakeRect(108, 6, frame.size.width - 120, 14);
    hint.font = [NSFont systemFontOfSize:10];
    hint.textColor = NSColor.tertiaryLabelColor;
    hint.lineBreakMode = NSLineBreakByTruncatingTail;
    hint.autoresizingMask = NSViewWidthSizable | NSViewMaxYMargin;
    [pane addSubview:hint];

    [table setMenu:[self makePluginsMenu]];
    return pane;
}

- (NSTableView *)makeTableWithColumns:(NSArray<NSArray *> *)columns {
    NSTableView *table = [[NSTableView alloc] initWithFrame:NSMakeRect(0, 0, 100, 100)];
    table.usesAlternatingRowBackgroundColors = YES;
    table.rowHeight = 22;
    table.allowsColumnReordering = NO;
    table.allowsColumnResizing = YES;
    table.dataSource = self;
    table.delegate = self;
    table.columnAutoresizingStyle = NSTableViewUniformColumnAutoresizingStyle;
    table.autoresizingMask = NSViewWidthSizable;
    for (NSArray *spec in columns) {
        NSTableColumn *column = [[NSTableColumn alloc] initWithIdentifier:spec[0]];
        column.title = spec[1];
        column.width = [spec[2] doubleValue];
        column.minWidth = 26;
        [table addTableColumn:column];
    }
    if (columns.count > 0) table.headerView = [[NSTableHeaderView alloc] init];
    return table;
}

#pragma mark State

- (void)loadState {
    NSFileManager *fm = NSFileManager.defaultManager;
    FNVEnsureProfileLayout(self.storageRoot, self.gameDir, self.userDir);
    if (self.activeProfile.length == 0) self.activeProfile = FNVActiveProfileName(self.storageRoot);
    self.modlistPath = FNVProfileModlistPath(self.storageRoot, self.activeProfile);
    [fm createDirectoryAtPath:self.modsDir withIntermediateDirectories:YES attributes:nil error:NULL];
    [fm createDirectoryAtPath:self.overwriteDir withIntermediateDirectories:YES attributes:nil error:NULL];
    [fm createDirectoryAtPath:self.modlistPath.stringByDeletingLastPathComponent
  withIntermediateDirectories:YES
                   attributes:nil
                        error:NULL];

    NSDictionary *json = FNVLoadModlist(self.modlistPath) ?: @{};
    self.archiveInvalidation = FNVModlistArchiveInvalidation(json, self.gameDir);
    self.profileSpecificSaves = json[@"profileSpecificSaves"] ? [json[@"profileSpecificSaves"] boolValue] : NO;
    self.profileSpecificIni = json[@"profileSpecificIni"] ? [json[@"profileSpecificIni"] boolValue] : NO;
    NSString *storedPreset = FNVStoredReShadeValue(json);
    self.reshadePresetKeyPresent = (storedPreset != nil);
    self.reshadePreset = storedPreset ?: @"";

    [self.mods removeAllObjects];
    [self.modsById removeAllObjects];
    for (NSDictionary *item in FNVJSONModArray(json)) {
        NSString *identifier = item[@"id"];
        if (![identifier isKindOfClass:NSString.class] || identifier.length == 0) continue;
        FNVModEntry *entry = [[FNVModEntry alloc] init];
        entry.identifier = identifier;
        NSString *name = item[@"name"];
        entry.name = [name isKindOfClass:NSString.class] && name.length ? name : identifier;
        NSString *archive = item[@"archive"];
        entry.archive = [archive isKindOfClass:NSString.class] ? archive : @"";
        NSString *stamp = item[@"installedAt"];
        entry.installedAt = [stamp isKindOfClass:NSString.class] ? stamp : @"";
        entry.enabled = item[@"enabled"] ? [item[@"enabled"] boolValue] : YES;
        entry.hasX86Dll = item[@"hasX86Dll"] ? [item[@"hasX86Dll"] boolValue] : NO;
        NSString *archivePath = item[@"archivePath"];
        entry.archivePath = [archivePath isKindOfClass:NSString.class] ? archivePath : @"";
        id nexusModId = item[@"nexusModId"];
        entry.nexusModId = [nexusModId respondsToSelector:@selector(integerValue)]
            ? [nexusModId integerValue] : 0;
        id nexusFileId = item[@"nexusFileId"];
        entry.nexusFileId = [nexusFileId respondsToSelector:@selector(integerValue)]
            ? [nexusFileId integerValue] : 0;
        NSString *version = item[@"version"];
        entry.version = [version isKindOfClass:NSString.class] ? version : @"";
        NSString *author = item[@"author"];
        entry.author = [author isKindOfClass:NSString.class] ? author : @"";
        NSDictionary *choices = item[@"fomodChoices"];
        entry.fomodChoices = [choices isKindOfClass:NSDictionary.class] && choices.count ? choices : nil;
        entry.isSeparator = item[@"separator"] ? [item[@"separator"] boolValue] : NO;
        if (entry.nexusModId == 0) {
            NSString *archiveName = entry.archivePath.length ? entry.archivePath.lastPathComponent
                                                             : entry.archive;
            entry.nexusModId = [FNVNexusClient guessModIdFromArchiveFilename:archiveName];
        }
        [self.mods addObject:entry];
        self.modsById[identifier.lowercaseString] = entry;
    }

    [self reconcileSharedModsWithMetadata:[self metadataByModIdentifierFromOtherProfiles]];

    [self.manualPlugins removeAllObjects];
    [self.manualPlugins addObjectsFromArray:FNVJSONStringArray(json, @"manualPlugins")];
}

// Metadata for every mod known to another profile, keyed by lowercase identifier. Used when the
// active profile does not list a mod that already exists in the shared mods/ directory.
- (NSDictionary<NSString *, NSDictionary *> *)metadataByModIdentifierFromOtherProfiles {
    NSMutableDictionary<NSString *, NSDictionary *> *out = [NSMutableDictionary dictionary];
    for (NSString *profile in FNVListProfiles(self.storageRoot)) {
        if ([profile caseInsensitiveCompare:self.activeProfile ?: @""] == NSOrderedSame) continue;
        NSDictionary *json = FNVLoadModlist(FNVProfileModlistPath(self.storageRoot, profile));
        for (NSDictionary *item in FNVJSONModArray(json)) {
            NSString *identifier = item[@"id"];
            if (![identifier isKindOfClass:NSString.class] || identifier.length == 0) continue;
            if (out[identifier.lowercaseString]) continue;
            out[identifier.lowercaseString] = item;
        }
    }
    return out;
}

// Mods live in one shared mods/ directory, so a mod installed while another profile was active is
// present on disk but absent from this profile's modlist.json. Discover those directories and add
// them disabled, so any profile can enable already-installed mods without re-extracting.
- (void)reconcileSharedModsWithMetadata:(NSDictionary<NSString *, NSDictionary *> *)metadata {
    NSArray<NSString *> *leaves = [NSFileManager.defaultManager contentsOfDirectoryAtPath:self.modsDir
                                                                                   error:NULL];
    leaves = [(leaves ?: @[]) sortedArrayUsingSelector:@selector(caseInsensitiveCompare:)];
    if (leaves.count == 0) return;

    for (NSString *leaf in leaves) {
        if ([leaf hasPrefix:@"."]) continue;
        NSString *dir = [self.modsDir stringByAppendingPathComponent:leaf];
        if (!FNVIsDirectory(dir)) continue;
        if (self.modsById[leaf.lowercaseString]) continue;

        NSDictionary *known = metadata[leaf.lowercaseString];
        FNVModEntry *entry = [[FNVModEntry alloc] init];
        entry.identifier = leaf;
        NSString *name = [known[@"name"] isKindOfClass:NSString.class] ? known[@"name"] : nil;
        entry.name = name.length ? name : leaf;
        NSString *archive = [known[@"archive"] isKindOfClass:NSString.class] ? known[@"archive"] : nil;
        entry.archive = archive ?: @"";
        NSString *stamp = [known[@"installedAt"] isKindOfClass:NSString.class] ? known[@"installedAt"] : nil;
        entry.installedAt = stamp ?: @"";
        entry.enabled = NO;   // discovered, never silently activated in this profile
        entry.hasX86Dll = known[@"hasX86Dll"] ? [known[@"hasX86Dll"] boolValue] : FNVTreeContainsDLL(dir);
        NSDictionary *knownChoices = known[@"fomodChoices"];
        entry.fomodChoices = [knownChoices isKindOfClass:NSDictionary.class] && knownChoices.count
            ? knownChoices : nil;
        NSString *archivePath = known[@"archivePath"];
        entry.archivePath = [archivePath isKindOfClass:NSString.class] ? archivePath : @"";
        id nexusModId = known[@"nexusModId"];
        entry.nexusModId = [nexusModId respondsToSelector:@selector(integerValue)]
            ? [nexusModId integerValue] : 0;
        id nexusFileId = known[@"nexusFileId"];
        entry.nexusFileId = [nexusFileId respondsToSelector:@selector(integerValue)]
            ? [nexusFileId integerValue] : 0;
        NSString *version = known[@"version"];
        entry.version = [version isKindOfClass:NSString.class] ? version : @"";
        NSString *author = known[@"author"];
        entry.author = [author isKindOfClass:NSString.class] ? author : @"";
        [self.mods addObject:entry];
        self.modsById[leaf.lowercaseString] = entry;
    }
}

// Serializes one mod entry for modlist.json. The Phase 3B fomodChoices key is emitted only when a
// FOMOD wizard selection was recorded, so older MacBeth builds keep reading the file unchanged.
static NSDictionary *FNVModEntryJSON(FNVModEntry *entry, BOOL enabled) {
    NSMutableDictionary *item = [NSMutableDictionary dictionary];
    item[@"id"] = entry.identifier ?: @"";
    item[@"name"] = entry.name ?: entry.identifier ?: @"";
    item[@"enabled"] = @(enabled);
    item[@"archive"] = entry.archive ?: @"";
    item[@"installedAt"] = entry.installedAt ?: @"";
    item[@"hasX86Dll"] = @(entry.hasX86Dll);
    item[@"archivePath"] = entry.archivePath ?: @"";
    item[@"nexusModId"] = @(entry.nexusModId);
    item[@"nexusFileId"] = @(entry.nexusFileId);
    item[@"version"] = entry.version ?: @"";
    item[@"author"] = entry.author ?: @"";
    if (entry.fomodChoices.count > 0) item[@"fomodChoices"] = entry.fomodChoices;
    if (entry.isSeparator) item[@"separator"] = @YES;   // omitted when false: older files stay valid
    return item;
}

- (void)saveState {
    NSMutableArray<NSDictionary *> *mods = [NSMutableArray array];
    for (FNVModEntry *entry in self.mods) {
        [mods addObject:FNVModEntryJSON(entry, entry.enabled)];
    }
    NSMutableDictionary *json = [@{
        @"version": @1,
        @"archiveInvalidation": @(self.archiveInvalidation),
        @"profileSpecificSaves": @(self.profileSpecificSaves),
        @"profileSpecificIni": @(self.profileSpecificIni),
        @"mods": mods,
        @"manualPlugins": self.manualPlugins ?: @[],
    } mutableCopy];
    // Written once the profile has been configured (an absent key lets FNVApp migrate the legacy default).
    if (self.reshadePresetKeyPresent || self.reshadePreset.length > 0) {
        json[@"reshadePreset"] = self.reshadePreset ?: @"";
    }
    NSError *error = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:json
                                                   options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys
                                                     error:&error];
    if (!data) {
        fprintf(stderr, "[modmgr] could not serialize modlist: %s\n",
                error.localizedDescription.UTF8String ?: "unknown error");
        return;
    }
    [NSFileManager.defaultManager createDirectoryAtPath:self.storageRoot
                            withIntermediateDirectories:YES
                                             attributes:nil
                                                  error:NULL];
    [NSFileManager.defaultManager createDirectoryAtPath:self.modlistPath.stringByDeletingLastPathComponent
                            withIntermediateDirectories:YES
                                             attributes:nil
                                                  error:NULL];
    if (![data writeToFile:self.modlistPath atomically:YES]) {
        fprintf(stderr, "[modmgr] could not write %s\n", self.modlistPath.UTF8String);
    }
}

- (void)savePluginOrder {
    NSMutableArray<NSString *> *enabled = [NSMutableArray array];
    for (FNVPluginRow *row in self.plugins) {
        if (row.enabled) [enabled addObject:row.name];
    }
    if (enabled.count == 0) [enabled addObject:FNVMasterPluginForGameDir(self.gameDir)];
    FNVWritePluginNames(self.gameDir, self.userDir, enabled);

    // Keep the active profile's snapshot in step with the live plugins.txt.
    if (self.activeProfile.length) {
        FNVWritePluginNamesToFile(FNVProfilePluginsPath(self.storageRoot, self.activeProfile), enabled);
    }
}

- (NSArray<NSString *> *)enabledPluginNames {
    NSMutableArray<NSString *> *enabled = [NSMutableArray array];
    for (FNVPluginRow *row in self.plugins) {
        if (row.enabled) [enabled addObject:row.name];
    }
    return enabled;
}

#pragma mark Refresh

// ---- Phase 3C: instant search / filtered row mapping -----------------------------------------
// Every table callback works in *visible* rows and translates through these helpers, so a filtered
// list never mis-addresses a checkbox, a context menu or a drag.
static BOOL FNVIndexOfVisibleRow(NSArray<NSNumber *> *map, NSUInteger total, NSInteger row, NSUInteger *out) {
    if (row < 0) return NO;
    NSUInteger visible = (NSUInteger)row;
    if (map.count == 0 && total == 0) return NO;
    NSUInteger real = 0;
    if (map.count) {
        if (visible >= map.count) return NO;
        real = map[visible].unsignedIntegerValue;
    } else {
        if (visible >= total) return NO;
        real = visible;
    }
    if (real >= total) return NO;
    if (out) *out = real;
    return YES;
}

// True when a search string is active: reordering a filtered view would scramble the real order.
- (BOOL)modsFiltered { return self.modFilter.length > 0; }
- (BOOL)pluginsFiltered { return self.pluginFilter.length > 0; }

- (NSUInteger)visibleModCount {
    return self.modsFiltered ? self.filteredModIndices.count : self.mods.count;
}

- (NSUInteger)visiblePluginCount {
    return self.pluginsFiltered ? self.filteredPluginIndices.count : self.plugins.count;
}

- (NSInteger)realModIndexForVisibleRow:(NSInteger)row {
    NSUInteger real = 0;
    if (!FNVIndexOfVisibleRow(self.filteredModIndices, self.mods.count, row, &real)) return -1;
    return (NSInteger)real;
}

- (NSInteger)realPluginIndexForVisibleRow:(NSInteger)row {
    NSUInteger real = 0;
    if (!FNVIndexOfVisibleRow(self.filteredPluginIndices, self.plugins.count, row, &real)) return -1;
    return (NSInteger)real;
}

// Visible row that currently shows `real`, or -1 when the filter hides it.
- (NSInteger)visibleRowForRealModIndex:(NSInteger)real {
    if (real < 0) return -1;
    if (!self.modsFiltered) return real;
    for (NSUInteger i = 0; i < self.filteredModIndices.count; i++) {
        if ((NSInteger)self.filteredModIndices[i].unsignedIntegerValue == real) return (NSInteger)i;
    }
    return -1;
}

- (NSInteger)visibleRowForRealPluginIndex:(NSInteger)real {
    if (real < 0) return -1;
    if (!self.pluginsFiltered) return real;
    for (NSUInteger i = 0; i < self.filteredPluginIndices.count; i++) {
        if ((NSInteger)self.filteredPluginIndices[i].unsignedIntegerValue == real) return (NSInteger)i;
    }
    return -1;
}

static BOOL FNVSearchMatches(NSString *needle, NSArray<NSString *> *haystacks) {
    if (needle.length == 0) return YES;
    for (NSString *hay in haystacks) {
        if (hay.length == 0) continue;
        if ([hay rangeOfString:needle options:NSCaseInsensitiveSearch].location != NSNotFound) return YES;
    }
    return NO;
}

- (void)rebuildFilteredIndices {
    NSString *modNeedle = self.modFilter ?: @"";
    NSMutableArray<NSNumber *> *mods = [NSMutableArray array];
    if (modNeedle.length == 0) {
        for (NSUInteger i = 0; i < self.mods.count; i++) [mods addObject:@(i)];
    } else {
        for (NSUInteger i = 0; i < self.mods.count; i++) {
            FNVModEntry *entry = self.mods[i];
            if (FNVSearchMatches(modNeedle, @[entry.name ?: @"", entry.identifier ?: @""])) {
                [mods addObject:@(i)];
            }
        }
    }
    self.filteredModIndices = mods;

    NSString *pluginNeedle = self.pluginFilter ?: @"";
    NSMutableArray<NSNumber *> *plugins = [NSMutableArray array];
    if (pluginNeedle.length == 0) {
        for (NSUInteger i = 0; i < self.plugins.count; i++) [plugins addObject:@(i)];
    } else {
        for (NSUInteger i = 0; i < self.plugins.count; i++) {
            FNVPluginRow *row = self.plugins[i];
            if (FNVSearchMatches(pluginNeedle, @[row.name ?: @"", row.origin ?: @""])) {
                [plugins addObject:@(i)];
            }
        }
    }
    self.filteredPluginIndices = plugins;
}

- (void)modSearchChanged:(NSSearchField *)sender {
    self.modFilter = sender.stringValue ?: @"";
    [self rebuildFilteredIndices];
    [self.modsTable reloadData];
}

- (void)pluginSearchChanged:(NSSearchField *)sender {
    self.pluginFilter = sender.stringValue ?: @"";
    [self rebuildFilteredIndices];
    [self.pluginsTable reloadData];
}

- (FNVModEntry *)visibleModAtRow:(NSInteger)row {
    NSInteger real = [self realModIndexForVisibleRow:row];
    return real < 0 ? nil : self.mods[(NSUInteger)real];
}

- (FNVPluginRow *)visiblePluginAtRow:(NSInteger)row {
    NSInteger real = [self realPluginIndexForVisibleRow:row];
    return real < 0 ? nil : self.plugins[(NSUInteger)real];
}

- (FNVModEntry *)modAtRow:(NSInteger)row {
    if (row < 0 || row >= (NSInteger)self.mods.count) return nil;
    return self.mods[(NSUInteger)row];
}

- (FNVPluginRow *)pluginAtRow:(NSInteger)row {
    if (row < 0 || row >= (NSInteger)self.plugins.count) return nil;
    return self.plugins[(NSUInteger)row];
}

// Row under the cursor (context menu) or else the selection, resolved through the active filter.
- (FNVModEntry *)targetedMod {
    NSInteger row = self.modsTable.clickedRow;
    if (row < 0) row = self.modsTable.selectedRow;
    return [self visibleModAtRow:row];
}

- (FNVPluginRow *)targetedPlugin {
    NSInteger row = self.pluginsTable.clickedRow;
    if (row < 0) row = self.pluginsTable.selectedRow;
    return [self visiblePluginAtRow:row];
}

- (NSInteger)targetedModVisibleRow {
    NSInteger row = self.modsTable.clickedRow;
    if (row < 0) row = self.modsTable.selectedRow;
    return row;
}

- (NSInteger)targetedPluginVisibleRow {
    NSInteger row = self.pluginsTable.clickedRow;
    if (row < 0) row = self.pluginsTable.selectedRow;
    return row;
}

// Classification of one mod's native binaries, cached per identifier. An installed mod's files only
// change through install/reinstall/overwrite, all of which reload the list (and clear this cache).
- (NSDictionary *)binaryReportForModEntry:(FNVModEntry *)entry {
    NSString *key = entry.identifier.lowercaseString;
    NSDictionary *cached = key ? self.binaryReportCache[key] : nil;
    if (cached) return cached;
    NSArray<NSString *> *provided = nil;
    NSArray<NSString *> *unprovided = nil;
    BOOL nativeDylib = NO;
    FNVClassifyModBinaries([self modPathForEntry:entry], &provided, &unprovided, &nativeDylib);
    NSDictionary *report = @{@"provided": provided ?: @[], @"unprovided": unprovided ?: @[],
                             @"dylib": @(nativeDylib)};
    if (key) self.binaryReportCache[key] = report;
    return report;
}

- (void)reloadMods {
    [self.binaryReportCache removeAllObjects];   // a mod's files may have just changed
    [self recomputeConflicts];
    [self rebuildFilteredIndices];
    [self.modsTable reloadData];
    [self updateSummary];
}

- (void)updateSummary {
    NSUInteger active = 0, modCount = 0;
    for (FNVModEntry *entry in self.mods) {
        if (entry.isSeparator) continue;          // separators are not mods
        modCount++;
        if (entry.enabled) active++;
    }
    NSUInteger pluginCount = 0;
    for (FNVPluginRow *row in self.plugins) {
        if (row.enabled) pluginCount++;
    }
    self.summaryLabel.stringValue = [NSString stringWithFormat:@"%@ · %lu mods (%lu active) · %lu plugins",
                                     self.activeProfile ?: kFNVDefaultProfileName,
                                     (unsigned long)modCount, (unsigned long)active,
                                     (unsigned long)pluginCount];
    [self updateOverwriteButton];
}

// Titles the overwrite pull-down with the number of runtime files staged under overwrite/ and
// refreshes the enabled state of its actions.
- (void)updateOverwriteButton {
    NSPopUpButton *popup = self.overwritePopup;
    if (!popup) return;
    NSUInteger count = [self overwriteFileCount];
    NSMenuItem *titleItem = popup.numberOfItems > 0 ? [popup itemAtIndex:0] : nil;
    titleItem.title = count > 0 ? [NSString stringWithFormat:@"Overwrite (%lu)", (unsigned long)count]
                               : @"Overwrite";
    for (NSMenuItem *item in popup.menu.itemArray) {
        if (item.tag == 2 || item.tag == 3) item.enabled = count > 0;
    }
    popup.contentTintColor = count > 0 ? NSColor.systemOrangeColor : nil;
    popup.toolTip = count > 0
        ? [NSString stringWithFormat:@"%lu file%@ written by the game under Data/ at runtime. "
                                     @"Click to open, turn into a mod, or clear the folder.",
                                     (unsigned long)count, count == 1 ? @"" : @"s"]
        : @"Runtime files written by the game under Data/ land here (copy-on-write). Click for options.";
}

- (NSUInteger)overwriteFileCount {
    return FNVCountFilesInDirectory(self.overwriteDir);
}

- (NSString *)modPathForEntry:(FNVModEntry *)entry {
    return [self.modsDir stringByAppendingPathComponent:entry.identifier];
}

// Index relative lowercased file paths across enabled mods. Index 0 is the lowest priority and the
// last entry the highest, matching host_vfs_add_mod_dir().
- (void)recomputeConflicts {
    [self.conflictOwners removeAllObjects];
    [self.modFileLists removeAllObjects];
    for (FNVModEntry *entry in self.mods) {
        entry.overwriteCount = 0;
        entry.overwrittenCount = 0;
    }

    NSMutableDictionary<NSString *, NSMutableArray<NSNumber *> *> *owners = [NSMutableDictionary dictionary];
    NSMutableArray<NSArray<NSString *> *> *lists = [NSMutableArray arrayWithCapacity:self.mods.count];
    for (NSUInteger index = 0; index < self.mods.count; index++) {
        FNVModEntry *entry = self.mods[index];
        if (!entry.enabled || entry.isSeparator || !FNVIsDirectory([self modPathForEntry:entry])) {
            [lists addObject:@[]];
            continue;
        }
        NSMutableArray<NSString *> *files = [NSMutableArray array];
        FNVEnumerateFiles([self modPathForEntry:entry], ^(NSString *relPath, NSString *fullPath) {
            (void)fullPath;
            [files addObject:relPath];
        });
        [lists addObject:files];
        for (NSString *rel in files) {
            NSString *key = rel.lowercaseString;
            NSMutableArray<NSNumber *> *list = owners[key];
            if (!list) {
                list = [NSMutableArray array];
                owners[key] = list;
            }
            [list addObject:@(index)];
        }
    }

    for (NSUInteger index = 0; index < lists.count; index++) {
        FNVModEntry *entry = self.mods[index];
        for (NSString *rel in lists[index]) {
            NSArray<NSNumber *> *list = owners[rel.lowercaseString];
            if (list.count < 2) continue;
            for (NSNumber *owner in list) {
                NSUInteger other = owner.unsignedIntegerValue;
                if (other == index) continue;
                if (other < index) entry.overwriteCount++;
                else entry.overwrittenCount++;
            }
        }
    }

    self.modFileLists = lists;
    for (NSString *key in owners) {
        self.conflictOwners[key] = owners[key];
    }
}

- (void)reloadPlugins {
    [self rebuildPluginRows];
    [self validatePlugins];
    [self rebuildFilteredIndices];
    [self.pluginsTable reloadData];
    [self updateSummary];
    [self startCompatibilityScan];
}

#pragma mark - Phase 3: FME script compatibility

// Where FME writes the commands scripts called but the extension does not implement yet. It lives
// with the port's other per-user state (see fme_set_dirs in fme_macbeth_shim.c), not under Data/.
- (NSString *)fmeMissingTsvPath {
    NSString *user = self.userDir.path;
    if (user.length == 0) return nil;
    return [[user stringByAppendingPathComponent:@"My Games"]
        stringByAppendingPathComponent:[NSString stringWithFormat:@"%@/fme_missing.tsv",
                                                                  self.gameDir ?: @"FalloutNV"]];
}

// Cache key for one plugin file: identity, content stamp, and fme_missing.tsv stamp so editing or
// reinstalling a plugin — or finishing a game run that updates fme_missing.tsv — rescans it while a
// mere reorder or toggle does not.
- (NSString *)compatCacheKeyForPluginPath:(NSString *)path {
    if (path.length == 0) return nil;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSDictionary *attributes = [fm attributesOfItemAtPath:path error:NULL];
    if (!attributes) return [path.lowercaseString stringByAppendingString:@"|?"];
    NSString *tsvPath = [self fmeMissingTsvPath];
    NSDictionary *tsvAttr = tsvPath.length ? [fm attributesOfItemAtPath:tsvPath error:NULL] : nil;
    unsigned long long tsvSize = tsvAttr ? tsvAttr.fileSize : 0;
    long long tsvMtime = tsvAttr ? (long long)tsvAttr.fileModificationDate.timeIntervalSince1970 : 0;
    return [NSString stringWithFormat:@"%@|%llu|%lld|%llu|%lld", path.lowercaseString,
            attributes.fileSize, (long long)attributes.fileModificationDate.timeIntervalSince1970,
            tsvSize, tsvMtime];
}

// The scan itself, as a pure function of its arguments: no `self`, no UI state, so it is safe on the
// background queue. Returns nil when the file cannot be read (that result is never cached, so putting
// the plugin in place is noticed on the next reload).
static NSDictionary *FNVScanPluginCompat(NSString *path, NSString *name, NSString *tsvPath) {
    if (path.length == 0) return nil;
    FmeMacbethCompat scan;
    memset(&scan, 0, sizeof scan);
    scan.status = FME_MACBETH_COMPAT_UNAVAILABLE;
    if (!fme_macbeth_compat_scan_plugin(path.fileSystemRepresentation, &scan)) return nil;

    // What the last run actually called and did not get: FME writes it at run time, per mod.
    char lastRun[2048];
    lastRun[0] = 0;
    if (tsvPath.length > 0 && name.length > 0) {
        fme_macbeth_compat_last_run(tsvPath.fileSystemRepresentation, name.UTF8String,
                                    lastRun, sizeof lastRun);
    }
    return @{
        @"status": @(scan.status),
        @"scripts": @(scan.scripts),
        @"commands": @(scan.commands),
        @"calls": @(scan.calls),
        @"missing": @(scan.missing),
        @"missingCalls": @(scan.missing_calls),
        @"report": scan.report[0] ? @(scan.report) : @"",
        @"lastRun": lastRun[0] ? @(lastRun) : @"",
        @"scanned": @YES,
    };
}

// Foreground wrapper: cache hit, else scan and remember the verdict.
- (NSDictionary *)compatEntryForPluginPath:(NSString *)path name:(NSString *)name {
    NSString *key = [self compatCacheKeyForPluginPath:path];
    NSDictionary *cached = key ? self.compatCache[key] : nil;
    if (cached) return cached;
    NSDictionary *entry = FNVScanPluginCompat(path, name, [self fmeMissingTsvPath]);
    if (key && entry) self.compatCache[key] = entry;
    return entry;
}

// Copies one cached verdict onto a row; cheap, so unchanged plugins stay instant on every reload.
- (void)applyCompatEntry:(NSDictionary *)entry toRow:(FNVPluginRow *)row {
    row.compatStatus = entry ? [entry[@"status"] integerValue] : FME_MACBETH_COMPAT_UNAVAILABLE;
    row.compatScripts = [entry[@"scripts"] integerValue];
    row.compatCommands = [entry[@"commands"] integerValue];
    row.compatCalls = [entry[@"calls"] integerValue];
    row.compatMissing = [entry[@"missing"] integerValue];
    row.compatMissingCalls = [entry[@"missingCalls"] integerValue];
    row.compatReport = entry[@"report"];
    row.compatLastRun = entry[@"lastRun"];
    row.compatScanned = [entry[@"scanned"] boolValue];
}

// Shows whatever is already cached (so a reorder never flickers back to "…") and scans the rest on
// the serial background queue, applying the results on the main queue. A generation counter makes a
// superseded batch a no-op, so a quick toggle cannot leave a stale verdict on screen.
- (void)startCompatibilityScan {
    if (self.closed || !fme_macbeth_compat_available()) return;

    self.compatGeneration++;
    NSUInteger generation = self.compatGeneration;

    NSMutableArray<NSArray<NSString *> *> *pending = [NSMutableArray array];
    NSMutableSet<NSString *> *queued = [NSMutableSet set];
    for (FNVPluginRow *row in self.plugins) {
        if (row.path.length == 0) continue;
        NSString *key = [self compatCacheKeyForPluginPath:row.path];
        NSDictionary *cached = key ? self.compatCache[key] : nil;
        if (cached) {
            [self applyCompatEntry:cached toRow:row];
            continue;
        }
        // Several load-order entries can resolve to one file; scan it once.
        NSString *dedupe = key ?: [NSString stringWithFormat:@"%@|%@", row.name ?: @"",
                                                             row.path ?: @""];
        if ([queued containsObject:dedupe]) continue;
        [queued addObject:dedupe];
        [pending addObject:@[row.name ?: @"", row.path ?: @"", key ?: @""]];
    }
    if (self.compatColumnAdded) [self.pluginsTable reloadData];
    if (pending.count == 0) return;

    // Everything the background queue needs is captured here: it never reads `self` off the main
    // thread. The results come back as (key -> entry) and are cached on the main queue.
    NSString *tsvPath = [self fmeMissingTsvPath] ?: @"";
    NSArray<NSArray<NSString *> *> *jobs = pending;
    __weak FNVModManagerWindow *weakSelf = self;
    dispatch_async(self.compatQueue, ^{
        NSMutableDictionary<NSString *, NSDictionary *> *scanned = [NSMutableDictionary dictionary];
        NSMutableSet<NSString *> *failedKeys = [NSMutableSet set];
        for (NSArray<NSString *> *job in jobs) {
            NSDictionary *entry = FNVScanPluginCompat(job[1], job[0], tsvPath);
            NSString *key = job[2].length ? job[2] : [NSString stringWithFormat:@"?%@", job[1]];
            if (entry) scanned[key] = entry;
            else [failedKeys addObject:key];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            FNVModManagerWindow *mainSelf = weakSelf;
            if (!mainSelf) return;
            // A newer refresh superseded this batch: its results are already unwanted.
            if (mainSelf.closed || generation != mainSelf.compatGeneration) return;
            for (NSString *key in scanned) {
                if (!key.length || [key hasPrefix:@"?"]) continue;
                mainSelf.compatCache[key] = scanned[key];
            }
            for (FNVPluginRow *row in mainSelf.plugins) {
                NSString *key = [mainSelf compatCacheKeyForPluginPath:row.path];
                NSDictionary *entry = key ? mainSelf.compatCache[key] : nil;
                if (entry) {
                    [mainSelf applyCompatEntry:entry toRow:row];
                } else if (key && [failedKeys containsObject:key]) {
                    row.compatStatus = FME_MACBETH_COMPAT_UNAVAILABLE;
                    row.compatScanned = YES;
                }
            }
            if (mainSelf.compatColumnAdded) [mainSelf.pluginsTable reloadData];
        });
    });
}

- (FNVTes4Info *)pluginInfoForPath:(NSString *)path {
    if (path.length == 0) return nil;
    NSString *key = path.lowercaseString;
    FNVTes4Info *cached = self.pluginInfoCache[key];
    if (cached) return cached;
    FNVTes4Info *info = FNVReadPluginInfo(path, FNVIsOblivion(self.gameDir));
    self.pluginInfoCache[key] = info;
    return info;
}

- (void)rebuildPluginRows {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *master = FNVMasterPluginForGameDir(self.gameDir);

    NSMutableDictionary<NSString *, NSString *> *originByKey = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSString *> *pathByKey = [NSMutableDictionary dictionary];
    NSMutableArray<NSString *> *discovered = [NSMutableArray array];

    void (^addDiscovered)(NSString *, NSString *) = ^(NSString *path, NSString *origin) {
        NSString *name = path.lastPathComponent;
        if (name.length == 0) return;
        NSString *key = name.lowercaseString;
        if (!pathByKey[key]) {
            [discovered addObject:name];
        }
        pathByKey[key] = path;
        originByKey[key] = origin;
    };

    // Vanilla Data/ first.
    NSString *dataDir = [self.gameRoot.path stringByAppendingPathComponent:@"Data"];
    for (NSString *leaf in [fm contentsOfDirectoryAtPath:dataDir error:NULL]) {
        NSString *ext = leaf.pathExtension.lowercaseString;
        if ([ext isEqualToString:@"esm"] || [ext isEqualToString:@"esp"]) {
            addDiscovered([dataDir stringByAppendingPathComponent:leaf], @"Base Game");
        }
    }
    // Enabled mods, ascending priority: only top-level Data/ plugins are loaded by the engine.
    for (FNVModEntry *entry in self.mods) {
        if (!entry.enabled || entry.isSeparator) continue;
        NSString *root = [self modPathForEntry:entry];
        if (!FNVIsDirectory(root)) continue;
        NSString *label = entry.name.length ? entry.name : entry.identifier;
        for (NSString *leaf in [fm contentsOfDirectoryAtPath:root error:NULL]) {
            if (FNVIsHiddenFileName(leaf)) continue;          // "Foo.esp.mohidden" is hidden
            NSString *fullPath = [root stringByAppendingPathComponent:leaf];
            if (FNVIsDirectory(fullPath)) continue;
            NSString *ext = leaf.pathExtension.lowercaseString;
            if ([ext isEqualToString:@"esm"] || [ext isEqualToString:@"esp"]) {
                addDiscovered(fullPath, label);
            }
        }
    }
    // Runtime overwrite folder (top-level only).
    for (NSString *leaf in [fm contentsOfDirectoryAtPath:self.overwriteDir error:NULL]) {
        if (FNVIsHiddenFileName(leaf)) continue;
        NSString *fullPath = [self.overwriteDir stringByAppendingPathComponent:leaf];
        if (FNVIsDirectory(fullPath)) continue;
        NSString *ext = leaf.pathExtension.lowercaseString;
        if ([ext isEqualToString:@"esm"] || [ext isEqualToString:@"esp"]) {
            addDiscovered(fullPath, @"Overwrite");
        }
    }
    for (NSString *manual in self.manualPlugins) {
        NSString *key = manual.lowercaseString;
        if (!pathByKey[key]) {
            [discovered addObject:manual];
            pathByKey[key] = @"";
        }
        originByKey[key] = @"Manual";
    }

    NSArray<NSString *> *existing = FNVReadPluginNames(FNVExistingPluginFilePath(self.gameDir, self.userDir));
    NSMutableArray<FNVPluginRow *> *rows = [NSMutableArray array];

    FNVPluginRow *(^makeRow)(NSString *, NSString *, BOOL, BOOL) = ^FNVPluginRow *(NSString *name, NSString *origin, BOOL enabled, BOOL manual) {
        FNVPluginRow *row = [[FNVPluginRow alloc] init];
        row.name = name;
        row.origin = origin ?: @"";
        row.enabled = enabled;
        row.manual = manual;
        row.path = pathByKey[name.lowercaseString] ?: @"";
        return row;
    };

    // Base master is always index 00 and cannot be unchecked.
    FNVPluginRow *masterRow = makeRow(master, originByKey[master.lowercaseString] ?: @"Base Game", YES,
                                     FNVArrayContainsCaseInsensitive(self.manualPlugins, master));
    masterRow.pinned = YES;
    [rows addObject:masterRow];

    NSMutableSet<NSString *> *seen = [NSMutableSet setWithObject:master.lowercaseString];
    for (NSString *name in existing) {
        NSString *key = name.lowercaseString;
        if ([seen containsObject:key]) continue;
        [seen addObject:key];
        NSString *origin = originByKey[key];
        BOOL found = origin != nil;
        FNVPluginRow *row = makeRow(name, found ? origin : @"Missing", YES,
                                    FNVArrayContainsCaseInsensitive(self.manualPlugins, name));
        row.missing = !found;
        [rows addObject:row];
    }
    for (NSString *name in discovered) {
        NSString *key = name.lowercaseString;
        if ([seen containsObject:key]) continue;
        [seen addObject:key];
        BOOL manual = FNVArrayContainsCaseInsensitive(self.manualPlugins, name);
        FNVPluginRow *row = makeRow(name, originByKey[key] ?: (manual ? @"Manual" : @"Base Game"), manual, manual);
        [rows addObject:row];
    }

    self.plugins = rows;
    [self.pluginInfoCache removeAllObjects];
    // Phase 3: fresh rows start from whatever the compatibility cache already knows for their file,
    // so moving a plugin up or down never re-reads it (startCompatibilityScan fills the gaps).
    if (fme_macbeth_compat_available()) {
        for (FNVPluginRow *row in self.plugins) {
            NSString *key = [self compatCacheKeyForPluginPath:row.path];
            NSDictionary *cached = key ? self.compatCache[key] : nil;
            if (cached) [self applyCompatEntry:cached toRow:row];
        }
    }
    self.lootNotes = @{};   // stale once the discovered plugin set changes
    self.lootUserRules = [FNVPluginSorter loadUserRulesForGameDir:self.gameDir];
}

// A plugin's persisted user rule summary, or nil. Reads the cache filled by rebuildPluginRows so
// rendering a long table never re-reads userlist.json per row.
- (NSString *)userRuleSummaryForPluginName:(NSString *)pluginName {
    if (pluginName.length == 0) return nil;
    NSDictionary *rule = self.lootUserRules[pluginName.lowercaseString];
    if (rule.count == 0) return nil;
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    NSString *group = [rule[@"group"] isKindOfClass:NSString.class] ? rule[@"group"] : nil;
    if (group.length) [parts addObject:[NSString stringWithFormat:@"group=%@", group]];
    NSArray<NSString *> *after = [rule[@"after"] isKindOfClass:NSArray.class] ? rule[@"after"] : nil;
    if (after.count) [parts addObject:[NSString stringWithFormat:@"after=%@",
                                       [after componentsJoinedByString:@", "]]];
    if (parts.count == 0) return nil;
    return [NSString stringWithFormat:@"LOOT user rule: %@", [parts componentsJoinedByString:@", "]];
}

- (NSString *)userRuleSummaryForPlugin:(NSString *)pluginName {
    return [self userRuleSummaryForPluginName:pluginName];
}

- (void)validatePlugins {
    NSString *master = FNVMasterPluginForGameDir(self.gameDir);
    NSMutableArray<NSString *> *order = [NSMutableArray array];
    for (FNVPluginRow *row in self.plugins) {
        row.note = nil;
        if (row.enabled) [order addObject:row.name];
    }

    for (FNVPluginRow *row in self.plugins) {
        if (row.missing) {
            row.note = [NSString stringWithFormat:@"%@ is listed in plugins.txt but the file was not found in Data/, a mod, or overwrite/.", row.name];
            continue;
        }
        if (!row.enabled || [row.name caseInsensitiveCompare:master] == NSOrderedSame) continue;
        FNVTes4Info *info = [self pluginInfoForPath:row.path];
        if (!info) continue;
        NSMutableArray<NSString *> *missing = [NSMutableArray array];
        NSInteger rowIndex = -1;
        for (NSUInteger i = 0; i < order.count; i++) {
            if ([order[i] caseInsensitiveCompare:row.name] == NSOrderedSame) {
                rowIndex = (NSInteger)i;
                break;
            }
        }
        for (NSString *required in info.masters) {
            if ([required caseInsensitiveCompare:master] == NSOrderedSame) continue;
            NSInteger idx = -1;
            for (NSUInteger i = 0; i < order.count; i++) {
                if ([order[i] caseInsensitiveCompare:required] == NSOrderedSame) {
                    idx = (NSInteger)i;
                    break;
                }
            }
            if (idx < 0) {
                [missing addObject:[NSString stringWithFormat:@"%@ (missing or disabled)", required]];
            } else if (rowIndex >= 0 && idx > rowIndex) {
                [missing addObject:[NSString stringWithFormat:@"%@ (loaded after it)", required]];
            }
        }
        if (missing.count) {
            row.note = [NSString stringWithFormat:@"Missing master%@: %@", missing.count > 1 ? @"s" : @"",
                        [missing componentsJoinedByString:@", "]];
        } else if (info.author.length || info.summary.length) {
            NSMutableString *tip = [NSMutableString string];
            if (info.author.length) [tip appendFormat:@"Author: %@", info.author];
            if (info.summary.length) {
                if (tip.length) [tip appendString:@"\n"];
                [tip appendString:info.summary];
            }
            row.note = tip;
        }
    }
}

#pragma mark Table data source / delegate

- (NSInteger)numberOfRowsInTableView:(NSTableView *)tableView {
    return (NSInteger)(tableView == self.modsTable ? [self visibleModCount] : [self visiblePluginCount]);
}

- (NSView *)tableView:(NSTableView *)tableView viewForTableColumn:(NSTableColumn *)tableColumn row:(NSInteger)row {
    NSString *identifier = tableColumn.identifier;
    BOOL isMods = (tableView == self.modsTable);

    if ([identifier isEqualToString:@"check"]) {
        NSButton *check = [NSButton checkboxWithTitle:@"" target:self
                                               action:isMods ? @selector(modEnabledToggled:) : @selector(pluginEnabledToggled:)];
        check.tag = row;                       // a *visible* row: the toggles map it back
        check.allowsMixedState = NO;
        if (isMods) {
            FNVModEntry *entry = [self visibleModAtRow:row];
            if (!entry) return [NSView new];
            if (entry.isSeparator) return [NSView new];       // a separator has no checkbox
            check.state = entry.enabled ? NSControlStateValueOn : NSControlStateValueOff;
        } else {
            FNVPluginRow *plugin = [self visiblePluginAtRow:row];
            check.state = plugin.enabled ? NSControlStateValueOn : NSControlStateValueOff;
            check.enabled = !plugin.pinned;
        }
        return check;
    }

    if (isMods) {
        FNVModEntry *entry = [self visibleModAtRow:row];
        if (!entry) return [NSTextField labelWithString:@""];
        NSInteger realRow = [self realModIndexForVisibleRow:row];
        if ([identifier isEqualToString:@"index"]) {
            if (entry.isSeparator) {
                NSTextField *dash = [NSTextField labelWithString:@"—"];
                dash.font = [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightRegular];
                dash.textColor = NSColor.tertiaryLabelColor;
                return dash;
            }
            NSTextField *label = [NSTextField labelWithString:[NSString stringWithFormat:@"%ld", (long)realRow]];
            label.font = [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightRegular];
            label.textColor = NSColor.secondaryLabelColor;
            return label;
        }
        if ([identifier isEqualToString:@"name"]) {
            if (entry.isSeparator) {
                // "── Name ──" in the accent colour: a category header, not a mod.
                NSString *title = entry.name.length ? entry.name : @"Category";
                NSTextField *header = [NSTextField labelWithString:
                    [NSString stringWithFormat:@"── %@ ──", title]];
                header.font = [NSFont boldSystemFontOfSize:12];
                header.textColor = NSColor.controlAccentColor ?: NSColor.secondaryLabelColor;
                header.lineBreakMode = NSLineBreakByTruncatingTail;
                header.toolTip = @"Category separator — a visual divider in the priority list";
                return header;
            }
            NSTextField *label = [NSTextField labelWithString:entry.name ?: entry.identifier];
            label.lineBreakMode = NSLineBreakByTruncatingMiddle;
            if (!entry.enabled) label.textColor = NSColor.tertiaryLabelColor;
            NSMutableArray<NSString *> *tips = [NSMutableArray array];
            if (entry.archive.length) [tips addObject:[NSString stringWithFormat:@"Archive: %@", entry.archive]];
            if (entry.installedAt.length) [tips addObject:[NSString stringWithFormat:@"Installed: %@", entry.installedAt]];
            [tips addObject:[NSString stringWithFormat:@"Priority %ld of %lu (higher wins conflicts)",
                             (long)realRow, (unsigned long)self.mods.count]];
            label.toolTip = [tips componentsJoinedByString:@"\n"];
            return label;
        }
        if (entry.isSeparator) {
            NSTextField *label = [NSTextField labelWithString:@"Separator"];
            label.font = [NSFont systemFontOfSize:11];
            label.textColor = NSColor.tertiaryLabelColor;
            return label;
        }
        // status
        // Phase 3: classify the mod's native code once, so the badge reflects what can really load:
        // x86 DLLs FME does not provide are a warning, FME-provided extender DLLs and native
        // Data/FME/Plugins/*.dylib are a green "FME" badge, and pure asset mods show neither.
        NSDictionary *binaryReport = [self binaryReportForModEntry:entry];
        NSArray<NSString *> *providedDlls = binaryReport[@"provided"];
        NSArray<NSString *> *unprovidedDlls = binaryReport[@"unprovided"];
        BOOL hasNativeFmeDylib = [binaryReport[@"dylib"] boolValue];
        BOOL fmeAvailable = fme_macbeth_compat_available() != 0;
        BOOL hasUnprovided = unprovidedDlls.count > 0 || (!fmeAvailable && entry.hasX86Dll);
        BOOL hasFmeNative = fmeAvailable && (providedDlls.count > 0 || hasNativeFmeDylib);

        NSMutableString *status = [NSMutableString string];
        if (entry.overwriteCount > 0 && entry.overwrittenCount > 0) [status appendString:@"◆ "];
        else if (entry.overwriteCount > 0) [status appendString:@"▲ "];
        else if (entry.overwrittenCount > 0) [status appendString:@"▼ "];
        if (hasUnprovided) {
            [status appendString:@"⚠️ DLL"];
        } else if (hasFmeNative) {
            [status appendString:@"✓ FME"];
        }
        BOOL updateAvailable = entry.latestVersion.length > 0 &&
            [FNVNexusClient isRemoteVersion:entry.latestVersion newerThanLocal:entry.version];
        if (updateAvailable) {
            if (status.length > 0) [status appendString:@" "];
            [status appendString:@"⬆"];
        }
        NSTextField *label = [NSTextField labelWithString:status];
        label.font = [NSFont systemFontOfSize:11];
        NSMutableArray<NSString *> *tips = [NSMutableArray array];
        if (updateAvailable) {
            NSString *local = entry.version.length ? entry.version : @"unknown";
            [tips addObject:[NSString stringWithFormat:@"Update available: v%@ -> v%@",
                                                       local, entry.latestVersion]];
        }
        if (entry.overwriteCount) [tips addObject:[NSString stringWithFormat:@"Overwrites %ld file(s) from lower-priority mods", (long)entry.overwriteCount]];
        if (entry.overwrittenCount) [tips addObject:[NSString stringWithFormat:@"%ld file(s) are overridden by higher-priority mods", (long)entry.overwrittenCount]];
        if (hasUnprovided) {
            if (unprovidedDlls.count) {
                [tips addObject:[NSString stringWithFormat:
                    @"Windows x86 binaries that cannot load natively on Apple silicon:\n  %@",
                    [unprovidedDlls componentsJoinedByString:@"\n  "]]];
            } else {
                [tips addObject:@"Contains Windows x86 .dll plugins that cannot load natively on Apple silicon"];
            }
            if (hasFmeNative) {
                if (providedDlls.count) {
                    [tips addObject:[NSString stringWithFormat:
                        @"The other extender files are supplied natively by FME:\n  %@",
                        [providedDlls componentsJoinedByString:@"\n  "]]];
                }
                if (hasNativeFmeDylib) {
                    [tips addObject:@"Also ships a native ARM64 FME plugin under Data/FME/Plugins/."];
                }
            }
        } else if (hasFmeNative) {
            if (providedDlls.count) {
                [tips addObject:[NSString stringWithFormat:
                    @"These extender DLLs are supplied natively by FME, so they need no x86 loading:\n  %@",
                    [providedDlls componentsJoinedByString:@"\n  "]]];
            }
            if (hasNativeFmeDylib) {
                [tips addObject:@"Ships a native ARM64 FME plugin under Data/FME/Plugins/, which the "
                                   @"extension loads directly."];
            }
        }
        label.toolTip = tips.count ? [tips componentsJoinedByString:@"\n"] : nil;
        if (hasUnprovided) label.textColor = NSColor.systemOrangeColor;
        else if (hasFmeNative) label.textColor = NSColor.systemGreenColor;
        return label;
    }

    FNVPluginRow *plugin = [self visiblePluginAtRow:row];
    if (!plugin) return [NSTextField labelWithString:@""];
    if ([identifier isEqualToString:@"index"]) {
        NSString *text = @"—";
        if (plugin.enabled) {
            NSInteger hex = 0;
            for (FNVPluginRow *candidate in self.plugins) {
                if (candidate == plugin) break;
                if (candidate.enabled) hex++;
            }
            text = hex <= 0xFE ? [NSString stringWithFormat:@"%02lX", (long)hex] : @"—";
        }
        NSTextField *label = [NSTextField labelWithString:text];
        label.font = [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightRegular];
        label.textColor = plugin.enabled ? NSColor.labelColor : NSColor.tertiaryLabelColor;
        return label;
    }
    if ([identifier isEqualToString:@"name"]) {
        NSTextField *label = [NSTextField labelWithString:plugin.name];
        label.lineBreakMode = NSLineBreakByTruncatingMiddle;
        // Missing-master diagnostics win; otherwise append any LOOT masterlist notes.
        NSString *lootNote = self.lootNotes[plugin.name.lowercaseString];
        NSString *userNote = [self userRuleSummaryForPlugin:plugin.name];
        if (userNote.length) {
            lootNote = lootNote.length
                ? [NSString stringWithFormat:@"%@\n\n%@", userNote, lootNote]
                : userNote;
        }
        if (plugin.note.length && lootNote.length &&
            ![plugin.note hasPrefix:@"Missing master"]) {
            label.toolTip = [NSString stringWithFormat:@"%@\n\nLOOT:\n%@", plugin.note, lootNote];
        } else if (plugin.note.length) {
            label.toolTip = plugin.note;
        } else {
            label.toolTip = lootNote;
        }
        if (plugin.note.length &&
            ([plugin.note hasPrefix:@"Missing master"] || plugin.missing)) {
            label.textColor = NSColor.systemRedColor;
        } else if (!plugin.enabled) {
            label.textColor = NSColor.tertiaryLabelColor;
        }
        return label;
    }
    if ([identifier isEqualToString:@"compat"]) {
        return [self compatibilityBadgeForPlugin:plugin];
    }
    NSTextField *label = [NSTextField labelWithString:plugin.origin ?: @""];
    label.font = [NSFont systemFontOfSize:11];
    label.textColor = plugin.enabled ? NSColor.secondaryLabelColor : NSColor.tertiaryLabelColor;
    label.lineBreakMode = NSLineBreakByTruncatingTail;
    return label;
}

// The 'compat' column: one crisp word per plugin, coloured by how much of what its scripts call the
// extension can actually run. The tooltip carries the scanner's full report plus last run's misses.
- (NSTextField *)compatibilityBadgeForPlugin:(FNVPluginRow *)plugin {
    NSString *text = @"—";
    NSColor *color = NSColor.tertiaryLabelColor;
    switch (plugin.compatStatus) {
    case FME_MACBETH_COMPAT_PLAIN:
        text = @"Vanilla";
        color = NSColor.tertiaryLabelColor;
        break;
    case FME_MACBETH_COMPAT_OK:
        text = @"Ready";
        color = NSColor.systemGreenColor;
        break;
    case FME_MACBETH_COMPAT_PARTIAL:
        text = @"Partial";
        color = NSColor.systemOrangeColor;
        break;
    case FME_MACBETH_COMPAT_NO:
        text = @"Not yet";
        color = NSColor.systemRedColor;
        break;
    case FME_MACBETH_COMPAT_UNAVAILABLE:
    default:
        // Either not scanned yet ("…") or missing/unreadable ("—").
        text = (plugin.path.length && !plugin.compatScanned) ? @"…" : @"—";
        color = NSColor.tertiaryLabelColor;
        break;
    }
    NSMutableString *tip = [NSMutableString string];
    if (plugin.compatStatus == FME_MACBETH_COMPAT_UNAVAILABLE) {
        if (!plugin.path.length) {
            [tip appendString:@"No plugin file found for this load-order entry, so there is nothing to scan."];
        } else if (plugin.compatScanned) {
            [tip appendString:@"Could not read this plugin's compiled scripts."];
        } else {
            [tip appendString:@"Scanning this plugin's compiled scripts…"];
        }
    } else if (plugin.compatReport.length) {
        [tip appendString:plugin.compatReport];
    }
    if (plugin.compatLastRun.length) {
        if (tip.length) [tip appendString:@"\n"];
        [tip appendString:@"Called last run and not implemented yet:\n"];
        [tip appendString:plugin.compatLastRun];
    }

    NSTextField *label = [NSTextField labelWithString:text];
    label.font = [NSFont systemFontOfSize:11 weight:NSFontWeightMedium];
    label.textColor = plugin.enabled ? color : [color colorWithAlphaComponent:0.5];
    label.lineBreakMode = NSLineBreakByTruncatingTail;
    label.toolTip = tip.length ? tip : nil;
    return label;
}

- (id<NSPasteboardWriting>)tableView:(NSTableView *)tableView pasteboardWriterForRow:(NSInteger)row {
    BOOL isMods = (tableView == self.modsTable);
    // A filtered list is display-only: reordering it would corrupt the real priority order.
    if (isMods ? [self modsFiltered] : [self pluginsFiltered]) return nil;
    if (!isMods) {
        FNVPluginRow *plugin = [self pluginAtRow:row];
        if (!plugin || plugin.pinned) return nil;
    }
    NSPasteboardItem *item = [[NSPasteboardItem alloc] init];
    [item setString:[NSString stringWithFormat:@"%ld", (long)row]
            forType:isMods ? kFNVModRowDragType : kFNVPluginRowDragType];
    return item;
}

- (NSDragOperation)tableView:(NSTableView *)tableView
                validateDrop:(id<NSDraggingInfo>)info
                 proposedRow:(NSInteger)row
       proposedDropOperation:(NSTableViewDropOperation)dropOperation {
    (void)dropOperation;
    BOOL isMods = (tableView == self.modsTable);
    NSString *rowType = isMods ? kFNVModRowDragType : kFNVPluginRowDragType;
    NSPasteboard *pasteboard = info.draggingPasteboard;

    if ([info draggingSource] != tableView) {
        if ([pasteboard availableTypeFromArray:@[NSPasteboardTypeFileURL]]) {
            return NSDragOperationCopy;   // archive dropped from Finder
        }
        return NSDragOperationNone;
    }
    if (![pasteboard availableTypeFromArray:@[rowType]]) return NSDragOperationNone;
    if (isMods ? [self modsFiltered] : [self pluginsFiltered]) return NSDragOperationNone;
    if (!isMods && row < 1) return NSDragOperationNone;   // keep the base master pinned at 0
    [tableView setDropRow:row dropOperation:NSTableViewDropAbove];
    return NSDragOperationMove;
}

- (BOOL)tableView:(NSTableView *)tableView
       acceptDrop:(id<NSDraggingInfo>)info
              row:(NSInteger)row
    dropOperation:(NSTableViewDropOperation)dropOperation {
    (void)dropOperation;
    BOOL isMods = (tableView == self.modsTable);
    NSPasteboard *pasteboard = info.draggingPasteboard;

    if ([info draggingSource] != tableView) {
        NSArray<NSURL *> *urls = [pasteboard readObjectsForClasses:@[NSURL.class]
                                                           options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
        BOOL installed = NO;
        for (NSURL *url in urls) {
            if ([self isInstallableDropURL:url]) {
                installed = [self installArchiveAtURL:url] || installed;
            }
        }
        if (installed) {
            [self reloadMods];
            [self reloadPlugins];
        }
        return installed;
    }

    if (isMods ? [self modsFiltered] : [self pluginsFiltered]) return NO;   // see pasteboardWriter
    NSString *rowType = isMods ? kFNVModRowDragType : kFNVPluginRowDragType;
    NSString *value = [pasteboard stringForType:rowType];
    if (!value) return NO;
    NSInteger source = value.integerValue;
    NSInteger destination = row;
    if (source < destination) destination -= 1;

    if (isMods) {
        if (source < 0 || source >= (NSInteger)self.mods.count) return NO;
        if (destination < 0) destination = 0;
        if (destination >= (NSInteger)self.mods.count) destination = (NSInteger)self.mods.count - 1;
        if (destination == source) return NO;
        FNVModEntry *entry = self.mods[(NSUInteger)source];
        [self.mods removeObjectAtIndex:(NSUInteger)source];
        [self.mods insertObject:entry atIndex:(NSUInteger)destination];
        [self saveState];
        [self reloadMods];
        [self reloadPlugins];
        NSInteger visible = [self visibleRowForRealModIndex:destination];
        if (visible >= 0) {
            [self.modsTable selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)visible]
                        byExtendingSelection:NO];
        }
        return YES;
    }

    if (source < 1 || source >= (NSInteger)self.plugins.count) return NO;
    if (destination < 1) destination = 1;
    if (destination >= (NSInteger)self.plugins.count) destination = (NSInteger)self.plugins.count - 1;
    if (destination == source) return NO;
    FNVPluginRow *plugin = self.plugins[(NSUInteger)source];
    if (plugin.pinned) return NO;
    [self.plugins removeObjectAtIndex:(NSUInteger)source];
    [self.plugins insertObject:plugin atIndex:(NSUInteger)destination];
    [self savePluginOrder];
    [self validatePlugins];
    [self.pluginsTable reloadData];
    [self updateSummary];
    NSInteger visible = [self visibleRowForRealPluginIndex:destination];
    if (visible >= 0) {
        [self.pluginsTable selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)visible]
                      byExtendingSelection:NO];
    }
    return YES;
}

#pragma mark Mod actions

- (void)modEnabledToggled:(NSButton *)sender {
    FNVModEntry *entry = [self visibleModAtRow:sender.tag];
    if (!entry) return;
    if (entry.isSeparator) return;          // separators are never enabled/disabled
    entry.enabled = (sender.state == NSControlStateValueOn);
    [self saveState];
    [self reloadMods];
    [self reloadPlugins];
}

- (void)pluginEnabledToggled:(NSButton *)sender {
    FNVPluginRow *row = [self visiblePluginAtRow:sender.tag];
    if (!row) return;
    if (row.pinned) {
        sender.state = NSControlStateValueOn;
        return;
    }
    row.enabled = (sender.state == NSControlStateValueOn);
    [self savePluginOrder];
    [self validatePlugins];
    [self.pluginsTable reloadData];
    [self updateSummary];
}

- (void)installArchiveClicked:(id)sender {
    (void)sender;
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.canChooseFiles = YES;
    panel.canChooseDirectories = NO;
    panel.allowsMultipleSelection = YES;
    panel.message = @"Choose one or more mod archives to install, or ReShade .ini presets.";
    NSMutableArray<UTType *> *types = [NSMutableArray array];
    for (NSString *ext in [FNVArchiveExtensions() arrayByAddingObjectsFromArray:@[@"gz", @"xz", @"bz2", @"ini", @"cfg"]]) {
        UTType *type = [UTType typeWithFilenameExtension:ext];
        if (type && ![types containsObject:type]) [types addObject:type];
    }
    if (types.count) panel.allowedContentTypes = types;
    if ([panel runModal] != NSModalResponseOK) return;
    BOOL installed = NO;
    for (NSURL *url in panel.URLs) {
        installed = [self installArchiveAtURL:url] || installed;
    }
    if (installed) {
        [self reloadMods];
        [self reloadPlugins];
    }
}

- (void)alertInstallFailure:(NSString *)archiveName detail:(NSString *)detail {
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = [NSString stringWithFormat:@"Could not extract %@", archiveName];
    alert.informativeText = [NSString stringWithFormat:
        @"No installed extractor understood this archive.\n\n"
        @"Install a modern extractor and try again:\n"
        @"    brew install sevenzip\n"
        @"    sudo port install p7zip\n\n"
        @"7-Zip and unar handle RAR5 and solid archives; bsdtar covers zip and tar variants.\n\n"
        @"Extractor output:\n%@", detail.length > 1600 ? [detail substringToIndex:1600] : detail];
    alert.alertStyle = NSAlertStyleWarning;
    [alert addButtonWithTitle:@"OK"];
    [alert runModal];
}

// Phase 3: the install-time warning now only fires for x86 binaries FME does not provide. A mod whose
// DLLs are all extender components the native FME extension supplies (or that ships a native
// Data/FME/Plugins/*.dylib) is stated as fine instead of being told it cannot run.
- (void)reportInstalledBinariesForMod:(FNVModEntry *)entry {
    NSString *root = [self modPathForEntry:entry];
    NSArray<NSString *> *providedDlls = nil;
    NSArray<NSString *> *unprovidedDlls = nil;
    BOOL hasNativeFmeDylib = NO;
    FNVClassifyModBinaries(root, &providedDlls, &unprovidedDlls, &hasNativeFmeDylib);

    if (unprovidedDlls.count > 0) {
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = [NSString stringWithFormat:@"%@ ships Windows binaries", entry.name];
        alert.informativeText = [NSString stringWithFormat:
            @"This mod contains x86 binaries that cannot load natively on ARM64 macOS:\n  %@\n\n"
            @"Its assets, .esp/.esm plugins and loose files still install and load normally.%@",
            [unprovidedDlls componentsJoinedByString:@"\n  "],
            providedDlls.count || hasNativeFmeDylib
                ? @"\n\nThe rest of its native code is covered by the FNV-Mac-Extension."
                : @""];
        alert.alertStyle = NSAlertStyleInformational;
        [alert addButtonWithTitle:@"OK"];
        [alert runModal];
        return;
    }
    // Nothing to warn about: the mod's native code is either covered by FME or not game code at all.
    // Install stays frictionless; the mod list's green "✓ FME" badge is where this is surfaced.
    if (!providedDlls.count && !hasNativeFmeDylib) return;
    fprintf(stderr, "[modmgr] %s: native code covered by FME (%lu extender DLL(s)%s)\n",
            entry.identifier.UTF8String, (unsigned long)providedDlls.count,
            hasNativeFmeDylib ? ", native FME plugin" : "");
}

// Resolves <fileDependency file="..."> states for the FOMOD wizard:
// - Active: provided by an enabled mod, the overwrite folder, or a loose file in gameRoot/Data
// - Inactive: shipped by the archive/another disabled mod but not currently winning
// - Missing: unknown everywhere
- (FNVFomodFileState)fomodFileStateForRelativePath:(NSString *)relativePath {
    NSString *norm = [(relativePath ?: @"") stringByReplacingOccurrencesOfString:@"\\" withString:@"/"];
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    for (NSString *component in [norm componentsSeparatedByString:@"/"]) {
        if (component.length > 0 && ![component isEqualToString:@"."]) [parts addObject:component];
    }
    if (parts.count > 0 && [parts.firstObject caseInsensitiveCompare:@"Data"] == NSOrderedSame) {
        [parts removeObjectAtIndex:0];
    }
    NSString *clean = [parts componentsJoinedByString:@"/"];
    if (clean.length == 0) return FNVFomodFileStateMissing;
    NSString *leaf = clean.lastPathComponent;
    NSString *ext = leaf.pathExtension.lowercaseString;

    // For .esm/.esp plugins, plugins.txt (self.plugins) is authoritative: an unchecked plugin
    // sitting in Data/ or an enabled mod must report Inactive, not Active.
    if ([ext isEqualToString:@"esm"] || [ext isEqualToString:@"esp"]) {
        for (FNVPluginRow *row in self.plugins) {
            if ([row.name caseInsensitiveCompare:leaf] != NSOrderedSame) continue;
            if (row.missing) return FNVFomodFileStateMissing;
            return row.enabled ? FNVFomodFileStateActive : FNVFomodFileStateInactive;
        }
    }

    // Enabled mods and the overwrite folder win the VFS, so loose files there are Active.
    for (FNVModEntry *entry in self.mods) {
        if (!entry.enabled) continue;
        NSString *root = [self modPathForEntry:entry];
        if (!FNVIsDirectory(root)) continue;
        if (FNVFileExists([root stringByAppendingPathComponent:clean])) return FNVFomodFileStateActive;
    }
    if (FNVFileExists([self.overwriteDir stringByAppendingPathComponent:clean])) return FNVFomodFileStateActive;
    if (FNVFileExists([self.overwriteDir stringByAppendingPathComponent:leaf])) return FNVFomodFileStateActive;

    // Loose files in the real Data/ folder are Active as well.
    NSString *dataDir = [self.gameRoot.path stringByAppendingPathComponent:@"Data"];
    if (FNVFileExists([dataDir stringByAppendingPathComponent:clean])) return FNVFomodFileStateActive;
    if (FNVFileExists([dataDir stringByAppendingPathComponent:leaf])) return FNVFomodFileStateActive;

    // Disabled mods still own the file, so the wizard can tell "Inactive" from "Missing".
    for (FNVModEntry *entry in self.mods) {
        if (entry.enabled) continue;
        NSString *root = [self modPathForEntry:entry];
        if (!FNVIsDirectory(root)) continue;
        if (FNVFileExists([root stringByAppendingPathComponent:clean])) return FNVFomodFileStateInactive;
        if (FNVFileExists([root stringByAppendingPathComponent:leaf])) return FNVFomodFileStateInactive;
    }
    return FNVFomodFileStateMissing;
}

- (BOOL)installArchiveAtURL:(NSURL *)url {
    return [self installArchiveAtURL:url identifier:NULL];
}

- (BOOL)installMpiAtPath:(NSString *)mpiPath archiveURL:(NSURL *)url identifier:(NSString **)outIdentifier {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *archiveBase = url.lastPathComponent.stringByDeletingPathExtension;
    if ([archiveBase.pathExtension.lowercaseString isEqualToString:@"tar"]) {
        archiveBase = archiveBase.stringByDeletingPathExtension;
    }
    NSString *base = FNVSanitizeIdentifier(archiveBase.length ? archiveBase : @"mpi-mod");
    NSString *identifier = base;
    for (int suffix = 2; FNVFileExists([self.modsDir stringByAppendingPathComponent:identifier]); suffix++) {
        identifier = [NSString stringWithFormat:@"%@-%d", base, suffix];
        if (suffix > 9999) break;
    }
    NSString *destination = [self.modsDir stringByAppendingPathComponent:identifier];
    [fm createDirectoryAtPath:destination withIntermediateDirectories:YES attributes:nil error:NULL];

    FNVMpiInstallResult *result = [FNVMpiInstaller runWizardForMpiPath:mpiPath
                                                        destinationDir:destination
                                                           archiveName:url.lastPathComponent
                                                        currentGameDir:self.gameDir
                                                       currentGameRoot:self.gameRoot.path
                                                          parentWindow:self.window];
    if (!result) {
        [fm removeItemAtPath:destination error:NULL];
        return NO;
    }

    BOOL hasDll = FNVTreeContainsDLL(destination);
    NSISO8601DateFormatter *formatter = [[NSISO8601DateFormatter alloc] init];
    FNVModEntry *entry = [[FNVModEntry alloc] init];
    entry.identifier = identifier;
    entry.name = result.modName.length ? result.modName : (archiveBase.length ? archiveBase : identifier);
    entry.version = result.modVersion ?: @"";
    entry.author = result.modAuthor ?: @"";
    entry.archive = url.lastPathComponent;
    entry.installedAt = [formatter stringFromDate:NSDate.date];
    entry.enabled = YES;
    entry.hasX86Dll = hasDll;
    entry.archivePath = url.path ?: @"";
    entry.nexusModId = [FNVNexusClient guessModIdFromArchiveFilename:url.lastPathComponent];
    [self.mods addObject:entry];
    self.modsById[identifier.lowercaseString] = entry;

    if (result.isTTW && result.createDedicatedTtwProfile) {
        [self configureDedicatedTtwProfileForMod:entry installedPlugins:result.installedPlugins];
    } else {
        [self saveState];
        [self autoEnableInstalledPlugins:result.installedPlugins];
    }

    fprintf(stderr, "[modmgr] mpi install %s -> %s (ttw=%d, profile=%d, plugins=%lu)\n",
            url.lastPathComponent.UTF8String, identifier.UTF8String,
            result.isTTW ? 1 : 0, result.createDedicatedTtwProfile ? 1 : 0,
            (unsigned long)result.installedPlugins.count);
    if (outIdentifier) *outIdentifier = identifier;
    return YES;
}

- (void)configureDedicatedTtwProfileForMod:(FNVModEntry *)ttwMod
                        installedPlugins:(NSArray<NSString *> *)installedPlugins {
    // Flush the user's current profile first (with the new TTW mod disabled there) so nothing is lost.
    ttwMod.enabled = NO;
    [self saveState];
    [self savePluginOrder];

    NSString *profileName = @"TTW";
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *profileDir = FNVProfileDir(self.storageRoot, profileName);
    NSString *savesDir = [profileDir stringByAppendingPathComponent:@"Saves"];
    NSString *iniDir = [profileDir stringByAppendingPathComponent:@"ini"];
    [fm createDirectoryAtPath:savesDir withIntermediateDirectories:YES attributes:nil error:NULL];
    [fm createDirectoryAtPath:iniDir withIntermediateDirectories:YES attributes:nil error:NULL];

    // Enable ONLY the TTW mod (plus YUPTTW if already installed in mods/).
    NSMutableArray<NSDictionary *> *modsJson = [NSMutableArray array];
    NSMutableArray<NSString *> *availablePlugins = [NSMutableArray array];
    NSString *vanillaData = [self.gameRoot.path stringByAppendingPathComponent:@"Data"];
    [availablePlugins addObjectsFromArray:[FNVMpiInstaller pluginsInDirectory:vanillaData]];
    [availablePlugins addObjectsFromArray:installedPlugins];

    for (FNVModEntry *m in self.mods) {
        BOOL enable = [m.identifier isEqualToString:ttwMod.identifier];
        if (!enable) {
            NSString *mPath = [self modPathForEntry:m];
            NSArray<NSString *> *mPlugins = [FNVMpiInstaller pluginsInDirectory:mPath];
            for (NSString *p in mPlugins) {
                if ([p caseInsensitiveCompare:@"YUPTTW.esm"] == NSOrderedSame) {
                    enable = YES;
                    [availablePlugins addObjectsFromArray:mPlugins];
                    break;
                }
            }
        }
        [modsJson addObject:FNVModEntryJSON(m, enable)];
    }

    NSDictionary *json = @{
        @"version": @1,
        @"archiveInvalidation": @YES,
        @"profileSpecificSaves": @YES,
        @"profileSpecificIni": @YES,
        @"mods": modsJson,
        @"manualPlugins": @[],
        @"reshadePreset": @"",
    };
    NSData *data = [NSJSONSerialization dataWithJSONObject:json
                                                   options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys
                                                     error:NULL];
    if (data) [data writeToFile:FNVProfileModlistPath(self.storageRoot, profileName) atomically:YES];

    NSArray<NSString *> *ordered = [FNVMpiInstaller officialTtwLoadOrderWithAvailablePlugins:availablePlugins];
    FNVWritePluginNamesToFile(FNVProfilePluginsPath(self.storageRoot, profileName), ordered);

    // Write/refresh official FalloutCustom.ini in the TTW profile's ini/ folder.
    NSString *customIni = [iniDir stringByAppendingPathComponent:@"FalloutCustom.ini"];
    [[FNVMpiInstaller ttwFalloutCustomIniContents] writeToFile:customIni
                                                    atomically:YES
                                                      encoding:NSUTF8StringEncoding
                                                         error:NULL];

    [self switchToProfile:profileName savingCurrent:NO];
    fprintf(stderr, "[modmgr] configured dedicated TTW profile (%lu plugins)\n", (unsigned long)ordered.count);
}

// outIdentifier receives the mods/<id> leaf that was created (used by the Nexus download flow).
- (BOOL)installArchiveAtURL:(NSURL *)url identifier:(NSString **)outIdentifier {
    // ReShade packages never reach the mod pipeline, whether picked, dropped or downloaded via nxm://.
    FNVReShadePackageKind reshadeKind = [FNVReShade classifyFileAtURL:url];
    if (reshadeKind != FNVReShadePackageNone) {
        return [self installReShadePackageAtURL:url kind:reshadeKind];
    }
    NSString *looseExtension = url.pathExtension.lowercaseString;
    if ([looseExtension isEqualToString:@"mpi"]) {
        return [self installMpiAtPath:url.path archiveURL:url identifier:outIdentifier];
    }
    if ([looseExtension isEqualToString:@"ini"] || [looseExtension isEqualToString:@"cfg"]) {
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = @"Not a ReShade preset";
        alert.informativeText = [NSString stringWithFormat:
            @"%@ is not a ReShade 3.0+ preset, so it was not installed.", url.lastPathComponent];
        alert.alertStyle = NSAlertStyleWarning;
        [alert addButtonWithTitle:@"OK"];
        [alert runModal];
        return NO;
    }
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *temp = [NSTemporaryDirectory() stringByAppendingPathComponent:
                         [NSString stringWithFormat:@"macbeth-mod-%@", NSUUID.UUID.UUIDString]];
    [fm createDirectoryAtPath:temp withIntermediateDirectories:YES attributes:nil error:NULL];

    // Fast path for archives containing an .mpi package (e.g. Tale of Two Wastelands .7z):
    // extract only the *.mpi file so Windows EXEs/DLLs are never unpacked to disk.
    BOOL isMpiArchive = NO;
    NSString *mpiErr = nil;
    NSString *extractedMpi = [FNVMpiInstaller extractOnlyMpiFromArchive:url.path
                                                                  toDir:temp
                                                             outMatched:&isMpiArchive
                                                               outError:&mpiErr];
    if (isMpiArchive) {
        if (!extractedMpi.length) {
            [self alertInstallFailure:url.lastPathComponent detail:mpiErr ?: @"Failed to extract .mpi package"];
            [fm removeItemAtPath:temp error:NULL];
            return NO;
        }
        BOOL ok = [self installMpiAtPath:extractedMpi archiveURL:url identifier:outIdentifier];
        [fm removeItemAtPath:temp error:NULL];
        return ok;
    }

    NSString *failure = nil;
    if (!FNVExtractArchive(url.path, temp, &failure)) {
        [self alertInstallFailure:url.lastPathComponent detail:failure ?: @"unknown error"];
        [fm removeItemAtPath:temp error:NULL];
        return NO;
    }
    // Fallback for archive formats (e.g. .tar.gz) that bypassed the 7z pre-check and contain an .mpi.
    NSString *nestedMpi = [FNVMpiInstaller detectMpiInDirectory:temp];
    if (nestedMpi.length) {
        BOOL ok = [self installMpiAtPath:nestedMpi archiveURL:url identifier:outIdentifier];
        [fm removeItemAtPath:temp error:NULL];
        return ok;
    }
    // Double-packed classic package (readme + a single .fomod): unpack the inner archive first.
    if (!FNVUnwrapNestedFomodIfNeeded(temp, &failure)) {
        [self alertInstallFailure:url.lastPathComponent detail:failure ?: @"unknown error"];
        [fm removeItemAtPath:temp error:NULL];
        return NO;
    }

    NSString *contentRoot = FNVNormalizeDataRoot(temp);

    // Phase 2A: a detected fomod/ModuleConfig.xml drives the guided wizard. The wizard returns a
    // plan of copy operations which is materialized into a fresh mod directory here; the plain
    // archive path below stays as the Phase 1 fallback (and for archives without FOMOD data).
    NSString *fomodConfig = FNVDetectFomod(temp);
    if (fomodConfig) {
        NSString *container = fomodConfig.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent;

        FNVFomodFileStateResolver fileStateBlock = ^FNVFomodFileState(NSString *relativePath) {
            return [self fomodFileStateForRelativePath:relativePath];
        };
        BOOL parseFailed = NO;
        FNVFomodInstallPlan *plan =
            [FNVFomodInstaller runWizardForPackageRoot:container
                                            configPath:fomodConfig
                                           archiveName:url.lastPathComponent
                                        fileStateBlock:fileStateBlock
                                        outParseFailed:&parseFailed];
        if (plan) {
            // Unique identifier derived from the archive name (or the mod name from the FOMOD).
            NSString *archiveBase = url.lastPathComponent.stringByDeletingPathExtension;
            if ([archiveBase.pathExtension.lowercaseString isEqualToString:@"tar"]) {
                archiveBase = archiveBase.stringByDeletingPathExtension;
            }
            NSString *base = FNVSanitizeIdentifier(archiveBase.length ? archiveBase : @"mod");
            NSString *identifier = base;
            for (int suffix = 2; FNVFileExists([self.modsDir stringByAppendingPathComponent:identifier]); suffix++) {
                identifier = [NSString stringWithFormat:@"%@-%d", base, suffix];
                if (suffix > 9999) break;
            }
            NSString *destination = [self.modsDir stringByAppendingPathComponent:identifier];
            [fm createDirectoryAtPath:destination withIntermediateDirectories:YES attributes:nil error:NULL];

            NSMutableArray<NSString *> *installedPlugins = [NSMutableArray array];
            if (![FNVFomodInstaller applyPlan:plan
                                  packageRoot:container
                               destinationDir:destination
                             installedPlugins:installedPlugins]) {
                [fm removeItemAtPath:destination error:NULL];
                [fm removeItemAtPath:temp error:NULL];
                [self alertInstallFailure:url.lastPathComponent
                                   detail:@"The FOMOD components could not be copied into the mod folder."];
                return NO;
            }

            BOOL hasDll = FNVTreeContainsDLL(destination);
            NSISO8601DateFormatter *formatter = [[NSISO8601DateFormatter alloc] init];
            FNVModEntry *entry = [[FNVModEntry alloc] init];
            entry.identifier = identifier;
            entry.name = plan.modName.length ? plan.modName : (archiveBase.length ? archiveBase : identifier);
            entry.archive = url.lastPathComponent;
            entry.installedAt = [formatter stringFromDate:NSDate.date];
            entry.enabled = YES;
            entry.hasX86Dll = hasDll;
            entry.archivePath = url.path ?: @"";
            entry.nexusModId = [FNVNexusClient guessModIdFromArchiveFilename:url.lastPathComponent];
            entry.fomodChoices = plan.selectedChoices.count ? plan.selectedChoices : nil;
            [self.mods addObject:entry];
            self.modsById[identifier.lowercaseString] = entry;

            // Only warn about native code that really cannot load; FME-provided extender DLLs and
            // native Data/FME/Plugins/*.dylib are reported as ready instead.
            [self reportInstalledBinariesForMod:entry];

            [fm removeItemAtPath:temp error:NULL];
            [self saveState];
            [self autoEnableInstalledPlugins:installedPlugins];

            fprintf(stderr, "[modmgr] fomod install %s -> %s (dll=%d, plugins=%lu)\n",
                    url.lastPathComponent.UTF8String, identifier.UTF8String,
                    hasDll ? 1 : 0, (unsigned long)installedPlugins.count);
            if (outIdentifier) *outIdentifier = identifier;
            return YES;
        }
        if (!parseFailed) {
            // The user cancelled the wizard: nothing is installed.
            [fm removeItemAtPath:temp error:NULL];
            return NO;
        }
        // ModuleConfig.xml is unreadable: fall back to the Phase 1 subfolder picker below.
        fprintf(stderr, "[modmgr] fomod parse failed, falling back to folder picker\n");
        NSMutableArray<NSString *> *choices = [NSMutableArray array];
        BOOL rootHasAssets = FNVDirHasKnownDataContent(container);
        if (rootHasAssets) [choices addObject:@". (archive root)"];
        for (NSString *leaf in FNVContentEntries(container)) {
            NSString *full = [container stringByAppendingPathComponent:leaf];
            if ([leaf.lowercaseString isEqualToString:@"fomod"]) continue;
            if (FNVIsDirectory(full)) [choices addObject:leaf];
        }
        if (choices.count == 0) [choices addObject:@". (archive root)"];

        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = [NSString stringWithFormat:@"%@ is a FOMOD installer", url.lastPathComponent];
        alert.informativeText = @"Its ModuleConfig.xml could not be read, so the guided wizard is "
                                @"unavailable. Pick the folder to install; the archive's FOMOD metadata "
                                @"is ignored.";
        NSPopUpButton *popup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(0, 0, 320, 26) pullsDown:NO];
        [popup addItemsWithTitles:choices];
        alert.accessoryView = popup;
        [alert addButtonWithTitle:@"Install Selected"];
        [alert addButtonWithTitle:@"Cancel"];
        if ([alert runModal] != NSAlertFirstButtonReturn) {
            [fm removeItemAtPath:temp error:NULL];
            return NO;
        }
        NSString *picked = popup.titleOfSelectedItem;
        if (picked.length && ![picked hasPrefix:@"."]) {
            NSString *candidate = [container stringByAppendingPathComponent:picked];
            if (FNVIsDirectory(candidate)) contentRoot = FNVNormalizeDataRoot(candidate);
        } else {
            contentRoot = FNVNormalizeDataRoot(container);
        }
    }

    BOOL hasDll = FNVTreeContainsDLL(contentRoot);

    // Unique identifier derived from the archive name.
    NSString *archiveBase = url.lastPathComponent.stringByDeletingPathExtension;
    if ([archiveBase.pathExtension.lowercaseString isEqualToString:@"tar"]) {
        archiveBase = archiveBase.stringByDeletingPathExtension;   // foo.tar.gz / foo.tar.xz
    }
    NSString *base = FNVSanitizeIdentifier(archiveBase.length ? archiveBase : @"mod");
    NSString *identifier = base;
    for (int suffix = 2; FNVFileExists([self.modsDir stringByAppendingPathComponent:identifier]); suffix++) {
        identifier = [NSString stringWithFormat:@"%@-%d", base, suffix];
        if (suffix > 9999) break;
    }
    NSString *destination = [self.modsDir stringByAppendingPathComponent:identifier];
    [fm createDirectoryAtPath:destination withIntermediateDirectories:YES attributes:nil error:NULL];

    // Each mod directory (<storage>/mods/<id>/) represents the virtual Data/ root directly,
    // so top-level files (.esp/.esm/.bsa) and subdirs (textures/, meshes/, ...) copy straight in.
    BOOL copied = NO;
    NSMutableArray<NSString *> *installedPlugins = [NSMutableArray array];
    for (NSString *leaf in FNVContentEntries(contentRoot)) {
        NSString *from = [contentRoot stringByAppendingPathComponent:leaf];
        // A top-level fomod/ is installer metadata, never Data/ content. Skipping it unconditionally
        // also covers C#-scripted FOMODs (MCM 1.5: fomod/info.xml + fomod/script.cs, no
        // ModuleConfig.xml), which have no wizard to consume it.
        if ([leaf.lowercaseString isEqualToString:@"fomod"] && FNVIsDirectory(from)) continue;
        NSString *to = [destination stringByAppendingPathComponent:leaf];
        NSError *error = nil;
        if ([fm copyItemAtPath:from toPath:to error:&error]) {
            copied = YES;
            if (!FNVIsDirectory(to)) {
                NSString *ext = leaf.pathExtension.lowercaseString;
                if ([ext isEqualToString:@"esm"] || [ext isEqualToString:@"esp"]) {
                    [installedPlugins addObject:leaf];
                }
            }
        } else {
            fprintf(stderr, "[modmgr] install: could not copy %s: %s\n", from.UTF8String,
                    error.localizedDescription.UTF8String ?: "unknown error");
        }
    }
    if (!copied) {
        [fm removeItemAtPath:destination error:NULL];
        [fm removeItemAtPath:temp error:NULL];
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = [NSString stringWithFormat:@"Nothing to install in %@", url.lastPathComponent];
        alert.informativeText = @"The archive did not contain any Data files after normalisation.";
        [alert addButtonWithTitle:@"OK"];
        [alert runModal];
        return NO;
    }

    NSISO8601DateFormatter *formatter = [[NSISO8601DateFormatter alloc] init];
    FNVModEntry *entry = [[FNVModEntry alloc] init];
    entry.identifier = identifier;
    entry.name = archiveBase.length ? archiveBase : identifier;
    entry.archive = url.lastPathComponent;
    entry.installedAt = [formatter stringFromDate:NSDate.date];
    entry.enabled = YES;
    entry.hasX86Dll = hasDll;
    entry.archivePath = url.path ?: @"";
    entry.nexusModId = [FNVNexusClient guessModIdFromArchiveFilename:url.lastPathComponent];
    [self.mods addObject:entry];
    self.modsById[identifier.lowercaseString] = entry;

    // Only warn about native code that really cannot load; FME-provided extender DLLs and native
    // Data/FME/Plugins/*.dylib are reported as ready instead.
    [self reportInstalledBinariesForMod:entry];

    [fm removeItemAtPath:temp error:NULL];
    [self saveState];

    // Auto-enable any top-level .esm/.esp plugins shipped by the newly installed mod.
    [self autoEnableInstalledPlugins:installedPlugins];

    fprintf(stderr, "[modmgr] installed %s -> %s (dll=%d, plugins=%lu)\n",
            url.lastPathComponent.UTF8String, identifier.UTF8String,
            hasDll ? 1 : 0, (unsigned long)installedPlugins.count);
    if (outIdentifier) *outIdentifier = identifier;
    return YES;
}

// Auto-enables the given top-level plugin names, placing masters after existing masters and
// regular plugins after existing enabled plugins. Shared by archive installs and FOMOD installs.
- (void)autoEnableInstalledPlugins:(NSArray<NSString *> *)installedPlugins {
    if (installedPlugins.count == 0) return;
    [self rebuildPluginRows];
    NSArray<NSString *> *sortedPlugins = [installedPlugins sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        BOOL aMaster = ([a.pathExtension caseInsensitiveCompare:@"esm"] == NSOrderedSame);
        BOOL bMaster = ([b.pathExtension caseInsensitiveCompare:@"esm"] == NSOrderedSame);
        if (aMaster != bMaster) return aMaster ? NSOrderedAscending : NSOrderedDescending;
        return [a caseInsensitiveCompare:b];
    }];
    for (NSString *pluginName in sortedPlugins) {
        NSInteger curIdx = -1;
        for (NSUInteger i = 0; i < self.plugins.count; i++) {
            if ([self.plugins[i].name caseInsensitiveCompare:pluginName] == NSOrderedSame) {
                curIdx = (NSInteger)i;
                break;
            }
        }
        if (curIdx < 0) continue;
        FNVPluginRow *row = self.plugins[(NSUInteger)curIdx];
        if (row.enabled) continue;
        row.enabled = YES;

        BOOL isMaster = ([row.name.pathExtension caseInsensitiveCompare:@"esm"] == NSOrderedSame);
        if (!isMaster && row.path.length > 0) {
            isMaster = [self pluginInfoForPath:row.path].isMaster;
        }
        NSUInteger targetIdx = 1;
        for (NSUInteger i = 0; i < self.plugins.count; i++) {
            FNVPluginRow *other = self.plugins[i];
            if (other == row || !other.enabled) continue;
            if (isMaster) {
                BOOL otherMaster = other.pinned ||
                    ([other.name.pathExtension caseInsensitiveCompare:@"esm"] == NSOrderedSame) ||
                    (other.path.length > 0 && [self pluginInfoForPath:other.path].isMaster);
                if (otherMaster) targetIdx = i + 1;
            } else {
                targetIdx = i + 1;
            }
        }
        if ((NSUInteger)curIdx > targetIdx) {
            [self.plugins removeObjectAtIndex:(NSUInteger)curIdx];
            [self.plugins insertObject:row atIndex:targetIdx];
        }
    }
}

- (void)removeModClicked:(id)sender {
    (void)sender;
    FNVModEntry *entry = [self targetedMod];   // filter-aware: cursor row, else the selection
    if (!entry) return;

    if (entry.isSeparator) {
        // A separator owns no files: removing it must never touch the shared mods/ folder.
        [self.mods removeObject:entry];
        [self saveState];
        [self reloadMods];
        return;
    }

    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = [NSString stringWithFormat:@"Remove %@?", entry.name];
    alert.informativeText = @"The extracted files are deleted from the mods folder. The original archive "
                            @"is not touched.";
    [alert addButtonWithTitle:@"Remove"];
    [alert addButtonWithTitle:@"Cancel"];
    if ([alert runModal] != NSAlertFirstButtonReturn) return;

    [NSFileManager.defaultManager removeItemAtPath:[self modPathForEntry:entry] error:NULL];
    [self.modsById removeObjectForKey:entry.identifier.lowercaseString];
    [self.mods removeObject:entry];
    [self saveState];
    [self reloadMods];
    [self reloadPlugins];
}

- (void)refreshClicked:(id)sender {
    (void)sender;
    [self loadState];
    [self.archiveInvalidationCheck setState:self.archiveInvalidation ? NSControlStateValueOn : NSControlStateValueOff];
    [self.pluginInfoCache removeAllObjects];
    [self.conflictOwners removeAllObjects];
    [self reloadMods];
    [self reloadPlugins];
    [self refreshProfilePopup];
}

- (void)archiveInvalidationToggled:(NSButton *)sender {
    self.archiveInvalidation = (sender.state == NSControlStateValueOn);
    [self saveState];
}

- (void)exploreGameDataClicked:(id)sender {
    (void)sender;
    NSString *dataDir = [self.gameRoot.path stringByAppendingPathComponent:@"Data"];
    NSURL *url = [NSURL fileURLWithPath:FNVIsDirectory(dataDir) ? dataDir : self.gameRoot.path isDirectory:YES];
    [NSWorkspace.sharedWorkspace openURL:url];
}

- (void)openModsFolderClicked:(id)sender {
    (void)sender;
    [NSWorkspace.sharedWorkspace openURL:[NSURL fileURLWithPath:self.storageRoot isDirectory:YES]];
}

- (void)doneClicked:(id)sender {
    (void)sender;
    [self saveState];
    [self savePluginOrder];
    [self.window performClose:nil];
}

#pragma mark Profiles (Phase 2C)

- (void)refreshProfilePopup {
    NSArray<NSString *> *profiles = FNVListProfiles(self.storageRoot);
    NSString *active = self.activeProfile ?: kFNVDefaultProfileName;
    NSPopUpButton *popup = self.profilePopup;
    if (popup) {
        [popup removeAllItems];
        [popup addItemsWithTitles:profiles];
        if ([popup itemWithTitle:active]) [popup selectItemWithTitle:active];
        popup.toolTip = [NSString stringWithFormat:@"Active profile: %@", active];
    }

    // Keep the pull-down actions' enabled states in sync with the profile list.
    NSPopUpButton *actions = self.profilesActionPopup;
    if (!actions) return;
    BOOL isDefault = [active caseInsensitiveCompare:kFNVDefaultProfileName] == NSOrderedSame;
    for (NSMenuItem *item in actions.menu.itemArray) {
        if (item.tag == 3 || item.tag == 4) item.enabled = !isDefault;
        if (item.tag == 4) item.enabled = !isDefault && profiles.count > 1;
    }
    actions.toolTip = [NSString stringWithFormat:@"Profile actions for “%@”", active];
}

// Prompts for a profile name and returns it sanitized, or nil when cancelled/invalid.
- (NSString *)promptForNewProfileNameWithTitle:(NSString *)title
                                      suggested:(NSString *)suggested {
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = title;
    alert.informativeText = @"Profiles share one mods folder, so no files are duplicated: each profile "
                            @"keeps its own enabled mods, priority order and plugins.txt.";
    NSTextField *field = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 320, 24)];
    field.placeholderString = @"Profile name";
    field.stringValue = suggested ?: @"";
    alert.accessoryView = field;
    // Focus the text field immediately so typing works without clicking it first.
    [alert layout];
    [alert.window makeFirstResponder:field];
    [alert addButtonWithTitle:@"Create"];
    [alert addButtonWithTitle:@"Cancel"];
    if ([alert runModal] != NSAlertFirstButtonReturn) return nil;

    NSString *name = FNVSanitizeProfileName(field.stringValue);
    if (name.length == 0) {
        NSAlert *warn = [[NSAlert alloc] init];
        warn.messageText = @"Invalid profile name";
        warn.informativeText = @"Enter a name that does not contain \"/\" or \":\" and is not \".\" or \"..\".";
        warn.alertStyle = NSAlertStyleWarning;
        [warn addButtonWithTitle:@"OK"];
        [warn runModal];
        return nil;
    }
    for (NSString *existing in FNVListProfiles(self.storageRoot)) {
        if ([existing caseInsensitiveCompare:name] == NSOrderedSame) {
            NSAlert *warn = [[NSAlert alloc] init];
            warn.messageText = [NSString stringWithFormat:@"Profile “%@” already exists", name];
            warn.informativeText = @"Pick a different name.";
            warn.alertStyle = NSAlertStyleWarning;
            [warn addButtonWithTitle:@"OK"];
            [warn runModal];
            return nil;
        }
    }
    return name;
}

// Saves the outgoing profile's state, flips active_profile.txt, syncs the incoming profile's
// plugins.txt into the live game files and reloads every derived view.
- (void)switchToProfile:(NSString *)profileName {
    [self switchToProfile:profileName savingCurrent:YES];
}

- (void)switchToProfile:(NSString *)profileName savingCurrent:(BOOL)savingCurrent {
    NSString *target = FNVSanitizeProfileName(profileName);
    if (target.length == 0) return;
    if ([target caseInsensitiveCompare:self.activeProfile ?: @""] == NSOrderedSame) return;

    if (savingCurrent) {
        [self saveState];
        [self savePluginOrder];
    }

    self.activeProfile = target;
    FNVSetActiveProfileName(self.storageRoot, target);
    self.modlistPath = FNVProfileModlistPath(self.storageRoot, target);

    NSString *profilePlugins = FNVProfilePluginsPath(self.storageRoot, target);
    if (FNVFileExists(profilePlugins)) {
        NSArray<NSString *> *names = FNVReadPluginNames(profilePlugins);
        if (names.count == 0) names = @[FNVMasterPluginForGameDir(self.gameDir)];
        FNVWritePluginNames(self.gameDir, self.userDir, names);
    }

    [self loadState];
    [self.archiveInvalidationCheck setState:self.archiveInvalidation ? NSControlStateValueOn : NSControlStateValueOff];
    [self.pluginInfoCache removeAllObjects];
    [self.conflictOwners removeAllObjects];
    [self reloadMods];
    [self reloadPlugins];
    [self refreshProfilePopup];
    [self refreshReShadePopup];
    fprintf(stderr, "[modmgr] profile=%s\n", self.activeProfile.UTF8String);
}

- (void)profilePopupChanged:(NSPopUpButton *)sender {
    NSString *title = sender.titleOfSelectedItem;
    if (title.length == 0) return;
    NSString *target = FNVSanitizeProfileName(title);
    if (target.length == 0 || [target caseInsensitiveCompare:self.activeProfile ?: @""] == NSOrderedSame) return;
    [self switchToProfile:target];
}

// Pull-down NSPopUpButton action for the Profiles… menu. Using a real NSControl (instead of a
// detached popUpMenuPositioningItem: menu) keeps the item actions alive during runModalForWindow:.
- (void)profilesPopupAction:(id)sender {
    NSInteger tag = [sender isKindOfClass:NSMenuItem.class]
        ? ((NSMenuItem *)sender).tag
        : self.profilesActionPopup.selectedItem.tag;
    // Pull-downs keep item 0 as their title; restore it so the next click opens the menu again.
    [self.profilesActionPopup selectItemAtIndex:0];
    [self refreshProfilePopup];
    switch (tag) {
        case 1: [self newProfileClicked:sender]; break;
        case 2: [self cloneProfileClicked:sender]; break;
        case 3: [self renameProfileClicked:sender]; break;
        case 4: [self deleteProfileClicked:sender]; break;
        case 5: [self profileSettingsClicked:sender]; break;
        case 10: [self exportModlistClicked:sender]; break;
        case 11: [self importModlistClicked:sender]; break;
        case 12: [self inspectExternalModlistClicked:sender]; break;
        default: break;
    }
    [self refreshProfilePopup];
}

- (void)newProfileClicked:(id)sender {
    (void)sender;
    NSString *base = self.activeProfile.length ? self.activeProfile : kFNVDefaultProfileName;
    NSString *name = [self promptForNewProfileNameWithTitle:@"New profile"
                                                 suggested:[NSString stringWithFormat:@"%@ Copy", base]];
    if (!name) return;

    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *dir = FNVProfileDir(self.storageRoot, name);
    [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:NULL];

    NSMutableArray<NSDictionary *> *mods = [NSMutableArray array];
    for (FNVModEntry *entry in self.mods) {
        // A brand new profile knows every shared mod but enables none of them.
        [mods addObject:FNVModEntryJSON(entry, NO)];
    }
    NSDictionary *json = @{
        @"version": @1,
        @"archiveInvalidation": @(self.archiveInvalidation),
        @"profileSpecificSaves": @NO,
        @"profileSpecificIni": @NO,
        @"mods": mods,
        @"manualPlugins": @[],
        @"reshadePreset": @"",
    };
    NSData *data = [NSJSONSerialization dataWithJSONObject:json
                                                   options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys
                                                     error:NULL];
    if (data) [data writeToFile:FNVProfileModlistPath(self.storageRoot, name) atomically:YES];

    FNVWritePluginNamesToFile(FNVProfilePluginsPath(self.storageRoot, name),
                              @[FNVMasterPluginForGameDir(self.gameDir)]);

    [self switchToProfile:name];
    fprintf(stderr, "[modmgr] created profile %s\n", name.UTF8String);
}

- (void)cloneProfileClicked:(id)sender {
    (void)sender;
    NSString *base = self.activeProfile.length ? self.activeProfile : kFNVDefaultProfileName;
    NSString *name = [self promptForNewProfileNameWithTitle:@"Clone current profile"
                                                 suggested:[NSString stringWithFormat:@"%@ Copy", base]];
    if (!name) return;

    // Flush the current profile first so the clone captures exactly what is on screen.
    [self saveState];
    [self savePluginOrder];

    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *sourceDir = FNVProfileDir(self.storageRoot, base);
    NSString *targetDir = FNVProfileDir(self.storageRoot, name);
    [fm createDirectoryAtPath:targetDir withIntermediateDirectories:YES attributes:nil error:NULL];
    for (NSString *leaf in @[@"modlist.json", @"plugins.txt"]) {
        NSString *from = [sourceDir stringByAppendingPathComponent:leaf];
        NSString *to = [targetDir stringByAppendingPathComponent:leaf];
        if (!FNVFileExists(from) || FNVFileExists(to)) continue;
        [fm copyItemAtPath:from toPath:to error:NULL];
    }

    [self switchToProfile:name];
    fprintf(stderr, "[modmgr] cloned profile %s -> %s\n", base.UTF8String, name.UTF8String);
}

- (void)renameProfileClicked:(id)sender {
    (void)sender;
    NSString *current = self.activeProfile ?: kFNVDefaultProfileName;
    if ([current caseInsensitiveCompare:kFNVDefaultProfileName] == NSOrderedSame) return;

    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"Rename profile";
    alert.informativeText = @"Shared mods are untouched; only the profile folder is renamed.";
    NSTextField *field = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 320, 24)];
    field.stringValue = current;
    alert.accessoryView = field;
    // Focus the text field immediately so typing works without clicking it first.
    [alert layout];
    [alert.window makeFirstResponder:field];
    [alert addButtonWithTitle:@"Rename"];
    [alert addButtonWithTitle:@"Cancel"];
    if ([alert runModal] != NSAlertFirstButtonReturn) return;

    NSString *name = FNVSanitizeProfileName(field.stringValue);
    if (name.length == 0 || [name caseInsensitiveCompare:current] == NSOrderedSame) return;
    for (NSString *existing in FNVListProfiles(self.storageRoot)) {
        if ([existing caseInsensitiveCompare:name] == NSOrderedSame) {
            NSAlert *warn = [[NSAlert alloc] init];
            warn.messageText = [NSString stringWithFormat:@"Profile “%@” already exists", name];
            warn.alertStyle = NSAlertStyleWarning;
            [warn addButtonWithTitle:@"OK"];
            [warn runModal];
            return;
        }
    }

    [self saveState];
    [self savePluginOrder];

    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *from = FNVProfileDir(self.storageRoot, current);
    NSString *to = FNVProfileDir(self.storageRoot, name);
    if (![fm moveItemAtPath:from toPath:to error:NULL]) {
        [fm createDirectoryAtPath:to withIntermediateDirectories:YES attributes:nil error:NULL];
        for (NSString *leaf in @[@"modlist.json", @"plugins.txt"]) {
            NSString *src = [from stringByAppendingPathComponent:leaf];
            if (!FNVFileExists(src)) continue;
            [fm copyItemAtPath:src toPath:[to stringByAppendingPathComponent:leaf] error:NULL];
        }
        [fm removeItemAtPath:from error:NULL];
    }

    self.activeProfile = name;
    FNVSetActiveProfileName(self.storageRoot, name);
    self.modlistPath = FNVProfileModlistPath(self.storageRoot, name);
    [self refreshProfilePopup];
    [self updateSummary];
    fprintf(stderr, "[modmgr] renamed profile %s -> %s\n", current.UTF8String, name.UTF8String);
}

- (void)deleteProfileClicked:(id)sender {
    (void)sender;
    NSString *current = self.activeProfile ?: kFNVDefaultProfileName;
    if ([current caseInsensitiveCompare:kFNVDefaultProfileName] == NSOrderedSame) return;
    NSArray<NSString *> *profiles = FNVListProfiles(self.storageRoot);
    if (profiles.count < 2) return;

    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = [NSString stringWithFormat:@"Delete profile “%@”?", current];
    alert.informativeText = @"Only this profile's modlist.json and plugins.txt are deleted. The shared "
                            @"mods folder is untouched.";
    alert.alertStyle = NSAlertStyleWarning;
    [alert addButtonWithTitle:@"Delete"];
    [alert addButtonWithTitle:@"Cancel"];
    if ([alert runModal] != NSAlertFirstButtonReturn) return;

    [NSFileManager.defaultManager removeItemAtPath:FNVProfileDir(self.storageRoot, current) error:NULL];

    // Do not save the outgoing state: its profile folder was just deleted.
    [self switchToProfile:kFNVDefaultProfileName savingCurrent:NO];
    [self refreshProfilePopup];
    fprintf(stderr, "[modmgr] deleted profile %s\n", current.UTF8String);
}

#pragma mark Per-profile saves & INI isolation (Phase 3C)

// profiles/<active>/Saves/ — the per-profile save-game root handed to the VFS as FNV_SAVES_DIR.
- (NSString *)profileSavesDir {
    return [FNVProfileDir(self.storageRoot, self.activeProfile ?: kFNVDefaultProfileName)
        stringByAppendingPathComponent:@"Saves"];
}

// profiles/<active>/ini/ — the per-profile INI root handed to the VFS as FNV_PROFILE_INI_DIR.
- (NSString *)profileIniDir {
    return [FNVProfileDir(self.storageRoot, self.activeProfile ?: kFNVDefaultProfileName)
        stringByAppendingPathComponent:@"ini"];
}

- (NSString *)userMyGamesDir {
    NSString *base = self.userDir.path ?: @"";
    return [base stringByAppendingPathComponent:
                [NSString stringWithFormat:@"My Games/%@", self.gameDir ?: @"FalloutNV"]];
}

// Non-destructive seed: every *.ini the user tree has and the profile does not gets a copy, so a
// fresh profile starts from the current settings instead of the game's defaults.
- (void)seedProfileIniDir {
    NSString *target = [self profileIniDir];
    NSString *source = [self userMyGamesDir];
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:target withIntermediateDirectories:YES attributes:nil error:NULL];
    for (NSString *leaf in [fm contentsOfDirectoryAtPath:source error:NULL]) {
        if ([leaf.pathExtension caseInsensitiveCompare:@"ini"] != NSOrderedSame) continue;
        NSString *to = [target stringByAppendingPathComponent:leaf];
        if (FNVFileExists(to)) continue;                       // never overwrite profile edits
        NSString *from = [source stringByAppendingPathComponent:leaf];
        if (![fm copyItemAtPath:from toPath:to error:NULL]) {
            fprintf(stderr, "[modmgr] could not seed profile INI %s\n", from.UTF8String);
        }
    }
}

- (void)openProfileSavesClicked:(id)sender {
    (void)sender;
    NSString *dir = [self profileSavesDir];
    [NSFileManager.defaultManager createDirectoryAtPath:dir
                            withIntermediateDirectories:YES attributes:nil error:NULL];
    [NSWorkspace.sharedWorkspace openURL:[NSURL fileURLWithPath:dir isDirectory:YES]];
}

- (void)openProfileIniClicked:(id)sender {
    (void)sender;
    [self seedProfileIniDir];
    [NSWorkspace.sharedWorkspace openURL:[NSURL fileURLWithPath:[self profileIniDir] isDirectory:YES]];
}

- (void)profileSettingsClicked:(id)sender {
    (void)sender;
    NSString *game = self.gameDir.length ? self.gameDir : @"FalloutNV";
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = [NSString stringWithFormat:@"Profile Settings — %@",
                         self.activeProfile ?: kFNVDefaultProfileName];
    alert.informativeText = @"Isolated data lives inside this profile's folder. Toggling an option "
                            @"never deletes existing saves or INIs.";

    NSView *accessory = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 420, 128)];

    NSButton *saves = [NSButton checkboxWithTitle:@"Profile-specific Save Games"
                                          target:nil action:nil];
    saves.frame = NSMakeRect(0, 106, 420, 20);
    saves.state = self.profileSpecificSaves ? NSControlStateValueOn : NSControlStateValueOff;
    [accessory addSubview:saves];

    NSTextField *savesHint = [NSTextField wrappingLabelWithString:
        [NSString stringWithFormat:@"Isolates My Games/%@/Saves inside this profile's folder.", game]];
    savesHint.frame = NSMakeRect(20, 82, 400, 22);
    savesHint.font = [NSFont systemFontOfSize:11];
    savesHint.textColor = NSColor.secondaryLabelColor;
    [accessory addSubview:savesHint];

    NSButton *ini = [NSButton checkboxWithTitle:@"Profile-specific INI Files"
                                       target:nil action:nil];
    ini.frame = NSMakeRect(0, 56, 420, 20);
    ini.state = self.profileSpecificIni ? NSControlStateValueOn : NSControlStateValueOff;
    [accessory addSubview:ini];

    NSTextField *iniHint = [NSTextField wrappingLabelWithString:
        [NSString stringWithFormat:@"Isolates *.ini files under My Games/%@/ inside this profile's folder.", game]];
    iniHint.frame = NSMakeRect(20, 32, 400, 22);
    iniHint.font = [NSFont systemFontOfSize:11];
    iniHint.textColor = NSColor.secondaryLabelColor;
    [accessory addSubview:iniHint];

    NSButton *openSavesBtn = [NSButton buttonWithTitle:@"Open Profile Saves"
                                                target:self
                                                action:@selector(openProfileSavesClicked:)];
    openSavesBtn.frame = NSMakeRect(0, 0, 152, 26);
    openSavesBtn.controlSize = NSControlSizeSmall;
    openSavesBtn.font = [NSFont systemFontOfSize:11];
    [accessory addSubview:openSavesBtn];

    NSButton *openIniBtn = [NSButton buttonWithTitle:@"Open Profile INI"
                                              target:self
                                              action:@selector(openProfileIniClicked:)];
    openIniBtn.frame = NSMakeRect(160, 0, 140, 26);
    openIniBtn.controlSize = NSControlSizeSmall;
    openIniBtn.font = [NSFont systemFontOfSize:11];
    [accessory addSubview:openIniBtn];

    alert.accessoryView = accessory;
    [alert addButtonWithTitle:@"Save"];
    [alert addButtonWithTitle:@"Cancel"];
    if ([alert runModal] != NSAlertFirstButtonReturn) return;

    self.profileSpecificSaves = (saves.state == NSControlStateValueOn);
    self.profileSpecificIni = (ini.state == NSControlStateValueOn);
    if (self.profileSpecificSaves) {
        [NSFileManager.defaultManager createDirectoryAtPath:[self profileSavesDir]
                                withIntermediateDirectories:YES attributes:nil error:NULL];
    }
    if (self.profileSpecificIni) [self seedProfileIniDir];
    [self saveState];
    fprintf(stderr, "[modmgr] profile %s saves_iso=%d ini_iso=%d\n",
            (self.activeProfile ?: kFNVDefaultProfileName).UTF8String,
            self.profileSpecificSaves ? 1 : 0, self.profileSpecificIni ? 1 : 0);
}

#pragma mark Portable modlist export / import & external inspection (Phase 3B)

// Builds the portable document for the active profile. Paths stay relative; SHA-256 digests are
// computed for any cached archive that still exists so an import can match renamed downloads.
- (FNVModlistDocument *)currentModlistDocument {
    NSMutableArray<FNVModlistEntry *> *entries = [NSMutableArray array];
    for (FNVModEntry *mod in self.mods) {
        if (mod.isSeparator) continue;
        FNVModlistEntry *entry = [[FNVModlistEntry alloc] init];
        entry.identifier = mod.identifier ?: @"";
        entry.name = mod.name.length ? mod.name : (mod.identifier ?: @"");
        entry.enabled = mod.enabled;
        entry.archive = mod.archive.length ? mod.archive.lastPathComponent
                                           : (mod.archivePath.lastPathComponent ?: @"");
        entry.nexusModId = mod.nexusModId;
        entry.nexusFileId = mod.nexusFileId;
        entry.version = mod.version ?: @"";
        entry.author = mod.author ?: @"";
        entry.hasX86Dll = mod.hasX86Dll;
        entry.fomodChoices = mod.fomodChoices;
        if (mod.archivePath.length && FNVFileExists(mod.archivePath)) {
            entry.archiveSha256 = [FNVModlistIO sha256ForFileAtPath:mod.archivePath] ?: @"";
        } else {
            entry.archiveSha256 = @"";
        }
        [entries addObject:entry];
    }

    NSISO8601DateFormatter *formatter = [[NSISO8601DateFormatter alloc] init];
    FNVModlistDocument *doc = [[FNVModlistDocument alloc] init];
    doc.format = @"macbeth-modlist";
    doc.version = 1;
    doc.gameDir = self.gameDir ?: @"";
    doc.profileName = self.activeProfile ?: kFNVDefaultProfileName;
    doc.exportedAt = [formatter stringFromDate:NSDate.date];
    doc.archiveInvalidation = self.archiveInvalidation;
    doc.mods = entries;
    doc.plugins = [self enabledPluginNames];
    doc.manualPlugins = self.manualPlugins ?: @[];
    doc.reshadePreset = self.reshadePreset ?: @"";
    return doc;
}

- (void)exportModlistClicked:(id)sender {
    (void)sender;
    [self saveState];
    [self savePluginOrder];
    [self refreshProfilePopup];

    NSSavePanel *panel = [NSSavePanel savePanel];
    panel.title = @"Export Modlist";
    panel.message = @"A portable .macbethlist.json with the mods, load order and recorded FOMOD "
                    @"choices of this profile. Archives are referenced by name and SHA-256, never "
                    @"copied.";
    NSString *name = [NSString stringWithFormat:@"%@-%@.macbethlist.json",
                      FNVSanitizeIdentifier(self.gameDir ?: @"Game"),
                      FNVSanitizeIdentifier(self.activeProfile ?: kFNVDefaultProfileName)];
    panel.nameFieldStringValue = name;
    UTType *jsonType = [UTType typeWithIdentifier:@"public.json"];
    if (jsonType) panel.allowedContentTypes = @[jsonType];
    if ([panel runModal] != NSModalResponseOK || !panel.URL) return;

    NSError *error = nil;
    NSData *data = [FNVModlistIO exportModlistDocument:[self currentModlistDocument] outError:&error];
    if (!data || ![data writeToFile:panel.URL.path atomically:YES]) {
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = @"Could not export the modlist";
        alert.informativeText = error.localizedDescription ?: [NSString stringWithFormat:
            @"Could not write %@.", panel.URL.path.lastPathComponent];
        alert.alertStyle = NSAlertStyleWarning;
        [alert addButtonWithTitle:@"OK"];
        [alert runModal];
        return;
    }

    NSAlert *done = [[NSAlert alloc] init];
    done.messageText = @"Modlist exported";
    done.informativeText = [NSString stringWithFormat:@"%@\n\n%lu mods · %lu enabled plugins%@",
        panel.URL.path.lastPathComponent, (unsigned long)self.mods.count,
        (unsigned long)[self enabledPluginNames].count,
        self.manualPlugins.count ? [NSString stringWithFormat:@" · %lu manual plugins",
                                                             (unsigned long)self.manualPlugins.count] : @""];
    done.alertStyle = NSAlertStyleInformational;
    [done addButtonWithTitle:@"OK"];
    [done runModal];
    fprintf(stderr, "[modmgr] exported modlist -> %s\n", panel.URL.path.UTF8String);
}

- (void)importModlistClicked:(id)sender {
    (void)sender;
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.canChooseFiles = YES;
    panel.canChooseDirectories = NO;
    panel.allowsMultipleSelection = NO;
    panel.title = @"Import Modlist";
    panel.message = @"Choose a .macbethlist.json exported by MacBeth.";
    UTType *jsonType = [UTType typeWithIdentifier:@"public.json"];
    if (jsonType) panel.allowedContentTypes = @[jsonType];
    if ([panel runModal] != NSModalResponseOK || !panel.URL) return;

    NSError *error = nil;
    NSData *data = [NSData dataWithContentsOfFile:panel.URL.path];
    FNVModlistDocument *doc = [FNVModlistIO parseModlistData:data outError:&error];
    if (!doc) {
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = @"Could not read the modlist";
        alert.informativeText = error.localizedDescription ?: @"Unknown error.";
        alert.alertStyle = NSAlertStyleWarning;
        [alert addButtonWithTitle:@"OK"];
        [alert runModal];
        return;
    }

    if (doc.gameDir.length && [doc.gameDir caseInsensitiveCompare:self.gameDir ?: @""] != NSOrderedSame) {
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = [NSString stringWithFormat:@"This modlist was exported from %@", doc.gameDir];
        alert.informativeText = [NSString stringWithFormat:
            @"The active game is %@. Mods that belong to another game will not work; import anyway?",
            self.gameDir ?: @"unknown"];
        alert.alertStyle = NSAlertStyleWarning;
        [alert addButtonWithTitle:@"Cancel"];
        [alert addButtonWithTitle:@"Import Anyway"];
        if ([alert runModal] != NSAlertSecondButtonReturn) return;
    }

    // Classify every entry: already installed, ready in Downloads/, or missing entirely.
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *downloads = [FNVNexusClient downloadsDirectoryForGameDir:self.gameDir];
    NSMutableArray<NSString *> *installedLines = [NSMutableArray array];
    NSMutableArray<NSString *> *readyLines = [NSMutableArray array];
    NSMutableArray<NSString *> *missingLines = [NSMutableArray array];
    NSMutableArray<FNVModlistEntry *> *readyEntries = [NSMutableArray array];

    for (FNVModlistEntry *entry in doc.mods) {
        FNVModEntry *existing = self.modsById[entry.identifier.lowercaseString];
        if (!existing) {
            for (FNVModEntry *candidate in self.mods) {
                if ([candidate.name caseInsensitiveCompare:entry.name] == NSOrderedSame) {
                    existing = candidate;
                    break;
                }
            }
        }
        if (existing) {
            [installedLines addObject:[NSString stringWithFormat:@"  %@%@", existing.name,
                entry.enabled ? @" (will be enabled)" : @""]];
            continue;
        }
        NSString *cached = [FNVModlistIO locateLocalArchiveForEntry:entry downloadsDir:downloads];
        if (cached.length) {
            [readyEntries addObject:entry];
            [readyLines addObject:[NSString stringWithFormat:@"  %@  ←  %@", entry.name,
                                   cached.lastPathComponent]];
            continue;
        }
        if (entry.nexusModId > 0) {
            [missingLines addObject:[NSString stringWithFormat:@"  %@  (nexusmods.com/%@/mods/%ld)",
                                     entry.name, [FNVNexusClient nexusDomainForGameDir:self.gameDir],
                                     (long)entry.nexusModId]];
        } else {
            [missingLines addObject:[NSString stringWithFormat:@"  %@  (no cached archive, no Nexus id)",
                                     entry.name]];
        }
    }

    NSMutableString *preview = [NSMutableString string];
    [preview appendFormat:@"Profile “%@” · exported %@\n", doc.profileName ?: @"(unnamed)",
                            doc.exportedAt.length ? doc.exportedAt : @"unknown"];
    if (installedLines.count) {
        [preview appendFormat:@"\nAlready installed (%lu):\n", (unsigned long)installedLines.count];
        for (NSString *line in installedLines) [preview appendFormat:@"%@\n", line];
    }
    if (readyLines.count) {
        [preview appendFormat:@"\nReady to install from Downloads/ (%lu):\n", (unsigned long)readyLines.count];
        for (NSString *line in readyLines) [preview appendFormat:@"%@\n", line];
    }
    if (missingLines.count) {
        [preview appendFormat:@"\nMissing / not cached (%lu):\n", (unsigned long)missingLines.count];
        for (NSString *line in missingLines) [preview appendFormat:@"%@\n", line];
    }
    if (doc.mods.count == 0) [preview appendString:@"\nThe document lists no mods (load order only).\n"];
    [preview appendFormat:@"\n%lu enabled plugins · %lu manual plugins · archive invalidation %@\n",
        (unsigned long)doc.plugins.count, (unsigned long)doc.manualPlugins.count,
        doc.archiveInvalidation ? @"on" : @"off"];

    NSTextView *textView = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, 560, 320)];
    textView.editable = NO;
    textView.selectable = YES;
    textView.font = [NSFont monospacedSystemFontOfSize:11 weight:NSFontWeightRegular];
    textView.string = preview;
    textView.verticallyResizable = YES;
    textView.textContainerInset = NSMakeSize(4, 4);
    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 0, 560, 320)];
    scroll.hasVerticalScroller = YES;
    scroll.documentView = textView;
    scroll.borderType = NSBezelBorder;

    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"Import this modlist into a new profile?";
    alert.informativeText = @"Profiles share the mods folder, so nothing is downloaded or duplicated "
                            @"here: cached archives are extracted and the load order is restored.";
    alert.accessoryView = scroll;
    [alert addButtonWithTitle:@"Import"];
    [alert addButtonWithTitle:@"Cancel"];
    if ([alert runModal] != NSAlertFirstButtonReturn) return;

    NSString *suggested = doc.profileName.length ? doc.profileName : @"Imported";
    NSString *profileName = [self promptForNewProfileNameWithTitle:@"Import into a new profile"
                                                        suggested:suggested];
    if (!profileName) return;

    // 1. Create the profile shell (an empty mod list, base master only).
    NSString *profileDir = FNVProfileDir(self.storageRoot, profileName);
    [fm createDirectoryAtPath:profileDir withIntermediateDirectories:YES attributes:nil error:NULL];
    FNVWritePluginNamesToFile(FNVProfilePluginsPath(self.storageRoot, profileName),
                              @[FNVMasterPluginForGameDir(self.gameDir)]);

    // 2. Extract every already-cached archive. FOMOD mods replay their recorded selection headlessly.
    NSUInteger extracted = 0;
    for (FNVModlistEntry *entry in readyEntries) {
        NSString *archive = [FNVModlistIO locateLocalArchiveForEntry:entry downloadsDir:downloads];
        if (!archive.length) continue;
        NSString *identifier = FNVSanitizeIdentifier(entry.identifier ?: entry.name);
        NSString *destination = [self.modsDir stringByAppendingPathComponent:identifier];
        if (FNVIsDirectory(destination)) continue;

        NSString *temp = [NSTemporaryDirectory() stringByAppendingPathComponent:
                             [NSString stringWithFormat:@"macbeth-import-%@", NSUUID.UUID.UUIDString]];
        [fm createDirectoryAtPath:temp withIntermediateDirectories:YES attributes:nil error:NULL];
        NSString *failure = nil;
        if (!FNVExtractArchive(archive, temp, &failure) ||
            !FNVUnwrapNestedFomodIfNeeded(temp, &failure)) {
            fprintf(stderr, "[modmgr] import: could not extract %s: %s\n", archive.lastPathComponent.UTF8String,
                    failure.UTF8String ?: "unknown error");
            [fm removeItemAtPath:temp error:NULL];
            continue;
        }

        NSMutableArray<NSString *> *installedPlugins = [NSMutableArray array];
        BOOL applied = NO;
        NSString *fomodConfig = FNVDetectFomod(temp);
        if (fomodConfig) {
            NSString *container = fomodConfig.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent;
            FNVFomodFileStateResolver fileStateBlock = ^FNVFomodFileState(NSString *relativePath) {
                return [self fomodFileStateForRelativePath:relativePath];
            };
            NSError *replayError = nil;
            FNVFomodInstallPlan *plan =
                [FNVFomodInstaller replayPlanForPackageRoot:container
                                                configPath:fomodConfig
                                           selectedChoices:entry.fomodChoices
                                            fileStateBlock:fileStateBlock
                                                  outError:&replayError];
            if (plan) {
                [fm createDirectoryAtPath:destination withIntermediateDirectories:YES attributes:nil error:NULL];
                if ([FNVFomodInstaller applyPlan:plan
                                     packageRoot:container
                                  destinationDir:destination
                                installedPlugins:installedPlugins]) {
                    applied = YES;
                } else {
                    [fm removeItemAtPath:destination error:NULL];
                }
            } else {
                fprintf(stderr, "[modmgr] import: FOMOD replay failed for %s: %s\n",
                        entry.name.UTF8String, replayError.localizedDescription.UTF8String ?: "unknown");
            }
        }

        if (!applied) {
            NSString *contentRoot = FNVNormalizeDataRoot(temp);
            [fm createDirectoryAtPath:destination withIntermediateDirectories:YES attributes:nil error:NULL];
            BOOL copied = NO;
            for (NSString *leaf in FNVContentEntries(contentRoot)) {
                NSString *from = [contentRoot stringByAppendingPathComponent:leaf];
                if ([leaf.lowercaseString isEqualToString:@"fomod"] && FNVIsDirectory(from)) continue;
                NSString *to = [destination stringByAppendingPathComponent:leaf];
                if (![fm copyItemAtPath:from toPath:to error:NULL]) continue;
                copied = YES;
                if (!FNVIsDirectory(to)) {
                    NSString *ext = leaf.pathExtension.lowercaseString;
                    if ([ext isEqualToString:@"esm"] || [ext isEqualToString:@"esp"]) {
                        [installedPlugins addObject:leaf];
                    }
                }
            }
            if (!copied) [fm removeItemAtPath:destination error:NULL];
            else applied = YES;
        }
        [fm removeItemAtPath:temp error:NULL];
        if (!applied) continue;
        extracted++;

        NSISO8601DateFormatter *formatter = [[NSISO8601DateFormatter alloc] init];
        FNVModEntry *mod = [[FNVModEntry alloc] init];
        mod.identifier = identifier;
        mod.name = entry.name.length ? entry.name : identifier;
        mod.archive = archive.lastPathComponent;
        mod.installedAt = [formatter stringFromDate:NSDate.date];
        mod.enabled = YES;
        mod.hasX86Dll = FNVTreeContainsDLL(destination);
        mod.archivePath = archive;
        mod.nexusModId = entry.nexusModId;
        mod.nexusFileId = entry.nexusFileId;
        mod.version = entry.version ?: @"";
        mod.author = entry.author ?: @"";
        mod.fomodChoices = entry.fomodChoices;
        [self.mods addObject:mod];
        self.modsById[identifier.lowercaseString] = mod;
        fprintf(stderr, "[modmgr] import: installed %s -> %s\n", archive.lastPathComponent.UTF8String,
                identifier.UTF8String);
    }

    // 3. Persist for the new profile, then adopt the imported load order, flags and plugins.txt.
    NSString *previousProfile = self.activeProfile;
    self.activeProfile = profileName;
    self.modlistPath = FNVProfileModlistPath(self.storageRoot, profileName);

    // Only the mods of this document belong to the new profile; shared extra mods stay disabled.
    NSMutableArray<FNVModEntry *> *documentMods = [NSMutableArray array];
    for (FNVModlistEntry *entry in doc.mods) {
        FNVModEntry *mod = self.modsById[FNVSanitizeIdentifier(entry.identifier ?: entry.name).lowercaseString];
        if (mod && ![documentMods containsObject:mod]) [documentMods addObject:mod];
    }
    if (documentMods.count) self.mods = documentMods;

    for (FNVModEntry *mod in self.mods) {
        BOOL matched = NO;
        for (FNVModlistEntry *entry in doc.mods) {
            if ([FNVSanitizeIdentifier(entry.identifier ?: entry.name).lowercaseString
                    isEqualToString:mod.identifier.lowercaseString]) {
                mod.enabled = entry.enabled;
                matched = YES;
                break;
            }
        }
        if (!matched) mod.enabled = NO;
    }
    if (doc.manualPlugins.count) {
        [self.manualPlugins removeAllObjects];
        [self.manualPlugins addObjectsFromArray:doc.manualPlugins];
    }
    self.archiveInvalidation = doc.archiveInvalidation;
    self.reshadePreset = doc.reshadePreset ?: @"";
    self.reshadePresetKeyPresent = YES;
    [self saveState];

    NSMutableArray<NSString *> *orderedPlugins = [NSMutableArray array];
    NSString *master = FNVMasterPluginForGameDir(self.gameDir);
    [orderedPlugins addObject:master];
    for (NSString *name in doc.plugins) {
        if (name.length == 0) continue;
        if (FNVArrayContainsCaseInsensitive(orderedPlugins, name)) continue;
        [orderedPlugins addObject:name];
    }
    FNVWritePluginNamesToFile(FNVProfilePluginsPath(self.storageRoot, profileName), orderedPlugins);

    self.activeProfile = previousProfile;   // switchToProfile: flips active_profile.txt correctly
    [self switchToProfile:profileName];
    [self.archiveInvalidationCheck setState:self.archiveInvalidation ? NSControlStateValueOn
                                                                    : NSControlStateValueOff];
    [self refreshProfilePopup];

    NSAlert *done = [[NSAlert alloc] init];
    done.messageText = [NSString stringWithFormat:@"Imported “%@”", profileName];
    done.informativeText = [NSString stringWithFormat:
        @"%lu mods extracted · %lu restored from the existing install · %lu could not be found.\n\n"
        @"Missing mods can be downloaded from their Nexus pages and installed normally; the load "
        @"order is already in place.", (unsigned long)extracted,
        (unsigned long)installedLines.count, (unsigned long)missingLines.count];
    done.alertStyle = NSAlertStyleInformational;
    [done addButtonWithTitle:@"OK"];
    [done runModal];
    fprintf(stderr, "[modmgr] imported modlist into profile %s (%lu extracted)\n",
            profileName.UTF8String, (unsigned long)extracted);
}

- (void)inspectExternalModlistClicked:(id)sender {
    (void)sender;
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.canChooseFiles = YES;
    panel.canChooseDirectories = NO;
    panel.allowsMultipleSelection = NO;
    panel.title = @"Inspect Wabbajack / Collection";
    panel.message = @"Choose a .wabbajack package, a collection.json, or an archive containing "
                    @"either one. Nothing is downloaded; mods already in Downloads/ are offered for "
                    @"import.";
    NSMutableArray<UTType *> *types = [NSMutableArray array];
    for (NSString *ext in @[@"wabbajack", @"json", @"7z", @"zip"]) {
        UTType *type = [UTType typeWithFilenameExtension:ext];
        if (type && ![types containsObject:type]) [types addObject:type];
    }
    if (types.count) panel.allowedContentTypes = types;
    if ([panel runModal] != NSModalResponseOK || !panel.URL) return;

    NSURL *downloads = [FNVNexusClient downloadsDirectoryForGameDir:self.gameDir];
    NSError *error = nil;
    FNVExternalModlistReport *report =
        [FNVModlistIO inspectExternalModlistAtURL:panel.URL
                                          gameDir:self.gameDir
                                     downloadsDir:downloads
                                         outError:&error];
    if (!report) {
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = @"Could not inspect the modlist";
        alert.informativeText = error.localizedDescription ?: @"Unknown error.";
        alert.alertStyle = NSAlertStyleWarning;
        [alert addButtonWithTitle:@"OK"];
        [alert runModal];
        return;
    }

    NSTextView *textView = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, 620, 400)];
    textView.editable = NO;
    textView.selectable = YES;
    textView.font = [NSFont monospacedSystemFontOfSize:11 weight:NSFontWeightRegular];
    textView.string = [FNVModlistIO formatExternalReport:report];
    textView.verticallyResizable = YES;
    textView.textContainerInset = NSMakeSize(4, 4);
    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 0, 620, 400)];
    scroll.hasVerticalScroller = YES;
    scroll.documentView = textView;
    scroll.borderType = NSBezelBorder;

    // Only cached, ARM64-compatible mods of a Nexus Collection can be installed in one click.
    // Phase 3: an item the native FME extension stands in for counts as compatible too.
    NSMutableArray<FNVExternalModItem *> *importable = [NSMutableArray array];
    if ([report.sourceFormat isEqualToString:@"Nexus Collection"]) {
        for (FNVExternalModItem *item in report.items) {
            BOOL compatible = item.compatibility == FNVModCompatCompatible ||
                              item.compatibility == FNVModCompatProvidedByFme;
            if (compatible && item.localArchivePath.length) {
                [importable addObject:item];
            }
        }
    }

    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = [NSString stringWithFormat:@"%@ · %@", report.sourceFormat ?: @"Modlist",
                                                   report.title ?: @"(untitled)"];
    alert.informativeText = [NSString stringWithFormat:
        @"%ld mods · %ld compatible · %ld need attention · %ld cached in Downloads/%@",
        (long)report.totalCount, (long)report.compatibleCount, (long)report.incompatibleCount,
        (long)report.localAvailableCount,
        importable.count ? @". Commit an ARM64-compatible subset below." : @" for this game."];
    alert.accessoryView = scroll;
    if (importable.count) [alert addButtonWithTitle:@"Import Local Compatible Mods"];
    [alert addButtonWithTitle:@"Close"];
    NSModalResponse response = [alert runModal];
    if (!importable.count || response != NSAlertFirstButtonReturn) return;

    NSString *profileName = [self promptForNewProfileNameWithTitle:@"Import cached compatible mods"
                                                        suggested:[NSString stringWithFormat:@"%@ Imported",
                                                                   report.title ?: @"Collection"]];
    if (!profileName) return;
    [self installCachedExternalItems:importable intoProfile:profileName];
}

// Extracts every item whose archive is already cached into a brand new profile.
- (void)installCachedExternalItems:(NSArray<FNVExternalModItem *> *)items
                       intoProfile:(NSString *)profileName {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *profileDir = FNVProfileDir(self.storageRoot, profileName);
    [fm createDirectoryAtPath:profileDir withIntermediateDirectories:YES attributes:nil error:NULL];
    FNVWritePluginNamesToFile(FNVProfilePluginsPath(self.storageRoot, profileName),
                              @[FNVMasterPluginForGameDir(self.gameDir)]);

    NSString *previousProfile = self.activeProfile;
    self.activeProfile = profileName;
    self.modlistPath = FNVProfileModlistPath(self.storageRoot, profileName);
    self.mods = [NSMutableArray array];
    [self.modsById removeAllObjects];
    [self.manualPlugins removeAllObjects];

    NSUInteger installed = 0;
    for (FNVExternalModItem *item in items) {
        NSString *archive = item.localArchivePath;
        if (!FNVIsDirectory(self.modsDir)) break;
        if (!FNVFileExists(archive)) continue;
        NSString *identifier = FNVSanitizeIdentifier(item.name.length ? item.name : archive.lastPathComponent);
        NSString *destination = [self.modsDir stringByAppendingPathComponent:identifier];

        NSString *temp = [NSTemporaryDirectory() stringByAppendingPathComponent:
                             [NSString stringWithFormat:@"macbeth-import-%@", NSUUID.UUID.UUIDString]];
        [fm createDirectoryAtPath:temp withIntermediateDirectories:YES attributes:nil error:NULL];
        NSString *failure = nil;
        if (!FNVExtractArchive(archive, temp, &failure) ||
            !FNVUnwrapNestedFomodIfNeeded(temp, &failure)) {
            fprintf(stderr, "[modmgr] import: could not extract %s: %s\n", archive.lastPathComponent.UTF8String,
                    failure.UTF8String ?: "unknown error");
            [fm removeItemAtPath:temp error:NULL];
            continue;
        }
        NSString *contentRoot = FNVNormalizeDataRoot(temp);
        [fm createDirectoryAtPath:destination withIntermediateDirectories:YES attributes:nil error:NULL];
        BOOL copied = NO;
        for (NSString *leaf in FNVContentEntries(contentRoot)) {
            if ([leaf.lowercaseString isEqualToString:@"fomod"]) continue;
            if ([fm copyItemAtPath:[contentRoot stringByAppendingPathComponent:leaf]
                            toPath:[destination stringByAppendingPathComponent:leaf]
                             error:NULL]) {
                copied = YES;
            }
        }
        [fm removeItemAtPath:temp error:NULL];
        if (!copied) {
            [fm removeItemAtPath:destination error:NULL];
            continue;
        }

        NSISO8601DateFormatter *formatter = [[NSISO8601DateFormatter alloc] init];
        FNVModEntry *mod = [[FNVModEntry alloc] init];
        mod.identifier = identifier;
        mod.name = item.name.length ? item.name : identifier;
        mod.archive = archive.lastPathComponent;
        mod.installedAt = [formatter stringFromDate:NSDate.date];
        mod.enabled = YES;
        mod.hasX86Dll = FNVTreeContainsDLL(destination);
        mod.archivePath = archive;
        mod.nexusModId = item.nexusModId;
        mod.nexusFileId = item.nexusFileId;
        mod.version = item.version ?: @"";
        mod.author = item.author ?: @"";
        [self.mods addObject:mod];
        self.modsById[identifier.lowercaseString] = mod;
        installed++;
    }

    [self saveState];
    self.activeProfile = previousProfile;
    [self switchToProfile:profileName];
    [self reloadMods];
    [self reloadPlugins];
    [self refreshProfilePopup];

    NSAlert *done = [[NSAlert alloc] init];
    done.messageText = [NSString stringWithFormat:@"Imported %lu mod%@ into “%@”",
                        (unsigned long)installed, installed == 1 ? @"" : @"s", profileName];
    done.informativeText = @"x86-only mods were skipped; install any remaining compatible mods from "
                            @"their Nexus pages to complete the collection.";
    done.alertStyle = NSAlertStyleInformational;
    [done addButtonWithTitle:@"OK"];
    [done runModal];
    fprintf(stderr, "[modmgr] imported %lu cached collection mods into %s\n",
            (unsigned long)installed, profileName.UTF8String);
}

#pragma mark Overwrite (Phase 2C)

// Pull-down NSPopUpButton action for the Overwrite menu (see profilesPopupAction:).
- (void)overwritePopupAction:(id)sender {
    NSInteger tag = [sender isKindOfClass:NSMenuItem.class]
        ? ((NSMenuItem *)sender).tag
        : self.overwritePopup.selectedItem.tag;
    [self.overwritePopup selectItemAtIndex:0];
    [self updateOverwriteButton];
    switch (tag) {
        case 1: [self openOverwriteFolderClicked:sender]; break;
        case 2: [self createModFromOverwriteClicked:sender]; break;
        case 3: [self clearOverwriteClicked:sender]; break;
        default: break;
    }
    [self updateOverwriteButton];
}

- (void)openOverwriteFolderClicked:(id)sender {
    (void)sender;
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:self.overwriteDir withIntermediateDirectories:YES attributes:nil error:NULL];
    [NSWorkspace.sharedWorkspace openURL:[NSURL fileURLWithPath:self.overwriteDir isDirectory:YES]];
}

- (void)createModFromOverwriteClicked:(id)sender {
    (void)sender;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSArray<NSString *> *items = FNVContentEntries(self.overwriteDir);
    if (items.count == 0) return;

    // Top-level .esm/.esp files are counted before the move so the entry can be skipped instead of
    // producing an orphan plugin-free "mod".
    NSMutableArray<NSString *> *plugins = [NSMutableArray array];
    for (NSString *leaf in items) {
        NSString *ext = leaf.pathExtension.lowercaseString;
        if ([ext isEqualToString:@"esm"] || [ext isEqualToString:@"esp"]) [plugins addObject:leaf];
    }
    NSString *suggested = @"Overwrite Output";
    if (plugins.count == 1) {
        suggested = plugins.firstObject.stringByDeletingPathExtension;
    } else if (plugins.count > 1) {
        suggested = [NSString stringWithFormat:@"%@ + %lu plugins",
                     plugins.firstObject.stringByDeletingPathExtension,
                     (unsigned long)plugins.count - 1];
    }

    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"Create mod from overwrite";
    alert.informativeText = @"The files currently in the overwrite folder are moved into a new mod, so "
                            @"they count as a normal priority-ordered mod from now on.";
    NSTextField *field = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 320, 24)];
    field.placeholderString = @"Overwrite Output";
    field.stringValue = suggested;
    alert.accessoryView = field;
    // Focus the text field immediately so typing works without clicking it first.
    [alert layout];
    [alert.window makeFirstResponder:field];
    [alert addButtonWithTitle:@"Create Mod"];
    [alert addButtonWithTitle:@"Cancel"];
    if ([alert runModal] != NSAlertFirstButtonReturn) return;

    NSString *display = FNVTrimmed(field.stringValue);
    if (display.length == 0) display = suggested;

    NSString *base = FNVSanitizeIdentifier(display);
    NSString *identifier = base;
    for (int suffix = 2; FNVFileExists([self.modsDir stringByAppendingPathComponent:identifier]); suffix++) {
        identifier = [NSString stringWithFormat:@"%@-%d", base, suffix];
        if (suffix > 9999) break;
    }
    NSString *destination = [self.modsDir stringByAppendingPathComponent:identifier];
    [fm createDirectoryAtPath:destination withIntermediateDirectories:YES attributes:nil error:NULL];

    NSMutableArray<NSString *> *installedPlugins = [NSMutableArray array];
    BOOL moved = NO;
    for (NSString *leaf in items) {
        NSString *from = [self.overwriteDir stringByAppendingPathComponent:leaf];
        NSString *to = [destination stringByAppendingPathComponent:leaf];
        NSError *error = nil;
        if (![fm moveItemAtPath:from toPath:to error:&error]) {
            fprintf(stderr, "[modmgr] overwrite: could not move %s: %s\n", from.UTF8String,
                    error.localizedDescription.UTF8String ?: "unknown error");
            continue;
        }
        moved = YES;
        if (!FNVIsDirectory(to)) {
            NSString *ext = leaf.pathExtension.lowercaseString;
            if ([ext isEqualToString:@"esm"] || [ext isEqualToString:@"esp"]) {
                [installedPlugins addObject:leaf];
            }
        }
    }

    // Keep overwrite/ itself so the running VFS host can keep writing into it.
    [fm createDirectoryAtPath:self.overwriteDir withIntermediateDirectories:YES attributes:nil error:NULL];

    if (!moved) {
        [fm removeItemAtPath:destination error:NULL];
        NSAlert *warn = [[NSAlert alloc] init];
        warn.messageText = @"Nothing could be moved out of the overwrite folder";
        warn.alertStyle = NSAlertStyleWarning;
        [warn addButtonWithTitle:@"OK"];
        [warn runModal];
        return;
    }

    NSISO8601DateFormatter *formatter = [[NSISO8601DateFormatter alloc] init];
    FNVModEntry *entry = [[FNVModEntry alloc] init];
    entry.identifier = identifier;
    entry.name = display;
    entry.archive = @"";
    entry.installedAt = [formatter stringFromDate:NSDate.date];
    entry.enabled = YES;
    entry.hasX86Dll = FNVTreeContainsDLL(destination);
    [self.mods addObject:entry];
    self.modsById[identifier.lowercaseString] = entry;

    [self saveState];
    [self autoEnableInstalledPlugins:installedPlugins];
    [self savePluginOrder];
    [self reloadMods];
    [self reloadPlugins];
    fprintf(stderr, "[modmgr] overwrite -> %s (plugins=%lu)\n", identifier.UTF8String,
            (unsigned long)installedPlugins.count);
}

- (void)clearOverwriteClicked:(id)sender {
    (void)sender;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSArray<NSString *> *items = FNVContentEntries(self.overwriteDir);
    if (items.count == 0) return;

    NSUInteger count = [self overwriteFileCount];
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"Clear the overwrite folder?";
    alert.informativeText = [NSString stringWithFormat:
        @"%lu file%@ written by the game at runtime will be deleted. This cannot be undone.",
        (unsigned long)count, count == 1 ? @"" : @"s"];
    alert.alertStyle = NSAlertStyleWarning;
    [alert addButtonWithTitle:@"Clear"];
    [alert addButtonWithTitle:@"Cancel"];
    if ([alert runModal] != NSAlertFirstButtonReturn) return;

    for (NSString *leaf in items) {
        [fm removeItemAtPath:[self.overwriteDir stringByAppendingPathComponent:leaf] error:NULL];
    }
    [fm createDirectoryAtPath:self.overwriteDir withIntermediateDirectories:YES attributes:nil error:NULL];

    [self reloadPlugins];
    [self updateSummary];
    fprintf(stderr, "[modmgr] overwrite cleared (%lu files)\n", (unsigned long)count);
}

#pragma mark Phase 3C: filtered reordering guard & category separators

// A filtered list is display-only: reordering through it would scramble the real priority order.
- (BOOL)refuseReorderWhileFiltered {
    if (![self modsFiltered] && ![self pluginsFiltered]) return NO;
    NSBeep();
    self.summaryLabel.stringValue = @"Clear the search field to reorder mods or plugins.";
    return YES;
}

- (void)createSeparatorClicked:(id)sender {
    (void)sender;
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"Create category separator";
    alert.informativeText = @"A separator is a visual divider in the priority list. It installs "
                            @"nothing and never affects conflicts or the load order.";
    NSTextField *field = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 320, 24)];
    field.placeholderString = @"e.g. Textures";
    alert.accessoryView = field;
    // Focus the text field immediately so typing works without clicking it first.
    [alert layout];
    [alert.window makeFirstResponder:field];
    [alert addButtonWithTitle:@"Create"];
    [alert addButtonWithTitle:@"Cancel"];
    if ([alert runModal] != NSAlertFirstButtonReturn) return;

    NSString *name = [field.stringValue stringByTrimmingCharactersInSet:
                         NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (name.length == 0) return;

    FNVModEntry *separator = [[FNVModEntry alloc] init];
    separator.identifier = [NSString stringWithFormat:@"--separator-%@",
                            [NSUUID.UUID.UUIDString substringToIndex:8]].lowercaseString;
    separator.name = name;
    separator.archive = @"";
    separator.installedAt = @"";
    separator.enabled = NO;
    separator.isSeparator = YES;

    // Insert right after the selected row, or at the end when nothing is selected.
    NSInteger insertAt = [self targetedModVisibleRow];
    NSInteger realInsert = insertAt < 0 ? (NSInteger)self.mods.count
                                        : [self realModIndexForVisibleRow:insertAt] + 1;
    if (realInsert < 0 || realInsert > (NSInteger)self.mods.count) realInsert = (NSInteger)self.mods.count;
    [self.mods insertObject:separator atIndex:(NSUInteger)realInsert];
    self.modsById[separator.identifier.lowercaseString] = separator;
    [self saveState];
    [self reloadMods];
    fprintf(stderr, "[modmgr] created separator %s at %ld\n", name.UTF8String, (long)realInsert);
}

#pragma mark Phase 3C: hide / unhide individual files

// Lists every file under mods/<id>/ — both plain and ".mohidden" — with the state the browser
// shows: Active (visible to the game), Hidden, Overwrites (also shipped by a lower mod) and
// Overridden (shadowed by a higher-priority mod).
- (NSArray<NSDictionary<NSString *, NSString *> *> *)fileBrowserRowsForEntry:(FNVModEntry *)entry {
    NSMutableArray<NSDictionary<NSString *, NSString *> *> *rows = [NSMutableArray array];
    NSString *root = [self modPathForEntry:entry];
    if (!FNVIsDirectory(root)) return rows;
    NSUInteger index = [self.mods indexOfObject:entry];
    if (index == NSNotFound) index = 0;

    NSMutableArray<NSString *> *visible = [NSMutableArray array];
    FNVEnumerateFilesEx(root, YES, ^(NSString *relPath, NSString *fullPath) {
        (void)fullPath;
        [visible addObject:relPath];
    });
    [visible sortUsingSelector:@selector(caseInsensitiveCompare:)];

    for (NSString *rel in visible) {
        BOOL hidden = FNVIsHiddenFileName(rel);
        NSString *gameRel = FNVVisibleRelativePath(rel);
        NSString *state = hidden ? @"Hidden" : @"Active";
        NSArray<NSNumber *> *owners = self.conflictOwners[gameRel.lowercaseString];
        if (!hidden && index < self.mods.count) {
            // Overwrites = beats a lower-priority mod; Overridden = shadowed by a higher one.
            BOOL wins = NO, loses = NO;
            for (NSNumber *owner in owners) {
                NSUInteger other = owner.unsignedIntegerValue;
                if (other == index) continue;
                if (other < index) wins = YES;
                else loses = YES;
            }
            if (wins && loses) state = @"Overwrites & Overridden";
            else if (wins) state = @"Overwrites";
            else if (loses) state = @"Overridden";
        }
        [rows addObject:@{@"path": rel, @"state": state}];
    }
    return rows;
}

// Renames <file> <-> <file>.mohidden on disk. Returns the new relative path, or nil on failure.
- (NSString *)toggleHiddenStateForFile:(NSString *)relPath inEntry:(FNVModEntry *)entry {
    NSString *root = [self modPathForEntry:entry];
    NSString *from = [root stringByAppendingPathComponent:relPath];
    NSString *targetRel = FNVIsHiddenFileName(relPath) ? [relPath stringByDeletingPathExtension]
                                                       : [relPath stringByAppendingString:@".mohidden"];
    NSString *to = [root stringByAppendingPathComponent:targetRel];
    if (!FNVFileExists(from)) return nil;
    if (FNVFileExists(to)) {
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = @"Both spellings exist";
        alert.informativeText = [NSString stringWithFormat:
            @"“%@” and “%@” are both on disk. Delete the one you do not want and try again.",
            relPath, targetRel];
        alert.alertStyle = NSAlertStyleWarning;
        [alert addButtonWithTitle:@"OK"];
        [alert runModal];
        return nil;
    }
    NSError *error = nil;
    if (![NSFileManager.defaultManager moveItemAtPath:from toPath:to error:&error]) {
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = @"Could not change the file's visibility";
        alert.informativeText = error.localizedDescription ?: @"Unknown filesystem error.";
        alert.alertStyle = NSAlertStyleWarning;
        [alert addButtonWithTitle:@"OK"];
        [alert runModal];
        return nil;
    }
    fprintf(stderr, "[modmgr] %s %s\n", FNVIsHiddenFileName(relPath) ? "unhid" : "hid",
            targetRel.UTF8String);
    return targetRel;
}

- (void)browseFilesClicked:(id)sender {
    (void)sender;
    FNVModEntry *entry = [self targetedMod];
    if (!entry || entry.isSeparator) return;

    NSWindow *panel = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 680, 440)
                                                  styleMask:(NSWindowStyleMaskTitled |
                                                             NSWindowStyleMaskClosable)
                                                    backing:NSBackingStoreBuffered
                                                      defer:NO];
    panel.title = [NSString stringWithFormat:@"Files — %@", entry.name ?: entry.identifier];
    panel.releasedWhenClosed = NO;
    NSView *content = panel.contentView;

    NSTextField *hint = [NSTextField labelWithString:
        @"A file renamed to “<name>.mohidden” is invisible to the game but kept on disk."];
    hint.frame = NSMakeRect(16, 406, 648, 16);
    hint.font = [NSFont systemFontOfSize:11];
    hint.textColor = NSColor.secondaryLabelColor;
    [content addSubview:hint];

    NSTableView *table = [[NSTableView alloc] initWithFrame:NSMakeRect(0, 0, 648, 320)];
    table.usesAlternatingRowBackgroundColors = YES;
    table.allowsMultipleSelection = NO;
    NSTableColumn *pathColumn = [[NSTableColumn alloc] initWithIdentifier:@"path"];
    pathColumn.title = @"Relative Path";
    pathColumn.width = 470;
    [table addTableColumn:pathColumn];
    NSTableColumn *stateColumn = [[NSTableColumn alloc] initWithIdentifier:@"state"];
    stateColumn.title = @"State";
    stateColumn.width = 160;
    [table addTableColumn:stateColumn];
    table.headerView = [[NSTableHeaderView alloc] init];

    // A tiny local data source/delegate: the browser is self-contained and modal.
    NSMutableArray<NSDictionary<NSString *, NSString *> *> *rows = [NSMutableArray arrayWithArray:
        [self fileBrowserRowsForEntry:entry]];
    FNVFileBrowserSource *source = [[FNVFileBrowserSource alloc] initWithRows:rows];
    __block NSString *pendingSelection = nil;
    __weak FNVFileBrowserSource *weakSource = source;
    void (^refresh)(void) = ^{
        [rows setArray:[self fileBrowserRowsForEntry:entry]];
        weakSource.rows = rows;
        [table reloadData];
    };
    source.actionHandler = ^(NSString *relPath) {
        NSString *updated = [self toggleHiddenStateForFile:relPath inEntry:entry];
        if (updated) pendingSelection = updated;
        refresh();
        if (pendingSelection.length) {
            for (NSUInteger i = 0; i < rows.count; i++) {
                if ([rows[i][@"path"] isEqualToString:pendingSelection]) {
                    [table selectRowIndexes:[NSIndexSet indexSetWithIndex:i] byExtendingSelection:NO];
                    [table scrollRowToVisible:(NSInteger)i];
                    break;
                }
            }
        }
    };
    table.dataSource = source;
    table.delegate = source;

    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(16, 72, 648, 320)];
    scroll.hasVerticalScroller = YES;
    scroll.borderType = NSBezelBorder;
    scroll.documentView = table;
    [content addSubview:scroll];

    NSButton *toggleButton = [NSButton buttonWithTitle:@"Hide / Unhide File" target:source
                                                action:@selector(toggleClicked:)];
    toggleButton.frame = NSMakeRect(16, 30, 170, 30);
    toggleButton.toolTip = @"Rename the selected file to “<name>.mohidden” (or back again)";
    source.table = table;
    [content addSubview:toggleButton];

    NSButton *closeButton = [NSButton buttonWithTitle:@"Close" target:source
                                               action:@selector(closeClicked:)];
    closeButton.frame = NSMakeRect(566, 30, 98, 30);
    closeButton.keyEquivalent = @"\r";
    source.window = panel;
    [content addSubview:closeButton];

    [panel center];
    [NSApp runModalForWindow:panel];
    [panel orderOut:nil];
    [panel close];

    // Hidden files change conflict resolution and plugin discovery: refresh both panes.
    [self reloadMods];
    [self reloadPlugins];
}

#pragma mark Rename

- (void)beginRenameForRow:(NSInteger)row {
    FNVModEntry *entry = [self modAtRow:row];
    if (!entry) return;
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = entry.isSeparator ? @"Rename separator" : @"Rename mod";
    alert.informativeText = @"Display name shown in this list only.";
    NSTextField *field = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 320, 24)];
    field.stringValue = entry.name ?: entry.identifier;
    alert.accessoryView = field;
    // Focus the text field immediately so typing works without clicking it first.
    [alert layout];
    [alert.window makeFirstResponder:field];
    [alert addButtonWithTitle:@"Rename"];
    [alert addButtonWithTitle:@"Cancel"];
    if ([alert runModal] != NSAlertFirstButtonReturn) return;
    NSString *name = [field.stringValue stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (name.length == 0) return;
    entry.name = name;
    [self saveState];
    [self reloadMods];
    [self reloadPlugins];
}

#pragma mark Plugin actions

- (void)moveModUpClicked:(id)sender {
    (void)sender;
    if ([self refuseReorderWhileFiltered]) return;
    NSInteger row = self.modsTable.selectedRow;
    if (row <= 0 || row >= (NSInteger)self.mods.count) return;
    [self.mods exchangeObjectAtIndex:(NSUInteger)row withObjectAtIndex:(NSUInteger)(row - 1)];
    [self saveState];
    [self reloadMods];
    [self reloadPlugins];
    [self.modsTable selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)(row - 1)]
                byExtendingSelection:NO];
}

- (void)moveModDownClicked:(id)sender {
    (void)sender;
    if ([self refuseReorderWhileFiltered]) return;
    NSInteger row = self.modsTable.selectedRow;
    if (row < 0 || row + 1 >= (NSInteger)self.mods.count) return;
    [self.mods exchangeObjectAtIndex:(NSUInteger)row withObjectAtIndex:(NSUInteger)(row + 1)];
    [self saveState];
    [self reloadMods];
    [self reloadPlugins];
    [self.modsTable selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)(row + 1)]
                byExtendingSelection:NO];
}

- (void)movePluginUpClicked:(id)sender {
    (void)sender;
    if ([self refuseReorderWhileFiltered]) return;
    NSInteger row = self.pluginsTable.selectedRow;
    if (row <= 1 || row >= (NSInteger)self.plugins.count) return;
    FNVPluginRow *row0 = [self pluginAtRow:row - 1];
    if (row0.pinned) return;
    [self.plugins exchangeObjectAtIndex:(NSUInteger)row withObjectAtIndex:(NSUInteger)(row - 1)];
    [self savePluginOrder];
    [self validatePlugins];
    [self.pluginsTable reloadData];
    [self updateSummary];
    [self.pluginsTable selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)(row - 1)]
                  byExtendingSelection:NO];
}

- (void)movePluginDownClicked:(id)sender {
    (void)sender;
    if ([self refuseReorderWhileFiltered]) return;
    NSInteger row = self.pluginsTable.selectedRow;
    if (row < 1 || row + 1 >= (NSInteger)self.plugins.count) return;
    [self.plugins exchangeObjectAtIndex:(NSUInteger)row withObjectAtIndex:(NSUInteger)(row + 1)];
    [self savePluginOrder];
    [self validatePlugins];
    [self.pluginsTable reloadData];
    [self updateSummary];
    [self.pluginsTable selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)(row + 1)]
                  byExtendingSelection:NO];
}

#pragma mark Automatic sorting (Phase 2B)

- (NSArray<FNVSortPluginInput *> *)sortInputsForEnabledPlugins {
    NSMutableArray<FNVSortPluginInput *> *inputs = [NSMutableArray array];
    for (FNVPluginRow *row in self.plugins) {
        if (!row.enabled) continue;
        FNVSortPluginInput *input = [[FNVSortPluginInput alloc] init];
        input.name = row.name;
        input.pinned = row.pinned;
        FNVTes4Info *info = row.path.length ? [self pluginInfoForPath:row.path] : nil;
        input.isMaster = info ? info.isMaster
                              : ([row.name.pathExtension caseInsensitiveCompare:@"esm"] == NSOrderedSame);
        if (row.pinned) input.isMaster = YES;
        input.masters = info.masters ?: @[];
        [inputs addObject:input];
    }
    return inputs;
}

- (NSTextView *)monospacedTextView:(NSString *)text frame:(NSRect)frame {
    NSTextView *view = [[NSTextView alloc] initWithFrame:frame];
    view.editable = NO;
    view.selectable = YES;
    view.font = [NSFont monospacedSystemFontOfSize:11 weight:NSFontWeightRegular];
    view.string = text;
    view.verticallyResizable = YES;
    view.textContainerInset = NSMakeSize(4, 4);
    return view;
}

- (void)applySortedPluginNames:(NSArray<NSString *> *)sortedNames {
    NSMutableDictionary<NSString *, FNVPluginRow *> *rowByKey = [NSMutableDictionary dictionary];
    for (FNVPluginRow *row in self.plugins) rowByKey[row.name.lowercaseString] = row;

    NSMutableArray<FNVPluginRow *> *reordered = [NSMutableArray arrayWithCapacity:self.plugins.count];
    NSMutableSet<NSString *> *placed = [NSMutableSet set];
    for (NSString *name in sortedNames) {
        FNVPluginRow *row = rowByKey[name.lowercaseString];
        if (!row || [placed containsObject:name.lowercaseString]) continue;
        [placed addObject:name.lowercaseString];
        [reordered addObject:row];
    }
    // Disabled rows (and anything the sorter did not see) keep their existing relative order.
    for (FNVPluginRow *row in self.plugins) {
        if ([placed containsObject:row.name.lowercaseString]) continue;
        [placed addObject:row.name.lowercaseString];
        [reordered addObject:row];
    }
    self.plugins = reordered;
    [self savePluginOrder];
    [self validatePlugins];
    [self.pluginsTable reloadData];
    [self updateSummary];
}

- (void)sortPluginsClicked:(id)sender {
    (void)sender;
    if ([self pluginsFiltered]) {
        // Sorting always applies to the whole load order; an invisible row would confuse the
        // before/after preview, so ask for an unfiltered view first.
        [self refuseReorderWhileFiltered];
        return;
    }
    if (self.plugins.count < 2) {
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = @"Nothing to sort";
        alert.informativeText = @"There is only the base game master in the load order.";
        [alert addButtonWithTitle:@"OK"];
        [alert runModal];
        return;
    }

    NSURL *cacheURL = [FNVPluginSorter masterlistCacheURLForGameDir:self.gameDir];
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *offlineNote = nil;
    if (![fm fileExistsAtPath:cacheURL.path]) {
        // No masterlist yet: fetch it once, but never block the offline TES4/MAST sort on network.
        // NSURLSession delivers on its own background queue, so waiting here is safe.
        NSError *downloadError = nil;
        if (![FNVPluginSorter updateMasterlistForGameDir:self.gameDir outError:&downloadError]) {
            offlineNote = downloadError.localizedDescription ?: @"the download failed";
        }
    }

    NSString *cachePath = [fm fileExistsAtPath:cacheURL.path] ? cacheURL.path : nil;
    // Phase 3C: the user's own LOOT overrides ride along and outrank the masterlist.
    NSDictionary<NSString *, NSDictionary *> *userRules =
        [FNVPluginSorter loadUserRulesForGameDir:self.gameDir];
    FNVSortResult *result = [FNVPluginSorter sortPlugins:[self sortInputsForEnabledPlugins]
                                                 gameDir:self.gameDir
                                          masterlistPath:cachePath
                                               userRules:userRules];

    NSMutableString *text = [NSMutableString string];
    if (result.usedMasterlist) {
        [text appendFormat:@"LOOT masterlist: %lu plugin rules read from\n    %@\n\n",
                           (unsigned long)result.masterlistPluginCount, cachePath];
    } else if (offlineNote) {
        [text appendFormat:@"Offline sort (no LOOT masterlist).\nThe download failed: %@\n\n", offlineNote];
    } else {
        [text appendString:@"Offline sort (no LOOT masterlist cached yet).\n"
                        @"Masters, TES4 master dependencies and official DLC order are still applied.\n\n"];
    }
    if (userRules.count) {
        [text appendFormat:@"User rules: %lu plugin%@ overridden in userlist.json\n\n",
                           (unsigned long)userRules.count, userRules.count == 1 ? @"" : @"s"];
    }
    if (result.movedCount > 0) {
        [text appendFormat:@"%lu plugin%@ move%@:\n", (unsigned long)result.movedCount,
                           result.movedCount == 1 ? @"" : @"s", result.movedCount == 1 ? @"s" : @""];
        for (NSString *change in result.changes) [text appendFormat:@"    %@\n", change];
    } else {
        [text appendString:@"Load order is already optimal.\n"];
    }
    if (result.warnings.count) {
        [text appendFormat:@"\nWarnings (%lu):\n", (unsigned long)result.warnings.count];
        for (NSString *warning in result.warnings) [text appendFormat:@"    • %@\n", warning];
    }

    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 0, 560, 320)];
    scroll.hasVerticalScroller = YES;
    scroll.borderType = NSBezelBorder;
    scroll.documentView = [self monospacedTextView:text frame:NSMakeRect(0, 0, 560, 320)];

    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = result.movedCount > 0 ? @"Sorted load order preview" : @"Load order check";
    alert.informativeText = @"Review the reordering before it is written to plugins.txt.";
    alert.accessoryView = scroll;
    BOOL apply = NO;
    if (result.movedCount > 0) {
        [alert addButtonWithTitle:@"Apply Order"];
        [alert addButtonWithTitle:@"Cancel"];
        apply = [alert runModal] == NSAlertFirstButtonReturn;
    } else {
        [alert addButtonWithTitle:@"OK"];
        [alert runModal];
    }

    // Remember the LOOT notes so plugin row tooltips can show them (missing masters win).
    self.lootNotes = result.pluginNotes ?: @{};
    [self.pluginsTable reloadData];

    if (apply) [self applySortedPluginNames:result.sortedNames];
}

- (void)updateLootClicked:(id)sender {
    (void)sender;
    NSError *error = nil;
    BOOL ok = [FNVPluginSorter updateMasterlistForGameDir:self.gameDir outError:&error];
    NSURL *cacheURL = [FNVPluginSorter masterlistCacheURLForGameDir:self.gameDir];
    NSAlert *alert = [[NSAlert alloc] init];
    if (ok) {
        NSDictionary *attributes =
            [NSFileManager.defaultManager attributesOfItemAtPath:cacheURL.path error:NULL];
        unsigned long long size = [attributes[NSFileSize] unsignedLongLongValue];
        alert.messageText = @"LOOT masterlist updated";
        alert.informativeText = [NSString stringWithFormat:@"%@ (%llu KB)\n%@",
                                 self.gameDir, size / 1024, cacheURL.path];
    } else {
        alert.messageText = @"Could not update the LOOT masterlist";
        alert.informativeText = error.localizedDescription ?: @"Unknown network error.";
        alert.alertStyle = NSAlertStyleWarning;
    }
    [alert addButtonWithTitle:@"OK"];
    [alert runModal];
}

#pragma mark LOOT user rules (Phase 3C)

- (void)reloadAfterUserRuleChange {
    [self rebuildPluginRows];
    [self validatePlugins];
    [self rebuildFilteredIndices];
    [self.pluginsTable reloadData];
    [self updateSummary];
}

- (BOOL)storeUserRules:(NSDictionary<NSString *, NSDictionary *> *)rules {
    NSError *error = nil;
    if ([FNVPluginSorter saveUserRules:rules forGameDir:self.gameDir outError:&error]) {
        self.lootUserRules = [FNVPluginSorter loadUserRulesForGameDir:self.gameDir];
        return YES;
    }
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"Could not save the LOOT user rules";
    alert.informativeText = error.localizedDescription ?: @"Unknown error.";
    alert.alertStyle = NSAlertStyleWarning;
    [alert addButtonWithTitle:@"OK"];
    [alert runModal];
    return NO;
}

// "Load After..." — pick another plugin plus the summary of the current user edges.
- (void)editLootAfterRuleClicked:(id)sender {
    (void)sender;
    FNVPluginRow *plugin = [self targetedPlugin];
    if (!plugin || plugin.pinned) return;

    NSMutableDictionary<NSString *, NSDictionary *> *rules =
        [[FNVPluginSorter loadUserRulesForGameDir:self.gameDir] mutableCopy];
    NSMutableDictionary *rule = [(rules[plugin.name.lowercaseString] ?: @{}) mutableCopy];
    NSArray<NSString *> *current = [rule[@"after"] isKindOfClass:NSArray.class] ? rule[@"after"] : @[];

    NSMutableArray<NSString *> *choices = [NSMutableArray array];
    for (FNVPluginRow *candidate in self.plugins) {
        if (candidate == plugin) continue;
        if ([candidate.name caseInsensitiveCompare:plugin.name] == NSOrderedSame) continue;
        [choices addObject:candidate.name];
    }
    if (choices.count == 0) {
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = @"No other plugins to load after";
        alert.informativeText = @"Enable at least one more plugin first.";
        [alert addButtonWithTitle:@"OK"];
        [alert runModal];
        return;
    }

    NSPopUpButton *popup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(0, 0, 340, 26) pullsDown:NO];
    [popup addItemsWithTitles:choices];
    NSView *accessory = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 360, 92)];
    NSTextField *label = [NSTextField labelWithString:[NSString stringWithFormat:@"%@ loads after:", plugin.name]];
    label.frame = NSMakeRect(0, 68, 360, 18);
    label.font = [NSFont systemFontOfSize:11];
    label.textColor = NSColor.secondaryLabelColor;
    [accessory addSubview:label];
    popup.frame = NSMakeRect(0, 40, 360, 26);
    [accessory addSubview:popup];
    NSTextField *summary = [NSTextField labelWithString:current.count
        ? [NSString stringWithFormat:@"Current rules: %@", [current componentsJoinedByString:@", "]]
        : @"Current rules: none"];
    summary.frame = NSMakeRect(0, 8, 360, 18);
    summary.font = [NSFont systemFontOfSize:10];
    summary.textColor = NSColor.tertiaryLabelColor;
    summary.lineBreakMode = NSLineBreakByTruncatingTail;
    [accessory addSubview:summary];

    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = [NSString stringWithFormat:@"Load After — %@", plugin.name];
    alert.informativeText = @"A user rule is stored in userlist.json and applied on top of the LOOT "
                            @"masterlist. Rules that would create a cycle are ignored with a warning.";
    alert.accessoryView = accessory;
    [alert addButtonWithTitle:@"Add Rule"];
    [alert addButtonWithTitle:@"Clear Rules"];
    [alert addButtonWithTitle:@"Cancel"];
    NSModalResponse response = [alert runModal];

    if (response == NSAlertSecondButtonReturn) {
        [rule removeObjectForKey:@"after"];
        if (rule.count) rules[plugin.name.lowercaseString] = rule;
        else [rules removeObjectForKey:plugin.name.lowercaseString];
        if ([self storeUserRules:rules]) [self reloadAfterUserRuleChange];
        return;
    }
    if (response != NSAlertFirstButtonReturn) return;

    NSString *target = popup.titleOfSelectedItem;
    if (target.length == 0) return;
    NSMutableArray<NSString *> *updated = [NSMutableArray array];
    for (NSString *name in current) {
        if ([name caseInsensitiveCompare:target] == NSOrderedSame) continue;
        [updated addObject:name];
    }
    [updated addObject:target];
    rule[@"after"] = updated;
    rules[plugin.name.lowercaseString] = rule;
    if ([self storeUserRules:rules]) [self reloadAfterUserRuleChange];
}

// "Assign LOOT Group..." — overrides the masterlist group for one plugin.
- (void)assignLootGroupClicked:(id)sender {
    (void)sender;
    FNVPluginRow *plugin = [self targetedPlugin];
    if (!plugin || plugin.pinned) return;

    NSMutableDictionary<NSString *, NSDictionary *> *rules =
        [[FNVPluginSorter loadUserRulesForGameDir:self.gameDir] mutableCopy];
    NSDictionary *rule = rules[plugin.name.lowercaseString] ?: @{};

    NSURL *cacheURL = [FNVPluginSorter masterlistCacheURLForGameDir:self.gameDir];
    NSString *cachePath = FNVFileExists(cacheURL.path) ? cacheURL.path : nil;
    NSArray<NSString *> *groups = [FNVPluginSorter knownGroupNamesForGameDir:self.gameDir
                                                              masterlistPath:cachePath];

    NSMutableArray<NSString *> *choices = [NSMutableArray arrayWithObject:@"(Auto / Masterlist)"];
    for (NSString *group in groups) {
        if (!FNVArrayContainsCaseInsensitive(choices, group)) [choices addObject:group];
    }
    NSString *assigned = [rule[@"group"] isKindOfClass:NSString.class] ? rule[@"group"] : nil;

    NSPopUpButton *popup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(0, 0, 340, 26) pullsDown:NO];
    [popup addItemsWithTitles:choices];
    if (assigned.length && [popup itemWithTitle:assigned]) [popup selectItemWithTitle:assigned];

    NSView *accessory = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 360, 56)];
    NSTextField *label = [NSTextField labelWithString:
        [NSString stringWithFormat:@"LOOT group for %@:", plugin.name]];
    label.frame = NSMakeRect(0, 32, 360, 18);
    label.font = [NSFont systemFontOfSize:11];
    label.textColor = NSColor.secondaryLabelColor;
    [accessory addSubview:label];
    popup.frame = NSMakeRect(0, 2, 360, 26);
    [accessory addSubview:popup];

    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"Assign LOOT Group";
    alert.informativeText = @"The user group overrides the masterlist group and is applied the next "
                            @"time you sort plugins.";
    alert.accessoryView = accessory;
    [alert addButtonWithTitle:@"Assign"];
    [alert addButtonWithTitle:@"Cancel"];
    if ([alert runModal] != NSAlertFirstButtonReturn) return;

    NSMutableDictionary *updated = [rule mutableCopy];
    NSString *picked = popup.titleOfSelectedItem;
    if (picked.length == 0 || [picked isEqualToString:@"(Auto / Masterlist)"]) {
        [updated removeObjectForKey:@"group"];
    } else {
        updated[@"group"] = picked;
    }
    if (updated.count) rules[plugin.name.lowercaseString] = updated;
    else [rules removeObjectForKey:plugin.name.lowercaseString];
    if ([self storeUserRules:rules]) [self reloadAfterUserRuleChange];
}

- (void)clearLootUserRulesClicked:(id)sender {
    (void)sender;
    FNVPluginRow *plugin = [self targetedPlugin];
    if (!plugin) return;
    NSMutableDictionary<NSString *, NSDictionary *> *rules =
        [[FNVPluginSorter loadUserRulesForGameDir:self.gameDir] mutableCopy];
    if (rules[plugin.name.lowercaseString] == nil) return;
    [rules removeObjectForKey:plugin.name.lowercaseString];
    if ([self storeUserRules:rules]) [self reloadAfterUserRuleChange];
}

#pragma mark Script compatibility report (Phase 3)

// "Script Compatibility Report…": the plugin's full scan report plus what the last run actually
// called and did not get, in a scrollable sheet with a Copy Report button.
- (void)showCompatibilityReportClicked:(id)sender {
    (void)sender;
    FNVPluginRow *plugin = [self targetedPlugin];
    if (!plugin) return;

    // A row can be selected before the background scan reaches it: make sure its verdict exists.
    if (!plugin.compatScanned && plugin.path.length) {
        NSDictionary *entry = [self compatEntryForPluginPath:plugin.path name:plugin.name];
        [self applyCompatEntry:entry toRow:plugin];
    }

    NSString *headline = @"Unavailable";
    switch (plugin.compatStatus) {
    case FME_MACBETH_COMPAT_PLAIN: headline = @"Vanilla — no script-extender commands"; break;
    case FME_MACBETH_COMPAT_OK: headline = @"Ready — every extender command is implemented"; break;
    case FME_MACBETH_COMPAT_PARTIAL: headline = @"Partial — some extender commands are missing"; break;
    case FME_MACBETH_COMPAT_NO: headline = @"Not yet — most extender commands are missing"; break;
    case FME_MACBETH_COMPAT_UNAVAILABLE:
    default: headline = plugin.path.length ? @"Not scanned" : @"Plugin file not found"; break;
    }

    NSMutableString *text = [NSMutableString string];
    [text appendFormat:@"%@\n%@\n\n", plugin.name ?: @"", headline];
    if (plugin.compatReport.length) [text appendString:plugin.compatReport];
    if (plugin.compatLastRun.length) {
        [text appendString:@"\nCalled last run and not implemented yet:\n"];
        [text appendString:plugin.compatLastRun];
    }
    if (plugin.compatReport.length == 0 && plugin.compatLastRun.length == 0) {
        [text appendString:plugin.path.length
            ? @"No compiled scripts to analyse, or the file could not be read.\n"
            : @"This load-order entry has no plugin file (it is listed in plugins.txt but missing).\n"];
    }
    [text appendFormat:@"\nPlugin file: %@\n", plugin.path.length ? plugin.path : @"(not found)"];
    NSString *tsv = [self fmeMissingTsvPath];
    if (tsv.length) [text appendFormat:@"Run-time misses: %@\n", tsv];

    NSTextView *textView = [self monospacedTextView:text frame:NSMakeRect(0, 0, 620, 380)];
    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 0, 620, 380)];
    scroll.hasVerticalScroller = YES;
    scroll.documentView = textView;
    scroll.borderType = NSBezelBorder;

    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = [NSString stringWithFormat:@"Script compatibility — %@", plugin.name ?: @""];
    alert.informativeText = @"What this plugin's compiled scripts call, and whether the native "
                            @"FNV-Mac-Extension implements it.";
    alert.accessoryView = scroll;
    [alert addButtonWithTitle:@"Close"];
    [alert addButtonWithTitle:@"Copy Report"];
    if ([alert runModal] == NSAlertSecondButtonReturn) {
        NSPasteboard *pasteboard = NSPasteboard.generalPasteboard;
        [pasteboard clearContents];
        [pasteboard setString:text forType:NSPasteboardTypeString];
    }
}

- (void)addManualPluginClicked:(id)sender {
    (void)sender;
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"Add manual plugin";
    alert.informativeText = @"Enter a plugin filename that lives in Data/ or arrives from an external "
                            @"installer, for example CustomMod.esp.";
    NSTextField *field = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 320, 24)];
    field.placeholderString = @"CustomMod.esp";
    alert.accessoryView = field;
    // Focus the text field immediately so typing works without clicking it first.
    [alert layout];
    [alert.window makeFirstResponder:field];
    [alert addButtonWithTitle:@"Add"];
    [alert addButtonWithTitle:@"Cancel"];
    if ([alert runModal] != NSAlertFirstButtonReturn) return;
    NSString *name = [field.stringValue stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].lastPathComponent;
    if (name.length == 0) return;
    NSString *ext = name.pathExtension.lowercaseString;
    if (![ext isEqualToString:@"esp"] && ![ext isEqualToString:@"esm"]) {
        NSAlert *warn = [[NSAlert alloc] init];
        warn.messageText = @"Plugins must end in .esp or .esm";
        [warn addButtonWithTitle:@"OK"];
        [warn runModal];
        return;
    }
    if (!FNVArrayContainsCaseInsensitive(self.manualPlugins, name)) {
        [self.manualPlugins addObject:name];
    }
    [self saveState];
    [self reloadPlugins];
    for (NSUInteger i = 0; i < self.plugins.count; i++) {
        if ([self.plugins[i].name caseInsensitiveCompare:name] == NSOrderedSame) {
            self.plugins[i].enabled = YES;
            [self savePluginOrder];
            [self validatePlugins];
            [self.pluginsTable reloadData];
            [self updateSummary];
            [self.pluginsTable selectRowIndexes:[NSIndexSet indexSetWithIndex:i] byExtendingSelection:NO];
            break;
        }
    }
}

- (void)removeManualPluginClicked:(id)sender {
    (void)sender;
    FNVPluginRow *plugin = [self targetedPlugin];   // filter-aware: cursor row, else the selection
    if (!plugin || plugin.pinned) return;
    if (!plugin.manual) return;   // only entries added with "+ Add Manual..." are removable
    for (NSUInteger i = 0; i < self.manualPlugins.count; i++) {
        if ([self.manualPlugins[i] caseInsensitiveCompare:plugin.name] == NSOrderedSame) {
            [self.manualPlugins removeObjectAtIndex:i];
            break;
        }
    }
    plugin.enabled = NO;
    [self saveState];
    [self savePluginOrder];
    [self reloadPlugins];
}

#pragma mark Context menus

- (NSMenu *)makeModsMenu {
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"Mods"];
    menu.autoenablesItems = NO;
    menu.delegate = self;
    [menu addItemWithTitle:@"Enable / Disable" action:@selector(toggleSelectedMod:) keyEquivalent:@""].target = self;
    [menu addItemWithTitle:@"Rename..." action:@selector(renameSelectedMod:) keyEquivalent:@""].target = self;
    [menu addItem:[NSMenuItem separatorItem]];
    [menu addItemWithTitle:@"Move Up" action:@selector(moveModUpClicked:) keyEquivalent:@""].target = self;
    [menu addItemWithTitle:@"Move Down" action:@selector(moveModDownClicked:) keyEquivalent:@""].target = self;
    [menu addItem:[NSMenuItem separatorItem]];
    NSMenuItem *reinstallItem =
        [menu addItemWithTitle:@"Reinstall Mod..." action:@selector(reinstallModClicked:) keyEquivalent:@""];
    reinstallItem.tag = 100;
    reinstallItem.target = self;
    NSMenuItem *openNexusItem =
        [menu addItemWithTitle:@"Open on Nexus Mods" action:@selector(openOnNexusClicked:) keyEquivalent:@""];
    openNexusItem.tag = 101;
    openNexusItem.target = self;
    [menu addItem:[NSMenuItem separatorItem]];
    [menu addItemWithTitle:@"View Conflicts..." action:@selector(viewConflictsClicked:) keyEquivalent:@""].target = self;
    [menu addItemWithTitle:@"Reveal in Finder" action:@selector(revealSelectedMod:) keyEquivalent:@""].target = self;
    [menu addItem:[NSMenuItem separatorItem]];
    [menu addItemWithTitle:@"Create Separator..." action:@selector(createSeparatorClicked:) keyEquivalent:@""].target = self;
    NSMenuItem *browseItem =
        [menu addItemWithTitle:@"Browse & Hide Files..." action:@selector(browseFilesClicked:) keyEquivalent:@""];
    browseItem.tag = 102;
    browseItem.target = self;
    [menu addItem:[NSMenuItem separatorItem]];
    [menu addItemWithTitle:@"Remove..." action:@selector(removeModClicked:) keyEquivalent:@""].target = self;
    return menu;
}

- (NSMenu *)makePluginsMenu {
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"Plugins"];
    menu.autoenablesItems = NO;
    [menu addItemWithTitle:@"Enable / Disable" action:@selector(toggleSelectedPlugin:) keyEquivalent:@""].target = self;
    [menu addItem:[NSMenuItem separatorItem]];
    [menu addItemWithTitle:@"Move Up" action:@selector(movePluginUpClicked:) keyEquivalent:@""].target = self;
    [menu addItemWithTitle:@"Move Down" action:@selector(movePluginDownClicked:) keyEquivalent:@""].target = self;
    [menu addItem:[NSMenuItem separatorItem]];
    [menu addItemWithTitle:@"Sort Plugins" action:@selector(sortPluginsClicked:) keyEquivalent:@""].target = self;
    [menu addItemWithTitle:@"Update LOOT Masterlist" action:@selector(updateLootClicked:) keyEquivalent:@""].target = self;
    [menu addItem:[NSMenuItem separatorItem]];
    NSMenuItem *afterItem =
        [menu addItemWithTitle:@"Load After..." action:@selector(editLootAfterRuleClicked:) keyEquivalent:@""];
    afterItem.tag = 110;
    afterItem.target = self;
    NSMenuItem *groupItem =
        [menu addItemWithTitle:@"Assign LOOT Group..." action:@selector(assignLootGroupClicked:) keyEquivalent:@""];
    groupItem.tag = 111;
    groupItem.target = self;
    [menu addItemWithTitle:@"Clear LOOT User Rules" action:@selector(clearLootUserRulesClicked:) keyEquivalent:@""].target = self;
    // Phase 3: the scanner's full verdict only exists where the extension can scan (FNV + FME).
    if (fme_macbeth_compat_available()) {
        [menu addItem:[NSMenuItem separatorItem]];
        NSMenuItem *compatItem =
            [menu addItemWithTitle:@"Script Compatibility Report…"
                            action:@selector(showCompatibilityReportClicked:)
                     keyEquivalent:@""];
        compatItem.tag = 112;
        compatItem.target = self;
    }
    [menu addItem:[NSMenuItem separatorItem]];
    [menu addItemWithTitle:@"Remove Manual Entry" action:@selector(removeManualPluginClicked:) keyEquivalent:@""].target = self;
    return menu;
}

- (void)toggleSelectedMod:(id)sender {
    (void)sender;
    FNVModEntry *entry = [self targetedMod];   // filter-aware: cursor row, else the selection
    if (!entry || entry.isSeparator) return;   // a separator has no enabled state
    entry.enabled = !entry.enabled;
    [self saveState];
    [self reloadMods];
    [self reloadPlugins];
}

- (void)renameSelectedMod:(id)sender {
    (void)sender;
    [self beginRenameForRow:[self realModIndexForVisibleRow:[self targetedModVisibleRow]]];
}

- (void)toggleSelectedPlugin:(id)sender {
    (void)sender;
    FNVPluginRow *plugin = [self targetedPlugin];   // filter-aware: cursor row, else the selection
    if (!plugin || plugin.pinned) return;
    plugin.enabled = !plugin.enabled;
    [self savePluginOrder];
    [self validatePlugins];
    [self.pluginsTable reloadData];
    [self updateSummary];
}

- (void)revealSelectedMod:(id)sender {
    (void)sender;
    FNVModEntry *entry = [self targetedMod];   // filter-aware: cursor row, else the selection
    if (!entry) return;
    NSString *path = [self modPathForEntry:entry];
    if (FNVIsDirectory(path)) {
        [NSWorkspace.sharedWorkspace activateFileViewerSelectingURLs:@[[NSURL fileURLWithPath:path isDirectory:YES]]];
    }
}

- (void)viewConflictsClicked:(id)sender {
    (void)sender;
    FNVModEntry *entry = [self targetedMod];   // filter-aware: cursor row, else the selection
    if (!entry) return;
    if (!entry.enabled) {
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = [NSString stringWithFormat:@"%@ is disabled", entry.name];
        alert.informativeText = @"Enable the mod to take part in conflict resolution.";
        [alert addButtonWithTitle:@"OK"];
        [alert runModal];
        return;
    }

    [self recomputeConflicts];
    NSMutableString *text = [NSMutableString string];
    NSUInteger index = [self.mods indexOfObject:entry];
    NSArray<NSString *> *files = index < self.modFileLists.count ? self.modFileLists[index] : @[];
    NSMutableArray<NSString *> *wins = [NSMutableArray array];
    NSMutableArray<NSString *> *losses = [NSMutableArray array];
    for (NSString *rel in files) {
        NSArray<NSNumber *> *owners = self.conflictOwners[rel.lowercaseString];
        if (owners.count < 2) continue;
        for (NSNumber *owner in owners) {
            NSUInteger other = owner.unsignedIntegerValue;
            if (other == index) continue;
            FNVModEntry *peer = other < self.mods.count ? self.mods[other] : nil;
            if (!peer) continue;
            if (other < index) {
                [wins addObject:[NSString stringWithFormat:@"%@  (beats “%@”)", rel, peer.name]];
            } else {
                [losses addObject:[NSString stringWithFormat:@"%@  (loses to “%@”)", rel, peer.name]];
            }
        }
    }
    [text appendFormat:@"%@ — priority %ld of %lu\n\n", entry.name, (long)index,
                       (unsigned long)self.mods.count];
    if (wins.count == 0 && losses.count == 0) {
        [text appendString:@"No file conflicts detected for this mod.\n"];
    }
    if (wins.count) {
        [text appendFormat:@"▲ Wins over lower-priority mods (%lu)\n", (unsigned long)wins.count];
        for (NSString *line in [wins sortedArrayUsingSelector:@selector(caseInsensitiveCompare:)]) {
            [text appendFormat:@"    %@\n", line];
        }
        [text appendString:@"\n"];
    }
    if (losses.count) {
        [text appendFormat:@"▼ Overridden by higher-priority mods (%lu)\n", (unsigned long)losses.count];
        for (NSString *line in [losses sortedArrayUsingSelector:@selector(caseInsensitiveCompare:)]) {
            [text appendFormat:@"    %@\n", line];
        }
    }

    NSTextView *textView = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, 560, 320)];
    textView.editable = NO;
    textView.selectable = YES;
    textView.font = [NSFont monospacedSystemFontOfSize:11 weight:NSFontWeightRegular];
    textView.string = text;
    textView.verticallyResizable = YES;
    textView.textContainerInset = NSMakeSize(4, 4);

    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 0, 560, 320)];
    scroll.hasVerticalScroller = YES;
    scroll.documentView = textView;
    scroll.borderType = NSBezelBorder;

    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"File conflicts";
    alert.informativeText = @"Winning files are served from this mod; losing files are shadowed by "
                            @"higher-priority mods.";
    alert.accessoryView = scroll;
    [alert addButtonWithTitle:@"Close"];
    [alert runModal];
}

#pragma mark Nexus Mods (Phase 3A)

// Cached archive for a mod: the recorded archivePath, then Downloads/<Game>/<archive>.
- (NSString *)cachedArchivePathForEntry:(FNVModEntry *)entry {
    NSFileManager *fm = NSFileManager.defaultManager;
    if (entry.archivePath.length && [fm fileExistsAtPath:entry.archivePath]) return entry.archivePath;
    if (entry.archive.length) {
        NSString *candidate = [[FNVNexusClient downloadsDirectoryForGameDir:self.gameDir].path
            stringByAppendingPathComponent:entry.archive.lastPathComponent];
        if ([fm fileExistsAtPath:candidate]) return candidate;
    }
    return nil;
}

// Replaces mods/<id>/ with a fresh extraction of the same archive. Priority (array position),
// display name and enabled state are preserved; Nexus metadata is carried over.
- (BOOL)reinstallEntry:(FNVModEntry *)entry withArchivePath:(NSString *)archive {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *temp = [NSTemporaryDirectory() stringByAppendingPathComponent:
                         [NSString stringWithFormat:@"macbeth-reinstall-%@", NSUUID.UUID.UUIDString]];
    [fm createDirectoryAtPath:temp withIntermediateDirectories:YES attributes:nil error:NULL];

    NSString *failure = nil;
    if (!FNVExtractArchive(archive, temp, &failure) ||
        !FNVUnwrapNestedFomodIfNeeded(temp, &failure)) {
        [self alertInstallFailure:archive.lastPathComponent detail:failure ?: @"unknown error"];
        [fm removeItemAtPath:temp error:NULL];
        return NO;
    }

    NSMutableArray<NSString *> *installedPlugins = [NSMutableArray array];
    BOOL applied = NO;
    NSDictionary *fomodChoices = nil;
    NSString *fomodConfig = FNVDetectFomod(temp);
    if (fomodConfig) {
        NSString *container = fomodConfig.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent;
        FNVFomodFileStateResolver fileStateBlock = ^FNVFomodFileState(NSString *relativePath) {
            return [self fomodFileStateForRelativePath:relativePath];
        };
        BOOL parseFailed = NO;
        FNVFomodInstallPlan *plan =
            [FNVFomodInstaller runWizardForPackageRoot:container
                                            configPath:fomodConfig
                                           archiveName:archive.lastPathComponent
                                        fileStateBlock:fileStateBlock
                                        outParseFailed:&parseFailed];
        if (plan) {
            // Phase 3B: keep the wizard selection so the mod can be replayed headlessly later.
            NSDictionary *recordedChoices = plan.selectedChoices.count ? plan.selectedChoices : nil;
            // Build the replacement next to the live folder so the swap stays atomic enough.
            NSString *staging = [self.modsDir stringByAppendingPathComponent:
                                     [NSString stringWithFormat:@".reinstall-%@", NSUUID.UUID.UUIDString]];
            [fm createDirectoryAtPath:staging withIntermediateDirectories:YES attributes:nil error:NULL];
            if ([FNVFomodInstaller applyPlan:plan
                                 packageRoot:container
                              destinationDir:staging
                          installedPlugins:installedPlugins]) {
                fomodChoices = recordedChoices;
                NSString *destination = [self modPathForEntry:entry];
                [fm removeItemAtPath:destination error:NULL];
                NSError *moveError = nil;
                if ([fm moveItemAtPath:staging toPath:destination error:&moveError]) {
                    applied = YES;
                } else {
                    fprintf(stderr, "[modmgr] reinstall: could not replace %s: %s\n",
                            destination.UTF8String,
                            moveError.localizedDescription.UTF8String ?: "unknown error");
                }
            }
            [fm removeItemAtPath:staging error:NULL];
        } else if (!parseFailed) {
            [fm removeItemAtPath:temp error:NULL];
            return NO;   // the user cancelled the wizard
        }
    }

    if (!applied) {
        // Plain (or unreadable-FOMOD) archive: replace the folder content with the Data/ root.
        NSString *contentRoot = FNVNormalizeDataRoot(temp);
        NSString *staging = [self.modsDir stringByAppendingPathComponent:
                                 [NSString stringWithFormat:@".reinstall-%@", NSUUID.UUID.UUIDString]];
        [fm createDirectoryAtPath:staging withIntermediateDirectories:YES attributes:nil error:NULL];
        BOOL copied = NO;
        for (NSString *leaf in FNVContentEntries(contentRoot)) {
            NSString *from = [contentRoot stringByAppendingPathComponent:leaf];
            if ([leaf.lowercaseString isEqualToString:@"fomod"] && FNVIsDirectory(from)) continue;
            NSString *to = [staging stringByAppendingPathComponent:leaf];
            if ([fm copyItemAtPath:from toPath:to error:NULL]) {
                copied = YES;
                if (!FNVIsDirectory(to)) {
                    NSString *ext = leaf.pathExtension.lowercaseString;
                    if ([ext isEqualToString:@"esm"] || [ext isEqualToString:@"esp"]) {
                        [installedPlugins addObject:leaf];
                    }
                }
            }
        }
        if (copied) {
            NSString *destination = [self modPathForEntry:entry];
            [fm removeItemAtPath:destination error:NULL];
            if ([fm moveItemAtPath:staging toPath:destination error:NULL]) applied = YES;
        } else {
            NSAlert *alert = [[NSAlert alloc] init];
            alert.messageText = [NSString stringWithFormat:@"Nothing to install in %@",
                                                           archive.lastPathComponent];
            alert.informativeText = @"The archive did not contain any Data files after normalisation.";
            [alert addButtonWithTitle:@"OK"];
            [alert runModal];
        }
        [fm removeItemAtPath:staging error:NULL];
    }

    [fm removeItemAtPath:temp error:NULL];
    if (!applied) return NO;

    entry.hasX86Dll = FNVTreeContainsDLL([self modPathForEntry:entry]);
    entry.archivePath = archive;
    entry.archive = archive.lastPathComponent;
    if (entry.fomodChoices == nil && fomodChoices.count) entry.fomodChoices = fomodChoices;
    if (entry.nexusModId == 0) {
        entry.nexusModId = [FNVNexusClient guessModIdFromArchiveFilename:archive.lastPathComponent];
    }
    [self saveState];
    [self reloadMods];
    [self reloadPlugins];
    [self autoEnableInstalledPlugins:installedPlugins];

    fprintf(stderr, "[modmgr] reinstalled %s -> %s\n", archive.lastPathComponent.UTF8String,
            entry.identifier.UTF8String);
    return YES;
}

- (void)reinstallModClicked:(id)sender {
    (void)sender;
    if (self.busy) return;
    if (![self.window makeFirstResponder:self.modsTable]) return;   // commits an in-place rename
    FNVModEntry *entry = [self targetedMod];   // filter-aware: cursor row, else the selection
    if (!entry) return;

    NSString *archive = [self cachedArchivePathForEntry:entry];
    if (!archive) {
        NSOpenPanel *panel = [NSOpenPanel openPanel];
        panel.canChooseFiles = YES;
        panel.canChooseDirectories = NO;
        panel.allowsMultipleSelection = NO;
        panel.message = [NSString stringWithFormat:
            @"Choose the original archive to reinstall “%@” from. Its priority, name and "
            @"enabled state are preserved.", entry.name ?: entry.identifier];
        NSMutableArray<UTType *> *types = [NSMutableArray array];
        for (NSString *ext in [FNVArchiveExtensions() arrayByAddingObjectsFromArray:@[@"gz", @"xz", @"bz2"]]) {
            UTType *type = [UTType typeWithFilenameExtension:ext];
            if (type && ![types containsObject:type]) [types addObject:type];
        }
        if (types.count) panel.allowedContentTypes = types;
        if ([panel runModal] != NSModalResponseOK || !panel.URL) return;
        archive = panel.URL.path;
    }

    if (![self reinstallEntry:entry withArchivePath:archive]) {
        fprintf(stderr, "[modmgr] reinstall of %s failed\n", entry.identifier.UTF8String);
    }
}

- (void)openOnNexusClicked:(id)sender {
    (void)sender;
    if (![self.window makeFirstResponder:self.modsTable]) return;
    FNVModEntry *entry = [self targetedMod];   // filter-aware: cursor row, else the selection
    if (!entry || entry.nexusModId <= 0) return;
    NSURL *url = [FNVNexusClient nexusWebURLForGameDir:self.gameDir modId:entry.nexusModId];
    if (url) [NSWorkspace.sharedWorkspace openURL:url];
}

// Keeps the context menu's availability in step with the row under the cursor.
- (void)menuNeedsUpdate:(NSMenu *)menu {
    FNVModEntry *entry = [self targetedMod];   // filter-aware: cursor row, else the selection
    FNVPluginRow *plugin = [self targetedPlugin];
    for (NSMenuItem *item in menu.itemArray) {
        if (item.tag == 100) item.enabled = (entry != nil) && !entry.isSeparator && !self.busy;
        if (item.tag == 101) item.enabled = (entry != nil) && !entry.isSeparator && entry.nexusModId > 0;
        if (item.tag == 102) item.enabled = (entry != nil) && !entry.isSeparator;
        if (item.tag == 110 || item.tag == 111) item.enabled = (plugin != nil) && !plugin.pinned;
        if (item.tag == 112) item.enabled = (plugin != nil);
    }
}

- (void)busyChanged:(BOOL)busy status:(NSString *)status {
    self.busy = busy;
    self.nexusPopup.enabled = !busy;
    if (status.length) {
        self.summaryLabel.stringValue = status;
        [self.summaryLabel displayIfNeeded];
    } else {
        [self updateSummary];
    }
}

- (void)nexusPopupAction:(id)sender {
    NSInteger tag = [sender isKindOfClass:NSMenuItem.class]
        ? ((NSMenuItem *)sender).tag
        : self.nexusPopup.selectedItem.tag;
    // Pull-downs keep item 0 as their title; restore it so the next click opens the menu again.
    [self.nexusPopup selectItemAtIndex:0];
    switch (tag) {
        case 1: [self downloadFromNxmClicked:sender]; break;
        case 2: [self checkForUpdatesClicked:sender]; break;
        case 3: {
            NSURL *dir = [FNVNexusClient downloadsDirectoryForGameDir:self.gameDir];
            [NSWorkspace.sharedWorkspace openURL:dir];
            break;
        }
        case 4: [FNVNexusClient presentSettingsFromWindow:self.window]; break;
        default: break;
    }
}

- (void)downloadFromNxmClicked:(id)sender {
    (void)sender;
    if (self.busy) return;
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"Download from Nexus";
    alert.informativeText = @"Paste an nxm:// link or a www.nexusmods.com mod URL.";
    NSTextField *field = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 400, 24)];
    field.placeholderString = @"nxm://newvegas/mods/2672/files/91234?key=...&expires=...";
    NSPasteboard *pasteboard = NSPasteboard.generalPasteboard;
    NSString *clipboard = [pasteboard stringForType:NSPasteboardTypeString];
    if (clipboard.length && [[FNVNexusClient parseNxmURLString:clipboard] isKindOfClass:FNVNxmLink.class] &&
        ([clipboard hasPrefix:@"nxm://"] || [clipboard containsString:@"nexusmods.com"])) {
        field.stringValue = clipboard;
    }
    alert.accessoryView = field;
    [alert layout];
    [alert.window makeFirstResponder:field];
    [alert addButtonWithTitle:@"Download"];
    [alert addButtonWithTitle:@"Cancel"];
    if ([alert runModal] != NSAlertFirstButtonReturn) return;
    [self downloadFromNxmString:field.stringValue];
}

// Prompts for the API key and reports whether one is available afterwards.
- (BOOL)ensureApiKeyWithPrompt:(NSString *)reason {
    if ([FNVNexusClient apiKey].length > 0) return YES;
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"A Nexus Mods API key is required";
    alert.informativeText = [NSString stringWithFormat:
        @"%@\n\nAdd your personal API key (Nexus Mods → My Account → API Access) in Nexus Settings. "
        @"Nexus Premium accounts can download and check for updates directly; free accounts can "
        @"still use “Mod Manager Download” nxm:// links.", reason ?: @""];
    [alert addButtonWithTitle:@"Open Nexus Settings…"];
    [alert addButtonWithTitle:@"Cancel"];
    if ([alert runModal] != NSAlertFirstButtonReturn) return NO;
    [FNVNexusClient presentSettingsFromWindow:self.window];
    return [FNVNexusClient apiKey].length > 0;
}

// Opens the mod page when the API cannot resolve a concrete file (free accounts, web URLs).
- (void)openModPageForLink:(FNVNxmLink *)link message:(NSString *)message {
    NSURL *web = [FNVNexusClient nexusWebURLForGameDir:link.gameDir ?: self.gameDir modId:link.modId];
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"Open the mod page on Nexus?";
    alert.informativeText = message.length ? message : @"Choose a file and click “Mod Manager Download”.";
    [alert addButtonWithTitle:@"Open Nexus Mod Page"];
    [alert addButtonWithTitle:@"Cancel"];
    if ([alert runModal] != NSAlertFirstButtonReturn) return;
    if (web) [NSWorkspace.sharedWorkspace openURL:web];
}

// Extracts an archive filename from a download URL, or nil when the last path component is not a
// usable mod archive (CDN URLs often end in an opaque token or a display name).
- (NSString *)archiveFilenameFromDownloadURL:(NSURL *)url {
    NSString *leaf = url.lastPathComponent.stringByRemovingPercentEncoding;
    if (leaf.length == 0) return nil;
    NSRange query = [leaf rangeOfString:@"?"];
    if (query.location != NSNotFound) leaf = [leaf substringToIndex:query.location];
    NSString *ext = leaf.pathExtension.lowercaseString;
    if (ext.length == 0) return nil;
    NSArray<NSString *> *archives = FNVArchiveExtensions();
    if (![archives containsObject:ext]) return nil;
    if (leaf.length <= ext.length + 1) return nil;
    return leaf;
}

// Full nxm:// workflow: resolve the download link, download into Downloads/<Game>/ and install the
// archive into the mod manager, attaching the Nexus metadata afterwards.
- (void)downloadFromNxmString:(NSString *)raw {
    FNVNxmLink *link = [FNVNexusClient parseNxmURLString:raw];
    if (!link) {
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = @"That is not a Nexus link MacBeth understands";
        alert.informativeText = @"Use “Mod Manager Download” on a Nexus mod page (nxm://…), or paste a "
                                @"https://www.nexusmods.com/<game>/mods/<id> URL.";
        alert.alertStyle = NSAlertStyleWarning;
        [alert addButtonWithTitle:@"OK"];
        [alert runModal];
        return;
    }
    NSString *targetGame = link.gameDir ?: self.gameDir;
    BOOL otherGame = [targetGame caseInsensitiveCompare:self.gameDir] != NSOrderedSame;

    if (link.isWebURL && link.fileId <= 0) {
        [self openModPageForLink:link message:
            @"This is a mod page URL, not a file download. Pick a file on the page and press "
            @"“Mod Manager Download” (Nexus Premium or a free account with the site’s manual "
            @"download flow)."];
        return;
    }
    if (![self ensureApiKeyWithPrompt:@"Downloading a Nexus file needs your API key."]) return;
    if (otherGame) {
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = [NSString stringWithFormat:@"This link targets %@", targetGame];
        alert.informativeText = [NSString stringWithFormat:
            @"The download is saved to %@ but installed into the %@ mod list.",
            [FNVNexusClient downloadsDirectoryForGameDir:targetGame].path, self.gameDir];
        [alert addButtonWithTitle:@"Continue"];
        [alert addButtonWithTitle:@"Cancel"];
        if ([alert runModal] != NSAlertFirstButtonReturn) return;
    }

    [self busyChanged:YES status:@"Contacting the Nexus…"];
    __block FNVNexusModInfo *info = nil;
    __block NSArray<FNVNexusDownloadLink *> *links = nil;
    __block NSError *linkError = nil;
    __block NSError *infoError = nil;
    NSString *domain = link.domain ?: [FNVNexusClient nexusDomainForGameDir:targetGame];
    dispatch_sync(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [FNVNexusClient fetchModInfoForDomain:domain modId:link.modId outInfo:&info outError:&infoError];
        [FNVNexusClient fetchDownloadLinksForLink:link outLinks:&links outError:&linkError];
    });
    if (infoError) {
        fprintf(stderr, "[nexus] mod info for %ld failed: %s\n", (long)link.modId,
                infoError.localizedDescription.UTF8String ?: "unknown error");
    }
    if (links.count == 0) {
        [self busyChanged:NO status:nil];
        NSString *reason = linkError.localizedDescription ?:
            @"The Nexus API did not return a download link for this file.";
        [self openModPageForLink:link message:reason];
        return;
    }

    FNVNexusDownloadLink *chosen = links.firstObject;
    // The CDN mirror's name is a display label (“Nexus Global Content Delivery Network”), not a
    // filename. Only keep the URL's last path component when it really is a mod archive; otherwise
    // pass nil so FNVNexusClient uses the HTTP Content-Disposition suggestedFilename / URL path.
    NSString *suggested = [self archiveFilenameFromDownloadURL:chosen.uri];
    NSURL *destDir = [FNVNexusClient downloadsDirectoryForGameDir:targetGame];
    NSString *title = info.name.length
        ? [NSString stringWithFormat:@"%@ (%@)", info.name, targetGame]
        : [NSString stringWithFormat:@"Nexus mod %ld", (long)link.modId];
    [self busyChanged:YES status:[NSString stringWithFormat:@"Downloading %@…", title]];
    NSError *downloadError = nil;
    NSString *path = [FNVNexusClient downloadArchiveFromURL:chosen.uri
                                               toDirectory:destDir
                                         suggestedFilename:suggested
                                              displayTitle:title
                                                  outError:&downloadError];
    if (!path) {
        [self busyChanged:NO status:nil];
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = @"The Nexus download did not complete";
        alert.informativeText = downloadError.localizedDescription ?: @"Unknown error.";
        alert.alertStyle = NSAlertStyleWarning;
        [alert addButtonWithTitle:@"OK"];
        [alert runModal];
        return;
    }

    // Archives and ReShade .ini/.cfg presets install directly (see isInstallableDropURL:).
    BOOL isInstallable = [self isInstallableDropURL:[NSURL fileURLWithPath:path]];
    if (!isInstallable) {
        [self busyChanged:NO status:nil];
        [NSWorkspace.sharedWorkspace activateFileViewerSelectingURLs:@[[NSURL fileURLWithPath:path]]];
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = @"Downloaded a file MacBeth cannot install";
        alert.informativeText = [NSString stringWithFormat:@"%@ was saved but is not a mod archive.",
                                                           path.lastPathComponent];
        [alert addButtonWithTitle:@"OK"];
        [alert runModal];
        return;
    }

    [self busyChanged:YES status:[NSString stringWithFormat:@"Installing %@…",
                                                           path.lastPathComponent]];
    NSString *identifier = nil;
    BOOL installed = [self installArchiveAtURL:[NSURL fileURLWithPath:path] identifier:&identifier];
    [self busyChanged:NO status:nil];
    if (!installed) return;

    FNVModEntry *entry = identifier.length ? self.modsById[identifier.lowercaseString] : nil;
    if (entry) {
        entry.archivePath = path;
        entry.archive = path.lastPathComponent;
        entry.nexusModId = link.modId;
        entry.nexusFileId = link.fileId;
        if (info.version.length) entry.version = info.version;
        if (info.author.length) entry.author = info.author;
        if (info.name.length && entry.name.length == 0) entry.name = info.name;
        [self saveState];
        [self reloadMods];
    }
    fprintf(stderr, "[nexus] installed mod %ld file %ld -> %s\n", (long)link.modId,
            (long)link.fileId, path.UTF8String);
}

// Live nxm:// delivery while this window is open (posted by +handleNxmURL:fromWindow:).
- (void)nxmURLNotification:(NSNotification *)notification {
    NSURL *url = [notification.object isKindOfClass:NSURL.class] ? notification.object : nil;
    NSString *target = notification.userInfo[@"gameDir"];
    NSMutableDictionary *state = notification.userInfo[@"state"];
    if (!url || self.closed) return;
    if (target.length && [target caseInsensitiveCompare:self.gameDir] != NSOrderedSame) return;
    if (state) state[@"handled"] = @YES;
    if (self.busy) return;
    [self downloadFromNxmString:url.absoluteString];
}

// Checks every mod that carries a Nexus id for a newer file version.
- (void)checkForUpdatesClicked:(id)sender {
    (void)sender;
    if (self.busy) return;
    NSMutableArray<FNVModEntry *> *tracked = [NSMutableArray array];
    for (FNVModEntry *entry in self.mods) {
        if (!entry.isSeparator && entry.nexusModId > 0) [tracked addObject:entry];
    }
    if (tracked.count == 0) {
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = @"No Nexus-linked mods to check";
        alert.informativeText = @"Mods installed from an nxm:// link (or with a Nexus archive name) "
                                @"carry a Nexus mod id. Install one and try again.";
        [alert addButtonWithTitle:@"OK"];
        [alert runModal];
        return;
    }
    if (![self ensureApiKeyWithPrompt:@"Checking for updates needs your API key."]) return;

    [self busyChanged:YES status:@"Checking the Nexus for updates…"];
    __block NSMutableArray<NSArray<id> *> *results = [NSMutableArray array];
    NSArray<NSString *> *domains = @[[FNVNexusClient nexusDomainForGameDir:self.gameDir]];
    dispatch_sync(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        for (FNVModEntry *entry in tracked) {
            FNVNexusModInfo *info = nil;
            NSError *error = nil;
            if ([FNVNexusClient fetchModInfoForDomain:domains.firstObject
                                                modId:entry.nexusModId
                                              outInfo:&info
                                             outError:&error]) {
                if (info) [results addObject:@[entry, info]];
            } else {
                fprintf(stderr, "[nexus] update check for mod %ld failed: %s\n",
                        (long)entry.nexusModId,
                        error.localizedDescription.UTF8String ?: "unknown error");
            }
        }
    });

    NSMutableArray<FNVModEntry *> *updated = [NSMutableArray array];
    for (NSArray<id> *pair in results) {
        FNVModEntry *entry = pair[0];
        FNVNexusModInfo *info = pair[1];
        if (info.version.length == 0) continue;
        if (entry.version.length == 0) {
            // No local version recorded: adopt the remote one without flagging an update.
            entry.version = info.version;
            continue;
        }
        if ([FNVNexusClient isRemoteVersion:info.version newerThanLocal:entry.version]) {
            entry.latestVersion = info.version;
            [updated addObject:entry];
        }
    }
    [self saveState];
    [self busyChanged:NO status:nil];
    [self reloadMods];

    NSAlert *alert = [[NSAlert alloc] init];
    if (updated.count == 0) {
        alert.messageText = @"Everything is up to date";
        alert.informativeText = [NSString stringWithFormat:
            @"Checked %lu Nexus-linked mod%@; no newer files were published.",
            (unsigned long)tracked.count, tracked.count == 1 ? @"" : @"s"];
    } else {
        NSMutableString *list = [NSMutableString string];
        for (FNVModEntry *entry in updated) {
            [list appendFormat:@"• %@: v%@ → v%@\n", entry.name ?: entry.identifier,
                                entry.version.length ? entry.version : @"?",
                                entry.latestVersion];
        }
        alert.messageText = [NSString stringWithFormat:@"%lu update%@ available",
                             (unsigned long)updated.count, updated.count == 1 ? @"" : @"s"];
        alert.informativeText = [NSString stringWithFormat:
            @"Checked %lu Nexus-linked mod%@.\n\n%@\nUpdates are downloaded with “Download from "
            @"NXM / URL…” or the mod’s page on Nexus.", (unsigned long)tracked.count,
            tracked.count == 1 ? @"" : @"s", list];
    }
    [alert addButtonWithTitle:updated.count ? @"Open Nexus Mods" : @"OK"];
    if (updated.count) [alert addButtonWithTitle:@"OK"];
    if (updated.count && [alert runModal] == NSAlertFirstButtonReturn) {
        for (FNVModEntry *entry in updated) {
            NSURL *url = [FNVNexusClient nexusWebURLForGameDir:self.gameDir modId:entry.nexusModId];
            if (url) [NSWorkspace.sharedWorkspace openURL:url];
        }
    }
}

#pragma mark ReShade (per-profile presets, package routing)

// Updates the active profile's preset and saves it straight away.
- (void)setReShadePresetValue:(NSString *)stored {
    self.reshadePreset = stored ?: @"";
    self.reshadePresetKeyPresent = YES;
    [self saveState];
}

// Archives (any supported extension) and ReShade .ini/.cfg presets are installable; other .ini/.cfg
// files are refused. Covers the Install panel, drag-and-drop and nxm:// downloads.
- (BOOL)isInstallableDropURL:(NSURL *)url {
    NSString *ext = url.pathExtension.lowercaseString;
    if ([FNVArchiveExtensions() containsObject:ext] || [ext isEqualToString:@"gz"] ||
        [ext isEqualToString:@"xz"] || [ext isEqualToString:@"bz2"]) {
        return YES;
    }
    if ([ext isEqualToString:@"ini"] || [ext isEqualToString:@"cfg"]) {
        return [FNVReShade classifyFileAtURL:url] != FNVReShadePackageNone;
    }
    return NO;
}

// Rebuilds the preset popup from the game's presets folder and selects the active profile's preset.
- (void)refreshReShadePopup {
    NSPopUpButton *popup = self.reshadePopup;
    if (!popup) return;
    NSString *stored = self.reshadePreset ?: @"";

    [popup removeAllItems];
    NSMenuItem *offItem = [popup.menu addItemWithTitle:@"Off" action:NULL keyEquivalent:@""];
    offItem.representedObject = @"";
    for (NSURL *url in [FNVReShade availablePresetsForGameDir:self.gameDir]) {
        NSMenuItem *item = [popup.menu addItemWithTitle:url.lastPathComponent action:NULL keyEquivalent:@""];
        item.representedObject = url.lastPathComponent;
    }

    BOOL listed = NO;
    for (NSMenuItem *item in popup.menu.itemArray) {
        if ([item.representedObject isEqualToString:stored]) listed = YES;
    }
    if (!listed) {
        // Keep a preset that is outside the presets folder or was deleted visible and selected.
        NSString *title = [stored hasPrefix:@"/"]
            ? [NSString stringWithFormat:@"%@ (outside presets)", stored.lastPathComponent]
            : [NSString stringWithFormat:@"%@ (missing)", stored];
        NSMenuItem *item = [popup.menu addItemWithTitle:title action:NULL keyEquivalent:@""];
        item.representedObject = stored;
    }
    for (NSMenuItem *item in popup.menu.itemArray) {
        if ([item.representedObject isEqualToString:stored]) {
            [popup selectItem:item];
            break;
        }
    }

    popup.toolTip = [NSString stringWithFormat:@"ReShade preset for profile “%@”. Applied the next time the game launches.",
                     self.activeProfile ?: kFNVDefaultProfileName];
    self.reshadeHintLabel.stringValue = FNVReShade.isCompilerAvailable
        ? @"Shift+F2 overlay · Shift+F10 toggle"
        : @"ReShade compiler unavailable: presets are saved but not applied";
}

- (void)reshadePresetPopupChanged:(NSPopUpButton *)sender {
    id value = sender.selectedItem.representedObject;
    [self setReShadePresetValue:[value isKindOfClass:NSString.class] ? value : @""];
}

// Pull-down action for the ReShade… menu. Tags: 1 import, 2 shaders folder, 3 presets folder,
// 4 refresh, 10/11/12 shader pack downloads (pack = tag - 9).
- (void)reshadeActionsPopupAction:(id)sender {
    NSInteger tag = [sender isKindOfClass:NSMenuItem.class]
        ? ((NSMenuItem *)sender).tag
        : self.reshadeActionsPopup.selectedItem.tag;
    [self.reshadeActionsPopup selectItemAtIndex:0];
    switch (tag) {
        case 1: [self importReShadePackageClicked:sender]; break;
        case 2: [self openReShadeFolder:FNVReShade.shadersDirectory]; break;
        case 3: [self openReShadeFolder:[FNVReShade presetsDirectoryForGameDir:self.gameDir]]; break;
        case 4: [self refreshReShadePopup]; break;
        case 10:
        case 11:
        case 12: [self downloadReShadeShaderPack:(FNVReShadeShaderPack)(tag - 9)]; break;
        default: break;
    }
}

- (void)openReShadeFolder:(NSURL *)folder {
    [NSFileManager.defaultManager createDirectoryAtURL:folder withIntermediateDirectories:YES
                                            attributes:nil error:NULL];
    [NSWorkspace.sharedWorkspace openURL:folder];
}

- (void)importReShadePackageClicked:(id)sender {
    (void)sender;
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.canChooseFiles = YES;
    panel.canChooseDirectories = NO;
    panel.allowsMultipleSelection = YES;
    panel.title = @"Import ReShade Preset / Shader Pack";
    panel.message = @"Choose a ReShade 3.0+ .ini preset, or a .zip, .7z or .rar with presets and a Shaders folder.";
    NSMutableArray<UTType *> *types = [NSMutableArray array];
    for (NSString *ext in @[@"ini", @"cfg", @"zip", @"7z", @"rar"]) {
        UTType *type = [UTType typeWithFilenameExtension:ext];
        if (type && ![types containsObject:type]) [types addObject:type];
    }
    if (types.count) panel.allowedContentTypes = types;
    if ([panel runModal] != NSModalResponseOK) return;

    for (NSURL *url in panel.URLs) {
        FNVReShadePackageKind kind = [FNVReShade classifyFileAtURL:url];
        if (kind == FNVReShadePackageNone) {
            NSAlert *alert = [[NSAlert alloc] init];
            alert.messageText = @"Not a ReShade package";
            alert.informativeText = [NSString stringWithFormat:
                @"%@ has no ReShade preset or shaders. Game mods are installed with + Install…",
                url.lastPathComponent];
            alert.alertStyle = NSAlertStyleWarning;
            [alert addButtonWithTitle:@"OK"];
            [alert runModal];
            continue;
        }
        [self installReShadePackageAtURL:url kind:kind];
    }
    [self refreshReShadePopup];
}

// Installs a classified ReShade package, selects its preset for the active profile and reports it.
- (BOOL)installReShadePackageAtURL:(NSURL *)url kind:(FNVReShadePackageKind)kind {
    if (kind == FNVReShadePackageLegacyCfg) {
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = @"Legacy ReShade preset not supported";
        alert.informativeText = [NSString stringWithFormat:
            @"%@ is a ReShade 1.x/2.x preset (Pipeline.cfg, SweetFX.cfg, GemFX.cfg, McFX.cfg or "
            @"CustomFX.cfg). MacBeth requires ReShade 3.0+ (.ini) presets. Re-save the preset from "
            @"ReShade 3.0+ and import the .ini instead.", url.lastPathComponent];
        alert.alertStyle = NSAlertStyleWarning;
        [alert addButtonWithTitle:@"OK"];
        [alert runModal];
        return NO;
    }

    NSURL *presetURL = nil;
    NSInteger shaderFiles = 0;
    NSError *error = nil;
    if (![FNVReShade installReShadePackageAtURL:url gameDir:self.gameDir installedPresetURL:&presetURL
                                 installedFiles:&shaderFiles error:&error]) {
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = [NSString stringWithFormat:@"Could not install %@", url.lastPathComponent];
        alert.informativeText = error.localizedDescription ?: @"Unknown error.";
        alert.alertStyle = NSAlertStyleWarning;
        [alert addButtonWithTitle:@"OK"];
        [alert runModal];
        return NO;
    }

    NSString *profile = self.activeProfile ?: kFNVDefaultProfileName;
    if (presetURL) [self setReShadePresetValue:presetURL.lastPathComponent];
    [self refreshReShadePopup];

    NSAlert *done = [[NSAlert alloc] init];
    done.alertStyle = NSAlertStyleInformational;
    if (presetURL) {
        done.messageText = [NSString stringWithFormat:@"ReShade preset “%@” installed", presetURL.lastPathComponent];
        done.informativeText = shaderFiles > 0
            ? [NSString stringWithFormat:@"Selected for profile “%@”. %ld shader/texture files installed.",
               profile, (long)shaderFiles]
            : [NSString stringWithFormat:@"Selected for profile “%@”.", profile];
    } else {
        done.messageText = @"ReShade shaders installed";
        done.informativeText = [NSString stringWithFormat:
            @"%ld shader/texture files installed. Pick a preset from the ReShade popup.", (long)shaderFiles];
    }
    [done addButtonWithTitle:@"OK"];
    [done runModal];
    return YES;
}

// Downloads a shader pack with the popups disabled, then reports the result on the main queue.
- (void)downloadReShadeShaderPack:(FNVReShadeShaderPack)pack {
    NSPopUpButton *actions = self.reshadeActionsPopup;
    actions.enabled = NO;
    self.reshadePopup.enabled = NO;
    actions.toolTip = [NSString stringWithFormat:@"Downloading %@…", [FNVReShade displayNameForShaderPack:pack]];

    __weak FNVModManagerWindow *weakSelf = self;
    [FNVReShade downloadShaderPack:pack completion:^(BOOL ok, NSInteger installedFiles, NSError *error) {
        FNVModManagerWindow *strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf.reshadeActionsPopup.enabled = YES;
        strongSelf.reshadePopup.enabled = YES;
        strongSelf.reshadeActionsPopup.toolTip = @"Import presets and shader packs, open the ReShade folders, "
                                                 @"or download a shader pack.";
        [strongSelf refreshReShadePopup];

        NSAlert *alert = [[NSAlert alloc] init];
        if (ok) {
            alert.messageText = [NSString stringWithFormat:@"%@ installed",
                                 [FNVReShade displayNameForShaderPack:pack]];
            alert.informativeText = [NSString stringWithFormat:
                @"%ld shader/texture files written to the ReShade Shaders folder.", (long)installedFiles];
            alert.alertStyle = NSAlertStyleInformational;
        } else {
            alert.messageText = @"The shader download did not complete";
            alert.informativeText = error.localizedDescription ?: @"Unknown error.";
            alert.alertStyle = NSAlertStyleWarning;
        }
        [alert addButtonWithTitle:@"OK"];
        [alert runModal];
    }];
}

#pragma mark NSWindowDelegate & window-level archive drop

- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)sender {
    NSPasteboard *pb = sender.draggingPasteboard;
    if ([pb availableTypeFromArray:@[NSPasteboardTypeFileURL]]) {
        return NSDragOperationCopy;
    }
    return NSDragOperationNone;
}

- (BOOL)performDragOperation:(id<NSDraggingInfo>)sender {
    NSPasteboard *pb = sender.draggingPasteboard;
    NSArray<NSURL *> *urls = [pb readObjectsForClasses:@[NSURL.class]
                                               options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
    BOOL installed = NO;
    for (NSURL *url in urls) {
        if ([self isInstallableDropURL:url]) {
            installed = [self installArchiveAtURL:url] || installed;
        }
    }
    if (installed) {
        [self reloadMods];
        [self reloadPlugins];
    }
    return installed;
}

- (void)windowWillClose:(NSNotification *)notification {
    (void)notification;
    self.closed = YES;
    [NSNotificationCenter.defaultCenter removeObserver:self
                                                  name:FNVModManagerNxmURLNotification
                                                object:nil];
    [self saveState];
    [self savePluginOrder];
    [NSApp stopModal];
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

@end

#pragma mark - Public entry points

NSString *const FNVModManagerNxmURLNotification = @"FNVModManagerNxmURLNotification";

@implementation FNVModManager

+ (void)handleNxmURL:(NSURL *)url
          fromWindow:(NSWindow *)parentWindow
    fallbackGameDir:(NSString *)fallbackGameDir {
    (void)parentWindow;
    if (![url isKindOfClass:NSURL.class]) return;
    NSString *raw = url.absoluteString;
    if (raw.length == 0) return;

    FNVNxmLink *link = [FNVNexusClient parseNxmURLString:raw];
    if (!link) {
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = @"Unsupported Nexus link";
        alert.informativeText = [NSString stringWithFormat:
            @"“%@” is not an nxm:// download link or a Nexus mod page URL.", raw];
        alert.alertStyle = NSAlertStyleWarning;
        [alert addButtonWithTitle:@"OK"];
        [alert runModal];
        return;
    }

    NSString *targetGameDir = link.gameDir.length
        ? link.gameDir
        : (fallbackGameDir.length ? fallbackGameDir : @"FalloutNV");

    // 1. An already open mod manager for this game takes the link live.
    NSMutableDictionary *state = [NSMutableDictionary dictionary];
    [NSNotificationCenter.defaultCenter postNotificationName:FNVModManagerNxmURLNotification
                                                      object:url
                                                    userInfo:@{@"gameDir": targetGameDir, @"state": state}];
    if ([state[@"handled"] boolValue]) {
        fprintf(stderr, "[modmgr] nxm link handed to the open %s manager\n",
                targetGameDir.UTF8String);
        return;
    }

    // 2. Nothing is open: install it and show the manager for the target game.
    fprintf(stderr, "[modmgr] nxm link for %s with no manager open, opening one\n",
            targetGameDir.UTF8String);
    FNVModManagerWindow *controller = [[FNVModManagerWindow alloc] initWithGameDir:targetGameDir
                                                                         gameRoot:nil
                                                                          userDir:nil];
    NSWindow *window = [controller makeWindow];
    [window center];
    [window makeKeyAndOrderFront:nil];
    // Kick the import once the modal session is running, so the download panel is the one the
    // user interacts with (the timer is in NSRunLoopCommonModes, which includes the modal mode).
    NSTimer *timer = [NSTimer timerWithTimeInterval:0.05
                                            repeats:NO
                                              block:^(NSTimer *fired) {
        (void)fired;
        [controller downloadFromNxmString:raw];
    }];
    [NSRunLoop.mainRunLoop addTimer:timer forMode:NSRunLoopCommonModes];
    [NSApp runModalForWindow:window];
    [window orderOut:nil];
}

+ (NSURL *)defaultGameRootForGameDir:(NSString *)gameDir {
    NSFileManager *fm = NSFileManager.defaultManager;
    const char *envRoot = NULL;
    if (FNVIsSkyrim(gameDir)) envRoot = getenv("SKYRIM_ROOT");
    if (!envRoot || !envRoot[0]) envRoot = getenv("FNV_ROOT");
    if (envRoot && envRoot[0]) return [NSURL fileURLWithPath:@(envRoot) isDirectory:YES];

    NSString *dir = gameDir.length ? gameDir : GAME_DIR;
    NSString *master = FNVMasterPluginForGameDir(dir);

    // The running .app only owns its own game: honour its bundled GameData when the requested game
    // is the one this bundle ships, or when GameData actually contains that game's master plugin.
    NSURL *bundleGameData = [NSBundle.mainBundle.resourceURL URLByAppendingPathComponent:@"GameData"
                                                                           isDirectory:YES];
    if (bundleGameData && [fm fileExistsAtPath:bundleGameData.path]) {
        BOOL sameGame = [dir caseInsensitiveCompare:GAME_DIR] == NSOrderedSame;
        NSURL *bundleMaster = [bundleGameData URLByAppendingPathComponent:master];
        if (sameGame || [fm fileExistsAtPath:bundleMaster.path]) return bundleGameData;
    }

    // Another game (e.g. Fallout 3.app handling nxm://newvegas/...): probe the sibling MacBeth
    // bundles for a GameData that holds the requested game's master ESM.
    NSArray<NSString *> *appNames = [self bundleAppNamesForGameDir:dir];
    NSArray<NSString *> *roots = @[@"~/Applications", @"/Applications"];
    for (NSString *appName in appNames) {
        NSString *bundleName = [appName stringByAppendingPathExtension:@"app"];
        for (NSString *root in roots) {
            NSString *base = [root stringByExpandingTildeInPath];
            NSURL *candidate = [[[NSURL fileURLWithPath:base isDirectory:YES]
                                    URLByAppendingPathComponent:bundleName isDirectory:YES]
                                   URLByAppendingPathComponent:@"Contents/Resources/GameData"
                                                   isDirectory:YES];
            if (![fm fileExistsAtPath:candidate.path]) continue;
            NSURL *candidateMaster = [candidate URLByAppendingPathComponent:master];
            if ([fm fileExistsAtPath:candidateMaster.path] ||
                [dir caseInsensitiveCompare:GAME_DIR] == NSOrderedSame) {
                return candidate;
            }
        }
    }

    if (bundleGameData && [fm fileExistsAtPath:bundleGameData.path]) return bundleGameData;
    return [NSURL fileURLWithPath:fm.currentDirectoryPath isDirectory:YES];
}

// Bundle display names a MacBeth install for gameDir may use, most specific first.
+ (NSArray<NSString *> *)bundleAppNamesForGameDir:(NSString *)gameDir {
    if (FNVIsFallout3(gameDir)) return @[@"Fallout 3", @"Fallout3", @"MacBeth"];
    if (FNVIsOblivion(gameDir)) return @[@"Oblivion", @"The Elder Scrolls IV Oblivion", @"MacBeth"];
    if (FNVIsSkyrim(gameDir)) return @[@"Skyrim", @"The Elder Scrolls V Skyrim", @"MacBeth"];
    return @[@"Fallout New Vegas", @"FalloutNV", @"MacBeth"];
}

+ (NSURL *)defaultUserDirForGameDir:(NSString *)gameDir {
    const char *envDir = NULL;
    if (FNVIsSkyrim(gameDir)) envDir = getenv("SKYRIM_USER_DIR");
    if (!envDir || !envDir[0]) envDir = getenv("FNV_USER_DIR");
    if (envDir && envDir[0]) return [NSURL fileURLWithPath:@(envDir) isDirectory:YES];
    NSURL *appSupport = [NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory
                                                             inDomains:NSUserDomainMask].firstObject;
    NSString *base = appSupport.path ?: [@"~/Library/Application Support" stringByExpandingTildeInPath];
    NSString *path = [base stringByAppendingPathComponent:
                         [NSString stringWithFormat:@"%@/UserDocuments", gameDir ?: @"FalloutNV"]];
    return [NSURL fileURLWithPath:path isDirectory:YES];
}

+ (NSURL *)modsStorageRootForGameDir:(NSString *)gameDir {
    NSURL *appSupport = [NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory
                                                             inDomains:NSUserDomainMask].firstObject;
    NSString *base = appSupport.path ?: [@"~/Library/Application Support" stringByExpandingTildeInPath];
    NSString *path = [base stringByAppendingPathComponent:
                         [NSString stringWithFormat:@"MacBeth/Mods/%@", gameDir ?: @"FalloutNV"]];
    return [NSURL fileURLWithPath:path isDirectory:YES];
}

+ (NSString *)activeReShadePresetForGameDir:(NSString *)gameDir {
    NSDictionary *json = FNVActiveModlistJSONForGameDir(gameDir, NULL);
    return FNVResolvedReShadePreset(FNVStoredReShadeValue(json) ?: @"", gameDir);
}

+ (void)setActiveReShadePreset:(NSString *)preset forGameDir:(NSString *)gameDir {
    NSString *path = nil;
    NSMutableDictionary *json = [FNVActiveModlistJSONForGameDir(gameDir, &path) mutableCopy];
    json[@"reshadePreset"] = FNVStoredReShadePreset(preset, gameDir);
    if (!FNVWriteModlistJSON(path, json)) {
        fprintf(stderr, "[modmgr] could not write ReShade preset to %s\n", path.UTF8String);
    }
}

+ (BOOL)hasProfileReShadePresetKeyForGameDir:(NSString *)gameDir {
    return FNVStoredReShadeValue(FNVActiveModlistJSONForGameDir(gameDir, NULL)) != nil;
}

+ (void)presentFromWindow:(NSWindow *)parentWindow
                  gameDir:(NSString *)gameDir
                 gameRoot:(NSURL *)gameRoot
                  userDir:(NSURL *)userDir {
    (void)parentWindow;
    FNVModManagerWindow *controller = [[FNVModManagerWindow alloc] initWithGameDir:gameDir
                                                                         gameRoot:gameRoot
                                                                          userDir:userDir];
    NSWindow *window = [controller makeWindow];
    [window center];
    [NSApp runModalForWindow:window];
    [window orderOut:nil];
}

+ (void)applyVFSForGameDir:(NSString *)gameDir
                  gameRoot:(NSURL *)gameRoot
                   userDir:(NSURL *)userDir {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *dir = gameDir.length ? gameDir : @"FalloutNV";
    NSURL *storage = [self modsStorageRootForGameDir:dir];
    NSString *modsRoot = [storage.path stringByAppendingPathComponent:@"mods"];
    NSString *overwrite = [storage.path stringByAppendingPathComponent:@"overwrite"];
    FNVEnsureProfileLayout(storage.path, dir, userDir);
    [fm createDirectoryAtPath:modsRoot withIntermediateDirectories:YES attributes:nil error:NULL];
    [fm createDirectoryAtPath:overwrite withIntermediateDirectories:YES attributes:nil error:NULL];

    // Only the active profile's modlist.json feeds the VFS; mods/ stays shared across profiles.
    NSString *activeProfile = FNVActiveProfileName(storage.path);
    NSDictionary *json = FNVLoadModlist(FNVProfileModlistPath(storage.path, activeProfile)) ?: @{};
    BOOL looseNewer = FNVModlistArchiveInvalidation(json, dir);
    // Phase 3C: optional per-profile isolation of save games and INI files. Unset by default, so
    // the historical behaviour (the shared game files) is preserved unless the user opts in.
    BOOL savesIso = json[@"profileSpecificSaves"] ? [json[@"profileSpecificSaves"] boolValue] : NO;
    BOOL iniIso = json[@"profileSpecificIni"] ? [json[@"profileSpecificIni"] boolValue] : NO;
    NSString *profileDir = FNVProfileDir(storage.path, activeProfile);
    NSString *profileSaves = [profileDir stringByAppendingPathComponent:@"Saves"];
    NSString *profileIni = [profileDir stringByAppendingPathComponent:@"ini"];

    host_vfs_clear();
    host_vfs_set_overwrite_dir(overwrite.fileSystemRepresentation);

    int modCount = 0;
    for (NSDictionary *item in FNVJSONModArray(json)) {
        if (item[@"separator"] && [item[@"separator"] boolValue]) continue;   // cosmetic only
        id enabled = item[@"enabled"];
        if ([enabled isKindOfClass:NSNumber.class] && ![enabled boolValue]) continue;
        NSString *identifier = item[@"id"];
        if (![identifier isKindOfClass:NSString.class] || identifier.length == 0) continue;
        NSString *modPath = [modsRoot stringByAppendingPathComponent:identifier];
        if (!FNVIsDirectory(modPath)) continue;
        host_vfs_add_mod_dir(modPath.fileSystemRepresentation);
        modCount++;
    }

    // Load order: keep the order recorded in plugins.txt, with the base master pinned first.
    NSString *master = FNVMasterPluginForGameDir(dir);
    NSMutableArray<NSString *> *plugins = [NSMutableArray arrayWithObject:master];
    for (NSString *name in FNVReadPluginNames(FNVExistingPluginFilePath(dir, userDir))) {
        if (!FNVArrayContainsCaseInsensitive(plugins, name)) [plugins addObject:name];
    }

    NSMutableArray<NSString *> *keepAlive = [NSMutableArray array];
    const char *names[512];
    int nameCount = 0;
    for (NSString *plugin in plugins) {
        if (nameCount >= 512) break;
        [keepAlive addObject:plugin];
        names[nameCount++] = plugin.UTF8String;
    }
    host_vfs_set_plugin_order((const char *const *)names, nameCount);
    host_vfs_set_loose_newer(looseNewer ? 1 : 0);

    // Where Archive Invalidation must be written: the profile's INI copy or the live game INI.
    NSString *invalidationIniPath = nil;
    if (savesIso) {
        [fm createDirectoryAtPath:profileSaves withIntermediateDirectories:YES attributes:nil error:NULL];
        setenv("FNV_SAVES_DIR", profileSaves.fileSystemRepresentation, 1);
    } else {
        unsetenv("FNV_SAVES_DIR");
    }

    if (iniIso) {
        [fm createDirectoryAtPath:profileIni withIntermediateDirectories:YES attributes:nil error:NULL];
        // Non-destructive seed: copy any INI the shared game folder has and the profile lacks.
        NSString *sharedIniDir = [(userDir.path ?: @"") stringByAppendingPathComponent:
                                     [NSString stringWithFormat:@"My Games/%@", dir]];
        for (NSString *leaf in [fm contentsOfDirectoryAtPath:sharedIniDir error:NULL]) {
            if ([leaf.pathExtension caseInsensitiveCompare:@"ini"] != NSOrderedSame) continue;
            NSString *to = [profileIni stringByAppendingPathComponent:leaf];
            if (FNVFileExists(to)) continue;                 // profile edits are never clobbered
            [fm copyItemAtPath:[sharedIniDir stringByAppendingPathComponent:leaf] toPath:to error:NULL];
        }
        NSString *leaf = FNVIsOblivion(dir) ? @"Oblivion.ini" : @"FALLOUT.INI";
        for (NSString *candidate in [fm contentsOfDirectoryAtPath:profileIni error:NULL]) {
            if ([candidate caseInsensitiveCompare:leaf] == NSOrderedSame) {
                invalidationIniPath = [profileIni stringByAppendingPathComponent:candidate];
                break;
            }
        }
        if (!invalidationIniPath) invalidationIniPath = [profileIni stringByAppendingPathComponent:leaf];
        setenv("FNV_PROFILE_INI_DIR", profileIni.fileSystemRepresentation, 1);
    } else {
        unsetenv("FNV_PROFILE_INI_DIR");
        invalidationIniPath = FNVMainIniPath(dir, userDir);
    }

    if (looseNewer && !FNVIsSkyrim(dir)) {
#ifndef FNV_PROBE
        NSString *iniPath = invalidationIniPath;
        NSString *text = [NSString stringWithContentsOfFile:iniPath
                                                   encoding:NSISOLatin1StringEncoding
                                                      error:NULL];
        if (text.length) {
            NSMutableArray<NSString *> *lines =
                [[text componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet] mutableCopy];
            FNVApplyIniSettings(lines, @{@"archive": @{
                @"binvalidateolderfiles": @[@"bInvalidateOlderFiles", @"1"],
                @"busearchives": @[@"bUseArchives", @"1"],
            }});
            [[lines componentsJoinedByString:@"\n"] writeToFile:iniPath
                                                      atomically:YES
                                                        encoding:NSISOLatin1StringEncoding
                                                           error:NULL];
        }
#endif
    }

    if (gameRoot && userDir) {
        // Nothing else to materialise: the overlay itself is configured above.
    }
    fprintf(stderr, "[modmgr] game=%s profile=%s mods=%d plugins=%d loose_newer=%d saves_iso=%d ini_iso=%d\n",
            dir.UTF8String, activeProfile.UTF8String, modCount, nameCount, looseNewer ? 1 : 0,
            savesIso ? 1 : 0, iniIso ? 1 : 0);
}

@end
