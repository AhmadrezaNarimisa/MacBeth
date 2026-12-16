// Generic MPI package installer (Tale of Two Wastelands, Oblivion BSA Decompressor, etc.).
#import "FNVMpiInstaller.h"
#import <CommonCrypto/CommonDigest.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <sys/stat.h>

static NSString *const kFNVMpiErrorDomain = @"dev.macbeth.mpi-installer";
static NSString *const kFNVMpiReleaseTag = @"v0.2.2-mac1";
static NSString *const kFNVMpiDefaultDownloadURL =
    @"https://github.com/pedroh77/MPI_Installer_Mac/releases/download/v0.2.2-mac1/mpi_installer-macos-arm64";

@implementation FNVMpiPackageInfo
@end

@implementation FNVMpiInstallResult
@end

#pragma mark - Private helpers

static BOOL FNVMpiIsDirectory(NSString *path) {
    BOOL isDir = NO;
    return path.length > 0 && [NSFileManager.defaultManager fileExistsAtPath:path isDirectory:&isDir] && isDir;
}

static BOOL FNVMpiIsExecutable(NSString *path) {
    BOOL isDir = NO;
    return path.length > 0 &&
           [NSFileManager.defaultManager fileExistsAtPath:path isDirectory:&isDir] &&
           !isDir &&
           [NSFileManager.defaultManager isExecutableFileAtPath:path];
}

static NSString * _Nullable FNVMpiFindSevenZip(void) {
    NSArray<NSString *> *searchDirs = @[
        @"/opt/homebrew/bin",
        @"/opt/local/bin",
        @"/usr/local/bin",
        @"/usr/bin",
    ];
    for (NSString *dir in searchDirs) {
        for (NSString *name in @[@"7zz", @"7z"]) {
            NSString *cand = [dir stringByAppendingPathComponent:name];
            if (FNVMpiIsExecutable(cand)) return cand;
        }
    }
    return nil;
}

static NSString *FNVMpiSha256Hex(NSData *data) {
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
        [hex appendFormat:@"%02x", digest[i]];
    }
    return hex;
}

static NSString * _Nullable FNVMpiRunCaptureStdout(NSString *executable,
                                                   NSArray<NSString *> *arguments,
                                                   int *outStatus,
                                                   NSString **outStderr) {
    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:executable];
    task.arguments = arguments;
    NSPipe *outPipe = [NSPipe pipe];
    NSPipe *errPipe = [NSPipe pipe];
    task.standardOutput = outPipe;
    task.standardError = errPipe;

    NSError *launchErr = nil;
    if (![task launchAndReturnError:&launchErr]) {
        if (outStatus) *outStatus = -1;
        if (outStderr) *outStderr = launchErr.localizedDescription ?: @"Failed to launch process";
        return nil;
    }

    __block NSData *outData = nil;
    __block NSData *errData = nil;
    dispatch_group_t grp = dispatch_group_create();
    dispatch_group_async(grp, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        outData = [outPipe.fileHandleForReading readDataToEndOfFile];
    });
    dispatch_group_async(grp, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        errData = [errPipe.fileHandleForReading readDataToEndOfFile];
    });
    [task waitUntilExit];
    dispatch_group_wait(grp, DISPATCH_TIME_FOREVER);

    if (outStatus) *outStatus = task.terminationStatus;
    if (outStderr && errData.length) {
        *outStderr = [[NSString alloc] initWithData:errData encoding:NSUTF8StringEncoding] ?: @"";
    }
    if (!outData) return @"";
    return [[NSString alloc] initWithData:outData encoding:NSUTF8StringEncoding] ?: @"";
}

#pragma mark - Modal wizard controller

@interface FNVMpiWizardController : NSObject <NSWindowDelegate>
@property (nonatomic, strong) NSWindow *window;
@property (nonatomic, copy) NSString *mpiPath;
@property (nonatomic, copy) NSString *destinationDir;
@property (nonatomic, copy) NSString *installerPath;
@property (nonatomic, strong) FNVMpiPackageInfo *packageInfo;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSTextField *> *gameFields;
@property (nonatomic, strong) NSButton *noOggReencodeCheck;
@property (nonatomic, strong) NSButton *dedicatedProfileCheck;
@property (nonatomic, strong) NSProgressIndicator *progressBar;
@property (nonatomic, strong) NSTextField *statusLabel;
@property (nonatomic, strong) NSTextView *logView;
@property (nonatomic, strong) NSButton *installButton;
@property (nonatomic, strong) NSButton *cancelButton;
@property (nonatomic, strong, nullable) NSTask *runningTask;
@property (nonatomic, assign) BOOL cancelled;
@property (nonatomic, strong, nullable) FNVMpiInstallResult *installResult;
@end

@implementation FNVMpiWizardController

