#import "VOTBackgroundKeepAlive.h"
#import "VOTOfflineCache.h"
#import "VOTOfflinePrefetcher.h"
#import "VOTSettings.h"
#import "VOTLog.h"
#import <AVFoundation/AVFoundation.h>
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>

NSNotificationName const VOTOfflineActivityDidChangeNotification = @"YouVOTOfflineActivityDidChange";

static const NSTimeInterval kVOTKeepAliveGracePeriod = 6.0;

static NSData *VOTSilentWAVData(void) {
    static NSData *data;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        const uint32_t sampleRate = 8000;
        const uint16_t channels = 1;
        const uint16_t bitsPerSample = 16;
        const uint32_t numSamples = sampleRate; // 1 second of silence
        const uint32_t dataSize = numSamples * channels * (bitsPerSample / 8);
        const uint32_t chunkSize = 36 + dataSize;
        const uint32_t subchunk1Size = 16;
        const uint16_t audioFormat = 1; // PCM
        const uint32_t byteRate = sampleRate * channels * (bitsPerSample / 8);
        const uint16_t blockAlign = channels * (bitsPerSample / 8);

        NSMutableData *wav = [NSMutableData dataWithCapacity:44 + dataSize];
        [wav appendBytes:"RIFF" length:4];
        [wav appendBytes:&chunkSize length:4];
        [wav appendBytes:"WAVE" length:4];
        [wav appendBytes:"fmt " length:4];
        [wav appendBytes:&subchunk1Size length:4];
        [wav appendBytes:&audioFormat length:2];
        [wav appendBytes:&channels length:2];
        [wav appendBytes:&sampleRate length:4];
        [wav appendBytes:&byteRate length:4];
        [wav appendBytes:&blockAlign length:2];
        [wav appendBytes:&bitsPerSample length:2];
        [wav appendBytes:"data" length:4];
        [wav appendBytes:&dataSize length:4];
        [wav increaseLengthBy:dataSize];
        data = [wav copy];
    });
    return data;
}

static NSUInteger VOTActiveYTKACEDownloadCount(void) {
    Class cls = objc_getClass("YTKACEDownloadProgressView");
    if (!cls) return 0;
    SEL sharedSel = NSSelectorFromString(@"sharedView");
    SEL snapSel = NSSelectorFromString(@"jobSnapshot");
    if (![cls respondsToSelector:sharedSel]) return 0;
    id view = ((id (*)(id, SEL))objc_msgSend)(cls, sharedSel);
    if (!view || ![view respondsToSelector:snapSel]) return 0;
    id snapshot = ((id (*)(id, SEL))objc_msgSend)(view, snapSel);
    if (![snapshot isKindOfClass:[NSArray class]]) return 0;

    NSUInteger active = 0;
    for (id entry in (NSArray *)snapshot) {
        if (![entry isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *job = (NSDictionary *)entry;
        if ([job[@"failed"] boolValue] || [job[@"paused"] boolValue]) continue;
        NSString *stage = [job[@"stage"] isKindOfClass:[NSString class]] ? job[@"stage"] : @"";
        double progress = [job[@"progress"] doubleValue];
        if ([stage caseInsensitiveCompare:@"Cancelled"] == NSOrderedSame ||
            [stage caseInsensitiveCompare:@"Failed"] == NSOrderedSame) {
            continue;
        }
        if (progress >= 0.999 && [stage caseInsensitiveCompare:@"Complete"] == NSOrderedSame) {
            continue;
        }
        active++;
    }
    return active;
}

@implementation VOTBackgroundKeepAlive {
    BOOL _observing;
    BOOL _appInBackground;
    BOOL _modifiedAudioSession;
    NSInteger _externalActivities;
    NSUInteger _stopGeneration;
    CFTimeInterval _startedAt;
    UIBackgroundTaskIdentifier _bgTask;
    AVAudioPlayer *_silentPlayer;
}

+ (instancetype)shared {
    static VOTBackgroundKeepAlive *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [VOTBackgroundKeepAlive new];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _bgTask = UIBackgroundTaskInvalid;
    }
    return self;
}

- (void)startObserving {
    if (_observing) return;
    _observing = YES;

    dispatch_async(dispatch_get_main_queue(), ^{
        self->_appInBackground = ([UIApplication sharedApplication].applicationState != UIApplicationStateActive);
        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        [nc addObserver:self selector:@selector(appWillResignActive:) name:UIApplicationWillResignActiveNotification object:nil];
        [nc addObserver:self selector:@selector(appDidEnterBackground:) name:UIApplicationDidEnterBackgroundNotification object:nil];
        [nc addObserver:self selector:@selector(appDidBecomeActive:) name:UIApplicationDidBecomeActiveNotification object:nil];
        [nc addObserver:self selector:@selector(activityDidChange:) name:@"YTKACEDownloadJobsDidChangeNotification" object:nil];
        [nc addObserver:self selector:@selector(activityDidChange:) name:@"YTKACEDownloadLibraryChanged" object:nil];
        [nc addObserver:self selector:@selector(activityDidChange:) name:VOTOfflineActivityDidChangeNotification object:nil];
        [nc addObserver:self selector:@selector(settingsDidChange:) name:VOTSettingsDidChangeNotification object:nil];
        [nc addObserver:self selector:@selector(audioSessionInterrupted:) name:AVAudioSessionInterruptionNotification object:nil];
        [nc addObserver:self selector:@selector(mediaServicesReset:) name:AVAudioSessionMediaServicesWereResetNotification object:nil];
        [self evaluateState];
    });
}

- (void)beginActivity {
    dispatch_async(dispatch_get_main_queue(), ^{
        self->_externalActivities++;
        [self evaluateState];
    });
}

- (void)endActivity {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_externalActivities > 0) self->_externalActivities--;
        [self evaluateState];
    });
}

