#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface BrowserNativeVideoAssetLoader : NSObject

- (instancetype)initWithRequestHeaders:(nullable NSDictionary<NSString *, NSString *> *)requestHeaders
                               cookies:(nullable NSArray<NSHTTPCookie *> *)cookies NS_DESIGNATED_INITIALIZER;

- (instancetype)init NS_UNAVAILABLE;

- (NSURL *)assetURLForPlaybackURL:(NSURL *)playbackURL;
- (BOOL)attachToAsset:(id)asset;

// Plays an HLS stream through a corrected master playlist: every audio track gets a unique name and
// a default, and the page's subtitle files ({src, label, language, active}) are added to the stream.
- (NSURL *)assetURLForHLSPlaybackURL:(NSURL *)playbackURL
                      subtitleTracks:(nullable NSArray<NSDictionary *> *)subtitleTracks;

@end

NS_ASSUME_NONNULL_END
