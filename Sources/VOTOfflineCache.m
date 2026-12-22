#import "VOTOfflineCache.h"
#import "VOTBackgroundKeepAlive.h"
#import "VOTLog.h"
#import "VOTYandexClient.h"
#import <sys/xattr.h>

static const char *const kYTKACESponsorAttribute = "com.ytkace.sponsorblock";

static NSString *SanitizedComponent(NSString *value) {
    if (!value.length) return @"";
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:@"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-"];
    NSMutableString *result = [NSMutableString stringWithCapacity:value.length];
    for (NSUInteger i = 0; i < value.length; i++) {
        unichar c = [value characterAtIndex:i];
        if ([allowed characterIsMember:c]) [result appendFormat:@"%C", c];
    }
    return result;
}

static NSURL *CacheDirectoryURL(void) {
    static NSURL *directory;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSURL *appSupport = [[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject;
        directory = [[appSupport URLByAppendingPathComponent:@"YouVOT" isDirectory:YES] URLByAppendingPathComponent:@"Cache" isDirectory:YES];
        [[NSFileManager defaultManager] createDirectoryAtURL:directory withIntermediateDirectories:YES attributes:nil error:nil];
        [directory setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:nil];
    });
    return directory;
}

static BOOL ValidCachedFile(NSURL *url) {
    if (!url.isFileURL) return NO;
    NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:url.path error:nil];
    return [attrs fileSize] > 0;
}

@implementation VOTOfflineCache {
    NSURLSession *_session;
    NSMutableDictionary<NSString *, NSMutableArray<void (^)(NSURL *, NSError *)> *> *_inFlight;
    dispatch_queue_t _queue;
}

+ (instancetype)shared {
    static VOTOfflineCache *cache;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        cache = [VOTOfflineCache new];
    });
    return cache;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        NSURLSessionConfiguration *config = [NSURLSessionConfiguration defaultSessionConfiguration];
        config.timeoutIntervalForRequest = 30;
        config.timeoutIntervalForResource = 300;
        _session = [NSURLSession sessionWithConfiguration:config];
        _inFlight = [NSMutableDictionary dictionary];
        _queue = dispatch_queue_create("com.dragoy.youvot.cache", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

- (NSString *)cacheKeyForVideoID:(NSString *)videoID responseLang:(NSString *)responseLang livelyVoice:(BOOL)livelyVoice {
    NSString *safeID = SanitizedComponent(videoID);
    NSString *safeLang = SanitizedComponent(responseLang.length ? responseLang : @"ru");
    if (!safeID.length) return nil;
    return [NSString stringWithFormat:@"%@_%@_%@", safeID, safeLang, livelyVoice ? @"lively" : @"standard"];
}

- (NSURL *)fileURLForKey:(NSString *)key {
    if (!key.length) return nil;
    return [CacheDirectoryURL() URLByAppendingPathComponent:[key stringByAppendingPathExtension:@"mp3"]];
}

- (NSURL *)cachedFileURLForVideoID:(NSString *)videoID
                      responseLang:(NSString *)responseLang
                       livelyVoice:(BOOL)livelyVoice
                allowVoiceFallback:(BOOL)allowFallback
                     matchedLively:(BOOL *)matchedLively {
    NSString *primaryKey = [self cacheKeyForVideoID:videoID responseLang:responseLang livelyVoice:livelyVoice];
    NSURL *primaryURL = [self fileURLForKey:primaryKey];
    if (ValidCachedFile(primaryURL)) {
        if (matchedLively) *matchedLively = livelyVoice;
        return primaryURL;
    }
    if (!allowFallback) return nil;
    NSString *fallbackKey = [self cacheKeyForVideoID:videoID responseLang:responseLang livelyVoice:!livelyVoice];
    NSURL *fallbackURL = [self fileURLForKey:fallbackKey];
    if (ValidCachedFile(fallbackURL)) {
        if (matchedLively) *matchedLively = !livelyVoice;
        return fallbackURL;
    }
    return nil;
}

- (BOOL)hasCachedTranslationForVideoID:(NSString *)videoID responseLang:(NSString *)responseLang {
    return [self cachedFileURLForVideoID:videoID responseLang:responseLang livelyVoice:YES allowVoiceFallback:YES matchedLively:NULL] != nil;
}

- (void)finishKey:(NSString *)key url:(NSURL *)url error:(NSError *)error {
    __block NSArray<void (^)(NSURL *, NSError *)> *callbacks = nil;
    dispatch_sync(_queue, ^{
        callbacks = [self->_inFlight[key] copy];
        [self->_inFlight removeObjectForKey:key];
    });
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:VOTOfflineActivityDidChangeNotification object:nil];
        for (void (^cb)(NSURL *, NSError *) in callbacks) cb(url, error);
    });
}

