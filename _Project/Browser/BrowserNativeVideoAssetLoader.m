#import "BrowserNativeVideoAssetLoader.h"

#import <AVFoundation/AVFoundation.h>
#import <objc/message.h>

static NSString * const kBrowserNativeVideoAssetLoaderLogPrefix = @"[NativeVideoAssetLoader]";
static NSString * const kBrowserNativeVideoHTTPProxyScheme = @"browserhttp";
static NSString * const kBrowserNativeVideoHTTPSProxyScheme = @"browserhttps";
static NSString * const kBrowserNativeVideoHLSScheme = @"browserhls";
static NSString * const kBrowserNativeVideoSubtitleGroup = @"browser-subtitles";

@interface BrowserNativeVideoAssetLoader () <AVAssetResourceLoaderDelegate>

@property (nonatomic, copy) NSDictionary<NSString *, NSString *> *requestHeaders;
@property (nonatomic, copy) NSArray<NSHTTPCookie *> *cookies;
@property (nonatomic, strong) NSURLSession *session;
@property (nonatomic, strong) dispatch_queue_t resourceLoaderQueue;
@property (nonatomic, strong) NSMapTable<AVAssetResourceLoadingRequest *, NSURLSessionDataTask *> *taskByLoadingRequest;
@property (nonatomic, strong) NSURL *HLSPlaybackURL;
@property (nonatomic, copy) NSArray<NSDictionary *> *subtitleTracks;
@property (nonatomic, strong) NSURL *firstMediaPlaylistURL;
@property (nonatomic, strong) NSNumber *mediaStartTimestamp;

@end

@implementation BrowserNativeVideoAssetLoader

- (void)log:(NSString *)format, ... NS_FORMAT_FUNCTION(1,2) {
    va_list arguments;
    va_start(arguments, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:arguments];
    va_end(arguments);
    NSLog(@"%@ %@", kBrowserNativeVideoAssetLoaderLogPrefix, message);
}

- (instancetype)initWithRequestHeaders:(NSDictionary<NSString *,NSString *> *)requestHeaders
                               cookies:(NSArray<NSHTTPCookie *> *)cookies {
    self = [super init];
    if (self) {
        _requestHeaders = [requestHeaders copy] ?: @{};
        _cookies = [cookies copy] ?: @[];
        NSURLSessionConfiguration *configuration = [NSURLSessionConfiguration defaultSessionConfiguration];
        configuration.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
        _session = [NSURLSession sessionWithConfiguration:configuration];
        _resourceLoaderQueue = dispatch_queue_create("com.browser.nativevideo.assetloader", DISPATCH_QUEUE_SERIAL);
        _taskByLoadingRequest = [NSMapTable weakToStrongObjectsMapTable];
    }
    return self;
}

- (NSURL *)assetURLForPlaybackURL:(NSURL *)playbackURL {
    NSURLComponents *components = [NSURLComponents componentsWithURL:playbackURL resolvingAgainstBaseURL:NO];
    NSString *scheme = components.scheme.lowercaseString;
    if ([scheme isEqualToString:@"https"]) {
        components.scheme = kBrowserNativeVideoHTTPSProxyScheme;
    } else if ([scheme isEqualToString:@"http"]) {
        components.scheme = kBrowserNativeVideoHTTPProxyScheme;
    }
    return components.URL ?: playbackURL;
}

- (BOOL)attachToAsset:(id)asset {
    if (asset == nil) {
        return NO;
    }

    SEL resourceLoaderSelector = NSSelectorFromString(@"resourceLoader");
    if (![asset respondsToSelector:resourceLoaderSelector]) {
        return NO;
    }

    AVAssetResourceLoader *resourceLoader = ((id (*)(id, SEL))objc_msgSend)(asset, resourceLoaderSelector);
    [resourceLoader setDelegate:self queue:self.resourceLoaderQueue];
    return YES;
}

- (NSURL *)playbackURLFromAssetURL:(NSURL *)assetURL {
    if (assetURL == nil) {
        return nil;
    }

    NSURLComponents *components = [NSURLComponents componentsWithURL:assetURL resolvingAgainstBaseURL:NO];
    NSString *scheme = components.scheme.lowercaseString;
    if ([scheme isEqualToString:kBrowserNativeVideoHTTPSProxyScheme]) {
        components.scheme = @"https";
    } else if ([scheme isEqualToString:kBrowserNativeVideoHTTPProxyScheme]) {
        components.scheme = @"http";
    }
    return components.URL;
}

- (NSString *)cookieHeaderValue {
    return [self cookieHeaderValueForURL:nil];
}