- (void)appWillResignActive:(NSNotification *)notification {
    _appInBackground = YES;
    [self evaluateState];
}

- (void)appDidEnterBackground:(NSNotification *)notification {
    _appInBackground = YES;
    [self evaluateState];
}

- (void)appDidBecomeActive:(NSNotification *)notification {
    _appInBackground = NO;
    [self stopKeepAliveNowWithReason:@"foreground"];
}

- (void)activityDidChange:(NSNotification *)notification {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self evaluateState];
    });
}

- (void)settingsDidChange:(NSNotification *)notification {
    NSString *key = notification.userInfo[VOTChangedKey];
    if (!key || [key isEqualToString:VOTBackgroundDownloadsKey]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self evaluateState];
        });
    }
}

- (void)audioSessionInterrupted:(NSNotification *)notification {
    NSUInteger type = [notification.userInfo[AVAudioSessionInterruptionTypeKey] unsignedIntegerValue];
    if (type == AVAudioSessionInterruptionTypeEnded) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self evaluateState];
        });
    }
}

- (void)mediaServicesReset:(NSNotification *)notification {
    dispatch_async(dispatch_get_main_queue(), ^{
        self->_silentPlayer = nil;
        self->_modifiedAudioSession = NO;
        [self evaluateState];
    });
}

- (void)queryActivityWithYTKACE:(NSUInteger *)ytkaceCount
                       prefetch:(BOOL *)prefetchBusy
                          cache:(BOOL *)cacheBusy
                         export:(NSInteger *)exportCount {
    if (ytkaceCount) *ytkaceCount = VOTActiveYTKACEDownloadCount();
    if (prefetchBusy) *prefetchBusy = [[VOTOfflinePrefetcher shared] isBusy];
    if (cacheBusy) *cacheBusy = [[VOTOfflineCache shared] hasActiveDownloads];
    if (exportCount) *exportCount = _externalActivities;
}

- (BOOL)hasActiveWork {
    NSUInteger ytkace = 0;
    BOOL prefetch = NO;
    BOOL cache = NO;
    NSInteger exp = 0;
    [self queryActivityWithYTKACE:&ytkace prefetch:&prefetch cache:&cache export:&exp];
    return ytkace > 0 || prefetch || cache || exp > 0;
}

- (void)ensureSilentPlayer {
    if (_silentPlayer) return;
    NSError *error = nil;
    AVAudioPlayer *player = [[AVAudioPlayer alloc] initWithData:VOTSilentWAVData() error:&error];
    if (!player) {
        VOTLog(@"background keep-alive player init failed: %@", error.localizedDescription);
        return;
    }
    player.numberOfLoops = -1;
    player.volume = 0.01f;
    [player prepareToPlay];
    _silentPlayer = player;
}

- (void)beginBackgroundTaskIfNeeded {
    if (_bgTask != UIBackgroundTaskInvalid) return;
    __weak VOTBackgroundKeepAlive *weakSelf = self;
    _bgTask = [[UIApplication sharedApplication] beginBackgroundTaskWithName:@"YouVOTBackgroundDownloads" expirationHandler:^{
        dispatch_async(dispatch_get_main_queue(), ^{
            VOTBackgroundKeepAlive *strongSelf = weakSelf;
            if (!strongSelf) return;
            [strongSelf endBackgroundTaskIfNeeded];
        });
    }];
}

