#import "VOTAudioExporter.h"
#import "VOTBackgroundKeepAlive.h"
#import "VOTOfflineCache.h"
#import "VOTYouTubeAudio.h"
#import "VOTYandexClient.h"
#import "VOTLog.h"
#import <AVFoundation/AVFoundation.h>

static NSString *SafeFileName(NSString *raw, NSString *fallback) {
    NSString *source = raw.length ? raw : (fallback.length ? fallback : @"YouVOT");
    NSCharacterSet *invalid = [NSCharacterSet characterSetWithCharactersInString:@"/\\:?%*|\"<>\n\r\t"];
    NSString *clean = [[source componentsSeparatedByCharactersInSet:invalid] componentsJoinedByString:@" "];
    while ([clean containsString:@"  "]) clean = [clean stringByReplacingOccurrencesOfString:@"  " withString:@" "];
    clean = [clean stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (clean.length > 80) clean = [clean substringToIndex:80];
    return clean.length ? clean : @"YouVOT";
}

static NSURL *ExportDirectoryURL(void) {
    NSURL *dir = [[NSURL fileURLWithPath:NSTemporaryDirectory() isDirectory:YES] URLByAppendingPathComponent:@"YouVOTExport" isDirectory:YES];
    [[NSFileManager defaultManager] createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return dir;
}

static NSURL *DownloadURLToTempFile(NSURL *remoteURL, NSString *extension, NSError **error) {
    NSURLSessionConfiguration *config = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    config.timeoutIntervalForRequest = 30;
    config.timeoutIntervalForResource = 300;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:config];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:remoteURL];
    NSHTTPURLResponse *response = nil;
    NSError *reqError = nil;
    NSData *data = VOTPerformRequest(session, request, &response, &reqError);
    [session invalidateAndCancel];
    if (!data.length || (response && (response.statusCode < 200 || response.statusCode >= 300))) {
        if (error) *error = reqError ?: VOTMakeError(response ? response.statusCode : -1, @"Failed to download translation audio");
        return nil;
    }
    NSURL *temp = [ExportDirectoryURL() URLByAppendingPathComponent:[[NSUUID UUID].UUIDString stringByAppendingPathExtension:extension]];
    if (![data writeToURL:temp options:NSDataWritingAtomic error:error]) return nil;
    return temp;
}

static NSURL *DownloadOriginalMP4Audio(NSString *videoID, NSError **error) {
    VOTYouTubeAudio *youtube = [VOTYouTubeAudio new];
    VOTYouTubeAudioFormat *format = [youtube mp4AudioFormatForVideoID:videoID error:error];
    if (!format) return nil;
    long long total = format.contentLength;
    if (total <= 0 || total > 250ll * 1024 * 1024) {
        if (error) *error = VOTMakeError(-1, @"Original audio stream size is unsupported");
        return nil;
    }
    NSURL *temp = [ExportDirectoryURL() URLByAppendingPathComponent:[[NSUUID UUID].UUIDString stringByAppendingPathExtension:@"m4a"]];
    [[NSFileManager defaultManager] createFileAtPath:temp.path contents:nil attributes:nil];
    NSFileHandle *handle = [NSFileHandle fileHandleForWritingToURL:temp error:error];
    if (!handle) return nil;

    long long chunkSize = VOTMinChunkSize;
    long long offset = 0;
    while (offset < total) {
        long long length = MIN(chunkSize, total - offset);
        NSData *chunk = nil;
        NSError *chunkError = nil;
        for (NSInteger attempt = 0; attempt < 3 && !chunk; attempt++) {
            if (attempt > 0) [NSThread sleepForTimeInterval:1.0 * attempt];
            chunk = [youtube downloadFormat:format offset:offset length:length error:&chunkError];
        }
        if (!chunk) {
            [handle closeFile];
            [[NSFileManager defaultManager] removeItemAtURL:temp error:nil];
            if (error) *error = chunkError ?: VOTMakeError(-1, @"Failed to download original audio");
            return nil;
        }
        [handle writeData:chunk];
        offset += length;
    }
    [handle closeFile];
    return temp;
}

