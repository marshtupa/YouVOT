#import "VOTYouTubeAudio.h"
#import "VOTYandexClient.h"
#import "VOTLanguage.h"

// Primary client: VISIONOS + visitorData (matches YTKACE DirectDownloader, avoids VPN bot checks).
static NSString *const kVOTVisionOSUserAgent = @"Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15";
static NSString *const kVOTVisionOSVisitorKey = @"YouVOTVisionOSVisitorData";

// Fallback client: ANDROID_VR (returns plain stream URLs without a PO token).
static NSString *const kVOTInnerTubeClientName = @"ANDROID_VR";
static NSString *const kVOTInnerTubeClientId = @"28";
static NSString *const kVOTInnerTubeClientVersion = @"1.65.10";
static NSString *const kVOTInnerTubeUserAgent = @"com.google.android.apps.youtube.vr.oculus/1.65.10 (Linux; U; Android 12L; eureka-user Build/SQ3A.220605.009.A1) gzip";

@implementation VOTYouTubeAudioFormat
@end

@implementation VOTYouTubeAudio {
    NSURLSession *_session;
    NSString *_lastUserAgent;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        NSURLSessionConfiguration *configuration = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        configuration.timeoutIntervalForRequest = 30;
        _session = [NSURLSession sessionWithConfiguration:configuration];
        _lastUserAgent = kVOTVisionOSUserAgent;
    }
    return self;
}

- (NSDictionary *)visionOSContextWithVisitor:(NSString *)visitor {
    NSMutableDictionary *client = [@{
        @"clientName": @"VISIONOS",
        @"clientVersion": @"1.02",
        @"osName": @"visionOS",
        @"osVersion": @"26.5.23O471",
        @"deviceMake": @"Apple",
        @"deviceModel": @"RealityDevice17,1",
        @"userAgent": kVOTVisionOSUserAgent,
        @"hl": @"en",
        @"gl": @"US",
    } mutableCopy];
    if (visitor.length) client[@"visitorData"] = visitor;
    return @{@"client": client};
}

- (NSString *)fetchVisionOSVisitorForceRefresh:(BOOL)refresh {
    if (!refresh) {
        NSString *cached = [[NSUserDefaults standardUserDefaults] stringForKey:kVOTVisionOSVisitorKey];
        if (cached.length) return cached;
    }
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://youtubei.googleapis.com/youtubei/v1/guide?prettyPrint=false&fields=responseContext.visitorData"]];
    request.HTTPMethod = @"POST";
    request.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{@"context": [self visionOSContextWithVisitor:nil]} options:0 error:nil];
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [request setValue:kVOTVisionOSUserAgent forHTTPHeaderField:@"User-Agent"];
    NSHTTPURLResponse *response = nil;
    NSData *data = VOTPerformRequest(_session, request, &response, nil);
    if (!data || response.statusCode != 200) return nil;
    NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    id visitor = [json isKindOfClass:[NSDictionary class]] ? json[@"responseContext"][@"visitorData"] : nil;
    if ([visitor isKindOfClass:[NSString class]] && [(NSString *)visitor length]) {
        [[NSUserDefaults standardUserDefaults] setObject:visitor forKey:kVOTVisionOSVisitorKey];
        return visitor;
    }
    return nil;
}