- (BOOL)cookie:(NSHTTPCookie *)cookie matchesURL:(NSURL *)URL {
    if (cookie == nil || URL == nil) {
        return NO;
    }

    NSString *host = URL.host.lowercaseString ?: @"";
    NSString *cookieDomain = cookie.domain.lowercaseString ?: @"";
    if (host.length == 0 || cookieDomain.length == 0) {
        return NO;
    }

    if ([cookieDomain hasPrefix:@"."]) {
        cookieDomain = [cookieDomain substringFromIndex:1];
    }

    BOOL domainMatches = [host isEqualToString:cookieDomain] || [host hasSuffix:[@"." stringByAppendingString:cookieDomain]];
    if (!domainMatches) {
        return NO;
    }

    if (cookie.isSecure && ![URL.scheme.lowercaseString isEqualToString:@"https"]) {
        return NO;
    }

    NSString *cookiePath = cookie.path.length > 0 ? cookie.path : @"/";
    NSString *requestPath = URL.path.length > 0 ? URL.path : @"/";
    return [requestPath hasPrefix:cookiePath];
}

- (NSArray<NSHTTPCookie *> *)cookiesForURL:(NSURL *)URL {
    if (self.cookies.count == 0 || URL == nil) {
        return @[];
    }

    NSMutableArray<NSHTTPCookie *> *matchingCookies = [NSMutableArray array];
    for (NSHTTPCookie *cookie in self.cookies) {
        if ([self cookie:cookie matchesURL:URL]) {
            [matchingCookies addObject:cookie];
        }
    }
    return matchingCookies;
}

- (NSString *)cookieHeaderValueForURL:(NSURL *)URL {
    NSArray<NSHTTPCookie *> *cookies = URL != nil ? [self cookiesForURL:URL] : self.cookies;
    if (cookies.count == 0) {
        return nil;
    }
    NSDictionary<NSString *, NSString *> *cookieHeaders = [NSHTTPCookie requestHeaderFieldsWithCookies:cookies];
    return cookieHeaders[@"Cookie"];
}

- (NSMutableURLRequest *)requestForPlaybackURL:(NSURL *)playbackURL loadingRequest:(AVAssetResourceLoadingRequest *)loadingRequest {
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:playbackURL];
    request.HTTPMethod = @"GET";
    request.timeoutInterval = 30.0;

    NSString *host = playbackURL.host.lowercaseString ?: @"";
    BOOL isGoogleVideoHost = [host containsString:@"googlevideo.com"];
    [self.requestHeaders enumerateKeysAndObjectsUsingBlock:^(NSString *key, NSString *value, __unused BOOL *stop) {
        if (value.length > 0) {
            if (isGoogleVideoHost && [key caseInsensitiveCompare:@"Origin"] == NSOrderedSame) {
                return;
            }
            [request setValue:value forHTTPHeaderField:key];
        }
    }];

    NSString *cookieHeader = [self cookieHeaderValueForURL:playbackURL];
    if (cookieHeader.length > 0) {
        [request setValue:cookieHeader forHTTPHeaderField:@"Cookie"];
    }

    AVAssetResourceLoadingDataRequest *dataRequest = loadingRequest.dataRequest;
    if (dataRequest != nil) {
        long long startOffset = dataRequest.currentOffset != 0 ? dataRequest.currentOffset : dataRequest.requestedOffset;
        if (startOffset < 0) {
            startOffset = 0;
        }

        NSString *rangeHeader = nil;
        if (dataRequest.requestsAllDataToEndOfResource) {
            rangeHeader = [NSString stringWithFormat:@"bytes=%lld-", startOffset];
        } else if (dataRequest.requestedLength > 0) {
            long long endOffset = startOffset + dataRequest.requestedLength - 1;
            rangeHeader = [NSString stringWithFormat:@"bytes=%lld-%lld", startOffset, endOffset];
        }

        if (rangeHeader.length > 0) {
            [request setValue:rangeHeader forHTTPHeaderField:@"Range"];
        }
    }

    return request;
}

- (BOOL)isPlaylistResponse:(NSHTTPURLResponse *)response data:(NSData *)data requestURL:(NSURL *)requestURL {
    NSString *contentType = [response valueForHTTPHeaderField:@"Content-Type"].lowercaseString ?: @"";
    NSString *pathExtension = requestURL.pathExtension.lowercaseString ?: @"";
    if ([contentType containsString:@"mpegurl"] || [contentType containsString:@"m3u"] || [pathExtension isEqualToString:@"m3u8"]) {
        return YES;
    }

    if (data.length >= 7) {
        NSData *prefixData = [data subdataWithRange:NSMakeRange(0, MIN((NSUInteger)128, data.length))];
        NSString *prefixString = [[NSString alloc] initWithData:prefixData encoding:NSUTF8StringEncoding];
        if ([prefixString containsString:@"#EXTM3U"]) {
            return YES;
        }
    }
    return NO;
}

