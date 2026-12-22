#import <Foundation/Foundation.h>

typedef NS_ENUM(NSInteger, VOTExportMode) {
    VOTExportModeTranslationOnly,
    VOTExportModeMixedAudio,
};

// Exports either the standalone Yandex MP3 or a mixed M4A (original audio ducked to
// originalVolume + translation at translationVolume) for sharing to Files / AirDrop.
@interface VOTAudioExporter : NSObject

+ (void)exportTranslationForVideoID:(NSString *)videoID
                              title:(NSString *)title
                       responseLang:(NSString *)responseLang
                     remoteAudioURL:(NSURL *)remoteAudioURL
                      localAudioURL:(NSURL *)localAudioURL
                    offlineMediaURL:(NSURL *)offlineMediaURL
                               mode:(VOTExportMode)mode
                     originalVolume:(float)originalVolume
                  translationVolume:(float)translationVolume
                         completion:(void (^)(NSURL *exportedFileURL, NSError *error))completion;

@end