- (NSDictionary *)visionOSPlayerResponseForVideoID:(NSString *)videoID error:(NSError **)error {
    NSError *lastError = nil;
    for (NSInteger attempt = 0; attempt < 2; attempt++) {
        NSString *visitor = [self fetchVisionOSVisitorForceRefresh:(attempt > 0)];
        NSDictionary *payload = @{
            @"context": [self visionOSContextWithVisitor:visitor],
            @"videoId": videoID,
            @"contentCheckOk": @YES,
            @"racyCheckOk": @YES,
        };
        NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://youtubei.googleapis.com/youtubei/v1/player?prettyPrint=false"]];
        request.HTTPMethod = @"POST";
        request.HTTPBody = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
        [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
        [request setValue:kVOTVisionOSUserAgent forHTTPHeaderField:@"User-Agent"];
        if (visitor.length) [request setValue:visitor forHTTPHeaderField:@"X-Goog-Visitor-Id"];

        NSHTTPURLResponse *response = nil;
        NSError *requestError = nil;
        NSData *data = VOTPerformRequest(_session, request, &response, &requestError);
        if (!data || response.statusCode != 200) {
            lastError = requestError ?: VOTMakeError(response.statusCode, @"YouTube player request failed");
            continue;
        }
        NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (![json isKindOfClass:[NSDictionary class]]) {
            lastError = VOTMakeError(-1, @"YouTube player response is not JSON");
            continue;
        }
        NSString *playability = json[@"playabilityStatus"][@"status"];
        if ([playability isEqual:@"OK"] && [json[@"streamingData"][@"adaptiveFormats"] count] > 0) {
            _lastUserAgent = kVOTVisionOSUserAgent;
            return json;
        }
        NSString *reason = json[@"playabilityStatus"][@"reason"] ?: playability;
        lastError = VOTMakeError(-1, [NSString stringWithFormat:@"YouTube: %@", reason ?: @"video is not playable"]);
    }
    if (error) *error = lastError;
    return nil;
}

- (NSDictionary *)androidVRPlayerResponseForVideoID:(NSString *)videoID error:(NSError **)error {
    NSDictionary *payload = @{
        @"context": @{
            @"client": @{
                @"clientName": kVOTInnerTubeClientName,
                @"clientVersion": kVOTInnerTubeClientVersion,
                @"deviceMake": @"Oculus",
                @"deviceModel": @"Quest 3",
                @"androidSdkVersion": @32,
                @"osName": @"Android",
                @"osVersion": @"12L",
                @"hl": @"en",
            },
        },
        @"videoId": videoID,
        @"contentCheckOk": @YES,
        @"racyCheckOk": @YES,
    };
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://www.youtube.com/youtubei/v1/player?prettyPrint=false"]];
    request.HTTPMethod = @"POST";
    request.HTTPBody = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [request setValue:kVOTInnerTubeUserAgent forHTTPHeaderField:@"User-Agent"];
    [request setValue:kVOTInnerTubeClientId forHTTPHeaderField:@"X-YouTube-Client-Name"];
    [request setValue:kVOTInnerTubeClientVersion forHTTPHeaderField:@"X-YouTube-Client-Version"];

    NSHTTPURLResponse *response = nil;
    NSError *requestError = nil;
    NSData *data = VOTPerformRequest(_session, request, &response, &requestError);
    if (!data || response.statusCode != 200) {
        if (error) *error = requestError ?: VOTMakeError(response.statusCode, @"YouTube player request failed");
        return nil;
    }
    NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![json isKindOfClass:[NSDictionary class]]) {
        if (error) *error = VOTMakeError(-1, @"YouTube player response is not JSON");
        return nil;
    }
    NSString *playability = json[@"playabilityStatus"][@"status"];
    if (![playability isEqual:@"OK"]) {
        NSString *reason = json[@"playabilityStatus"][@"reason"] ?: playability;
        if (error) *error = VOTMakeError(-1, [NSString stringWithFormat:@"YouTube: %@", reason ?: @"video is not playable"]);
        return nil;
    }
    _lastUserAgent = kVOTInnerTubeUserAgent;
    return json;
}

- (NSDictionary *)playerResponseForVideoID:(NSString *)videoID error:(NSError **)error {
    NSError *visionError = nil;
    NSDictionary *json = [self visionOSPlayerResponseForVideoID:videoID error:&visionError];
    if (json) return json;
    NSError *vrError = nil;
    json = [self androidVRPlayerResponseForVideoID:videoID error:&vrError];
    if (json) return json;
    if (error) *error = visionError ?: vrError;
    return nil;
}

- (VOTYouTubeAudioFormat *)audioFormatForVideoID:(NSString *)videoID error:(NSError **)error {
    NSDictionary *json = [self playerResponseForVideoID:videoID error:error];
    return json ? [self audioFormatFromPlayerResponse:json error:error] : nil;
}

- (VOTYouTubeAudioFormat *)mp4AudioFormatForVideoID:(NSString *)videoID error:(NSError **)error {
    NSDictionary *json = [self playerResponseForVideoID:videoID error:error];
    return json ? [self mp4AudioFormatFromPlayerResponse:json error:error] : nil;
}