- (instancetype)initWithMpiPath:(NSString *)mpiPath
                 destinationDir:(NSString *)destinationDir
                  installerPath:(NSString *)installerPath
                    packageInfo:(FNVMpiPackageInfo *)info
                  detectedGames:(NSDictionary<NSString *, NSString *> *)detected {
    self = [super init];
    if (!self) return nil;

    _mpiPath = [mpiPath copy];
    _destinationDir = [destinationDir copy];
    _installerPath = [installerPath copy];
    _packageInfo = info;
    _gameFields = [NSMutableDictionary dictionary];

    NSRect frame = NSMakeRect(0, 0, 660, 480);
    NSWindowStyleMask style = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable;
    _window = [[NSWindow alloc] initWithContentRect:frame
                                          styleMask:style
                                            backing:NSBackingStoreBuffered
                                              defer:NO];
    _window.title = [NSString stringWithFormat:@"MPI Installer — %@", info.title.length ? info.title : @"Package"];
    _window.delegate = self;
    [_window center];

    NSView *content = _window.contentView;
    CGFloat pad = 18.0;
    CGFloat width = frame.size.width - pad * 2.0;
    CGFloat y = frame.size.height - pad;

    // Header
    NSTextField *titleLabel = [NSTextField labelWithString:
        [NSString stringWithFormat:@"%@  v%@", info.title ?: @"MPI Package", info.version ?: @"?"]];
    titleLabel.font = [NSFont boldSystemFontOfSize:15.0];
    titleLabel.frame = NSMakeRect(pad, y - 22.0, width, 22.0);
    [content addSubview:titleLabel];
    y -= 24.0;

    NSString *subtitle = [NSString stringWithFormat:@"Author: %@  •  %ld assets",
                          info.author.length ? info.author : @"Unknown",
                          (long)info.assetCount];
    NSTextField *subLabel = [NSTextField labelWithString:subtitle];
    subLabel.font = [NSFont systemFontOfSize:11.5];
    subLabel.textColor = NSColor.secondaryLabelColor;
    subLabel.frame = NSMakeRect(pad, y - 18.0, width, 18.0);
    [content addSubview:subLabel];
    y -= 28.0;

    // Required games rows
    NSArray<NSString *> *games = info.requiredGames.count ? info.requiredGames : @[@"fo3", @"fnv"];
    NSDictionary<NSString *, NSString *> *labels = @{
        @"fo3": @"Fallout 3:",
        @"fnv": @"Fallout: New Vegas:",
        @"oblivion": @"Oblivion:",
    };
    for (NSString *key in games) {
        NSTextField *lbl = [NSTextField labelWithString:labels[key] ?: [key stringByAppendingString:@":"]];
        lbl.font = [NSFont systemFontOfSize:12.0 weight:NSFontWeightMedium];
        lbl.frame = NSMakeRect(pad, y - 22.0, 130.0, 20.0);
        [content addSubview:lbl];

        NSTextField *field = [[NSTextField alloc] initWithFrame:NSMakeRect(pad + 134.0, y - 24.0, width - 224.0, 24.0)];
        field.font = [NSFont systemFontOfSize:11.5];
        field.placeholderString = @"Select .app bundle or GameData folder…";
        field.stringValue = detected[key] ?: @"";
        field.target = self;
        field.action = @selector(validateInputs);
        [content addSubview:field];
        _gameFields[key] = field;

        NSButton *browse = [NSButton buttonWithTitle:@"Browse…" target:self action:@selector(browseGameClicked:)];
        browse.frame = NSMakeRect(pad + width - 84.0, y - 25.0, 84.0, 26.0);
        browse.identifier = key;
        [content addSubview:browse];
        y -= 32.0;
    }

    y -= 4.0;

    // Options checkboxes
    if (info.oggReencodeCount > 0) {
        _noOggReencodeCheck = [NSButton checkboxWithTitle:
            @"Skip lossy OGG voice re-encoding (recommended — keeps 44.1 kHz audio & installs much faster)"
                                                   target:nil
                                                   action:NULL];
        _noOggReencodeCheck.state = NSControlStateValueOn;
        _noOggReencodeCheck.frame = NSMakeRect(pad, y - 20.0, width, 20.0);
        [content addSubview:_noOggReencodeCheck];
        y -= 24.0;
    }

    if (info.isTTW) {
        _dedicatedProfileCheck = [NSButton checkboxWithTitle:
            @"Create clean \"TTW\" profile with official load order, isolated saves & FalloutCustom.ini"
                                                      target:nil
                                                      action:NULL];
        _dedicatedProfileCheck.state = NSControlStateValueOn;
        _dedicatedProfileCheck.frame = NSMakeRect(pad, y - 20.0, width, 20.0);
        [content addSubview:_dedicatedProfileCheck];
        y -= 26.0;
    }

    // Progress bar + status
    _progressBar = [[NSProgressIndicator alloc] initWithFrame:NSMakeRect(pad, y - 16.0, width, 16.0)];
    _progressBar.indeterminate = NO;
    _progressBar.minValue = 0.0;
    _progressBar.maxValue = 10000.0;
    _progressBar.doubleValue = 0.0;
    [content addSubview:_progressBar];
    y -= 22.0;

    _statusLabel = [NSTextField labelWithString:@"Ready to install."];
    _statusLabel.font = [NSFont systemFontOfSize:11.5];
    _statusLabel.textColor = NSColor.secondaryLabelColor;
    _statusLabel.frame = NSMakeRect(pad, y - 18.0, width, 18.0);
    [content addSubview:_statusLabel];
    y -= 24.0;

    // Log view
    CGFloat bottomBarH = 44.0;
    CGFloat logH = MAX(80.0, y - bottomBarH - 8.0);
    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(pad, bottomBarH + 8.0, width, logH)];
    scroll.hasVerticalScroller = YES;
    scroll.borderType = NSBezelBorder;
    _logView = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, width, logH)];
    _logView.editable = NO;
    _logView.font = [NSFont monospacedSystemFontOfSize:10.5 weight:NSFontWeightRegular];
    scroll.documentView = _logView;
    [content addSubview:scroll];

    // Bottom buttons
    _installButton = [NSButton buttonWithTitle:@"Install" target:self action:@selector(installClicked:)];
    _installButton.keyEquivalent = @"\r";
    _installButton.frame = NSMakeRect(frame.size.width - pad - 104.0, 12.0, 104.0, 28.0);
    [content addSubview:_installButton];

    _cancelButton = [NSButton buttonWithTitle:@"Cancel" target:self action:@selector(cancelClicked:)];
    _cancelButton.keyEquivalent = @"\033";
    _cancelButton.frame = NSMakeRect(frame.size.width - pad - 216.0, 12.0, 104.0, 28.0);
    [content addSubview:_cancelButton];

    [self validateInputs];
    return self;
}