- (NSString *)proxyURLStringForPlaylistEntry:(NSString *)entry baseURL:(NSURL *)baseURL {
    if (entry.length == 0) {
        return entry;
    }

    NSURL *resolvedURL = [NSURL URLWithString:entry relativeToURL:baseURL].absoluteURL;
    if (resolvedURL == nil) {
        return entry;
    }

    NSString *scheme = resolvedURL.scheme.lowercaseString;
    if (!([scheme isEqualToString:@"http"] || [scheme isEqualToString:@"https"])) {
        return entry;
    }

    return [[self assetURLForPlaybackURL:resolvedURL] absoluteString] ?: entry;
}

- (NSString *)rewrittenPlaylistLine:(NSString *)line baseURL:(NSURL *)baseURL {
    NSString *trimmedLine = [line stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    if (trimmedLine.length == 0) {
        return line;
    }

    if (![trimmedLine hasPrefix:@"#"]) {
        return [self proxyURLStringForPlaylistEntry:trimmedLine baseURL:baseURL];
    }

    NSError *error = nil;
    NSRegularExpression *URIExpression = [NSRegularExpression regularExpressionWithPattern:@"URI=\"([^\"]+)\"" options:0 error:&error];
    if (URIExpression == nil || error != nil) {
        return line;
    }

    NSMutableString *rewrittenLine = [line mutableCopy];
    NSArray<NSTextCheckingResult *> *matches = [URIExpression matchesInString:line options:0 range:NSMakeRange(0, line.length)];
    for (NSTextCheckingResult *match in [matches reverseObjectEnumerator]) {
        if (match.numberOfRanges < 2) {
            continue;
        }
        NSRange valueRange = [match rangeAtIndex:1];
        NSString *originalValue = [line substringWithRange:valueRange];
        NSString *replacementValue = [self proxyURLStringForPlaylistEntry:originalValue baseURL:baseURL];
        [rewrittenLine replaceCharactersInRange:valueRange withString:replacementValue];
    }
    return rewrittenLine;
}

- (NSData *)rewrittenPlaylistDataFromData:(NSData *)data responseURL:(NSURL *)responseURL {
    NSString *playlistString = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (playlistString.length == 0) {
        return data;
    }

    NSMutableArray<NSString *> *rewrittenLines = [NSMutableArray array];
    [playlistString enumerateLinesUsingBlock:^(NSString *line, __unused BOOL *stop) {
        [rewrittenLines addObject:[self rewrittenPlaylistLine:line baseURL:responseURL]];
    }];

    NSString *rewrittenString = [rewrittenLines componentsJoinedByString:@"\n"];
    if ([playlistString hasSuffix:@"\n"]) {
        rewrittenString = [rewrittenString stringByAppendingString:@"\n"];
    }
    return [rewrittenString dataUsingEncoding:NSUTF8StringEncoding] ?: data;
}

- (void)fillContentInfoForLoadingRequest:(AVAssetResourceLoadingRequest *)loadingRequest
                                response:(NSHTTPURLResponse *)response
                                    data:(NSData *)data
                              requestURL:(NSURL *)requestURL {
    AVAssetResourceLoadingContentInformationRequest *contentInformationRequest = loadingRequest.contentInformationRequest;
    if (contentInformationRequest == nil) {
        return;
    }

    NSString *contentType = [response valueForHTTPHeaderField:@"Content-Type"] ?: response.MIMEType;
    if ([self isPlaylistResponse:response data:data requestURL:requestURL]) {
        contentType = @"application/vnd.apple.mpegurl";
    }

    if (contentType.length > 0) {
        contentInformationRequest.contentType = contentType;
    }

    long long expectedLength = response.expectedContentLength;
    if (expectedLength > 0) {
        contentInformationRequest.contentLength = expectedLength;
    } else if (data.length > 0) {
        contentInformationRequest.contentLength = (long long)data.length;
    }

    NSString *acceptRanges = [response valueForHTTPHeaderField:@"Accept-Ranges"] ?: @"";
    contentInformationRequest.byteRangeAccessSupported = [acceptRanges.lowercaseString containsString:@"bytes"] || response.statusCode == 206;
}

- (NSData *)responseDataForLoadingRequest:(AVAssetResourceLoadingRequest *)loadingRequest data:(NSData *)data {
    AVAssetResourceLoadingDataRequest *dataRequest = loadingRequest.dataRequest;
    if (dataRequest == nil || data.length == 0) {
        return data ?: [NSData data];
    }

    if (dataRequest.requestedOffset <= 0 && dataRequest.currentOffset <= 0) {
        return data;
    }

    long long startOffset = dataRequest.currentOffset != 0 ? dataRequest.currentOffset : dataRequest.requestedOffset;
    if (startOffset < 0 || startOffset >= (long long)data.length) {
        return [NSData data];
    }

    NSUInteger length = data.length - (NSUInteger)startOffset;
    if (!dataRequest.requestsAllDataToEndOfResource && dataRequest.requestedLength > 0) {
        length = MIN(length, (NSUInteger)dataRequest.requestedLength);
    }
    return [data subdataWithRange:NSMakeRange((NSUInteger)startOffset, length)];
}

#pragma mark - HLS correction

- (NSURL *)assetURLForHLSPlaybackURL:(NSURL *)playbackURL subtitleTracks:(NSArray<NSDictionary *> *)subtitleTracks {
    self.HLSPlaybackURL = playbackURL;
    self.subtitleTracks = subtitleTracks ?: @[];
    return [NSURL URLWithString:[NSString stringWithFormat:@"%@://master/index.m3u8", kBrowserNativeVideoHLSScheme]];
}

- (void)loadURL:(NSURL *)URL range:(NSString *)range completion:(void (^)(NSData *data, NSURL *responseURL, NSError *error))completion {
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:URL];
    request.timeoutInterval = 30.0;
    if (range.length > 0) {
        [request setValue:range forHTTPHeaderField:@"Range"];
    }
    dispatch_queue_t queue = self.resourceLoaderQueue;
    [[self.session dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSInteger status = [response isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)response).statusCode : 0;
        if (error == nil && (status < 200 || status >= 300)) {
            error = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorBadServerResponse userInfo:nil];
        }
        dispatch_async(queue, ^{
            completion(error == nil ? data : nil, response.URL ?: URL, error);
        });
    }] resume];
}