- (VOTYouTubeAudioFormat *)selectAudioFormatFromPlayerResponse:(NSDictionary *)json mp4Only:(BOOL)mp4Only preferHighest:(BOOL)preferHighest error:(NSError **)error {
    NSString *requiredPrefix = mp4Only ? @"audio/mp4" : @"audio/";
    NSMutableArray<NSDictionary *> *candidates = [NSMutableArray array];
    for (NSDictionary *format in json[@"streamingData"][@"adaptiveFormats"]) {
        if (![format isKindOfClass:[NSDictionary class]]) continue;
        if (![format[@"mimeType"] hasPrefix:requiredPrefix] || ![format[@"url"] length]) continue;
        // Skip dynamic range compressed variants, like the extension's isDrcAudioFormat()
        if ([format[@"isDrc"] boolValue] || [format[@"xtags"] containsString:@"drc=1"] || [format[@"url"] containsString:@"drc%3D1"] || [format[@"url"] containsString:@"drc=1"]) continue;
        [candidates addObject:format];
    }
    // Multi-language videos: Yandex must get the original speech, never a dub
    NSArray *original = [candidates filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSDictionary *format, NSDictionary *bindings) {
        return VOTInnerTubeAudioTrackKind(format) == VOTAudioTrackKindOriginal;
    }]];
    NSArray *notDubbed = [candidates filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSDictionary *format, NSDictionary *bindings) {
        return VOTInnerTubeAudioTrackKind(format) != VOTAudioTrackKindDubbed;
    }]];
    NSArray *defaults = [notDubbed filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSDictionary *format, NSDictionary *bindings) {
        return [format[@"audioTrack"][@"audioIsDefault"] boolValue];
    }]];
    if (original.count) candidates = [original mutableCopy];
    else if (defaults.count) candidates = [defaults mutableCopy];
    else if (notDubbed.count) candidates = [notDubbed mutableCopy];
    NSDictionary *best = nil;
    long long bestLength = preferHighest ? 0 : LLONG_MAX;
    for (NSDictionary *format in candidates) {
        long long length = [format[@"contentLength"] longLongValue];
        if (length <= 0) continue;
        if (preferHighest ? (length > bestLength) : (length < bestLength)) {
            best = format;
            bestLength = length;
        }
    }
    if (!best) {
        if (error) *error = VOTMakeError(-1, @"No downloadable audio stream");
        return nil;
    }
    VOTYouTubeAudioFormat *result = [VOTYouTubeAudioFormat new];
    result.url = best[@"url"];
    result.mimeType = best[@"mimeType"];
    result.userAgent = _lastUserAgent ?: kVOTVisionOSUserAgent;
    result.itag = [best[@"itag"] integerValue];
    result.contentLength = bestLength;
    return result;
}

- (VOTYouTubeAudioFormat *)audioFormatFromPlayerResponse:(NSDictionary *)json error:(NSError **)error {
    return [self selectAudioFormatFromPlayerResponse:json mp4Only:NO preferHighest:NO error:error];
}

- (VOTYouTubeAudioFormat *)mp4AudioFormatFromPlayerResponse:(NSDictionary *)json error:(NSError **)error {
    return [self selectAudioFormatFromPlayerResponse:json mp4Only:YES preferHighest:YES error:error];
}

- (NSData *)downloadFormat:(VOTYouTubeAudioFormat *)format offset:(long long)offset length:(long long)length error:(NSError **)error {
    // googlevideo throttles plain GETs; ranged requests through the query parameter are served at full speed
    NSString *url = [NSString stringWithFormat:@"%@&range=%lld-%lld", format.url, offset, offset + length - 1];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
    [request setValue:format.userAgent ?: kVOTVisionOSUserAgent forHTTPHeaderField:@"User-Agent"];
    request.timeoutInterval = 60;
    NSHTTPURLResponse *response = nil;
    NSError *requestError = nil;
    NSData *data = VOTPerformRequest(_session, request, &response, &requestError);
    if (!data || response.statusCode >= 300 || (long long)data.length != length) {
        if (error) *error = requestError ?: VOTMakeError(response.statusCode, @"Audio download failed");
        return nil;
    }
    return data;
}

@end