- (void)endBackgroundTaskIfNeeded {
    if (_bgTask == UIBackgroundTaskInvalid) return;
    UIBackgroundTaskIdentifier task = _bgTask;
    _bgTask = UIBackgroundTaskInvalid;
    [[UIApplication sharedApplication] endBackgroundTask:task];
}

- (void)evaluateState {
    if (!VOTBackgroundDownloadsEnabled()) {
        [self stopKeepAliveNowWithReason:@"disabled"];
        return;
    }
    if (!_appInBackground) {
        [self stopKeepAliveNowWithReason:@"foreground"];
        return;
    }

    NSUInteger ytkace = 0;
    BOOL prefetch = NO;
    BOOL cache = NO;
    NSInteger exp = 0;
    [self queryActivityWithYTKACE:&ytkace prefetch:&prefetch cache:&cache export:&exp];
    BOOL active = (ytkace > 0 || prefetch || cache || exp > 0);

    if (active) {
        _stopGeneration++;
        [self beginBackgroundTaskIfNeeded];
        [self startKeepAliveWithYTKACE:ytkace prefetch:prefetch cache:cache export:exp];
    } else if (_silentPlayer.isPlaying || _bgTask != UIBackgroundTaskInvalid) {
        NSUInteger gen = ++_stopGeneration;
        __weak VOTBackgroundKeepAlive *weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kVOTKeepAliveGracePeriod * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            VOTBackgroundKeepAlive *strongSelf = weakSelf;
            if (!strongSelf || strongSelf->_stopGeneration != gen) return;
            if (![strongSelf hasActiveWork]) {
                [strongSelf stopKeepAliveNowWithReason:@"idle"];
            }
        });
    }
}

- (void)startKeepAliveWithYTKACE:(NSUInteger)ytkace
                        prefetch:(BOOL)prefetch
                           cache:(BOOL)cache
                          export:(NSInteger)exp {
    [self ensureSilentPlayer];
    if (!_silentPlayer || _silentPlayer.isPlaying) return;

    BOOL mediaPlaying = self.isMediaPlayingProvider ? self.isMediaPlayingProvider() : NO;
    if (!mediaPlaying) {
        AVAudioSession *session = [AVAudioSession sharedInstance];
        BOOL needsCategory = ![session.category isEqualToString:AVAudioSessionCategoryPlayback] ||
                             !(session.categoryOptions & AVAudioSessionCategoryOptionMixWithOthers);
        if (needsCategory) {
            NSError *catError = nil;
            if ([session setCategory:AVAudioSessionCategoryPlayback
                         withOptions:AVAudioSessionCategoryOptionMixWithOthers
                               error:&catError]) {
                _modifiedAudioSession = YES;
            } else if (catError) {
                VOTLog(@"background keep-alive setCategory failed: %@", catError.localizedDescription);
            }
        }
        NSError *actError = nil;
        if (![session setActive:YES error:&actError] && actError) {
            VOTLog(@"background keep-alive setActive failed: %@", actError.localizedDescription);
        }
    }

    if ([_silentPlayer play]) {
        _startedAt = CACurrentMediaTime();
        VOTLog(@"background keep-alive started (ytkace=%lu prefetch=%d cache=%d export=%ld mediaPlaying=%d)",
               (unsigned long)ytkace, prefetch, cache, (long)exp, mediaPlaying);
    } else {
        VOTLog(@"background keep-alive play failed (mediaPlaying=%d)", mediaPlaying);
    }
}

- (void)stopKeepAliveNowWithReason:(NSString *)reason {
    _stopGeneration++;
    BOOL wasPlaying = _silentPlayer.isPlaying;
    if (wasPlaying) {
        [_silentPlayer stop];
        _silentPlayer.currentTime = 0;
        double elapsed = _startedAt > 0 ? (CACurrentMediaTime() - _startedAt) : 0;
        _startedAt = 0;
        VOTLog(@"background keep-alive stopped (%.0fs, reason=%@)", elapsed, reason ?: @"");
    }
    if (_modifiedAudioSession) {
        BOOL mediaPlaying = self.isMediaPlayingProvider ? self.isMediaPlayingProvider() : NO;
        _modifiedAudioSession = NO;
        if (!mediaPlaying && ![reason isEqualToString:@"foreground"]) {
            [[AVAudioSession sharedInstance] setActive:NO
                                           withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation
                                                 error:nil];
        }
    }
    [self endBackgroundTaskIfNeeded];
}

@end
