//
//  PTMCConfig.m
//  PlayTools
//

#import "PTMCConfig.h"
#import <limits.h>
#import <mach/mach_time.h>
#import <pwd.h>
#import <stdlib.h>
#import <unistd.h>

static mach_timebase_info_data_t g_ptmc_timebase;
static dispatch_once_t g_ptmc_timebase_once;

static void ptmc_init_timebase(void) {
    dispatch_once(&g_ptmc_timebase_once, ^{
        mach_timebase_info(&g_ptmc_timebase);
        if (g_ptmc_timebase.denom == 0) {
            g_ptmc_timebase.numer = 1;
            g_ptmc_timebase.denom = 1;
        }
    });
}

uint64_t PTMCNsToTicks(uint64_t ns) {
    ptmc_init_timebase();
    return (uint64_t)(((__uint128_t)ns * g_ptmc_timebase.denom) / g_ptmc_timebase.numer);
}

uint64_t PTMCTicksToNs(uint64_t ticks) {
    ptmc_init_timebase();
    return (uint64_t)(((__uint128_t)ticks * g_ptmc_timebase.numer) / g_ptmc_timebase.denom);
}

NSString *PTMCRealUserHomeDirectory(void) {
    long bufSize = sysconf(_SC_GETPW_R_SIZE_MAX);
    size_t cap = bufSize > 0 ? (size_t)bufSize : 4096;
    char *buf = (char *)malloc(cap);
    if (buf) {
        struct passwd pwd;
        struct passwd *res = NULL;
        if (getpwuid_r(getuid(), &pwd, buf, cap, &res) == 0 && res && pwd.pw_dir && pwd.pw_dir[0] != '\0') {
            NSString *home = [NSString stringWithUTF8String:pwd.pw_dir];
            free(buf);
            return home;
        }
        free(buf);
    }
    NSString *fallback = NSHomeDirectory();
    NSRange range = [fallback rangeOfString:@"/Library/Containers/io.playcover.PlayCover"];
    if (range.location != NSNotFound) {
        return [fallback substringToIndex:range.location];
    }
    return fallback;
}

NSString *PTMCSharedContainerDirectory(void) {
    return [PTMCRealUserHomeDirectory() stringByAppendingPathComponent:@"Library/Containers/io.playcover.PlayCover"];
}

NSString *PTMCBundleIdentifier(void) {
    NSString *bundleID = NSBundle.mainBundle.bundleIdentifier;
    return bundleID.length > 0 ? bundleID : @"unknown";
}