- (NSString *)valueOfAttribute:(NSString *)name inTag:(NSString *)tag {
    NSString *pattern = [NSString stringWithFormat:@"[:,]\\s*%@=(\"[^\"]*\"|[^,]*)", name];
    NSRegularExpression *expression = [NSRegularExpression regularExpressionWithPattern:pattern options:0 error:nil];
    NSTextCheckingResult *match = [expression firstMatchInString:tag options:0 range:NSMakeRange(0, tag.length)];
    if (match == nil) {
        return nil;
    }
    return [[tag substringWithRange:[match rangeAtIndex:1]] stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"\" "]];
}

// value includes its quotes when the attribute is a quoted string.
- (NSString *)tag:(NSString *)tag bySettingAttribute:(NSString *)name value:(NSString *)value {
    NSString *pattern = [NSString stringWithFormat:@"([:,]\\s*%@=)(\"[^\"]*\"|[^,]*)", name];
    NSRegularExpression *expression = [NSRegularExpression regularExpressionWithPattern:pattern options:0 error:nil];
    NSTextCheckingResult *match = [expression firstMatchInString:tag options:0 range:NSMakeRange(0, tag.length)];
    if (match == nil) {
        return [tag stringByAppendingFormat:@",%@=%@", name, value];
    }
    return [tag stringByReplacingCharactersInRange:[match rangeAtIndex:2] withString:value];
}

- (NSString *)audioTrackNameForTag:(NSString *)tag name:(NSString *)name shared:(BOOL)shared usedNames:(NSSet<NSString *> *)usedNames {
    if (name.length > 0 && !shared && ![usedNames containsObject:name]) {
        return name;
    }
    NSString *baseName = name.length > 0 && [name caseInsensitiveCompare:@"audio"] != NSOrderedSame ? name : @"Audio";
    NSInteger channels = [self valueOfAttribute:@"CHANNELS" inTag:tag].integerValue;
    NSDictionary<NSNumber *, NSString *> *layouts = @{ @1: @"Mono", @2: @"Stereo", @6: @"5.1", @8: @"7.1" };
    NSString *candidate = layouts[@(channels)] != nil ? [NSString stringWithFormat:@"%@ (%@)", baseName, layouts[@(channels)]] : baseName;
    for (NSUInteger number = 2; [usedNames containsObject:candidate]; number++) {
        candidate = [NSString stringWithFormat:@"%@ %lu", baseName, (unsigned long)number];
    }
    return candidate;
}

