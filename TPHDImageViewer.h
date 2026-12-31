#import <UIKit/UIKit.h>

@class TPMenuItem;

// Posted on the main queue when HD disk cache changes (clear/trim) or network policy improves.
extern NSString *const TPHDCacheDidChangeNotification;
extern NSString *const TPHDNetworkDidBecomeReachableNotification;

// Bridges Tweak.x's existing web-original resolution helpers without duplicating parsing logic.
typedef void (^TPHDOriginalsReadBlock)(NSURL *page,
                                       BOOL avatars,
                                       BOOL (^stopped)(void),
                                       void (^started)(NSURLSessionTask *task),
                                       void (^done)(NSDictionary<NSString *, NSURL *> *originals, NSString *log));

typedef NSArray<NSDictionary *> *(^TPHDItemsWithOriginalsBlock)(NSArray<NSDictionary *> *items,
                                                                NSDictionary<NSString *, NSURL *> *originals,
                                                                BOOL lone,
                                                                NSInteger *matched);

typedef NS_ENUM(NSInteger, TPHDButtonState) {
    TPHDButtonStateIdle = 0,
    TPHDButtonStateLoading = 1,
    TPHDButtonStateReady = 2,
};

@interface TPHDPhotoDescriptor : NSObject
@property (nonatomic, copy) NSString *postCode;
@property (nonatomic, copy) NSString *photoKey;
@property (nonatomic, copy) NSString *altPhotoKey;
@property (nonatomic, strong) NSURL *nativeURL;
@property (nonatomic, strong) NSURL *displayedURL;
@property (nonatomic, strong) UIImage *fallbackImage;
@property (nonatomic) BOOL singlePhotoPost;
@property (nonatomic) NSInteger photoIndex;   // 1-based within post photos, 0 if unknown
@property (nonatomic) NSInteger photoCount;   // total photos in post, 0 if unknown
- (NSString *)cacheKey;
@end

@interface TPHDImageResult : NSObject
@property (nonatomic, strong) UIImage *image;
@property (nonatomic, strong) NSURL *resolvedURL;
@property (nonatomic) NSInteger pixelWidth;
@property (nonatomic) NSInteger pixelHeight;
@property (nonatomic) unsigned long long fileBytes;
@property (nonatomic) BOOL isUpgraded;        // YES when resolved URL/pixels improved on the native image
@property (nonatomic) BOOL isHDR;             // YES when decoded image carries HDR / Gain Map headroom
@property (nonatomic) BOOL hasAlpha;
@property (nonatomic) BOOL fromCache;
@property (nonatomic, strong) NSError *error;
@end

@interface TPHDImageManager : NSObject
+ (instancetype)shared;
+ (void)registerOriginalsReader:(TPHDOriginalsReadBlock)reader
                        matcher:(TPHDItemsWithOriginalsBlock)matcher;

// Cache management (Library/Caches/ThreadsPulseHDImages).
+ (NSString *)cacheDirectory;
+ (unsigned long long)diskCacheSize;
+ (unsigned long long)cacheLimitBytes;
+ (void)clearCacheWithCompletion:(void (^)(unsigned long long freedBytes))completion;
+ (unsigned long long)clearCacheSync; // off-main-thread only; serialized on the HD cache I/O queue
+ (void)trimDiskCacheAsync;

// Network policy check for Auto-HD mode (respects TPKeyHDWifiOnly).
- (void)checkAutoLoadAllowed:(void (^)(BOOL allowed))completion;

// Synchronous memory-cache lookup for an already-decoded HD image.
- (TPHDImageResult *)cachedMemoryResultForPhotoKey:(NSString *)photoKey;

// Asynchronously resolves, downloads, and decodes the highest available image off the main thread.
// Always calls completion on the main queue unless cancelled via cancelToken:.
// When cacheOnly is YES, only memory/disk cache is checked with zero network activity.
- (NSUUID *)loadHDForPhoto:(TPHDPhotoDescriptor *)photo
               forceReload:(BOOL)forceReload
                completion:(void (^)(TPHDImageResult *result))completion;
- (NSUUID *)loadHDForPhoto:(TPHDPhotoDescriptor *)photo
               forceReload:(BOOL)forceReload
                 cacheOnly:(BOOL)cacheOnly
                completion:(void (^)(TPHDImageResult *result))completion;
- (void)cancelToken:(NSUUID *)token;
@end

// Standalone full-screen HD image viewer: pinch/double-tap zoom, pan, swipe-down dismiss,
// loading status, actual pixel dimensions, and native fallback on failure.
@interface TPHDImageViewerController : UIViewController
+ (void)presentFrom:(UIViewController *)presenter
              photo:(TPHDPhotoDescriptor *)photo
        forceReload:(BOOL)forceReload
           onLoaded:(void (^)(TPHDImageResult *result))onLoaded;
@end

// Lightbox UI helpers: HD top-bar button and non-destructive Auto-HD overlay.
@interface TPHDLightboxHelper : NSObject
+ (UIButton *)hdButtonWithDiameter:(CGFloat)diameter
                             onTap:(void (^)(void))tap
                         menuItems:(NSArray<TPMenuItem *> *)menuItems;
+ (void)setButton:(UIButton *)button state:(TPHDButtonState)state;

// Non-destructively attaches a passive child UIImageView onto `nativeImageView` without mutating
// IGImageView.image or scroll/zoom state. Returns NO if preconditions fail (aspect ratio mismatch,
// missing view/bounds, or no real pixel gain), leaving the native view untouched.
+ (BOOL)applyOverlayImage:(UIImage *)hdImage
                 hasAlpha:(BOOL)hasAlpha
                 photoKey:(NSString *)photoKey
          toNativeImgView:(UIImageView *)nativeImageView
                 animated:(BOOL)animated;
+ (void)syncOverlayLayoutInNativeImgView:(UIImageView *)nativeImageView;
+ (void)removeOverlayFromNativeImgView:(UIImageView *)nativeImageView;
+ (BOOL)hasActiveOverlayForPhotoKey:(NSString *)photoKey inNativeImgView:(UIImageView *)nativeImageView;
+ (BOOL)isOverlayImageView:(UIView *)view;

// Brief non-interactive resolution badge shown in the lightbox after Auto-HD upgrades an image.
+ (void)showResolutionBadgeInView:(UIView *)container
                           result:(TPHDImageResult *)result
                            photo:(TPHDPhotoDescriptor *)photo;

// True pixel dimensions of a UIImage (accounting for scale and orientation).
+ (CGSize)pixelSizeOfImage:(UIImage *)image;
+ (BOOL)isImageHDR:(UIImage *)image;
@end