NSString *PTMCRuntimeConfigPath(void) {
    const char *overridePath = getenv("PTMC_CONFIG_PLIST");
    if (overridePath && *overridePath) {
        return [NSString stringWithUTF8String:overridePath];
    }
    return [[PTMCSharedContainerDirectory() stringByAppendingPathComponent:@"PTMC Config"]
        stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.plist", PTMCBundleIdentifier()]];
}

static NSString *ptmc_default_status_path(void) {
    const char *envPath = getenv("PTMC_STATUS_FILE");
    if (envPath && *envPath) {
        return [[NSString stringWithUTF8String:envPath] stringByExpandingTildeInPath];
    }
    return [[PTMCSharedContainerDirectory() stringByAppendingPathComponent:@"PTMC Status"]
        stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.json", PTMCBundleIdentifier()]];
}

static BOOL ptmc_read_bool(NSDictionary *dict, NSString *key, const char *envKey, BOOL fallback) {
    id val = dict[key];
    if ([val isKindOfClass:[NSNumber class]]) {
        return [val boolValue];
    }
    if ([val isKindOfClass:[NSString class]]) {
        NSString *lower = ((NSString *)val).lowercaseString;
        if ([lower isEqualToString:@"1"] || [lower isEqualToString:@"true"] || [lower isEqualToString:@"yes"]) return YES;
        if ([lower isEqualToString:@"0"] || [lower isEqualToString:@"false"] || [lower isEqualToString:@"no"]) return NO;
    }
    if (envKey) {
        const char *raw = getenv(envKey);
        if (raw && *raw) {
            return strcmp(raw, "0") != 0 && strcasecmp(raw, "false") != 0 && strcasecmp(raw, "no") != 0;
        }
    }
    return fallback;
}

static NSInteger ptmc_read_int(NSDictionary *dict, NSString *key, const char *envKey,
                               NSInteger fallback, NSInteger lo, NSInteger hi) {
    NSInteger out = fallback;
    BOOL found = NO;
    id val = dict[key];
    if ([val isKindOfClass:[NSNumber class]] || [val isKindOfClass:[NSString class]]) {
        out = [val integerValue];
        found = YES;
    } else if (envKey) {
        const char *raw = getenv(envKey);
        if (raw && *raw) {
            char *end = NULL;
            long parsed = strtol(raw, &end, 10);
            if (end != raw) {
                out = (NSInteger)parsed;
                found = YES;
            }
        }
    }
    if (!found) return fallback;
    if (out < lo) return lo;
    if (out > hi) return hi;
    return out;
}

static double ptmc_read_double(NSDictionary *dict, NSString *key, const char *envKey,
                               double fallback, double lo, double hi) {
    double out = fallback;
    BOOL found = NO;
    id val = dict[key];
    if ([val isKindOfClass:[NSNumber class]] || [val isKindOfClass:[NSString class]]) {
        out = [val doubleValue];
        found = YES;
    } else if (envKey) {
        const char *raw = getenv(envKey);
        if (raw && *raw) {
            char *end = NULL;
            double parsed = strtod(raw, &end);
            if (end != raw) {
                out = parsed;
                found = YES;
            }
        }
    }
    if (!found) return fallback;
    if (out < lo) return lo;
    if (out > hi) return hi;
    return out;
}

static NSString *ptmc_read_string(NSDictionary *dict, NSString *key, const char *envKey, NSString *fallback) {
    id val = dict[key];
    if ([val isKindOfClass:[NSString class]] && ((NSString *)val).length > 0) {
        return (NSString *)val;
    }
    if (envKey) {
        const char *raw = getenv(envKey);
        if (raw && *raw) {
            return [NSString stringWithUTF8String:raw];
        }
    }
    return fallback;
}

NSString *PTMCNormalizeCodecName(NSString * _Nullable raw) {
    NSString *lower = raw.lowercaseString ?: @"";
    if ([lower isEqualToString:@"hevc422"] || [lower isEqualToString:@"hevc422long"]) return @"hevc422";
    if ([lower isEqualToString:@"hevc422_alli"] || [lower isEqualToString:@"hevc422alli"]) return @"hevc422_alli";
    if ([lower isEqualToString:@"prores_lt"] || [lower isEqualToString:@"prores422lt"]) return @"prores_lt";
    if ([lower isEqualToString:@"prores_422"] || [lower isEqualToString:@"prores422"]) return @"prores_422";
    if ([lower isEqualToString:@"prores_hq"] || [lower isEqualToString:@"prores422hq"]) return @"prores_hq";
    return @"hevc";
}

BOOL PTMCCodecIsHEVC(NSString *codecName) {
    NSString *norm = PTMCNormalizeCodecName(codecName);
    return [norm isEqualToString:@"hevc"] || [norm isEqualToString:@"hevc422"] || [norm isEqualToString:@"hevc422_alli"];
}

BOOL PTMCCodecIsHEVC422(NSString *codecName) {
    NSString *norm = PTMCNormalizeCodecName(codecName);
    return [norm isEqualToString:@"hevc422"] || [norm isEqualToString:@"hevc422_alli"];
}

BOOL PTMCCodecIsAllIntra(NSString *codecName) {
    return [PTMCNormalizeCodecName(codecName) isEqualToString:@"hevc422_alli"];
}

static NSUInteger ptmc_even_dim(NSUInteger v) {
    if (v < 2) return 2;
    return v & ~1u;
}

void PTMCResolveOutputSize(NSUInteger sourceWidth,
                           NSUInteger sourceHeight,
                           NSString *resolutionMode,
                           NSInteger customWidth,
                           NSInteger customHeight,
                           NSUInteger *outWidth,
                           NSUInteger *outHeight) {
    NSUInteger sw = ptmc_even_dim(sourceWidth);
    NSUInteger sh = ptmc_even_dim(sourceHeight);
    NSString *mode = resolutionMode.lowercaseString ?: @"source";
    NSUInteger maxW = sw;
    NSUInteger maxH = sh;

    if ([mode isEqualToString:@"2160p"]) {
        maxW = 3840; maxH = 2160;
    } else if ([mode isEqualToString:@"1440p"]) {
        maxW = 2560; maxH = 1440;
    } else if ([mode isEqualToString:@"1080p"]) {
        maxW = 1920; maxH = 1080;
    } else if ([mode isEqualToString:@"720p"]) {
        maxW = 1280; maxH = 720;
    } else if ([mode isEqualToString:@"custom"]) {
        maxW = (NSUInteger)MAX(2, MIN(16384, customWidth));
        maxH = (NSUInteger)MAX(2, MIN(16384, customHeight));
    }

    NSUInteger width = sw;
    NSUInteger height = sh;
    if (![mode isEqualToString:@"source"] && sw > 0 && sh > 0) {
        double scaleW = (double)maxW / (double)sw;
        double scaleH = (double)maxH / (double)sh;
        double scale = MIN(1.0, MIN(scaleW, scaleH));
        width = ptmc_even_dim((NSUInteger)llround((double)sw * scale));
        height = ptmc_even_dim((NSUInteger)llround((double)sh * scale));
    }
    if (outWidth) *outWidth = width;
    if (outHeight) *outHeight = height;
}

@implementation PTMCConfig

+ (instancetype)loadCurrentConfig {
    NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:PTMCRuntimeConfigPath()];
    if (![dict isKindOfClass:[NSDictionary class]]) {
        dict = @{};
    }

    PTMCConfig *cfg = [[PTMCConfig alloc] init];
    cfg.enabled = ptmc_read_bool(dict, @"enabled", "PTMC_ENABLE", YES);
    cfg.autostart = ptmc_read_bool(dict, @"autostart", "PTMC_AUTOSTART", NO);
    cfg.codec = PTMCNormalizeCodecName(ptmc_read_string(dict, @"codec", "PTMC_CODEC", @"hevc"));
    cfg.resolutionMode = ptmc_read_string(dict, @"resolutionMode", "PTMC_RESOLUTION_MODE", @"source").lowercaseString;
    cfg.customWidth = ptmc_read_int(dict, @"customWidth", "PTMC_CAPTURE_WIDTH", 1920, 2, 16384);
    cfg.customHeight = ptmc_read_int(dict, @"customHeight", "PTMC_CAPTURE_HEIGHT", 1080, 2, 16384);
    cfg.fps = ptmc_read_int(dict, @"fps", "PTMC_FPS", 60, 1, 240);
    cfg.bitrate = ptmc_read_int(dict, @"bitrate", "PTMC_BITRATE", 120000000, 1000000, 1000000000);
    cfg.bufferCount = ptmc_read_int(dict, @"bufferCount", "PTMC_BUFFERS", 3, 2, 12);

    NSString *audioFmt = ptmc_read_string(dict, @"audioFormat", "PTMC_AUDIO_FORMAT", @"pcm").lowercaseString;
    if ([audioFmt isEqualToString:@"off"]) {
        cfg.audioEnabled = NO;
        cfg.audioFormat = @"off";
    } else {
        cfg.audioEnabled = ptmc_read_bool(dict, @"audioEnabled", "PTMC_AUDIO_ENABLED", YES);
        cfg.audioFormat = [audioFmt isEqualToString:@"aac"] ? @"aac" : @"pcm";
    }
    cfg.audioBitrate = ptmc_read_int(dict, @"audioBitrate", "PTMC_AUDIO_BITRATE", 320000, 64000, 512000);

    NSString *defaultDir = [PTMCRealUserHomeDirectory() stringByAppendingPathComponent:@"Movies/PlayCover Captures"];
    cfg.outputDirectory = [ptmc_read_string(dict, @"outputDirectory", "PTMC_OUTPUT_DIR", defaultDir) stringByExpandingTildeInPath];
    const char *explicitOut = getenv("PTMC_OUTPUT");
    if (explicitOut && *explicitOut) {
        cfg.explicitOutputFile = [[NSString stringWithUTF8String:explicitOut] stringByExpandingTildeInPath];
    }
    cfg.statusFilePath = ptmc_default_status_path();

    cfg.includeMetalHUDInCapture = ptmc_read_bool(dict, @"includeMetalHUDInCapture", "PTMC_CAPTURE_METAL_HUD", NO);
    cfg.disableDisplaySync = ptmc_read_bool(dict, @"disableDisplaySync", "PTMC_DISABLE_DISPLAY_SYNC", NO);
    cfg.forceSDRDisplay = ptmc_read_bool(dict, @"forceSDRDisplay", "PTMC_FORCE_SDR_DISPLAY", YES);
    cfg.spoofMaxFPS = ptmc_read_int(dict, @"spoofMaxFPS", "PTMC_SPOOF_MAX_FPS", 0, 0, 240);

    cfg.hudMode = ptmc_read_string(dict, @"hudMode", "PTMC_HUD_MODE", @"off").lowercaseString;
    cfg.hudElements = ptmc_read_string(dict, @"hudElements", "MTL_HUD_ELEMENTS", @"");
    cfg.hudScale = ptmc_read_double(dict, @"hudScale", "MTL_HUD_SCALE", 0.0, 0.0, 3.0);
    cfg.recordingOverlayMode = ptmc_read_string(dict, @"recordingOverlayMode", "PTMC_RECORDING_HUD", @"compact").lowercaseString;

    cfg.directDisplay = ptmc_read_bool(dict, @"directDisplay", "PTMC_DIRECT_DISPLAY", NO);
    cfg.matchMacDisplay = ptmc_read_bool(dict, @"matchMacDisplay", "PTMC_MATCH_MAC_DISPLAY", NO);
    return cfg;
}

+ (BOOL)updateRuntimeConfigKey:(NSString *)key value:(id)value {
    if (key.length == 0 || !value) return NO;
    NSString *path = PTMCRuntimeConfigPath();
    if (path.length == 0) return NO;

    NSDictionary *existing = [NSDictionary dictionaryWithContentsOfFile:path];
    NSMutableDictionary *mutable = [existing isKindOfClass:[NSDictionary class]]
        ? [existing mutableCopy]
        : [NSMutableDictionary dictionary];
    mutable[key] = value;

    NSString *dir = [path stringByDeletingLastPathComponent];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];
    NSError *err = nil;
    NSData *plistData = [NSPropertyListSerialization dataWithPropertyList:mutable
                                                                  format:NSPropertyListXMLFormat_v1_0
                                                                 options:0
                                                                   error:&err];
    if (!plistData || err) return NO;
    return [plistData writeToFile:path atomically:YES];
}

- (NSString *)nextOutputPath {
    if (self.explicitOutputFile.length > 0) {
        return self.explicitOutputFile;
    }
    NSDateFormatter *fmt = [[NSDateFormatter alloc] init];
    fmt.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    fmt.dateFormat = @"yyyyMMdd-HHmmss-SSS";
    NSString *stamp = [fmt stringFromDate:[NSDate date]];
    return [self.outputDirectory stringByAppendingPathComponent:
            [NSString stringWithFormat:@"PlayTools-Capture-%@.mov", stamp]];
}

@end