- (NSString *)subtitleTagForTrack:(NSDictionary *)track index:(NSUInteger)index usedNames:(NSMutableSet<NSString *> *)usedNames {
    NSCharacterSet *unsafeCharacters = [NSCharacterSet characterSetWithCharactersInString:@"\"\r\n"];
    NSString *language = [track[@"language"] isKindOfClass:[NSString class]] ? track[@"language"] : @"";
    NSString *label = [track[@"label"] isKindOfClass:[NSString class]] ? track[@"label"] : @"";
    language = [[language componentsSeparatedByCharactersInSet:unsafeCharacters] componentsJoinedByString:@""];
    label = [[label componentsSeparatedByCharactersInSet:unsafeCharacters] componentsJoinedByString:@" "];
    if (label.length == 0 || [label caseInsensitiveCompare:language] == NSOrderedSame) {
        label = [[NSLocale currentLocale] displayNameForKey:NSLocaleIdentifier value:language] ?: label;
    }
    NSString *baseName = label.length > 0 ? label : @"Subtitles";
    NSString *name = baseName;
    for (NSUInteger number = 2; [usedNames containsObject:name]; number++) {
        name = [NSString stringWithFormat:@"%@ %lu", baseName, (unsigned long)number];
    }
    [usedNames addObject:name];

    BOOL active = [track[@"active"] respondsToSelector:@selector(boolValue)] && [track[@"active"] boolValue];
    NSString *languageAttribute = language.length > 0 ? [NSString stringWithFormat:@",LANGUAGE=\"%@\"", language] : @"";
    return [NSString stringWithFormat:@"#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID=\"%@\",NAME=\"%@\"%@,DEFAULT=%@,AUTOSELECT=YES,FORCED=NO,URI=\"%@://subtitles/%lu.m3u8\"",
            kBrowserNativeVideoSubtitleGroup, name, languageAttribute, active ? @"YES" : @"NO", kBrowserNativeVideoHLSScheme, (unsigned long)index];
}