- (void)cacheAudioFromURL:(NSURL *)remoteURL
                  videoID:(NSString *)videoID
             responseLang:(NSString *)responseLang
              livelyVoice:(BOOL)livelyVoice
               completion:(void (^)(NSURL *localURL, NSError *error))completion {
    NSString *key = [self cacheKeyForVideoID:videoID responseLang:responseLang livelyVoice:livelyVoice];
    NSURL *targetURL = [self fileURLForKey:key];
    if (!remoteURL || !targetURL) {
        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(nil, VOTMakeError(-1, @"Invalid cache parameters"));
            });
        }
        return;
    }

    if (ValidCachedFile(targetURL)) {
        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(targetURL, nil);
            });
        }
        return;
    }

    if (remoteURL.isFileURL) {
        dispatch_async(_queue, ^{
            NSError *copyError = nil;
            NSFileManager *fm = [NSFileManager defaultManager];
            [fm removeItemAtURL:targetURL error:nil];
            BOOL ok = [fm copyItemAtURL:remoteURL toURL:targetURL error:&copyError];
            if (ok) [targetURL setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:nil];
            if (completion) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    completion(ok ? targetURL : nil, ok ? nil : copyError);
                });
            }
        });
        return;
    }

    __block BOOL shouldStart = NO;
    dispatch_sync(_queue, ^{
        NSMutableArray *list = self->_inFlight[key];
        if (!list) {
            list = [NSMutableArray array];
            self->_inFlight[key] = list;
            shouldStart = YES;
        }
        if (completion) [list addObject:[completion copy]];
    });
    if (!shouldStart) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:VOTOfflineActivityDidChangeNotification object:nil];
    });

    NSURLSessionDownloadTask *task = [_session downloadTaskWithURL:remoteURL completionHandler:^(NSURL *location, NSURLResponse *response, NSError *error) {
        NSHTTPURLResponse *http = [response isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)response : nil;
        if (error || !location || (http && (http.statusCode < 200 || http.statusCode >= 300))) {
            NSError *failError = error ?: VOTMakeError(http ? http.statusCode : -1, @"Failed to download translation audio");
            VOTLog(@"cache download failed for %@: %@", key, failError.localizedDescription);
            [self finishKey:key url:nil error:failError];
            return;
        }
        NSFileManager *fm = [NSFileManager defaultManager];
        unsigned long long size = [[fm attributesOfItemAtPath:location.path error:nil] fileSize];
        if (size == 0) {
            [self finishKey:key url:nil error:VOTMakeError(-1, @"Downloaded translation audio is empty")];
            return;
        }
        NSError *moveError = nil;
        NSURL *dir = CacheDirectoryURL();
        [fm createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:nil];
        NSURL *tempURL = [dir URLByAppendingPathComponent:[[NSUUID UUID].UUIDString stringByAppendingPathExtension:@"tmp"]];
        if (![fm moveItemAtURL:location toURL:tempURL error:&moveError]) {
            [self finishKey:key url:nil error:moveError];
            return;
        }
        [fm removeItemAtURL:targetURL error:nil];
        if (![fm moveItemAtURL:tempURL toURL:targetURL error:&moveError]) {
            [fm removeItemAtURL:tempURL error:nil];
            [self finishKey:key url:nil error:moveError];
            return;
        }
        [targetURL setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:nil];
        VOTLog(@"cached %@ (%.2f MB)", key, (double)size / (1024.0 * 1024.0));
        [self finishKey:key url:targetURL error:nil];
    }];
    [task resume];
}

