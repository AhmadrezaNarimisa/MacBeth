// Generic MPI package installer (Tale of Two Wastelands, Oblivion BSA Decompressor, etc.).
// Detects *.mpi packages directly or inside .7z/.zip archives, ensures a SHA-256-verified
// arm64 mpi_installer helper binary (bundle / cache / release download), runs the guided
// AppKit wizard with live NDJSON progress, and supplies official TTW load order & INI helpers.
#import <Cocoa/Cocoa.h>

NS_ASSUME_NONNULL_BEGIN

@interface FNVMpiPackageInfo : NSObject
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *version;
@property (nonatomic, copy) NSString *author;
@property (nonatomic, copy) NSArray<NSString *> *requiredGames; // e.g. @[@"fo3", @"fnv"]
@property (nonatomic, assign) NSInteger assetCount;
@property (nonatomic, assign) NSInteger oggReencodeCount;
@property (nonatomic, assign) BOOL isTTW;
@end

@interface FNVMpiInstallResult : NSObject
@property (nonatomic, copy) NSString *modName;
@property (nonatomic, copy) NSString *modVersion;
@property (nonatomic, copy) NSString *modAuthor;
@property (nonatomic, assign) BOOL isTTW;
@property (nonatomic, assign) BOOL createDedicatedTtwProfile;
@property (nonatomic, copy) NSArray<NSString *> *installedPlugins;
@end

@interface FNVMpiInstaller : NSObject

// ---- Pure Foundation / testable helpers ----

/// Scans dir (and 1 level of non-hidden subdirectories) for a *.mpi file (case-insensitive).
+ (nullable NSString *)detectMpiInDirectory:(NSString *)dir;

/// Fast pre-check for archives (.7z/.zip/.rar): if the archive contains a *.mpi entry, sets
/// *outMatched = YES, extracts ONLY *.mpi into destDir (skipping Windows EXEs/DLLs), and
/// returns the extracted .mpi path. Otherwise sets *outMatched = NO and returns nil.
+ (nullable NSString *)extractOnlyMpiFromArchive:(NSString *)archivePath
                                           toDir:(NSString *)destDir
                                      outMatched:(BOOL *)outMatched
                                        outError:(NSString * _Nullable * _Nullable)outError;

/// Finds an already-installed/cached mpi_installer binary (env override, app bundle, cache, ~/bin).
+ (nullable NSString *)findCachedInstallerBinary;

/// Default cache path (~/Library/Caches/MacBeth/tools/mpi_installer) and release URLs.
+ (NSString *)cachedInstallerPath;
+ (NSString *)installerDownloadURL;
+ (NSString *)installerSha256URL;

/// Returns a cached mpi_installer binary or downloads & SHA-256-verifies the arm64 release.
+ (nullable NSString *)ensureInstallerBinaryWithProgress:(nullable void (^)(NSString *status, double fraction))progress
                                                   error:(NSError * _Nullable * _Nullable)outError;

/// Runs `mpi_installer inspect --json --mpi <mpiPath>` and parses the metadata.
+ (nullable FNVMpiPackageInfo *)inspectMpiAtPath:(NSString *)mpiPath
                                   installerPath:(NSString *)installerPath
                                           error:(NSError * _Nullable * _Nullable)outError;

/// Detects installed base games ("fo3", "fnv", "oblivion") via mpi_installer + macOS .app scan.
+ (NSDictionary<NSString *, NSString *> *)detectGamesWithInstallerPath:(nullable NSString *)installerPath
                                                        currentGameDir:(nullable NSString *)gameDir
                                                       currentGameRoot:(nullable NSString *)gameRoot;

/// If path is a macOS .app bundle containing Contents/Resources/GameData, returns that directory.
+ (NSString *)normalizeGameBundlePath:(NSString *)path;

/// Parses a single NDJSON line from `mpi_installer install --progress-json`; returns nil for non-JSON lines.
+ (nullable NSDictionary *)parseProgressEventLine:(NSString *)line;

/// Returns available plugins ordered according to the official TTW 3.4 load order (preserving casing).
+ (NSArray<NSString *> *)officialTtwLoadOrderWithAvailablePlugins:(NSArray<NSString *> *)available;

/// Official TTW FalloutCustom.ini contents.
+ (NSString *)ttwFalloutCustomIniContents;

/// Lists top-level .esm/.esp files in dir (sorted case-insensitively).
+ (NSArray<NSString *> *)pluginsInDirectory:(NSString *)dir;

// ---- Guided AppKit modal wizard ----

/// Presents the modal MPI installer wizard, downloads mpi_installer if needed, runs the install
/// with live progress and Cancel support, and returns FNVMpiInstallResult on success (nil on cancel/error).
+ (nullable FNVMpiInstallResult *)runWizardForMpiPath:(NSString *)mpiPath
                                       destinationDir:(NSString *)destinationDir
                                          archiveName:(NSString *)archiveName
                                       currentGameDir:(NSString *)gameDir
                                      currentGameRoot:(NSString *)gameRoot
                                         parentWindow:(nullable NSWindow *)parentWindow;

@end

NS_ASSUME_NONNULL_END