- (void)appendLog:(NSString *)line {
    if (!line.length) return;
    NSString *text = [line stringByAppendingString:@"\n"];
    NSDictionary *attrs = @{
        NSFontAttributeName: [NSFont monospacedSystemFontOfSize:10.5 weight:NSFontWeightRegular],
        NSForegroundColorAttributeName: NSColor.textColor,
    };
    NSAttributedString *as = [[NSAttributedString alloc] initWithString:text attributes:attrs];
    [self.logView.textStorage appendAttributedString:as];
    [self.logView scrollRangeToVisible:NSMakeRange(self.logView.string.length, 0)];
}

- (void)validateInputs {
    BOOL allValid = YES;
    for (NSString *key in self.gameFields) {
        NSString *p = [FNVMpiInstaller normalizeGameBundlePath:self.gameFields[key].stringValue];
        if (!FNVMpiIsDirectory(p)) {
            allValid = NO;
            break;
        }
    }
    self.installButton.enabled = allValid && (self.runningTask == nil);
}

- (void)browseGameClicked:(NSButton *)sender {
    NSString *key = sender.identifier;
    if (!key.length) return;
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.canChooseFiles = YES;
    panel.canChooseDirectories = YES;
    panel.allowsMultipleSelection = NO;
    panel.treatsFilePackagesAsDirectories = NO;
    panel.message = @"Select the game .app bundle (e.g. Fallout 3.app) or its GameData folder.";
    if ([panel runModal] == NSModalResponseOK && panel.URL.path.length) {
        NSString *norm = [FNVMpiInstaller normalizeGameBundlePath:panel.URL.path];
        self.gameFields[key].stringValue = norm;
        [self validateInputs];
    }
}

- (void)cancelClicked:(id)sender {
    (void)sender;
    self.cancelled = YES;
    if (self.runningTask && self.runningTask.isRunning) {
        [self.runningTask terminate];
        self.statusLabel.stringValue = @"Cancelling…";
        self.cancelButton.enabled = NO;
    } else {
        [NSApp stopModalWithCode:NSModalResponseCancel];
    }
}

- (BOOL)windowShouldClose:(NSWindow *)sender {
    (void)sender;
    [self cancelClicked:nil];
    return NO;
}