- (unsigned long long)totalCacheSize {
    unsigned long long total = 0;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSURL *> *files = [fm contentsOfDirectoryAtURL:CacheDirectoryURL()
                                includingPropertiesForKeys:@[NSURLFileSizeKey]
                                                   options:NSDirectoryEnumerationSkipsHiddenFiles
                                                     error:nil];
    for (NSURL *file in files) {
        if (![file.pathExtension.lowercaseString isEqualToString:@"mp3"]) continue;
        NSNumber *size = nil;
        [file getResourceValue:&size forKey:NSURLFileSizeKey error:nil];
        total += size.unsignedLongLongValue;
    }
    return total;
}

- (NSUInteger)cachedItemCount {
    NSUInteger count = 0;
    NSArray<NSURL *> *files = [[NSFileManager defaultManager] contentsOfDirectoryAtURL:CacheDirectoryURL()
                                                            includingPropertiesForKeys:nil
                                                                               options:NSDirectoryEnumerationSkipsHiddenFiles
                                                                                 error:nil];
    for (NSURL *file in files) {
        if ([file.pathExtension.lowercaseString isEqualToString:@"mp3"]) count++;
    }
    return count;
}

- (BOOL)hasActiveDownloads {
    __block BOOL active = NO;
    dispatch_sync(_queue, ^{
        active = self->_inFlight.count > 0;
    });
    return active;
}

- (void)clearCache {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSURL *> *files = [fm contentsOfDirectoryAtURL:CacheDirectoryURL()
                                includingPropertiesForKeys:nil
                                                   options:0
                                                     error:nil];
    for (NSURL *file in files) [fm removeItemAtURL:file error:nil];
    VOTLog(@"cleared offline translation cache");
}

@end

NSString *VOTYTKACEVideoIDForFileURL(NSURL *fileURL) {
    if (!fileURL.isFileURL) return nil;
    const char *path = fileURL.fileSystemRepresentation;
    if (!path) return nil;
    ssize_t length = getxattr(path, kYTKACESponsorAttribute, NULL, 0, 0, 0);
    if (length <= 0 || length > 256 * 1024) return nil;
    NSMutableData *data = [NSMutableData dataWithLength:(NSUInteger)length];
    if (getxattr(path, kYTKACESponsorAttribute, data.mutableBytes, (size_t)length, 0, 0) != length) return nil;
    id record = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![record isKindOfClass:[NSDictionary class]]) return nil;
    id videoID = record[@"id"];
    if (![videoID isKindOfClass:[NSString class]] || [(NSString *)videoID length] < 6) return nil;
    return videoID;
}

NSArray<NSURL *> *VOTYTKACEDownloadedMediaURLs(void) {
    NSURL *appSupport = [[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject;
    if (!appSupport) return @[];
    NSURL *downloads = [[appSupport URLByAppendingPathComponent:@"YTKACE" isDirectory:YES] URLByAppendingPathComponent:@"Downloads" isDirectory:YES];
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:downloads.path]) return @[];
    NSSet<NSString *> *extensions = [NSSet setWithArray:@[@"mp4", @"m4a", @"mov", @"m4v"]];
    NSMutableArray<NSURL *> *result = [NSMutableArray array];
    for (NSString *sub in @[@"Video", @"Audio"]) {
        NSURL *dir = [downloads URLByAppendingPathComponent:sub isDirectory:YES];
        NSArray<NSURL *> *files = [fm contentsOfDirectoryAtURL:dir
                                    includingPropertiesForKeys:@[NSURLContentModificationDateKey]
                                                       options:NSDirectoryEnumerationSkipsHiddenFiles
                                                         error:nil];
        for (NSURL *file in files) {
            if ([extensions containsObject:file.pathExtension.lowercaseString]) [result addObject:file];
        }
    }
    return result;
}