- (NSString *)correctedMasterPlaylistFromString:(NSString *)playlist baseURL:(NSURL *)baseURL {
    NSMutableArray<NSString *> *subtitleTags = [NSMutableArray array];
    if (![playlist containsString:@"TYPE=SUBTITLES"]) {
        NSMutableSet<NSString *> *usedNames = [NSMutableSet set];
        [self.subtitleTracks enumerateObjectsUsingBlock:^(NSDictionary *track, NSUInteger index, __unused BOOL *stop) {
            [subtitleTags addObject:[self subtitleTagForTrack:track index:index usedNames:usedNames]];
        }];
    }

    if (![playlist containsString:@"#EXT-X-STREAM-INF"]) {
        // A single-quality stream: wrap it, so that it can carry subtitles.
        self.firstMediaPlaylistURL = baseURL;
        NSString *subtitleAttribute = subtitleTags.count > 0 ? [NSString stringWithFormat:@",SUBTITLES=\"%@\"", kBrowserNativeVideoSubtitleGroup] : @"";
        return [NSString stringWithFormat:@"#EXTM3U\n%@\n#EXT-X-STREAM-INF:BANDWIDTH=5000000%@\n%@\n",
                [subtitleTags componentsJoinedByString:@"\n"], subtitleAttribute, baseURL.absoluteString];
    }

    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    NSMutableSet<NSString *> *groupsWithDefault = [NSMutableSet set];
    NSCountedSet<NSString *> *audioNameCounts = [NSCountedSet set];
    [playlist enumerateLinesUsingBlock:^(NSString *line, __unused BOOL *stop) {
        [lines addObject:line];
        if ([line hasPrefix:@"#EXT-X-MEDIA:"] && [[self valueOfAttribute:@"TYPE" inTag:line] isEqualToString:@"AUDIO"]) {
            [audioNameCounts addObject:[NSString stringWithFormat:@"%@|%@", [self valueOfAttribute:@"GROUP-ID" inTag:line], [self valueOfAttribute:@"NAME" inTag:line]]];
        }
        if ([line hasPrefix:@"#EXT-X-MEDIA:"] && [[self valueOfAttribute:@"DEFAULT" inTag:line] isEqualToString:@"YES"]) {
            [groupsWithDefault addObject:[NSString stringWithFormat:@"%@|%@", [self valueOfAttribute:@"TYPE" inTag:line], [self valueOfAttribute:@"GROUP-ID" inTag:line]]];
        }
    }];

    NSMutableDictionary<NSString *, NSMutableSet<NSString *> *> *namesByGroup = [NSMutableDictionary dictionary];
    NSMutableArray<NSString *> *correctedLines = [NSMutableArray array];
    BOOL addedSubtitles = NO;
    for (NSString *originalLine in lines) {
        NSString *line = originalLine;
        if ([line hasPrefix:@"#"]) {
            NSString *URI = [self valueOfAttribute:@"URI" inTag:line];
            NSURL *resolvedURL = URI.length > 0 ? [NSURL URLWithString:URI relativeToURL:baseURL].absoluteURL : nil;
            if (resolvedURL != nil) {
                line = [self tag:line bySettingAttribute:@"URI" value:[NSString stringWithFormat:@"\"%@\"", resolvedURL.absoluteString]];
            }
        } else if (line.length > 0) {
            NSString *entry = [line stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
            NSURL *resolvedURL = [NSURL URLWithString:entry relativeToURL:baseURL].absoluteURL;
            if (resolvedURL != nil) {
                line = resolvedURL.absoluteString;
                self.firstMediaPlaylistURL = self.firstMediaPlaylistURL ?: resolvedURL;
            }
        }

        if ([line hasPrefix:@"#EXT-X-MEDIA:"] && [[self valueOfAttribute:@"TYPE" inTag:line] isEqualToString:@"AUDIO"]) {
            // AVPlayer drops tracks that share a name, and plays no audio when no track is the default.
            NSString *group = [@"AUDIO|" stringByAppendingString:[self valueOfAttribute:@"GROUP-ID" inTag:line] ?: @""];
            NSMutableSet<NSString *> *usedNames = namesByGroup[group] ?: [NSMutableSet set];
            namesByGroup[group] = usedNames;
            NSString *name = [self valueOfAttribute:@"NAME" inTag:line];
            BOOL shared = [audioNameCounts countForObject:[NSString stringWithFormat:@"%@|%@", [self valueOfAttribute:@"GROUP-ID" inTag:line], name]] > 1;
            NSString *uniqueName = [self audioTrackNameForTag:line name:name shared:shared usedNames:usedNames];
            [usedNames addObject:uniqueName];
            if (![uniqueName isEqualToString:name]) {
                line = [self tag:line bySettingAttribute:@"NAME" value:[NSString stringWithFormat:@"\"%@\"", uniqueName]];
            }
            if (![groupsWithDefault containsObject:group]) {
                [groupsWithDefault addObject:group];
                line = [self tag:line bySettingAttribute:@"DEFAULT" value:@"YES"];
                line = [self tag:line bySettingAttribute:@"AUTOSELECT" value:@"YES"];
            }
        } else if ([line hasPrefix:@"#EXT-X-STREAM-INF:"] && subtitleTags.count > 0) {
            if (!addedSubtitles) {
                addedSubtitles = YES;
                [correctedLines addObjectsFromArray:subtitleTags];
            }
            line = [self tag:line bySettingAttribute:@"SUBTITLES" value:[NSString stringWithFormat:@"\"%@\"", kBrowserNativeVideoSubtitleGroup]];
        }
        [correctedLines addObject:line];
    }
    return [[correctedLines componentsJoinedByString:@"\n"] stringByAppendingString:@"\n"];
}

// First timestamp (90 kHz) in an MPEG-TS segment, or 0 for other formats.
- (unsigned long long)firstTimestampInTransportStream:(NSData *)data {
    const uint8_t *bytes = data.bytes;
    for (NSUInteger offset = 0; offset + 188 <= data.length; offset += 188) {
        const uint8_t *packet = bytes + offset;
        if (packet[0] != 0x47) {
            return 0;
        }
        NSUInteger payload = 4 + ((packet[3] & 0x20) != 0 ? 1 + (NSUInteger)packet[4] : 0);
        BOOL startsUnit = (packet[1] & 0x40) != 0;
        if (!startsUnit || payload + 14 > 188 || packet[payload] != 0 || packet[payload + 1] != 0 || packet[payload + 2] != 1 || (packet[payload + 7] & 0x80) == 0) {
            continue;
        }
        const uint8_t *stamp = packet + payload + 9;
        return ((unsigned long long)((stamp[0] >> 1) & 7) << 30) | ((unsigned long long)stamp[1] << 22) |
            ((unsigned long long)(stamp[2] >> 1) << 15) | ((unsigned long long)stamp[3] << 7) | (unsigned long long)(stamp[4] >> 1);
    }
    return 0;
}

- (void)loadMediaStartTimestampWithCompletion:(void (^)(unsigned long long timestamp))completion {
    if (self.mediaStartTimestamp != nil || self.firstMediaPlaylistURL == nil) {
        completion(self.mediaStartTimestamp.unsignedLongLongValue);
        return;
    }
    [self loadURL:self.firstMediaPlaylistURL range:nil completion:^(NSData *data, NSURL *responseURL, __unused NSError *error) {
        NSString *playlist = data != nil ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
        __block NSURL *segmentURL = nil;
        [playlist enumerateLinesUsingBlock:^(NSString *line, BOOL *stop) {
            if (line.length > 0 && ![line hasPrefix:@"#"]) {
                segmentURL = [NSURL URLWithString:line relativeToURL:responseURL].absoluteURL;
                *stop = YES;
            }
        }];
        if (segmentURL == nil) {
            completion(0);
            return;
        }
        [self loadURL:segmentURL range:@"bytes=0-37599" completion:^(NSData *segment, __unused NSURL *segmentResponseURL, __unused NSError *segmentError) {
            if (segment != nil) {
                self.mediaStartTimestamp = @([self firstTimestampInTransportStream:segment]);
            }
            completion(self.mediaStartTimestamp.unsignedLongLongValue);
        }];
    }];
}

- (NSString *)WebVTTFromSubtitleData:(NSData *)data startTimestamp:(unsigned long long)startTimestamp {
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding];
    text = [text stringByReplacingOccurrencesOfString:@"\uFEFF" withString:@""];
    text = [text stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\n"];
    text = [text stringByReplacingOccurrencesOfString:@"\r" withString:@"\n"];
    if ([text hasPrefix:@"WEBVTT"]) {
        NSRange headerEnd = [text rangeOfString:@"\n"];
        text = headerEnd.location != NSNotFound ? [text substringFromIndex:NSMaxRange(headerEnd)] : @"";
    }
    // SRT writes milliseconds after a comma, WebVTT after a period.
    text = [text stringByReplacingOccurrencesOfString:@"(\\d{2}:\\d{2}),(\\d{3})" withString:@"$1.$2" options:NSRegularExpressionSearch range:NSMakeRange(0, text.length)];
    return [NSString stringWithFormat:@"WEBVTT\nX-TIMESTAMP-MAP=MPEGTS:%llu,LOCAL:00:00:00.000\n\n%@", startTimestamp,
            [text stringByTrimmingCharactersInSet:[NSCharacterSet newlineCharacterSet]]];
}

- (void)finishLoadingRequest:(AVAssetResourceLoadingRequest *)loadingRequest text:(NSString *)text contentType:(NSString *)contentType error:(NSError *)error {
    if (loadingRequest.isCancelled || loadingRequest.isFinished) {
        return;
    }
    if (text == nil) {
        [self log:@"HLS resource failed url=%@ error=%@", loadingRequest.request.URL, error];
        [loadingRequest finishLoadingWithError:error ?: [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorCannotParseResponse userInfo:nil]];
        return;
    }
    NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding];
    loadingRequest.contentInformationRequest.contentType = contentType;
    loadingRequest.contentInformationRequest.contentLength = (long long)data.length;
    loadingRequest.contentInformationRequest.byteRangeAccessSupported = NO;
    [loadingRequest.dataRequest respondWithData:[self responseDataForLoadingRequest:loadingRequest data:data]];
    [loadingRequest finishLoading];
}