- (void)installClicked:(id)sender {
    (void)sender;
    [self validateInputs];
    if (!self.installButton.enabled) return;

    // Warn if low free disk space for TTW (~20 GB recommended).
    if (self.packageInfo.isTTW) {
        NSString *parent = self.destinationDir.stringByDeletingLastPathComponent;
        NSDictionary *attrs = [NSFileManager.defaultManager attributesOfFileSystemForPath:parent error:NULL];
        unsigned long long freeBytes = [attrs[NSFileSystemFreeSize] unsignedLongLongValue];
        unsigned long long minBytes = 20ULL * 1024ULL * 1024ULL * 1024ULL;
        if (freeBytes > 0 && freeBytes < minBytes) {
            NSAlert *warn = [[NSAlert alloc] init];
            warn.messageText = @"Low disk space";
            warn.informativeText = [NSString stringWithFormat:
                @"Only %.1f GB free on the destination volume. Tale of Two Wastelands typically requires ~20 GB. Continue anyway?",
                (double)freeBytes / (1024.0 * 1024.0 * 1024.0)];
            warn.alertStyle = NSAlertStyleWarning;
            [warn addButtonWithTitle:@"Continue"];
            [warn addButtonWithTitle:@"Cancel"];
            if ([warn runModal] != NSAlertFirstButtonReturn) return;
        }
    }

    self.installButton.enabled = NO;
    for (NSTextField *f in self.gameFields.allValues) f.enabled = NO;
    if (self.noOggReencodeCheck) self.noOggReencodeCheck.enabled = NO;
    if (self.dedicatedProfileCheck) self.dedicatedProfileCheck.enabled = NO;
    self.statusLabel.stringValue = @"Starting mpi_installer…";

    NSMutableArray<NSString *> *args = [NSMutableArray arrayWithObjects:
        @"install",
        @"--mpi", self.mpiPath,
        @"--dest", self.destinationDir,
        @"--progress-json",
        nil];
    if (self.gameFields[@"fo3"].stringValue.length) {
        [args addObjectsFromArray:@[@"--fo3", [FNVMpiInstaller normalizeGameBundlePath:self.gameFields[@"fo3"].stringValue]]];
    }
    if (self.gameFields[@"fnv"].stringValue.length) {
        [args addObjectsFromArray:@[@"--fnv", [FNVMpiInstaller normalizeGameBundlePath:self.gameFields[@"fnv"].stringValue]]];
    }
    if (self.gameFields[@"oblivion"].stringValue.length) {
        [args addObjectsFromArray:@[@"--oblivion", [FNVMpiInstaller normalizeGameBundlePath:self.gameFields[@"oblivion"].stringValue]]];
    }
    if (self.noOggReencodeCheck && self.noOggReencodeCheck.state == NSControlStateValueOn) {
        [args addObject:@"--no-ogg-reencode"];
    }

    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:self.installerPath];
    task.arguments = args;
    NSPipe *outPipe = [NSPipe pipe];
    NSPipe *errPipe = [NSPipe pipe];
    task.standardOutput = outPipe;
    task.standardError = errPipe;
    self.runningTask = task;

    NSMutableString *lineBuffer = [NSMutableString string];
    NSMutableString *errBuffer = [NSMutableString string];
    __weak typeof(self) weakSelf = self;

    outPipe.fileHandleForReading.readabilityHandler = ^(NSFileHandle *handle) {
        NSData *chunk = handle.availableData;
        if (chunk.length == 0) {
            handle.readabilityHandler = nil;
            return;
        }
        NSString *s = [[NSString alloc] initWithData:chunk encoding:NSUTF8StringEncoding];
        if (!s.length) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            [lineBuffer appendString:s];
            NSRange nl;
            while ((nl = [lineBuffer rangeOfString:@"\n"]).location != NSNotFound) {
                NSString *line = [lineBuffer substringToIndex:nl.location];
                [lineBuffer deleteCharactersInRange:NSMakeRange(0, nl.location + 1)];
                NSDictionary *ev = [FNVMpiInstaller parseProgressEventLine:line];
                if (!ev) continue;
                NSString *type = ev[@"type"];
                if ([type isEqualToString:@"progress"]) {
                    double cur = [ev[@"current"] doubleValue];
                    double tot = MAX(1.0, [ev[@"total"] doubleValue]);
                    strongSelf.progressBar.maxValue = tot;
                    strongSelf.progressBar.doubleValue = cur;
                    NSString *msg = ev[@"message"];
                    if (msg.length) {
                        strongSelf.statusLabel.stringValue = [NSString stringWithFormat:@"%.0f%% — %@", (cur / tot) * 100.0, msg];
                    }
                } else if ([type isEqualToString:@"log"]) {
                    NSString *msg = ev[@"message"];
                    if (msg.length) [strongSelf appendLog:msg];
                } else if ([type isEqualToString:@"done"]) {
                    strongSelf.progressBar.doubleValue = strongSelf.progressBar.maxValue;
                    strongSelf.statusLabel.stringValue = @"Installation complete.";
                }
            }
        });
    };

    errPipe.fileHandleForReading.readabilityHandler = ^(NSFileHandle *handle) {
        NSData *chunk = handle.availableData;
        if (chunk.length == 0) {
            handle.readabilityHandler = nil;
            return;
        }
        NSString *s = [[NSString alloc] initWithData:chunk encoding:NSUTF8StringEncoding];
        if (!s.length) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            [errBuffer appendString:s];
        });
    };

    task.terminationHandler = ^(NSTask *finished) {
        outPipe.fileHandleForReading.readabilityHandler = nil;
        errPipe.fileHandleForReading.readabilityHandler = nil;
        int status = finished.terminationStatus;
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            strongSelf.runningTask = nil;
            if (strongSelf.cancelled) {
                [NSApp stopModalWithCode:NSModalResponseCancel];
                return;
            }
            if (status == 0) {
                FNVMpiInstallResult *res = [[FNVMpiInstallResult alloc] init];
                res.modName = strongSelf.packageInfo.title.length ? strongSelf.packageInfo.title : @"MPI Package";
                res.modVersion = strongSelf.packageInfo.version ?: @"";
                res.modAuthor = strongSelf.packageInfo.author ?: @"";
                res.isTTW = strongSelf.packageInfo.isTTW;
                res.createDedicatedTtwProfile =
                    strongSelf.dedicatedProfileCheck ? (strongSelf.dedicatedProfileCheck.state == NSControlStateValueOn) : NO;
                res.installedPlugins = [FNVMpiInstaller pluginsInDirectory:strongSelf.destinationDir];
                strongSelf.installResult = res;
                [NSApp stopModalWithCode:NSModalResponseOK];
            } else {
                NSAlert *errAlert = [[NSAlert alloc] init];
                errAlert.messageText = @"MPI installation failed";
                errAlert.informativeText = errBuffer.length
                    ? [errBuffer substringToIndex:MIN(errBuffer.length, 600)]
                    : [NSString stringWithFormat:@"mpi_installer exited with code %d.", status];
                errAlert.alertStyle = NSAlertStyleCritical;
                [errAlert addButtonWithTitle:@"OK"];
                [errAlert runModal];
                [NSApp stopModalWithCode:NSModalResponseCancel];
            }
        });
    };

    NSError *launchErr = nil;
    if (![task launchAndReturnError:&launchErr]) {
        self.runningTask = nil;
        NSAlert *errAlert = [[NSAlert alloc] init];
        errAlert.messageText = @"Could not launch mpi_installer";
        errAlert.informativeText = launchErr.localizedDescription ?: @"Unknown launch error.";
        errAlert.alertStyle = NSAlertStyleCritical;
        [errAlert addButtonWithTitle:@"OK"];
        [errAlert runModal];
        [NSApp stopModalWithCode:NSModalResponseCancel];
    }
}

