#import "VOTOfflinePrefetcher.h"
#import "VOTOfflineCache.h"
#import "VOTTranslator.h"
#import "VOTLanguage.h"
#import "VOTSettings.h"
#import "VOTLog.h"
#import <AVFoundation/AVFoundation.h>

@interface VOTPrefetchItem : NSObject
@property (nonatomic, copy) NSString *videoID;
@property (nonatomic, strong) NSURL *fileURL;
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

- (void)startNextIfNeeded {
    if (self.currentItem || !self.queue.count) return;
    if (!VOTOfflineCacheEnabled() || !VOTPrefetchOfflineEnabled()) {
        [self.queue removeAllObjects];
        return;
    }
    VOTPrefetchItem *item = self.queue.firstObject;
    [self.queue removeObjectAtIndex:0];
    self.currentItem = item;

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:item.fileURL options:nil];
        double duration = CMTimeGetSeconds(asset.duration);
        if (!isfinite(duration) || duration <= 0) duration = 341.0;
        NSString *title = item.fileURL.lastPathComponent.stringByDeletingPathExtension;
        VOTVideoLanguage *videoLang = [VOTVideoLanguage new];
        videoLang.title = title;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.currentItem != item) return;
            VOTLog(@"prefetching offline translation for %@ (%.0fs)", item.videoID, duration);
            NSMutableSet *skip = [NSMutableSet setWithObject:VOTResponseLang()];
            [skip addObjectsFromArray:VOTDontTranslateLanguages()];
            VOTTranslator *translator = [[VOTTranslator alloc] initWithVideoID:item.videoID
                                                                      duration:duration
                                                                   requestLang:VOTRequestLang()
                                                                  responseLang:VOTResponseLang()
                                                                 videoLanguage:videoLang
                                                                 skipLanguages:skip
                                                                     automatic:YES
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