- (BOOL)handleHLSLoadingRequest:(AVAssetResourceLoadingRequest *)loadingRequest {
    static NSString * const playlistType = @"application/vnd.apple.mpegurl";
    NSURL *URL = loadingRequest.request.URL;
    if ([URL.host isEqualToString:@"master"]) {
        [self loadURL:self.HLSPlaybackURL range:nil completion:^(NSData *data, NSURL *responseURL, NSError *error) {
            NSString *playlist = data != nil ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
            NSString *corrected = [playlist containsString:@"#EXTM3U"] ? [self correctedMasterPlaylistFromString:playlist baseURL:responseURL] : nil;
            [self finishLoadingRequest:loadingRequest text:corrected contentType:playlistType error:error];
        }];
        return YES;
    }

    NSUInteger index = (NSUInteger)URL.lastPathComponent.integerValue;
    NSURL *subtitleURL = index < self.subtitleTracks.count ? [NSURL URLWithString:self.subtitleTracks[index][@"src"]] : nil;
    if (![URL.host isEqualToString:@"subtitles"] || subtitleURL == nil) {
        return NO;
    }
    [self loadMediaStartTimestampWithCompletion:^(unsigned long long timestamp) {
        [self loadURL:subtitleURL range:nil completion:^(NSData *data, __unused NSURL *responseURL, NSError *error) {
            // AVPlayer only takes playlists from a resource loader, so the subtitle text is embedded in one
            // as a single segment. Its length only has to cover the video.
            NSString *playlist = nil;
            if (data != nil) {
                NSData *subtitles = [[self WebVTTFromSubtitleData:data startTimestamp:timestamp] dataUsingEncoding:NSUTF8StringEncoding];
                playlist = [NSString stringWithFormat:@"#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:86400\n#EXT-X-MEDIA-SEQUENCE:0\n#EXT-X-PLAYLIST-TYPE:VOD\n#EXTINF:86400.0,\ndata:text/vtt;base64,%@\n#EXT-X-ENDLIST\n",
                            [subtitles base64EncodedStringWithOptions:0]];
            }
            [self finishLoadingRequest:loadingRequest text:playlist contentType:playlistType error:error];
        }];
    }];
    return YES;
}