@end

#pragma mark - FNVMpiInstaller

@implementation FNVMpiInstaller

+ (nullable NSString *)detectMpiInDirectory:(NSString *)dir {
    if (!FNVMpiIsDirectory(dir)) return nil;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSArray<NSString *> *top = [fm contentsOfDirectoryAtPath:dir error:NULL];
    NSMutableArray<NSString *> *subdirs = [NSMutableArray array];
    for (NSString *entry in top) {
        if ([entry hasPrefix:@"."]) continue;
        NSString *full = [dir stringByAppendingPathComponent:entry];
        if (!FNVMpiIsDirectory(full)) {
            if ([entry.pathExtension caseInsensitiveCompare:@"mpi"] == NSOrderedSame) {
                return full;
            }
        } else {
            [subdirs addObject:full];
        }
    }
    for (NSString *sub in subdirs) {
        NSArray<NSString *> *nested = [fm contentsOfDirectoryAtPath:sub error:NULL];
        for (NSString *entry in nested) {
            if ([entry hasPrefix:@"."]) continue;
            NSString *full = [sub stringByAppendingPathComponent:entry];
            if (!FNVMpiIsDirectory(full) && [entry.pathExtension caseInsensitiveCompare:@"mpi"] == NSOrderedSame) {
                return full;
            }
        }
    }
    return nil;
}

