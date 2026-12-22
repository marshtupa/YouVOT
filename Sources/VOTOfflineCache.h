#import <Foundation/Foundation.h>

// Local disk cache of finished Yandex translation MP3s, stored in Application Support
// (excluded from iCloud backup so iOS does not purge them before a flight).
@interface VOTOfflineCache : NSObject

+ (instancetype)shared;

// Returns a cached file URL if present on disk. When allowFallback is YES, falls back
// between lively and regular voices for the same videoID and responseLang.
- (NSURL *)cachedFileURLForVideoID:(NSString *)videoID
                      responseLang:(NSString *)responseLang
                       livelyVoice:(BOOL)livelyVoice
                allowVoiceFallback:(BOOL)allowFallback
                     matchedLively:(BOOL *)matchedLively;

- (BOOL)hasCachedTranslationForVideoID:(NSString *)videoID
                          responseLang:(NSString *)responseLang;

// Downloads remoteURL atomically into the cache. Deduplicates concurrent downloads
// for the same key and always invokes completion on the main queue.
- (void)cacheAudioFromURL:(NSURL *)remoteURL
                  videoID:(NSString *)videoID
             responseLang:(NSString *)responseLang
              livelyVoice:(BOOL)livelyVoice
               completion:(void (^)(NSURL *localURL, NSError *error))completion;

- (unsigned long long)totalCacheSize;
- (NSUInteger)cachedItemCount;
- (BOOL)hasActiveDownloads;
- (void)clearCache;

@end

// Helpers for reading video metadata attached by YTKACE Downloads (no compile-time dependency).
FOUNDATION_EXPORT NSString *VOTYTKACEVideoIDForFileURL(NSURL *fileURL);
FOUNDATION_EXPORT NSArray<NSURL *> *VOTYTKACEDownloadedMediaURLs(void);
