#import "VOTOfflinePrefetcher.h"
#import "VOTBackgroundKeepAlive.h"
#import "VOTOfflineCache.h"
#import "VOTTranslator.h"
#import "VOTLanguage.h"
#import "VOTSettings.h"
#import "VOTLog.h"
#import <AVFoundation/AVFoundation.h>

@interface VOTPrefetchItem : NSObject
@property (nonatomic, copy) NSString *videoID;
@property (nonatomic, strong) NSURL *fileURL;
@property (nonatomic, copy) NSString *title;
@property (nonatomic, assign) double duration;
@property (nonatomic, assign) BOOL forced;
@end

@implementation VOTPrefetchItem
@end

@interface VOTOfflinePrefetcher () <VOTTranslatorDelegate>
@property (nonatomic, strong) NSMutableSet<NSString *> *seenVideoIDs;
@property (nonatomic, strong) NSMutableArray<VOTPrefetchItem *> *queue;
@property (nonatomic, strong) VOTPrefetchItem *currentItem;
@property (nonatomic, strong) VOTTranslator *translator;
@property (nonatomic, assign) BOOL initializedSnapshot;
@property (nonatomic, assign) BOOL observing;
@end

@implementation VOTOfflinePrefetcher

+ (instancetype)shared {
    static VOTOfflinePrefetcher *prefetcher;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        prefetcher = [VOTOfflinePrefetcher new];
    });
    return prefetcher;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _seenVideoIDs = [NSMutableSet set];
        _queue = [NSMutableArray array];
    }
    return self;
}

- (void)startObserving {
    if (self.observing) return;
    self.observing = YES;
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(libraryDidChange:)
                                                 name:@"YTKACEDownloadLibraryChanged"
                                               object:nil];
    // Snapshot already downloaded files once so we do not flood Yandex on launch
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSArray<NSURL *> *files = VOTYTKACEDownloadedMediaURLs();
        NSMutableSet<NSString *> *existing = [NSMutableSet set];
        for (NSURL *file in files) {
            NSString *videoID = VOTYTKACEVideoIDForFileURL(file);
            if (videoID.length) [existing addObject:videoID];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            [self.seenVideoIDs unionSet:existing];
            self.initializedSnapshot = YES;
        });
    });
}

- (void)libraryDidChange:(NSNotification *)notification {
    [self scanForNewDownloads];
}

- (void)scanForNewDownloads {
    if (!VOTOfflineCacheEnabled() || !VOTPrefetchOfflineEnabled()) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSArray<NSURL *> *files = VOTYTKACEDownloadedMediaURLs();
        NSMutableArray<VOTPrefetchItem *> *discovered = [NSMutableArray array];
        for (NSURL *file in files) {
            NSString *videoID = VOTYTKACEVideoIDForFileURL(file);
            if (!videoID.length) continue;
            VOTPrefetchItem *item = [VOTPrefetchItem new];
            item.videoID = videoID;
            item.fileURL = file;
            [discovered addObject:item];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!self.initializedSnapshot) {
                for (VOTPrefetchItem *item in discovered) [self.seenVideoIDs addObject:item.videoID];
                self.initializedSnapshot = YES;
                return;
            }
            NSString *responseLang = VOTResponseLang();
            for (VOTPrefetchItem *item in discovered) {
                if ([self.seenVideoIDs containsObject:item.videoID]) continue;
                [self.seenVideoIDs addObject:item.videoID];
                if ([[VOTOfflineCache shared] hasCachedTranslationForVideoID:item.videoID responseLang:responseLang]) continue;
                [self.queue addObject:item];
            }
            [self startNextIfNeeded];
        });
    });
}

- (void)prefetchVideoID:(NSString *)videoID title:(NSString *)title duration:(double)duration forced:(BOOL)forced {
    if (!videoID.length) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        [self.seenVideoIDs addObject:videoID];
        if ([[VOTOfflineCache shared] hasCachedTranslationForVideoID:videoID responseLang:VOTResponseLang()]) {
            if (forced && self.onPrefetched) self.onPrefetched(videoID);
            return;
        }
        if ([self.currentItem.videoID isEqualToString:videoID]) return;
        for (VOTPrefetchItem *existing in self.queue) {
            if ([existing.videoID isEqualToString:videoID]) return;
        }
        VOTPrefetchItem *item = [VOTPrefetchItem new];
        item.videoID = videoID;
        item.title = title;
        item.duration = duration;
        item.forced = forced;
        if (forced) [self.queue insertObject:item atIndex:0];
        else [self.queue addObject:item];
        [self startNextIfNeeded];
    });
}