+ (nullable NSString *)extractOnlyMpiFromArchive:(NSString *)archivePath
                                           toDir:(NSString *)destDir
                                      outMatched:(BOOL *)outMatched
                                        outError:(NSString * _Nullable * _Nullable)outError {
    if (outMatched) *outMatched = NO;
    NSString *sevenZip = FNVMpiFindSevenZip();
    if (!sevenZip || !archivePath.length) return nil;

    int listStatus = -1;
    NSString *listErr = nil;
    NSString *listing = FNVMpiRunCaptureStdout(sevenZip, @[@"l", @"-slt", archivePath], &listStatus, &listErr);
    if (listStatus != 0 || !listing.length) return nil;

    BOOL hasMpi = NO;
    for (NSString *rawLine in [listing componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
        NSString *line = [rawLine stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if ([line hasPrefix:@"Path = "]) {
            NSString *entryPath = [line substringFromIndex:7];
            if ([entryPath.pathExtension caseInsensitiveCompare:@"mpi"] == NSOrderedSame) {
                hasMpi = YES;
                break;
            }
        }
    }
    if (!hasMpi) return nil;

    if (outMatched) *outMatched = YES;
    [NSFileManager.defaultManager createDirectoryAtPath:destDir withIntermediateDirectories:YES attributes:nil error:NULL];

    int extStatus = -1;
    NSString *extErr = nil;
    NSString *outArg = [NSString stringWithFormat:@"-o%@", destDir];
    FNVMpiRunCaptureStdout(sevenZip, @[@"e", @"-y", outArg, archivePath, @"*.mpi", @"-r"], &extStatus, &extErr);
    if (extStatus != 0) {
        if (outError) *outError = extErr.length ? extErr : @"Failed to extract .mpi from archive";
        return nil;
    }
    NSString *mpi = [self detectMpiInDirectory:destDir];
    if (!mpi && outError) {
        *outError = @"No .mpi file found after extraction";
    }
    return mpi;
}

+ (NSString *)cachedInstallerPath {
    NSString *caches = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Caches/MacBeth/tools"];
    NSString *name = [NSString stringWithFormat:@"mpi_installer-%@", kFNVMpiReleaseTag];
    return [caches stringByAppendingPathComponent:name];
}

+ (NSString *)installerDownloadURL {
    const char *env = getenv("MACBETH_MPI_INSTALLER_URL");
    if (env && env[0]) return [NSString stringWithUTF8String:env];
    return kFNVMpiDefaultDownloadURL;
}

+ (NSString *)installerSha256URL {
    return [[self installerDownloadURL] stringByAppendingString:@".sha256"];
}

+ (nullable NSString *)findCachedInstallerBinary {
    const char *env = getenv("MACBETH_MPI_INSTALLER");
    if (env && env[0]) {
        NSString *p = [NSString stringWithUTF8String:env];
        if (FNVMpiIsExecutable(p)) return p;
    }
    NSString *bundled = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"Contents/Helpers/mpi_installer"];
    if (FNVMpiIsExecutable(bundled)) return bundled;

    NSString *cached = [self cachedInstallerPath];
    if (FNVMpiIsExecutable(cached)) return cached;

    return nil;
}

+ (nullable NSString *)ensureInstallerBinaryWithProgress:(nullable void (^)(NSString *status, double fraction))progress
                                                   error:(NSError * _Nullable * _Nullable)outError {
    NSString *existing = [self findCachedInstallerBinary];
    if (existing) return existing;

    if (progress) progress(@"Downloading mpi_installer SHA-256…", 0.05);
    NSURL *shaURL = [NSURL URLWithString:[self installerSha256URL]];
    NSURL *binURL = [NSURL URLWithString:[self installerDownloadURL]];
    if (!shaURL || !binURL) {
        if (outError) {
            *outError = [NSError errorWithDomain:kFNVMpiErrorDomain code:1
                                        userInfo:@{NSLocalizedDescriptionKey: @"Invalid mpi_installer release URL"}];
        }
        return nil;
    }

    __block NSData *shaData = nil;
    __block NSError *shaErr = nil;
    __block NSInteger shaStatus = 0;
    dispatch_semaphore_t sem1 = dispatch_semaphore_create(0);
    [[NSURLSession.sharedSession dataTaskWithURL:shaURL completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        if ([r isKindOfClass:NSHTTPURLResponse.class]) shaStatus = ((NSHTTPURLResponse *)r).statusCode;
        shaData = d;
        shaErr = e;
        dispatch_semaphore_signal(sem1);
    }] resume];
    dispatch_semaphore_wait(sem1, DISPATCH_TIME_FOREVER);

    if (!shaData.length || shaErr || (shaStatus != 0 && shaStatus != 200)) {
        if (outError) {
            NSString *msg = (shaStatus != 0 && shaStatus != 200)
                ? [NSString stringWithFormat:@"Could not download mpi_installer .sha256 (HTTP %ld)", (long)shaStatus]
                : @"Could not download mpi_installer .sha256";
            *outError = shaErr ?: [NSError errorWithDomain:kFNVMpiErrorDomain code:2
                                                  userInfo:@{NSLocalizedDescriptionKey: msg}];
        }
        return nil;
    }
    NSString *shaLine = [[NSString alloc] initWithData:shaData encoding:NSUTF8StringEncoding] ?: @"";
    NSString *expectedSha = [[shaLine stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]
                             componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceCharacterSet].firstObject.lowercaseString;
    if (expectedSha.length != 64) {
        if (outError) {
            *outError = [NSError errorWithDomain:kFNVMpiErrorDomain code:3
                                        userInfo:@{NSLocalizedDescriptionKey: @"Malformed mpi_installer .sha256 file"}];
        }
        return nil;
    }

    if (progress) progress(@"Downloading mpi_installer (arm64)…", 0.25);
    __block NSData *binData = nil;
    __block NSError *binErr = nil;
    __block NSInteger binStatus = 0;
    dispatch_semaphore_t sem2 = dispatch_semaphore_create(0);
    [[NSURLSession.sharedSession dataTaskWithURL:binURL completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        if ([r isKindOfClass:NSHTTPURLResponse.class]) binStatus = ((NSHTTPURLResponse *)r).statusCode;
        binData = d;
        binErr = e;
        dispatch_semaphore_signal(sem2);
    }] resume];
    dispatch_semaphore_wait(sem2, DISPATCH_TIME_FOREVER);

    if (!binData.length || binErr || (binStatus != 0 && binStatus != 200)) {
        if (outError) {
            NSString *msg = (binStatus != 0 && binStatus != 200)
                ? [NSString stringWithFormat:@"Could not download mpi_installer binary (HTTP %ld)", (long)binStatus]
                : @"Could not download mpi_installer binary";
            *outError = binErr ?: [NSError errorWithDomain:kFNVMpiErrorDomain code:4
                                                  userInfo:@{NSLocalizedDescriptionKey: msg}];
        }
        return nil;
    }

    if (progress) progress(@"Verifying SHA-256…", 0.85);
    NSString *actualSha = FNVMpiSha256Hex(binData);
    if (![actualSha isEqualToString:expectedSha]) {
        if (outError) {
            NSString *msg = [NSString stringWithFormat:@"SHA-256 mismatch for mpi_installer (expected %@, got %@)",
                             expectedSha, actualSha];
            *outError = [NSError errorWithDomain:kFNVMpiErrorDomain code:5 userInfo:@{NSLocalizedDescriptionKey: msg}];
        }
        return nil;
    }

    NSString *dest = [self cachedInstallerPath];
    [NSFileManager.defaultManager createDirectoryAtPath:dest.stringByDeletingLastPathComponent
                            withIntermediateDirectories:YES
                                             attributes:nil
                                                  error:NULL];
    NSError *writeErr = nil;
    if (![binData writeToFile:dest options:NSDataWritingAtomic error:&writeErr]) {
        if (outError) *outError = writeErr;
        return nil;
    }
    chmod(dest.fileSystemRepresentation, 0755);
    if (progress) progress(@"Ready.", 1.0);
    return dest;
}

