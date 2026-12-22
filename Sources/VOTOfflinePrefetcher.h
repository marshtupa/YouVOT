#import <Foundation/Foundation.h>

// Watches YTKACE offline downloads and automatically fetches & caches Yandex
// translations for newly downloaded foreign-language videos.
@interface VOTOfflinePrefetcher : NSObject

+ (instancetype)shared;
@property (nonatomic, copy) void (^onPrefetched)(NSString *videoID);

- (void)startObserving;
- (void)scanForNewDownloads;
- (BOOL)isBusy;
// Explicitly queue a translation download for offline playback (e.g. from YTKACE Audio Language menu).
- (void)prefetchVideoID:(NSString *)videoID title:(NSString *)title duration:(double)duration forced:(BOOL)forced;

@end