- (BOOL)isBusy {
    return self.currentItem != nil || self.queue.count > 0;
}

- (void)startNextIfNeeded {
    if (self.currentItem || !self.queue.count) return;
    VOTPrefetchItem *next = self.queue.firstObject;
    if (!next.forced && (!VOTOfflineCacheEnabled() || !VOTPrefetchOfflineEnabled())) {
        [self.queue removeAllObjects];
        [[NSNotificationCenter defaultCenter] postNotificationName:VOTOfflineActivityDidChangeNotification object:nil];
        return;
    }
    VOTPrefetchItem *item = next;
    [self.queue removeObjectAtIndex:0];
    self.currentItem = item;
    [[NSNotificationCenter defaultCenter] postNotificationName:VOTOfflineActivityDidChangeNotification object:nil];

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        double duration = item.duration;
        if ((!isfinite(duration) || duration <= 0) && item.fileURL) {
            AVURLAsset *asset = [AVURLAsset URLAssetWithURL:item.fileURL options:nil];
            duration = CMTimeGetSeconds(asset.duration);
        }
        if (!isfinite(duration) || duration <= 0) duration = 341.0;
        NSString *title = item.title.length ? item.title : item.fileURL.lastPathComponent.stringByDeletingPathExtension;
        VOTVideoLanguage *videoLang = [VOTVideoLanguage new];
        videoLang.title = title;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.currentItem != item) return;
            VOTLog(@"prefetching offline translation for %@ (%.0fs, forced=%d)", item.videoID, duration, item.forced);
            NSMutableSet *skip = [NSMutableSet setWithObject:VOTResponseLang()];
            if (!item.forced) [skip addObjectsFromArray:VOTDontTranslateLanguages()];
            VOTTranslator *translator = [[VOTTranslator alloc] initWithVideoID:item.videoID
                                                                      duration:duration
                                                                   requestLang:VOTRequestLang()
                                                                  responseLang:VOTResponseLang()
                                                                 videoLanguage:videoLang
                                                                 skipLanguages:skip
                                                                     automatic:!item.forced
                                                                   livelyVoice:VOTLivelyVoice()
                                                                    oauthToken:VOTAccountToken()
                                                                   uploadAudio:VOTUploadAudio()];
            translator.delegate = self;
            self.translator = translator;
            [translator start];
        });
    });
}

- (void)finishCurrent {
    [self.translator cancel];
    self.translator = nil;
    self.currentItem = nil;
    [[NSNotificationCenter defaultCenter] postNotificationName:VOTOfflineActivityDidChangeNotification object:nil];
    [self startNextIfNeeded];
}

#pragma mark VOTTranslatorDelegate

- (void)translator:(VOTTranslator *)translator didDetectLanguage:(NSString *)language {}

- (void)translator:(VOTTranslator *)translator didSkipVideoInLanguage:(NSString *)language {
    if (translator != self.translator) return;
    VOTLog(@"prefetch skipped %@ (language=%@)", translator.videoID, language ?: @"unknown");
    [self finishCurrent];
}

- (void)translator:(VOTTranslator *)translator didReceiveAudioURL:(NSURL *)url complete:(BOOL)complete livelyVoice:(BOOL)livelyVoice {
    if (translator != self.translator || !complete) return;
    NSString *videoID = translator.videoID;
    [[VOTOfflineCache shared] cacheAudioFromURL:url
                                        videoID:videoID
                                   responseLang:VOTResponseLang()
                                    livelyVoice:livelyVoice
                                     completion:^(NSURL *localURL, NSError *error) {
        if (localURL && self.onPrefetched) self.onPrefetched(videoID);
        [self finishCurrent];
    }];
}

- (void)translator:(VOTTranslator *)translator didFallBackToStandardVoice:(VOTVoiceFallback)reason {}
- (void)translator:(VOTTranslator *)translator isWaitingWithRemainingTime:(NSInteger)seconds {}
- (void)translatorIsUploadingAudio:(VOTTranslator *)translator {}

- (void)translator:(VOTTranslator *)translator didFailWithError:(NSError *)error {
    if (translator != self.translator) return;
    VOTLog(@"prefetch failed for %@: %@", translator.videoID, error.localizedDescription);
    [self finishCurrent];
}

@end