+ (nullable FNVMpiPackageInfo *)inspectMpiAtPath:(NSString *)mpiPath
                                   installerPath:(NSString *)installerPath
                                           error:(NSError * _Nullable * _Nullable)outError {
    int status = -1;
    NSString *stderrText = nil;
    NSString *stdoutText = FNVMpiRunCaptureStdout(installerPath, @[@"inspect", @"--json", @"--mpi", mpiPath], &status, &stderrText);
    if (status != 0 || !stdoutText.length) {
        if (outError) {
            NSString *msg = stderrText.length ? stderrText : @"mpi_installer inspect failed";
            *outError = [NSError errorWithDomain:kFNVMpiErrorDomain code:10 userInfo:@{NSLocalizedDescriptionKey: msg}];
        }
        return nil;
    }

    NSData *data = [stdoutText dataUsingEncoding:NSUTF8StringEncoding];
    NSError *jsonErr = nil;
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:&jsonErr];
    if (![obj isKindOfClass:NSDictionary.class]) {
        if (outError) {
            *outError = jsonErr ?: [NSError errorWithDomain:kFNVMpiErrorDomain code:11
                                                   userInfo:@{NSLocalizedDescriptionKey: @"Invalid JSON from mpi_installer inspect"}];
        }
        return nil;
    }

    NSDictionary *dict = (NSDictionary *)obj;
    FNVMpiPackageInfo *info = [[FNVMpiPackageInfo alloc] init];
    info.title = [dict[@"title"] isKindOfClass:NSString.class] ? dict[@"title"] : mpiPath.lastPathComponent.stringByDeletingPathExtension;
    info.version = [dict[@"version"] isKindOfClass:NSString.class] ? dict[@"version"] : @"";
    info.author = [dict[@"author"] isKindOfClass:NSString.class] ? dict[@"author"] : @"";
    info.requiredGames = [dict[@"required_games"] isKindOfClass:NSArray.class] ? dict[@"required_games"] : @[];
    info.assetCount = [dict[@"asset_count"] integerValue];
    info.oggReencodeCount = [dict[@"ogg_reencode_count"] integerValue];
    info.isTTW = [info.title localizedCaseInsensitiveContainsString:@"Tale of Two Wastelands"] ||
                 ([info.requiredGames containsObject:@"fo3"] && [info.requiredGames containsObject:@"fnv"]);
    return info;
}

+ (NSDictionary<NSString *, NSString *> *)detectGamesWithInstallerPath:(nullable NSString *)installerPath
                                                        currentGameDir:(nullable NSString *)gameDir
                                                       currentGameRoot:(nullable NSString *)gameRoot {
    NSMutableDictionary<NSString *, NSString *> *out = [NSMutableDictionary dictionary];

    if (gameRoot.length && FNVMpiIsDirectory(gameRoot)) {
        if ([gameDir caseInsensitiveCompare:@"FalloutNV"] == NSOrderedSame) out[@"fnv"] = gameRoot;
        else if ([gameDir caseInsensitiveCompare:@"Fallout3"] == NSOrderedSame) out[@"fo3"] = gameRoot;
        else if ([gameDir caseInsensitiveCompare:@"Oblivion"] == NSOrderedSame) out[@"oblivion"] = gameRoot;
    }

    if (installerPath.length && FNVMpiIsExecutable(installerPath)) {
        int status = -1;
        NSString *stdoutText = FNVMpiRunCaptureStdout(installerPath, @[@"detect", @"--json"], &status, NULL);
        if (status == 0 && stdoutText.length) {
            id obj = [NSJSONSerialization JSONObjectWithData:[stdoutText dataUsingEncoding:NSUTF8StringEncoding] options:0 error:NULL];
            if ([obj isKindOfClass:NSDictionary.class]) {
                NSDictionary *d = (NSDictionary *)obj;
                NSDictionary *map = @{@"fallout3": @"fo3", @"falloutnv": @"fnv", @"oblivion": @"oblivion"};
                for (NSString *k in map) {
                    NSString *shortKey = map[k];
                    if (out[shortKey].length) continue;
                    id entry = d[k];
                    if ([entry isKindOfClass:NSDictionary.class]) {
                        NSString *p = entry[@"path"];
                        if ([p isKindOfClass:NSString.class] && FNVMpiIsDirectory(p)) out[shortKey] = p;
                    }
                }
            }
        }
    }

    // Native macOS .app fallback
    NSArray<NSString *> *appDirs = @[
        [NSHomeDirectory() stringByAppendingPathComponent:@"Applications"],
        @"/Applications",
    ];
    NSDictionary<NSString *, NSString *> *bundles = @{
        @"fo3": @"Fallout 3.app",
        @"fnv": @"Fallout New Vegas.app",
        @"oblivion": @"Oblivion.app",
    };
    for (NSString *key in bundles) {
        if (out[key].length) continue;
        for (NSString *dir in appDirs) {
            NSString *gd = [[dir stringByAppendingPathComponent:bundles[key]]
                            stringByAppendingPathComponent:@"Contents/Resources/GameData"];
            if (FNVMpiIsDirectory(gd)) {
                out[key] = gd;
                break;
            }
        }
    }
    return out;
}

+ (NSString *)normalizeGameBundlePath:(NSString *)path {
    if (!path.length) return @"";
    if ([path.pathExtension caseInsensitiveCompare:@"app"] == NSOrderedSame) {
        NSString *gd = [path stringByAppendingPathComponent:@"Contents/Resources/GameData"];
        if (FNVMpiIsDirectory(gd)) return gd;
    }
    return path;
}

