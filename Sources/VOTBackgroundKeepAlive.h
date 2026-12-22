#import <Foundation/Foundation.h>

FOUNDATION_EXPORT NSNotificationName const VOTOfflineActivityDidChangeNotification;

// Keeps the YouTube app process alive in the background while YTKACE video
// downloads, YouVOT translation caching/prefetching, or Files exports are running.
@interface VOTBackgroundKeepAlive : NSObject

+ (instancetype)shared;

// Returns YES if YouTube (online or offline player) is actively playing media,
// so keep-alive avoids altering AVAudioSession category/options.
@property (nonatomic, copy) BOOL (^isMediaPlayingProvider)(void);

- (void)startObserving;
- (void)beginActivity;
- (void)endActivity;

@end
