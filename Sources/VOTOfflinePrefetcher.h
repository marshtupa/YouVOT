#import <Foundation/Foundation.h>

// Watches YTKACE offline downloads and automatically fetches & caches Yandex
// translations for newly downloaded foreign-language videos.
@interface VOTOfflinePrefetcher : NSObject

+ (instancetype)shared;
@property (nonatomic, copy) void (^onPrefetched)(NSString *videoID);

- (void)startObserving;
- (void)scanForNewDownloads;

@end