+ (nullable NSDictionary *)parseProgressEventLine:(NSString *)line {
    if (!line.length) return nil;
    NSString *trimmed = [line stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (![trimmed hasPrefix:@"{"]) return nil;
    NSData *data = [trimmed dataUsingEncoding:NSUTF8StringEncoding];
    if (!data) return nil;
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    return [obj isKindOfClass:NSDictionary.class] ? (NSDictionary *)obj : nil;
}

+ (NSArray<NSString *> *)officialTtwLoadOrderWithAvailablePlugins:(NSArray<NSString *> *)available {
    NSArray<NSString *> *canonical = @[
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
    ];
    NSSet<NSString *> *excluded = [NSSet setWithArray:@[
        @"falloutnv_lang.esp",
    ]];
    NSMutableDictionary<NSString *, NSString *> *byLower = [NSMutableDictionary dictionary];
    NSMutableArray<NSString *> *order = [NSMutableArray array];
    for (NSString *name in available) {
        if (!name.length) continue;
        NSString *low = name.lowercaseString;
        if ([excluded containsObject:low]) continue;
        if (!byLower[low]) {
            byLower[low] = name;
            [order addObject:low];
        }
    }

    NSMutableArray<NSString *> *result = [NSMutableArray array];
    NSMutableSet<NSString *> *emitted = [NSMutableSet set];
    for (NSString *c in canonical) {
        NSString *low = c.lowercaseString;
        NSString *actual = byLower[low];
        if (actual) {
            [result addObject:actual];
            [emitted addObject:low];
        }
    }
    for (NSString *low in order) {
        if (![emitted containsObject:low]) {
            [result addObject:byLower[low]];
            [emitted addObject:low];
        }
    }
    return result;
}

+ (NSString *)ttwFalloutCustomIniContents {
    return @"[General]\n"
           @"SCharGenQuest=001FFFF8\n"
           @"sIntroMovie=\n"
           @"bLoadFaceGenHeadEGTFiles=1\n"
           @"bPreemptivelyUnloadCells=1\n"
           @"\n"
           @"[BackgroundLoad]\n"
           @"bBackgroundCellLoads=1\n"
           @"bBackgroundLoadLipFiles=1\n"
           @"bLoadBackgroundFaceGen=1\n"
           @"bSelectivePurgeUnusedOnFastTravel=1\n"
           @"bUseMultiThreadedFaceGen=1\n"
           @"bUseMultiThreadedTrees=1\n"
           @"\n"
           @"[Archive]\n"
           @"bInvalidateOlderFiles=1\n"
           @"bUseArchives=1\n";
}

+ (NSArray<NSString *> *)pluginsInDirectory:(NSString *)dir {
    if (!FNVMpiIsDirectory(dir)) return @[];
    NSArray<NSString *> *entries = [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:NULL];
    NSMutableArray<NSString *> *plugins = [NSMutableArray array];
    for (NSString *entry in entries) {
        if ([entry hasPrefix:@"."]) continue;
        NSString *ext = entry.pathExtension.lowercaseString;
        if ([ext isEqualToString:@"esm"] || [ext isEqualToString:@"esp"]) {
            [plugins addObject:entry];
        }
    }
    [plugins sortUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
    return plugins;
}

+ (nullable FNVMpiInstallResult *)runWizardForMpiPath:(NSString *)mpiPath
                                       destinationDir:(NSString *)destinationDir
                                          archiveName:(NSString *)archiveName
                                       currentGameDir:(NSString *)gameDir
                                      currentGameRoot:(NSString *)gameRoot
                                         parentWindow:(nullable NSWindow *)parentWindow {
    (void)archiveName;
    (void)parentWindow;

    NSError *err = nil;
    NSString *installer = [self ensureInstallerBinaryWithProgress:nil error:&err];
    if (!installer) {
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = @"mpi_installer unavailable";
        alert.informativeText = err.localizedDescription
            ?: @"Could not locate or download the mpi_installer helper binary.";
        alert.alertStyle = NSAlertStyleCritical;
        [alert addButtonWithTitle:@"OK"];
        [alert runModal];
        return nil;
    }

    FNVMpiPackageInfo *info = [self inspectMpiAtPath:mpiPath installerPath:installer error:&err];
    if (!info) {
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = @"Could not inspect MPI package";
        alert.informativeText = err.localizedDescription ?: @"The .mpi package manifest could not be read.";
        alert.alertStyle = NSAlertStyleCritical;
        [alert addButtonWithTitle:@"OK"];
        [alert runModal];
        return nil;
    }

    NSDictionary<NSString *, NSString *> *detected = [self detectGamesWithInstallerPath:installer
                                                                         currentGameDir:gameDir
                                                                        currentGameRoot:gameRoot];
    FNVMpiWizardController *ctrl = [[FNVMpiWizardController alloc] initWithMpiPath:mpiPath
                                                                    destinationDir:destinationDir
                                                                     installerPath:installer
                                                                       packageInfo:info
                                                                     detectedGames:detected];
    [ctrl.window makeKeyAndOrderFront:nil];
    NSModalResponse resp = [NSApp runModalForWindow:ctrl.window];
    [ctrl.window orderOut:nil];
    return (resp == NSModalResponseOK) ? ctrl.installResult : nil;
}

@end