- (BOOL)resourceLoader:(AVAssetResourceLoader *)resourceLoader shouldWaitForLoadingOfRequestedResource:(AVAssetResourceLoadingRequest *)loadingRequest {
    __unused AVAssetResourceLoader *unusedResourceLoader = resourceLoader;
    NSURL *requestURL = loadingRequest.request.URL;
    if ([requestURL.scheme.lowercaseString isEqualToString:kBrowserNativeVideoHLSScheme]) {
        return [self handleHLSLoadingRequest:loadingRequest];
    }
    NSURL *playbackURL = [self playbackURLFromAssetURL:requestURL];
    if (playbackURL == nil) {
        NSError *error = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorBadURL userInfo:nil];
        [loadingRequest finishLoadingWithError:error];
        return NO;
    }

    NSMutableURLRequest *request = [self requestForPlaybackURL:playbackURL loadingRequest:loadingRequest];
    [self log:@"requesting resource url=%@ range=%@", playbackURL.absoluteString ?: @"", [request valueForHTTPHeaderField:@"Range"] ?: @""];

    __weak typeof(self) weakSelf = self;
    NSURLSessionDataTask *task = [self.session dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf == nil) {
            return;
        }

        dispatch_async(strongSelf.resourceLoaderQueue, ^{
            [strongSelf.taskByLoadingRequest removeObjectForKey:loadingRequest];

            if (error != nil) {
                [strongSelf log:@"resource failed url=%@ error=%@", playbackURL.absoluteString ?: @"", error];
                [loadingRequest finishLoadingWithError:error];
                return;
            }

            NSHTTPURLResponse *httpResponse = (NSHTTPURLResponse *)response;
            if (![httpResponse isKindOfClass:[NSHTTPURLResponse class]]) {
                NSError *invalidResponseError = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorBadServerResponse userInfo:nil];
                [loadingRequest finishLoadingWithError:invalidResponseError];
                return;
            }

            if (httpResponse.statusCode < 200 || httpResponse.statusCode >= 300) {
                NSString *bodyPreview = data.length > 0 ? [[NSString alloc] initWithData:[data subdataWithRange:NSMakeRange(0, MIN((NSUInteger)160, data.length))] encoding:NSUTF8StringEncoding] : @"";
                [strongSelf log:@"resource HTTP status=%ld url=%@ preview=%@",
                 (long)httpResponse.statusCode,
                 playbackURL.absoluteString ?: @"",
                 bodyPreview ?: @""];
                NSError *statusError = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorBadServerResponse userInfo:@{
                    NSLocalizedDescriptionKey: [NSString stringWithFormat:@"HTTP %ld", (long)httpResponse.statusCode]
                }];
                [loadingRequest finishLoadingWithError:statusError];
                return;
            }

            NSData *responseData = data ?: [NSData data];
            if ([strongSelf isPlaylistResponse:httpResponse data:responseData requestURL:playbackURL]) {
                responseData = [strongSelf rewrittenPlaylistDataFromData:responseData responseURL:playbackURL];
            }

            [strongSelf fillContentInfoForLoadingRequest:loadingRequest response:httpResponse data:responseData requestURL:playbackURL];
            NSData *dataForRequest = [strongSelf responseDataForLoadingRequest:loadingRequest data:responseData];
            if (dataForRequest.length > 0) {
                [loadingRequest.dataRequest respondWithData:dataForRequest];
            }
            [loadingRequest finishLoading];
        });
    }];

    [self.taskByLoadingRequest setObject:task forKey:loadingRequest];
    [task resume];
    return YES;
}

- (void)resourceLoader:(AVAssetResourceLoader *)resourceLoader didCancelLoadingRequest:(AVAssetResourceLoadingRequest *)loadingRequest {
    __unused AVAssetResourceLoader *unusedResourceLoader = resourceLoader;
    NSURLSessionDataTask *task = [self.taskByLoadingRequest objectForKey:loadingRequest];
    [task cancel];
    [self.taskByLoadingRequest removeObjectForKey:loadingRequest];
}

@end