@implementation VOTAudioExporter

+ (void)exportTranslationForVideoID:(NSString *)videoID
                              title:(NSString *)title
                       responseLang:(NSString *)responseLang
                     remoteAudioURL:(NSURL *)remoteAudioURL
                      localAudioURL:(NSURL *)localAudioURL
                    offlineMediaURL:(NSURL *)offlineMediaURL
                               mode:(VOTExportMode)mode
                     originalVolume:(float)originalVolume
                  translationVolume:(float)translationVolume
                         completion:(void (^)(NSURL *exportedFileURL, NSError *error))completion {
    [[VOTBackgroundKeepAlive shared] beginActivity];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        __block BOOL finished = NO;
        void (^finish)(NSURL *, NSError *) = ^(NSURL *url, NSError *err) {
            if (finished) return;
            finished = YES;
            [[VOTBackgroundKeepAlive shared] endActivity];
            if (!completion) return;
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(url, err);
            });
        };

        NSFileManager *fm = [NSFileManager defaultManager];
        NSURL *translationFile = nil;
        BOOL ownsTranslationTemp = NO;
        if (localAudioURL.isFileURL && [fm fileExistsAtPath:localAudioURL.path]) {
            translationFile = localAudioURL;
        } else if (remoteAudioURL) {
            NSError *dlError = nil;
            translationFile = DownloadURLToTempFile(remoteAudioURL, @"mp3", &dlError);
            if (!translationFile) {
                finish(nil, dlError);
                return;
            }
            ownsTranslationTemp = YES;
        } else {
            finish(nil, VOTMakeError(-1, @"Translation audio is not available"));
            return;
        }

        NSString *baseName = SafeFileName(title, videoID);
        NSString *lang = responseLang.length ? responseLang : @"ru";

        if (mode == VOTExportModeTranslationOnly) {
            NSURL *outputURL = [ExportDirectoryURL() URLByAppendingPathComponent:[NSString stringWithFormat:@"%@ (YouVOT %@).mp3", baseName, lang]];
            [fm removeItemAtURL:outputURL error:nil];
            NSError *copyError = nil;
            BOOL ok = [fm copyItemAtURL:translationFile toURL:outputURL error:&copyError];
            if (ownsTranslationTemp) [fm removeItemAtURL:translationFile error:nil];
            finish(ok ? outputURL : nil, ok ? nil : copyError);
            return;
        }

        // Mixed mode: original audio + translated voice-over -> M4A
        NSURL *originalFile = nil;
        BOOL ownsOriginalTemp = NO;
        if (offlineMediaURL.isFileURL && [fm fileExistsAtPath:offlineMediaURL.path]) {
            originalFile = offlineMediaURL;
        } else if (videoID.length) {
            for (NSURL *candidate in VOTYTKACEDownloadedMediaURLs()) {
                if ([VOTYTKACEVideoIDForFileURL(candidate) isEqualToString:videoID]) {
                    originalFile = candidate;
                    break;
                }
            }
        }
        if (!originalFile && videoID.length) {
            NSError *origError = nil;
            originalFile = DownloadOriginalMP4Audio(videoID, &origError);
            if (!originalFile) {
                if (ownsTranslationTemp) [fm removeItemAtURL:translationFile error:nil];
                finish(nil, origError ?: VOTMakeError(-1, @"Could not download original audio"));
                return;
            }
            ownsOriginalTemp = YES;
        } else if (!originalFile) {
            if (ownsTranslationTemp) [fm removeItemAtURL:translationFile error:nil];
            finish(nil, VOTMakeError(-1, @"Original audio source is unavailable"));
            return;
        }

        AVURLAsset *origAsset = [AVURLAsset URLAssetWithURL:originalFile options:nil];
        AVURLAsset *transAsset = [AVURLAsset URLAssetWithURL:translationFile options:nil];
        AVAssetTrack *origTrack = [origAsset tracksWithMediaType:AVMediaTypeAudio].firstObject;
        AVAssetTrack *transTrack = [transAsset tracksWithMediaType:AVMediaTypeAudio].firstObject;
        if (!origTrack || !transTrack) {
            if (ownsTranslationTemp) [fm removeItemAtURL:translationFile error:nil];
            if (ownsOriginalTemp) [fm removeItemAtURL:originalFile error:nil];
            finish(nil, VOTMakeError(-1, @"Audio track could not be opened for mixing"));
            return;
        }

        AVMutableComposition *composition = [AVMutableComposition composition];
        AVMutableCompositionTrack *compOrig = [composition addMutableTrackWithMediaType:AVMediaTypeAudio preferredTrackID:kCMPersistentTrackID_Invalid];
        AVMutableCompositionTrack *compTrans = [composition addMutableTrackWithMediaType:AVMediaTypeAudio preferredTrackID:kCMPersistentTrackID_Invalid];

        NSError *insertError = nil;
        CMTime origDuration = origAsset.duration;
        CMTime transDuration = transAsset.duration;
        if (![compOrig insertTimeRange:CMTimeRangeMake(kCMTimeZero, origDuration) ofTrack:origTrack atTime:kCMTimeZero error:&insertError] ||
            ![compTrans insertTimeRange:CMTimeRangeMake(kCMTimeZero, transDuration) ofTrack:transTrack atTime:kCMTimeZero error:&insertError]) {
            if (ownsTranslationTemp) [fm removeItemAtURL:translationFile error:nil];
            if (ownsOriginalTemp) [fm removeItemAtURL:originalFile error:nil];
            finish(nil, insertError ?: VOTMakeError(-1, @"Failed to build mixed audio composition"));
            return;
        }

        AVMutableAudioMixInputParameters *origParams = [AVMutableAudioMixInputParameters audioMixInputParametersWithTrack:compOrig];
        [origParams setVolume:originalVolume atTime:kCMTimeZero];
        AVMutableAudioMixInputParameters *transParams = [AVMutableAudioMixInputParameters audioMixInputParametersWithTrack:compTrans];
        [transParams setVolume:translationVolume atTime:kCMTimeZero];

        AVMutableAudioMix *audioMix = [AVMutableAudioMix audioMix];
        audioMix.inputParameters = @[origParams, transParams];

        NSURL *outputURL = [ExportDirectoryURL() URLByAppendingPathComponent:[NSString stringWithFormat:@"%@ (YouVOT %@ mix).m4a", baseName, lang]];
        [fm removeItemAtURL:outputURL error:nil];

        AVAssetExportSession *exporter = [[AVAssetExportSession alloc] initWithAsset:composition presetName:AVAssetExportPresetAppleM4A];
        exporter.outputURL = outputURL;
        exporter.outputFileType = AVFileTypeAppleM4A;
        exporter.audioMix = audioMix;

        [exporter exportAsynchronouslyWithCompletionHandler:^{
            if (ownsTranslationTemp) [fm removeItemAtURL:translationFile error:nil];
            if (ownsOriginalTemp) [fm removeItemAtURL:originalFile error:nil];
            if (exporter.status == AVAssetExportSessionStatusCompleted) {
                VOTLog(@"exported mixed audio: %@", outputURL.lastPathComponent);
                finish(outputURL, nil);
            } else {
                [fm removeItemAtURL:outputURL error:nil];
                NSError *expError = exporter.error ?: VOTMakeError(-1, @"Audio export failed");
                VOTLog(@"mixed audio export failed: %@", expError.localizedDescription);
                finish(nil, expError);
            }
        }];
    });
}

@end
