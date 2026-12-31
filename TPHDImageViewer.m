#import "TPHDImageViewer.h"
#import <CommonCrypto/CommonDigest.h>
#import <ImageIO/ImageIO.h>
#import <Network/Network.h>
#import <dlfcn.h>
#import <math.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <os/lock.h>
#import <stdatomic.h>
#import "TPHUD.h"
#import "TPLocalization.h"
#import "TPLog.h"
#import "TPPrefs.h"
#import "TPUI.h"

NSString *const TPHDCacheDidChangeNotification = @"TPHDCacheDidChangeNotification";
NSString *const TPHDNetworkDidBecomeReachableNotification = @"TPHDNetworkDidBecomeReachableNotification";

static NSString *const kTPHDErrorDomain = @"com.h4x.threadspulse.hdviewer";
static const void *kTPHDIOQueueKey = &kTPHDIOQueueKey;
static const NSTimeInterval kTPHDPageCacheTTL = 480.0;            // 8 minutes (signed CDN URLs expire)
static const NSUInteger kTPHDPageCacheMaxEntries = 64;
static const NSUInteger kTPHDMemoryCacheMaxCount = 8;
static const NSUInteger kTPHDMemoryCacheMaxCost = 64 * 1024 * 1024; // 64 MB decoded bitmap budget
static const NSInteger kTPHDMaxDecodeEdge = 6144;                 // prevents Jetsam OOM on huge panoramas
static const int64_t kTPHDMaxDecodePixelsSDR = 20LL * 1000LL * 1000LL; // ~80 MB peak RGBA8
static const int64_t kTPHDMaxDecodePixelsHDR = 14LL * 1000LL * 1000LL; // ~112 MB peak RGBA16F
static const NSUInteger kTPHDMaxImageBytes = 40 * 1024 * 1024;    // 40 MB safety cap per image response
static const NSTimeInterval kTPHDDiskMaxAge = 14.0 * 24.0 * 3600.0;

static TPHDOriginalsReadBlock sTPHDOriginalsReader;
static TPHDItemsWithOriginalsBlock sTPHDItemsMatcher;

static void TPHDDebugLog(NSString *msg) {
    if (![TPPrefs boolForKey:TPKeyDebugToast]) return;
    TPLogWrite(@"hd", msg);
}

static NSString *TPHDSHA256Hex(NSString *input) {
    NSData *d = [input dataUsingEncoding:NSUTF8StringEncoding];
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(d.bytes, (CC_LONG)d.length, digest);
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [hex appendFormat:@"%02x", digest[i]];
    return hex;
}

static UIImageOrientation TPHDOrientationFromEXIF(NSInteger exif) {
    switch (exif) {
        case 2: return UIImageOrientationUpMirrored;
        case 3: return UIImageOrientationDown;
        case 4: return UIImageOrientationDownMirrored;
        case 5: return UIImageOrientationLeftMirrored;
        case 6: return UIImageOrientationRight;
        case 7: return UIImageOrientationRightMirrored;
        case 8: return UIImageOrientationLeft;
        default: return UIImageOrientationUp;
    }
}

// iOS 17+ UIImageDynamicRange raw values (verified against iPhoneOS SDK UIInterface.h;
// safe when compiling against the iOS 16.5 SDK).
static const NSInteger kTPHDDynamicRangeUnspecified = -1;
static const NSInteger kTPHDDynamicRangeHigh = 2;

typedef float (*TPHDCGImageGetContentHeadroomFn)(CGImageRef);

static BOOL TPHDImageIsHDR(UIImage *image) {
    if (!image) return NO;
    SEL sel = NSSelectorFromString(@"isHighDynamicRange");
    if ([image respondsToSelector:sel]) {
        if (((BOOL (*)(id, SEL))objc_msgSend)(image, sel)) return YES;
    }
    CGImageRef cg = image.CGImage;
    if (!cg) return NO;
    static TPHDCGImageGetContentHeadroomFn sGetHeadroom;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        sGetHeadroom = (TPHDCGImageGetContentHeadroomFn)dlsym(RTLD_DEFAULT, "CGImageGetContentHeadroom");
    });
    if (sGetHeadroom && sGetHeadroom(cg) > 1.0f) return YES;
    CGColorSpaceRef cs = CGImageGetColorSpace(cg);
    if (cs) {
        if (CGColorSpaceUsesITUR_2100TF(cs)) return YES;
        if (CGColorSpaceUsesExtendedRange(cs) && CGImageGetBitsPerComponent(cg) >= 16) return YES;
    }
    return NO;
}

static NSInteger TPHDGetPreferredDynamicRange(UIImageView *iv) {
    if (!iv) return kTPHDDynamicRangeUnspecified;
    SEL sel = NSSelectorFromString(@"preferredImageDynamicRange");
    if ([iv respondsToSelector:sel]) {
        return ((NSInteger (*)(id, SEL))objc_msgSend)(iv, sel);
    }
    return kTPHDDynamicRangeUnspecified;
}

static void TPHDSetPreferredDynamicRange(UIImageView *iv, NSInteger range) {
    if (!iv) return;
    SEL sel = NSSelectorFromString(@"setPreferredImageDynamicRange:");
    if ([iv respondsToSelector:sel]) {
        ((void (*)(id, SEL, NSInteger))objc_msgSend)(iv, sel, range);
    }
}

static id TPHDCreateHDRImageReader(CGSize maxPixelSize) {
    Class cfgCls = NSClassFromString(@"UIImageReaderConfiguration");
    Class readerCls = NSClassFromString(@"UIImageReader");
    SEL hdrSel = NSSelectorFromString(@"setPrefersHighDynamicRange:");
    SEL prepSel = NSSelectorFromString(@"setPreparesImagesForDisplay:");
    SEL thumbSel = NSSelectorFromString(@"setPreferredThumbnailSize:");
    SEL makeSel = NSSelectorFromString(@"readerWithConfiguration:");
    if (!cfgCls || !readerCls || ![cfgCls instancesRespondToSelector:hdrSel] || ![readerCls respondsToSelector:makeSel]) {
        return nil;
    }
    id cfg = [cfgCls new];
    ((void (*)(id, SEL, BOOL))objc_msgSend)(cfg, hdrSel, YES);
    if ([cfg respondsToSelector:prepSel]) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(cfg, prepSel, YES);
    }
    if (maxPixelSize.width > 0 && maxPixelSize.height > 0 && [cfg respondsToSelector:thumbSel]) {
        ((void (*)(id, SEL, CGSize))objc_msgSend)(cfg, thumbSel, maxPixelSize);
    }
    return ((id (*)(id, SEL, id))objc_msgSend)(readerCls, makeSel, cfg);
}

static id TPHDSharedHDRImageReader(void) {
    static id reader;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        reader = TPHDCreateHDRImageReader(CGSizeZero);
    });
    return reader;
}

static BOOL TPHDSourceHasHDRHint(CGImageSourceRef src, CFDictionaryRef props) {
    if (!src) return NO;
    CFDictionaryRef gm = CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, kCGImageAuxiliaryDataTypeHDRGainMap);
    if (gm) { CFRelease(gm); return YES; }
    static CFStringRef sISOGainMap;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const CFStringRef *p = (const CFStringRef *)dlsym(RTLD_DEFAULT, "kCGImageAuxiliaryDataTypeISOGainMap");
        if (p && *p) sISOGainMap = *p;
    });
    if (sISOGainMap) {
        CFDictionaryRef iso = CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, sISOGainMap);
        if (iso) { CFRelease(iso); return YES; }
    }
    if (props) {
        NSNumber *depth = (__bridge NSNumber *)CFDictionaryGetValue(props, kCGImagePropertyDepth);
        if (depth.integerValue > 8) return YES;
    }
    return NO;
}

static NSInteger TPHDTargetMaxEdge(NSInteger rawW, NSInteger rawH, BOOL likelyHDR) {
    if (rawW <= 0 || rawH <= 0) return kTPHDMaxDecodeEdge;
    NSInteger maxEdge = MAX(rawW, rawH);
    NSInteger target = MIN(maxEdge, kTPHDMaxDecodeEdge);
    int64_t maxPixels = likelyHDR ? kTPHDMaxDecodePixelsHDR : kTPHDMaxDecodePixelsSDR;
    double scale = (double)target / (double)maxEdge;
    double scaledPixels = (double)rawW * scale * (double)rawH * scale;
    if (scaledPixels > (double)maxPixels) {
        double factor = sqrt((double)maxPixels / scaledPixels);
        target = MAX(512, (NSInteger)floor((double)target * factor));
    }
    return target;
}

// Distinguishes truly transparent PNG/WebP cutouts from opaque 32-bit RGBA screenshots.
static BOOL TPHDImageHasRealTransparency(UIImage *img, BOOL propSaysHasAlpha) {
    if (!propSaysHasAlpha || !img) return NO;
    CGImageRef cg = img.CGImage;
    if (!cg) return YES;
    CGImageAlphaInfo info = CGImageGetAlphaInfo(cg);
    if (info == kCGImageAlphaNone || info == kCGImageAlphaNoneSkipLast || info == kCGImageAlphaNoneSkipFirst) {
        return NO;
    }
    const size_t sampleSize = 32;
    uint8_t buf[sampleSize * sampleSize * 4];
    memset(buf, 255, sizeof(buf));
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    if (!cs) return YES;
    CGContextRef ctx = CGBitmapContextCreate(buf, sampleSize, sampleSize, 8, sampleSize * 4, cs,
                                             (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(cs);
    if (!ctx) return YES;
    CGContextSetBlendMode(ctx, kCGBlendModeCopy);
    CGContextSetInterpolationQuality(ctx, kCGInterpolationLow);
    CGContextDrawImage(ctx, CGRectMake(0, 0, sampleSize, sampleSize), cg);
    CGContextRelease(ctx);
    for (size_t i = 3; i < sizeof(buf); i += 4) {
        if (buf[i] < 250) return YES;
    }
    return NO;
}

static void TPHDApplyImageIOHDROption(NSMutableDictionary *opts) {
    static CFStringRef sDecodeRequestKey;
    static CFStringRef sDecodeToHDRVal;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const CFStringRef *reqPtr = (const CFStringRef *)dlsym(RTLD_DEFAULT, "kCGImageSourceDecodeRequest");
        const CFStringRef *hdrPtr = (const CFStringRef *)dlsym(RTLD_DEFAULT, "kCGImageSourceDecodeToHDR");
        if (reqPtr && *reqPtr && hdrPtr && *hdrPtr) {
            sDecodeRequestKey = *reqPtr;
            sDecodeToHDRVal = *hdrPtr;
        }
    });
    if (sDecodeRequestKey && sDecodeToHDRVal) {
        opts[(__bridge id)sDecodeRequestKey] = (__bridge id)sDecodeToHDRVal;
    }
}

// Decodes JPEG/WebP/HEIC/PNG image bytes off the main thread while preserving HDR Gain Maps on
// iOS 17+ (via UIImageReader / ImageIO DecodeToHDR), capping peak bitmap memory against Jetsam,
// and preventing main-thread decode stalls.
static UIImage *TPHDDecodeImageData(NSData *data, NSInteger *outWidth, NSInteger *outHeight, BOOL *outHasAlpha, BOOL *outIsHDR) {
    if (!data.length) return nil;
    CGImageSourceRef src = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (!src) return nil;
    if (CGImageSourceGetCount(src) == 0) {
        CFRelease(src);
        return nil;
    }

    NSInteger rawW = 0, rawH = 0, exif = 1;
    BOOL hasAlphaProp = NO;
    BOOL foundAlphaProp = NO;
    CFDictionaryRef props = CGImageSourceCopyPropertiesAtIndex(src, 0, NULL);
    if (props) {
        NSNumber *wNum = (__bridge NSNumber *)CFDictionaryGetValue(props, kCGImagePropertyPixelWidth);
        NSNumber *hNum = (__bridge NSNumber *)CFDictionaryGetValue(props, kCGImagePropertyPixelHeight);
        NSNumber *oNum = (__bridge NSNumber *)CFDictionaryGetValue(props, kCGImagePropertyOrientation);
        NSNumber *aNum = (__bridge NSNumber *)CFDictionaryGetValue(props, kCGImagePropertyHasAlpha);
        rawW = wNum.integerValue;
        rawH = hNum.integerValue;
        if (oNum) exif = oNum.integerValue;
        if (aNum) { foundAlphaProp = YES; hasAlphaProp = aNum.boolValue; }
    }
    BOOL likelyHDR = TPHDSourceHasHDRHint(src, props);
    if (props) CFRelease(props);

    NSInteger targetMaxEdge = TPHDTargetMaxEdge(rawW, rawH, likelyHDR);
    BOOL hasKnownDims = (rawW > 0 && rawH > 0);
    BOOL needsDownsample = !hasKnownDims || MAX(rawW, rawH) > targetMaxEdge;

    // Primary iOS 17+ path: UIImageReader preserves Apple/ISO HDR Gain Maps and prepares the
    // display bitmap off the main thread. For oversized images, request a bounded thumbnail size
    // and verify the output dimensions stay within budget.
    if (hasKnownDims) {
        id reader = needsDownsample
            ? TPHDCreateHDRImageReader(CGSizeMake((CGFloat)targetMaxEdge, (CGFloat)targetMaxEdge))
            : TPHDSharedHDRImageReader();
        SEL imgSel = NSSelectorFromString(@"imageWithData:");
        if (reader && [reader respondsToSelector:imgSel]) {
            UIImage *hdrImg = ((UIImage *(*)(id, SEL, NSData *))objc_msgSend)(reader, imgSel, data);
            if (hdrImg) {
                CGSize px = [TPHDLightboxHelper pixelSizeOfImage:hdrImg];
                NSInteger w = (NSInteger)llround(px.width);
                NSInteger h = (NSInteger)llround(px.height);
                if (w <= 0 || h <= 0) {
                    UIImageOrientation o = TPHDOrientationFromEXIF(exif);
                    BOOL swapped = (o == UIImageOrientationLeft || o == UIImageOrientationRight ||
                                    o == UIImageOrientationLeftMirrored || o == UIImageOrientationRightMirrored);
                    w = swapped ? rawH : rawW;
                    h = swapped ? rawW : rawH;
                }
                if (w > 0 && h > 0 && (!needsDownsample || MAX(w, h) <= targetMaxEdge + 16)) {
                    CFRelease(src);
                    if (outWidth) *outWidth = w;
                    if (outHeight) *outHeight = h;
                    if (outHasAlpha) *outHasAlpha = TPHDImageHasRealTransparency(hdrImg, foundAlphaProp ? hasAlphaProp : NO);
                    if (outIsHDR) *outIsHDR = TPHDImageIsHDR(hdrImg);
                    return hdrImg;
                }
            }
        }
    }

    CGImageRef cg = NULL;
    UIImageOrientation orient = TPHDOrientationFromEXIF(exif);
    if (needsDownsample) {
        NSMutableDictionary *opts = [@{
            (id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
            (id)kCGImageSourceCreateThumbnailWithTransform: @YES,
            (id)kCGImageSourceShouldCacheImmediately: @YES,
            (id)kCGImageSourceThumbnailMaxPixelSize: @(targetMaxEdge),
        } mutableCopy];
        TPHDApplyImageIOHDROption(opts);
        cg = CGImageSourceCreateThumbnailAtIndex(src, 0, (__bridge CFDictionaryRef)opts);
        if (!cg) {
            NSDictionary *sdrOpts = @{
                (id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
                (id)kCGImageSourceCreateThumbnailWithTransform: @YES,
                (id)kCGImageSourceShouldCacheImmediately: @YES,
                (id)kCGImageSourceThumbnailMaxPixelSize: @(targetMaxEdge),
            };
            cg = CGImageSourceCreateThumbnailAtIndex(src, 0, (__bridge CFDictionaryRef)sdrOpts);
        }
        orient = UIImageOrientationUp;
    } else {
        NSMutableDictionary *opts = [@{
            (id)kCGImageSourceShouldCache: @YES,
            (id)kCGImageSourceShouldCacheImmediately: @YES,
        } mutableCopy];
        TPHDApplyImageIOHDROption(opts);
        cg = CGImageSourceCreateImageAtIndex(src, 0, (__bridge CFDictionaryRef)opts);
        if (!cg) {
            NSDictionary *sdrOpts = @{
                (id)kCGImageSourceShouldCache: @YES,
                (id)kCGImageSourceShouldCacheImmediately: @YES,
            };
            cg = CGImageSourceCreateImageAtIndex(src, 0, (__bridge CFDictionaryRef)sdrOpts);
        }
    }
    CFRelease(src);
    if (!cg) return nil;

    NSInteger w = (NSInteger)CGImageGetWidth(cg);
    NSInteger h = (NSInteger)CGImageGetHeight(cg);
    if (w <= 0 || h <= 0) {
        CGImageRelease(cg);
        return nil;
    }
    if (orient == UIImageOrientationLeft || orient == UIImageOrientationRight ||
        orient == UIImageOrientationLeftMirrored || orient == UIImageOrientationRightMirrored) {
        NSInteger tmp = w;
        w = h;
        h = tmp;
    }
    UIImage *img = [UIImage imageWithCGImage:cg scale:1.0 orientation:orient];
    CGImageRelease(cg);
    if (outWidth) *outWidth = w;
    if (outHeight) *outHeight = h;
    if (outHasAlpha) *outHasAlpha = TPHDImageHasRealTransparency(img, foundAlphaProp ? hasAlphaProp : NO);
    if (outIsHDR) *outIsHDR = TPHDImageIsHDR(img);
    return img;
}

static NSString *TPHDFormatBytes(unsigned long long bytes) {
    return [NSByteCountFormatter stringFromByteCount:(long long)bytes countStyle:NSByteCountFormatterCountStyleFile];
}

@implementation TPHDPhotoDescriptor
- (NSString *)cacheKey {
    return self.photoKey.length ? self.photoKey : self.nativeURL.absoluteString;
}
@end

@implementation TPHDImageResult
@end

#pragma mark - Internal In-Flight Request Groups

@interface TPHDPageCacheEntry : NSObject
@property (nonatomic, copy) NSDictionary<NSString *, NSURL *> *originals;
@property (nonatomic) CFAbsoluteTime savedAt;
@end
@implementation TPHDPageCacheEntry
@end

@interface TPHDPageFetchGroup : NSObject
@property (nonatomic, copy) NSString *code;
@property (nonatomic, strong) NSMutableDictionary<NSUUID *, void (^)(NSDictionary<NSString *, NSURL *> *)> *waiters;
@property (nonatomic, strong) NSURLSessionTask *task;
@property (nonatomic) uint64_t cacheEpoch;
@property (atomic) BOOL cancelled;
@property (nonatomic) BOOL finished;
@end
@implementation TPHDPageFetchGroup
- (instancetype)init {
    if ((self = [super init])) _waiters = [NSMutableDictionary dictionary];
    return self;
}
@end

@interface TPHDLoadGroup : NSObject
@property (nonatomic, copy) NSString *groupKey;
@property (nonatomic, copy) NSString *cacheKey;
@property (nonatomic, strong) TPHDPhotoDescriptor *photo;
@property (nonatomic) BOOL forceReload;
@property (nonatomic) BOOL cacheOnly;
@property (nonatomic) uint64_t cacheEpoch;
@property (nonatomic) BOOL usedPageCache;
@property (nonatomic) BOOL didRefreshPage;
@property (nonatomic) BOOL upgradedURLMatched;
@property (nonatomic, strong) NSMutableDictionary<NSUUID *, void (^)(TPHDImageResult *)> *waiters;
@property (nonatomic, strong) NSUUID *pageWaiterToken;
@property (nonatomic, copy) NSString *pageFetchCode;
@property (nonatomic, strong) NSURLSessionTask *downloadTask;
@property (atomic) BOOL cancelled;
@property (nonatomic) BOOL finished;
@end
@implementation TPHDLoadGroup
- (instancetype)init {
    if ((self = [super init])) _waiters = [NSMutableDictionary dictionary];
    return self;
}
@end

@interface TPHDDownloadTransfer : NSObject
@property (nonatomic, strong) TPHDLoadGroup *group;
@property (nonatomic, copy) NSArray<NSURL *> *urls;
@property (nonatomic) NSUInteger index;
@property (nonatomic, strong) NSURL *url;
@property (nonatomic) NSInteger httpStatus;
@property (nonatomic) BOOL badResponse;
@property (nonatomic) BOOL exceededLimit;
@property (nonatomic, strong) NSMutableData *data;
@end
@implementation TPHDDownloadTransfer
@end

#pragma mark - TPHDImageManager

@interface TPHDImageManager () <NSURLSessionDataDelegate>
@end

@implementation TPHDImageManager {
    dispatch_queue_t _stateQueue;
    dispatch_queue_t _ioQueue;
    dispatch_queue_t _decodeQueue;
    dispatch_queue_t _netQueue;
    NSURLSession *_session;
    NSCache<NSString *, TPHDImageResult *> *_memCache;
    NSMutableDictionary<NSString *, TPHDPageCacheEntry *> *_pageCache;
    NSMutableDictionary<NSString *, TPHDPageFetchGroup *> *_activePageFetches;
    NSMutableDictionary<NSString *, TPHDLoadGroup *> *_activeLoads;
    NSMutableDictionary<NSUUID *, NSString *> *_tokenToGroupKey;
    NSMutableDictionary<NSNumber *, TPHDDownloadTransfer *> *_transfers;
    os_unfair_lock _tokenLock;
    NSMutableSet<NSUUID *> *_liveTokens;
    _Atomic uint64_t _cacheEpoch;
    nw_path_monitor_t _pathMonitor;
    BOOL _pathMonitorStarted;
    BOOL _hasPathStatus;
    BOOL _pathSatisfied;
    BOOL _isWifi;
    BOOL _isConstrained;
    NSMutableArray<void (^)(BOOL)> *_pendingNetChecks;
    BOOL _trimScheduled;
}

+ (instancetype)shared {
    static TPHDImageManager *mgr;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ mgr = [TPHDImageManager new]; });
    return mgr;
}

+ (void)registerOriginalsReader:(TPHDOriginalsReadBlock)reader
                        matcher:(TPHDItemsWithOriginalsBlock)matcher {
    sTPHDOriginalsReader = [reader copy];
    sTPHDItemsMatcher = [matcher copy];
}

- (instancetype)init {
    if ((self = [super init])) {
        _stateQueue = dispatch_queue_create("com.h4x.threadspulse.hd.state", DISPATCH_QUEUE_SERIAL);
        _ioQueue = dispatch_queue_create("com.h4x.threadspulse.hd.io", DISPATCH_QUEUE_SERIAL);
        dispatch_queue_set_specific(_ioQueue, kTPHDIOQueueKey, (void *)kTPHDIOQueueKey, NULL);
        // Serial decode queue prevents concurrent multi-megapixel bitmap spikes (Jetsam safety).
        _decodeQueue = dispatch_queue_create("com.h4x.threadspulse.hd.decode", DISPATCH_QUEUE_SERIAL);
        _netQueue = dispatch_queue_create("com.h4x.threadspulse.hd.net", DISPATCH_QUEUE_SERIAL);

        NSURLSessionConfiguration *cfg = NSURLSessionConfiguration.ephemeralSessionConfiguration;
        cfg.timeoutIntervalForRequest = 20;
        cfg.timeoutIntervalForResource = 40;
        cfg.HTTPMaximumConnectionsPerHost = 4;
        NSOperationQueue *delegateQueue = [NSOperationQueue new];
        delegateQueue.maxConcurrentOperationCount = 1;
        delegateQueue.underlyingQueue = _stateQueue;
        _session = [NSURLSession sessionWithConfiguration:cfg delegate:self delegateQueue:delegateQueue];

        _memCache = [NSCache new];
        _memCache.countLimit = kTPHDMemoryCacheMaxCount;
        _memCache.totalCostLimit = kTPHDMemoryCacheMaxCost;

        _pageCache = [NSMutableDictionary dictionary];
        _activePageFetches = [NSMutableDictionary dictionary];
        _activeLoads = [NSMutableDictionary dictionary];
        _tokenToGroupKey = [NSMutableDictionary dictionary];
        _transfers = [NSMutableDictionary dictionary];
        _tokenLock = OS_UNFAIR_LOCK_INIT;
        _liveTokens = [NSMutableSet set];
        atomic_init(&_cacheEpoch, 1);
        _pendingNetChecks = [NSMutableArray array];

        __weak typeof(self) weak = self;
        [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidReceiveMemoryWarningNotification
                                                        object:nil
                                                         queue:nil
                                                    usingBlock:^(NSNotification *n) {
            typeof(self) s = weak;
            if (!s) return;
            [s->_memCache removeAllObjects];
            dispatch_async(s->_stateQueue, ^{ [s->_pageCache removeAllObjects]; });
        }];
        [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidEnterBackgroundNotification
                                                        object:nil
                                                         queue:nil
                                                    usingBlock:^(NSNotification *n) {
            typeof(self) s = weak;
            if (!s) return;
            // Drop decoded bitmaps on backgrounding to keep background Jetsam footprint low;
            // raw files remain on disk and active on-screen overlays keep their UIImage.
            [s->_memCache removeAllObjects];
        }];
        [NSNotificationCenter.defaultCenter addObserverForName:TPPrefsDidChangeNotification
                                                        object:nil
                                                         queue:nil
                                                    usingBlock:^(NSNotification *n) {
            typeof(self) s = weak;
            if (!s) return;
            NSString *k = n.userInfo[@"key"];
            if ([k isEqualToString:TPKeyHDCacheEnabled] && ![TPPrefs boolForKey:TPKeyHDCacheEnabled]) {
                [s->_memCache removeAllObjects];
            } else if ([k isEqualToString:TPKeyHDCacheLimit]) {
                [TPHDImageManager trimDiskCacheAsync];
            }
        }];
    }
    return self;
}

- (void)registerLiveToken:(NSUUID *)token {
    if (!token) return;
    os_unfair_lock_lock(&_tokenLock);
    [_liveTokens addObject:token];
    os_unfair_lock_unlock(&_tokenLock);
}

- (BOOL)consumeLiveToken:(NSUUID *)token {
    if (!token) return NO;
    os_unfair_lock_lock(&_tokenLock);
    BOOL live = [_liveTokens containsObject:token];
    if (live) [_liveTokens removeObject:token];
    os_unfair_lock_unlock(&_tokenLock);
    return live;
}

#pragma mark Cache Management

+ (NSString *)cacheDirectory {
    static NSString *dir;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
        dir = [caches stringByAppendingPathComponent:@"ThreadsPulseHDImages"];
    });
    return dir;
}

+ (unsigned long long)cacheLimitBytes {
    static const unsigned long long kLimits[] = {
        50ULL * 1024 * 1024,
        100ULL * 1024 * 1024,
        250ULL * 1024 * 1024,
        500ULL * 1024 * 1024,
    };
    NSInteger idx = [TPPrefs integerForKey:TPKeyHDCacheLimit];
    if (idx < 0 || idx > 3) idx = 1;
    return kLimits[idx];
}

+ (NSString *)diskPathForKey:(NSString *)key {
    if (!key.length) return nil;
    NSString *name = [TPHDSHA256Hex(key) stringByAppendingString:@".img"];
    return [[self cacheDirectory] stringByAppendingPathComponent:name];
}

static unsigned long long TPHDDiskCacheSizeLocked(void) {
    NSString *dir = [TPHDImageManager cacheDirectory];
    NSFileManager *fm = NSFileManager.defaultManager;
    if (![fm fileExistsAtPath:dir]) return 0;
    unsigned long long total = 0;
    NSDirectoryEnumerator *e = [fm enumeratorAtURL:[NSURL fileURLWithPath:dir]
                        includingPropertiesForKeys:@[NSURLTotalFileAllocatedSizeKey, NSURLFileSizeKey]
                                           options:NSDirectoryEnumerationSkipsSubdirectoryDescendants
                                      errorHandler:nil];
    for (NSURL *u in e) {
        NSNumber *n = nil;
        [u getResourceValue:&n forKey:NSURLTotalFileAllocatedSizeKey error:nil];
        if (!n) [u getResourceValue:&n forKey:NSURLFileSizeKey error:nil];
        total += n.unsignedLongLongValue;
    }
    return total;
}

+ (unsigned long long)diskCacheSize {
    if (dispatch_get_specific(kTPHDIOQueueKey)) return TPHDDiskCacheSizeLocked();
    TPHDImageManager *mgr = [self shared];
    __block unsigned long long total = 0;
    dispatch_sync(mgr->_ioQueue, ^{
        total = TPHDDiskCacheSizeLocked();
    });
    return total;
}

+ (void)clearCacheWithCompletion:(void (^)(unsigned long long freedBytes))completion {
    TPHDImageManager *mgr = [self shared];
    // Advance cache epoch synchronously so in-flight loads cannot write stale bytes back after clear.
    atomic_fetch_add(&mgr->_cacheEpoch, 1);
    [mgr->_memCache removeAllObjects];
    dispatch_async(mgr->_stateQueue, ^{
        [mgr->_pageCache removeAllObjects];
    });
    dispatch_async(mgr->_ioQueue, ^{
        unsigned long long before = TPHDDiskCacheSizeLocked();
        NSString *dir = [self cacheDirectory];
        [NSFileManager.defaultManager removeItemAtPath:dir error:nil];
        dispatch_async(dispatch_get_main_queue(), ^{
            [NSNotificationCenter.defaultCenter postNotificationName:TPHDCacheDidChangeNotification object:nil];
            if (completion) completion(before);
        });
    });
}

+ (unsigned long long)clearCacheSync {
    TPHDImageManager *mgr = [self shared];
    atomic_fetch_add(&mgr->_cacheEpoch, 1);
    [mgr->_memCache removeAllObjects];
    dispatch_async(mgr->_stateQueue, ^{
        [mgr->_pageCache removeAllObjects];
    });
    __block unsigned long long before = 0;
    dispatch_sync(mgr->_ioQueue, ^{
        before = TPHDDiskCacheSizeLocked();
        NSString *dir = [self cacheDirectory];
        [NSFileManager.defaultManager removeItemAtPath:dir error:nil];
    });
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter postNotificationName:TPHDCacheDidChangeNotification object:nil];
    });
    return before;
}

+ (void)trimDiskCacheAsync {
    TPHDImageManager *mgr = [self shared];
    dispatch_async(mgr->_ioQueue, ^{
        [mgr performDiskTrimLocked];
    });
}

- (void)scheduleThrottledTrim {
    dispatch_async(_ioQueue, ^{
        if (self->_trimScheduled) return;
        self->_trimScheduled = YES;
        __weak typeof(self) weak = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), self->_ioQueue, ^{
            typeof(self) s = weak;
            if (!s) return;
            s->_trimScheduled = NO;
            [s performDiskTrimLocked];
        });
    });
}

- (void)performDiskTrimLocked {
    NSString *dir = [TPHDImageManager cacheDirectory];
    NSFileManager *fm = NSFileManager.defaultManager;
    if (![fm fileExistsAtPath:dir]) return;

    NSArray<NSURL *> *urls = [fm contentsOfDirectoryAtURL:[NSURL fileURLWithPath:dir]
                               includingPropertiesForKeys:@[NSURLContentModificationDateKey, NSURLTotalFileAllocatedSizeKey, NSURLFileSizeKey]
                                                  options:NSDirectoryEnumerationSkipsHiddenFiles
                                                    error:nil];
    if (!urls.count) return;

    NSDate *expiry = [NSDate dateWithTimeIntervalSinceNow:-kTPHDDiskMaxAge];
    NSMutableArray<NSDictionary *> *entries = [NSMutableArray arrayWithCapacity:urls.count];
    unsigned long long total = 0;
    BOOL removedAny = NO;

    for (NSURL *u in urls) {
        NSDate *mtime = nil;
        NSNumber *sz = nil;
        [u getResourceValue:&mtime forKey:NSURLContentModificationDateKey error:nil];
        [u getResourceValue:&sz forKey:NSURLTotalFileAllocatedSizeKey error:nil];
        if (!sz) [u getResourceValue:&sz forKey:NSURLFileSizeKey error:nil];
        if (mtime && [mtime compare:expiry] == NSOrderedAscending) {
            if ([fm removeItemAtURL:u error:nil]) removedAny = YES;
            continue;
        }
        unsigned long long bytes = sz.unsignedLongLongValue;
        total += bytes;
        [entries addObject:@{ @"url": u, @"mtime": mtime ?: [NSDate distantPast], @"size": @(bytes) }];
    }

    unsigned long long limit = [TPHDImageManager cacheLimitBytes];
    if (total > limit) {
        // Evict least-recently-used files down to 85% of the limit.
        unsigned long long target = (unsigned long long)(limit * 0.85);
        [entries sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            return [(NSDate *)a[@"mtime"] compare:(NSDate *)b[@"mtime"]];
        }];
        for (NSDictionary *e in entries) {
            if (total <= target) break;
            NSURL *u = e[@"url"];
            unsigned long long bytes = [e[@"size"] unsignedLongLongValue];
            if ([fm removeItemAtURL:u error:nil]) {
                total = total > bytes ? total - bytes : 0;
                removedAny = YES;
            }
        }
    }
    if (removedAny) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [NSNotificationCenter.defaultCenter postNotificationName:TPHDCacheDidChangeNotification object:nil];
        });
    }
}

#pragma mark Network Policy (Wi-Fi Only, Low Data Mode & Reachability)

- (BOOL)isCurrentPathAllowedLocked {
    if (!_pathSatisfied || _isConstrained) return NO;
    if ([TPPrefs boolForKey:TPKeyHDWifiOnly]) return _isWifi;
    return YES;
}

- (void)startPathMonitorIfNeededLocked {
    if (_pathMonitorStarted) return;
    _pathMonitorStarted = YES;
    _pathMonitor = nw_path_monitor_create();
    if (!_pathMonitor) {
        _hasPathStatus = YES;
        _pathSatisfied = YES;
        _isWifi = NO;
        _isConstrained = NO;
        return;
    }
    __weak typeof(self) weak = self;
    nw_path_monitor_set_update_handler(_pathMonitor, ^(nw_path_t path) {
        typeof(self) s = weak;
        if (!s) return;
        BOOL hadStatus = s->_hasPathStatus;
        BOOL prevSat = s->_pathSatisfied;
        BOOL prevWifi = s->_isWifi;
        BOOL prevConstrained = s->_isConstrained;

        BOOL satisfied = nw_path_get_status(path) == nw_path_status_satisfied;
        BOOL wifi = satisfied && (nw_path_uses_interface_type(path, nw_interface_type_wifi) ||
                                  nw_path_uses_interface_type(path, nw_interface_type_wired));
        BOOL constrained = nw_path_is_constrained(path);

        s->_hasPathStatus = YES;
        s->_pathSatisfied = satisfied;
        s->_isWifi = wifi;
        s->_isConstrained = constrained;

        BOOL allowed = [s isCurrentPathAllowedLocked];
        if (s->_pendingNetChecks.count) {
            NSArray<void (^)(BOOL)> *cbs = [s->_pendingNetChecks copy];
            [s->_pendingNetChecks removeAllObjects];
            dispatch_async(dispatch_get_main_queue(), ^{
                for (void (^cb)(BOOL) in cbs) cb(allowed);
            });
        }
        BOOL improved = hadStatus && ((!prevSat && satisfied) || (!prevWifi && wifi) || (prevConstrained && !constrained));
        if (improved && allowed) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [NSNotificationCenter.defaultCenter postNotificationName:TPHDNetworkDidBecomeReachableNotification object:nil];
            });
        }
    });
    nw_path_monitor_set_queue(_pathMonitor, _netQueue);
    nw_path_monitor_start(_pathMonitor);
}

- (void)checkAutoLoadAllowed:(void (^)(BOOL allowed))completion {
    if (!completion) return;
    __weak typeof(self) weak = self;
    dispatch_async(_netQueue, ^{
        typeof(self) s = weak;
        if (!s) return;
        [s startPathMonitorIfNeededLocked];
        if (s->_hasPathStatus) {
            BOOL ok = [s isCurrentPathAllowedLocked];
            dispatch_async(dispatch_get_main_queue(), ^{ completion(ok); });
            return;
        }
        [s->_pendingNetChecks addObject:[completion copy]];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.45 * NSEC_PER_SEC)), s->_netQueue, ^{
            typeof(self) s2 = weak;
            if (!s2 || !s2->_pendingNetChecks.count) return;
            BOOL ok = s2->_hasPathStatus ? [s2 isCurrentPathAllowedLocked] : ![TPPrefs boolForKey:TPKeyHDWifiOnly];
            NSArray<void (^)(BOOL)> *cbs = [s2->_pendingNetChecks copy];
            [s2->_pendingNetChecks removeAllObjects];
            dispatch_async(dispatch_get_main_queue(), ^{
                for (void (^cb)(BOOL) in cbs) cb(ok);
            });
        });
    });
}

#pragma mark Memory Lookup & Loading

- (TPHDImageResult *)cachedMemoryResultForPhotoKey:(NSString *)photoKey {
    if (!photoKey.length || ![TPPrefs boolForKey:TPKeyHDCacheEnabled]) return nil;
    return [_memCache objectForKey:photoKey];
}

- (NSUUID *)loadHDForPhoto:(TPHDPhotoDescriptor *)photo
               forceReload:(BOOL)forceReload
                completion:(void (^)(TPHDImageResult *result))completion {
    return [self loadHDForPhoto:photo forceReload:forceReload cacheOnly:NO completion:completion];
}

- (NSUUID *)loadHDForPhoto:(TPHDPhotoDescriptor *)photo
               forceReload:(BOOL)forceReload
                 cacheOnly:(BOOL)cacheOnly
                completion:(void (^)(TPHDImageResult *result))completion {
    NSString *cacheKey = photo.cacheKey;
    if (!photo || !cacheKey.length) {
        TPHDImageResult *res = [TPHDImageResult new];
        if (!cacheOnly) {
            res.error = [NSError errorWithDomain:kTPHDErrorDomain code:1 userInfo:@{ NSLocalizedDescriptionKey: TPL(@"No image found") }];
        }
        if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(res); });
        return nil;
    }

    BOOL cacheEnabled = [TPPrefs boolForKey:TPKeyHDCacheEnabled];
    if (cacheOnly && !cacheEnabled) {
        TPHDImageResult *res = [TPHDImageResult new];
        if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(res); });
        return nil;
    }

    if (!forceReload && cacheEnabled) {
        TPHDImageResult *hit = [_memCache objectForKey:cacheKey];
        if (hit && hit.image) {
            TPHDImageResult *copy = [TPHDImageResult new];
            copy.image = hit.image;
            copy.resolvedURL = hit.resolvedURL;
            copy.pixelWidth = hit.pixelWidth;
            copy.pixelHeight = hit.pixelHeight;
            copy.fileBytes = hit.fileBytes;
            copy.isUpgraded = hit.isUpgraded;
            copy.isHDR = hit.isHDR;
            copy.hasAlpha = hit.hasAlpha;
            copy.fromCache = YES;
            if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(copy); });
            return nil;
        }
    }

    NSUUID *token = [NSUUID UUID];
    [self registerLiveToken:token];
    uint64_t epoch = atomic_load(&_cacheEpoch);
    NSString *groupKey = forceReload
        ? [cacheKey stringByAppendingFormat:@"#reload#%@", token.UUIDString]
        : (cacheOnly ? [cacheKey stringByAppendingString:@"#cacheonly"] : cacheKey);

    dispatch_async(_stateQueue, ^{
        TPHDLoadGroup *existing = self->_activeLoads[groupKey];
        if (existing && !existing.finished && !existing.cancelled) {
            if (completion) existing.waiters[token] = [completion copy];
            self->_tokenToGroupKey[token] = groupKey;
            return;
        }

        TPHDLoadGroup *group = [TPHDLoadGroup new];
        group.groupKey = groupKey;
        group.cacheKey = cacheKey;
        group.photo = photo;
        group.forceReload = forceReload;
        group.cacheOnly = cacheOnly;
        group.cacheEpoch = epoch;
        if (completion) group.waiters[token] = [completion copy];
        self->_activeLoads[groupKey] = group;
        self->_tokenToGroupKey[token] = groupKey;

        if (!forceReload && cacheEnabled) {
            [self tryDiskCacheForGroup:group];
        } else if (cacheOnly) {
            [self finishGroup:group withResult:[TPHDImageResult new]];
        } else {
            [self resolveOriginalsForGroup:group forcePageRefresh:forceReload];
        }
    });
    return token;
}

- (void)cancelToken:(NSUUID *)token {
    if (!token) return;
    // Remove from live token set synchronously so already-enqueued main-queue callbacks never fire.
    [self consumeLiveToken:token];
    dispatch_async(_stateQueue, ^{
        NSString *groupKey = self->_tokenToGroupKey[token];
        if (!groupKey) return;
        [self->_tokenToGroupKey removeObjectForKey:token];
        TPHDLoadGroup *group = self->_activeLoads[groupKey];
        if (!group || group.finished) return;
        [group.waiters removeObjectForKey:token];
        if (group.waiters.count > 0) return;

        group.cancelled = YES;
        [self->_activeLoads removeObjectForKey:groupKey];
        NSURLSessionTask *dl = group.downloadTask;
        group.downloadTask = nil;
        [dl cancel];

        if (group.pageWaiterToken && group.pageFetchCode) {
            [self cancelPageWaiter:group.pageWaiterToken code:group.pageFetchCode];
            group.pageWaiterToken = nil;
        }
    });
}

- (void)finishGroup:(TPHDLoadGroup *)group withResult:(TPHDImageResult *)result {
    dispatch_async(_stateQueue, ^{
        if (group.finished || group.cancelled) return;
        group.finished = YES;
        group.downloadTask = nil;
        [self->_activeLoads removeObjectForKey:group.groupKey];
        NSDictionary<NSUUID *, void (^)(TPHDImageResult *)> *waitersCopy = [group.waiters copy];
        [group.waiters removeAllObjects];
        for (NSUUID *t in waitersCopy) [self->_tokenToGroupKey removeObjectForKey:t];
        if (!waitersCopy.count) return;
        __weak typeof(self) weak = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            typeof(self) s = weak;
            if (!s) return;
            for (NSUUID *t in waitersCopy) {
                if (![s consumeLiveToken:t]) continue;
                void (^cb)(TPHDImageResult *) = waitersCopy[t];
                if (cb) cb(result);
            }
        });
    });
}

#pragma mark Disk Cache Lookup

- (void)tryDiskCacheForGroup:(TPHDLoadGroup *)group {
    NSString *path = [TPHDImageManager diskPathForKey:group.cacheKey];
    dispatch_async(_ioQueue, ^{
        void (^onMiss)(void) = ^{
            dispatch_async(self->_stateQueue, ^{
                if (group.cancelled) return;
                if (group.cacheOnly) {
                    [self finishGroup:group withResult:[TPHDImageResult new]];
                } else {
                    [self resolveOriginalsForGroup:group forcePageRefresh:NO];
                }
            });
        };

        NSFileManager *fm = NSFileManager.defaultManager;
        if (!path.length || ![fm fileExistsAtPath:path]) {
            onMiss();
            return;
        }
        NSDictionary *attrs = [fm attributesOfItemAtPath:path error:nil];
        unsigned long long fsize = [attrs fileSize];
        NSDate *mtime = [attrs fileModificationDate];
        if (fsize == 0 || fsize > kTPHDMaxImageBytes || (mtime && -[mtime timeIntervalSinceNow] > kTPHDDiskMaxAge)) {
            [fm removeItemAtPath:path error:nil];
            onMiss();
            return;
        }
        NSData *data = [NSData dataWithContentsOfFile:path];
        if (!data.length || data.length > kTPHDMaxImageBytes) {
            [fm removeItemAtPath:path error:nil];
            onMiss();
            return;
        }
        [fm setAttributes:@{ NSFileModificationDate: [NSDate date] } ofItemAtPath:path error:nil];

        dispatch_async(self->_decodeQueue, ^{
            @autoreleasepool {
                if (group.cancelled) return;
                NSInteger pw = 0, ph = 0;
                BOOL hasAlpha = NO, isHDR = NO;
                UIImage *img = TPHDDecodeImageData(data, &pw, &ph, &hasAlpha, &isHDR);
                if (!img) {
                    dispatch_async(self->_ioQueue, ^{ [NSFileManager.defaultManager removeItemAtPath:path error:nil]; });
                    onMiss();
                    return;
                }
                CGSize nativePx = [TPHDLightboxHelper pixelSizeOfImage:group.photo.fallbackImage];
                double nativeArea = nativePx.width * nativePx.height;
                double decodedArea = (double)pw * (double)ph;
                TPHDImageResult *res = [TPHDImageResult new];
                res.image = img;
                res.pixelWidth = pw;
                res.pixelHeight = ph;
                res.fileBytes = (unsigned long long)data.length;
                res.isUpgraded = (nativeArea <= 0) || (decodedArea > nativeArea * 1.02);
                res.isHDR = isHDR;
                res.hasAlpha = hasAlpha;
                res.fromCache = YES;
                if ([TPPrefs boolForKey:TPKeyHDCacheEnabled] && res.isUpgraded && atomic_load(&self->_cacheEpoch) == group.cacheEpoch) {
                    NSUInteger bpp = isHDR ? 8 : 4;
                    NSUInteger cost = (NSUInteger)MAX(1L, pw) * (NSUInteger)MAX(1L, ph) * bpp;
                    [self->_memCache setObject:res forKey:group.cacheKey cost:cost];
                }
                TPHDDebugLog([NSString stringWithFormat:@"disk hit %ldx%ld (%@, hdr=%d)", (long)pw, (long)ph, TPHDFormatBytes(res.fileBytes), isHDR]);
                [self finishGroup:group withResult:res];
            }
        });
    });
}

#pragma mark Page Originals Resolution (Coalesced)

- (void)cancelPageWaiter:(NSUUID *)waiterToken code:(NSString *)code {
    TPHDPageFetchGroup *pf = _activePageFetches[code];
    if (!pf || pf.finished) return;
    [pf.waiters removeObjectForKey:waiterToken];
    if (pf.waiters.count > 0) return;
    pf.cancelled = YES;
    [_activePageFetches removeObjectForKey:code];
    NSURLSessionTask *t = pf.task;
    pf.task = nil;
    [t cancel];
}

- (void)resolveOriginalsForGroup:(TPHDLoadGroup *)group forcePageRefresh:(BOOL)forcePageRefresh {
    NSString *code = group.photo.postCode;
    if (!code.length || !sTPHDOriginalsReader || !sTPHDItemsMatcher) {
        NSArray<NSURL *> *urls = group.photo.nativeURL ? @[group.photo.nativeURL] : @[];
        group.usedPageCache = NO;
        group.upgradedURLMatched = NO;
        [self downloadCandidates:urls index:0 forGroup:group];
        return;
    }

    if (!forcePageRefresh) {
        TPHDPageCacheEntry *entry = _pageCache[code];
        if (entry) {
            if (CFAbsoluteTimeGetCurrent() - entry.savedAt < kTPHDPageCacheTTL) {
                group.usedPageCache = YES;
                [self applyOriginals:entry.originals toGroup:group];
                return;
            }
            [_pageCache removeObjectForKey:code];
        }
    } else {
        [_pageCache removeObjectForKey:code];
    }

    group.usedPageCache = NO;
    NSUUID *waiterToken = [NSUUID UUID];
    group.pageWaiterToken = waiterToken;
    group.pageFetchCode = code;

    __weak typeof(self) weak = self;
    void (^onOriginals)(NSDictionary<NSString *, NSURL *> *) = ^(NSDictionary<NSString *, NSURL *> *originals) {
        typeof(self) s = weak;
        if (!s) return;
        dispatch_async(s->_stateQueue, ^{
            group.pageWaiterToken = nil;
            if (group.cancelled || group.finished) return;
            [s applyOriginals:originals ?: @{} toGroup:group];
        });
    };

    TPHDPageFetchGroup *pf = _activePageFetches[code];
    if (pf && !pf.finished && !pf.cancelled) {
        pf.waiters[waiterToken] = onOriginals;
        return;
    }

    pf = [TPHDPageFetchGroup new];
    pf.code = code;
    pf.cacheEpoch = atomic_load(&_cacheEpoch);
    pf.waiters[waiterToken] = onOriginals;
    _activePageFetches[code] = pf;

    NSURL *page = [NSURL URLWithString:[@"https://www.threads.com/t/" stringByAppendingString:code]];
    sTPHDOriginalsReader(page, NO, ^BOOL {
        return pf.cancelled;
    }, ^(NSURLSessionTask *task) {
        typeof(self) s = weak;
        if (!s) { [task cancel]; return; }
        dispatch_async(s->_stateQueue, ^{
            if (pf.cancelled || pf.finished) { [task cancel]; return; }
            pf.task = task;
        });
    }, ^(NSDictionary<NSString *, NSURL *> *originals, NSString *log) {
        typeof(self) s = weak;
        if (!s) return;
        dispatch_async(s->_stateQueue, ^{
            if (pf.finished) return;
            pf.finished = YES;
            pf.task = nil;
            [s->_activePageFetches removeObjectForKey:code];
            if (originals.count && atomic_load(&s->_cacheEpoch) == pf.cacheEpoch) {
                if (s->_pageCache.count >= kTPHDPageCacheMaxEntries) {
                    NSString *oldestKey = nil;
                    CFAbsoluteTime oldest = DBL_MAX;
                    for (NSString *k in s->_pageCache) {
                        TPHDPageCacheEntry *e = s->_pageCache[k];
                        if (e.savedAt < oldest) { oldest = e.savedAt; oldestKey = k; }
                    }
                    if (oldestKey) [s->_pageCache removeObjectForKey:oldestKey];
                }
                TPHDPageCacheEntry *e = [TPHDPageCacheEntry new];
                e.originals = originals;
                e.savedAt = CFAbsoluteTimeGetCurrent();
                s->_pageCache[code] = e;
            }
            if (log.length) TPHDDebugLog([NSString stringWithFormat:@"code %@ · %lu originals", code, (unsigned long)originals.count]);
            NSArray<void (^)(NSDictionary<NSString *, NSURL *> *)> *cbs = pf.waiters.allValues;
            [pf.waiters removeAllObjects];
            for (void (^cb)(NSDictionary<NSString *, NSURL *> *) in cbs) cb(originals);
        });
    });
}

- (void)applyOriginals:(NSDictionary<NSString *, NSURL *> *)originals toGroup:(TPHDLoadGroup *)group {
    TPHDPhotoDescriptor *photo = group.photo;
    NSMutableDictionary *item = [NSMutableDictionary dictionary];
    item[@"video"] = @NO;
    item[@"urls"] = photo.nativeURL ? @[photo.nativeURL] : @[];
    if (photo.photoKey.length) item[@"key"] = photo.photoKey;

    NSInteger matched = 0;
    NSArray<NSDictionary *> *upgraded = sTPHDItemsMatcher
        ? sTPHDItemsMatcher(@[item], originals, photo.singlePhotoPost, &matched)
        : @[item];

    if (matched == 0 && photo.altPhotoKey.length && ![photo.altPhotoKey isEqualToString:photo.photoKey] && sTPHDItemsMatcher) {
        NSMutableDictionary *altItem = [item mutableCopy];
        altItem[@"key"] = photo.altPhotoKey;
        NSInteger altMatched = 0;
        NSArray<NSDictionary *> *altUpgraded = sTPHDItemsMatcher(@[altItem], originals, photo.singlePhotoPost, &altMatched);
        if (altMatched > 0) {
            upgraded = altUpgraded;
            matched = altMatched;
        }
    }

    id rawURLs = upgraded.firstObject[@"urls"];
    NSArray<NSURL *> *urls = [rawURLs isKindOfClass:[NSArray class]] ? rawURLs : @[];
    group.upgradedURLMatched = (matched > 0);

    // Avoid re-downloading the exact same image URL Threads is already displaying when web
    // originals had no match (e.g. private post or login wall).
    if (matched == 0 && photo.fallbackImage &&
        (!photo.nativeURL || (photo.displayedURL && [photo.nativeURL isEqual:photo.displayedURL]))) {
        CGSize natPx = [TPHDLightboxHelper pixelSizeOfImage:photo.fallbackImage];
        TPHDImageResult *res = [TPHDImageResult new];
        res.image = photo.fallbackImage;
        res.resolvedURL = photo.nativeURL ?: photo.displayedURL;
        res.pixelWidth = (NSInteger)llround(natPx.width);
        res.pixelHeight = (NSInteger)llround(natPx.height);
        res.isUpgraded = NO;
        res.isHDR = TPHDImageIsHDR(photo.fallbackImage);
        res.fromCache = YES;
        TPHDDebugLog(@"no web original matched; reusing displayed native image");
        [self finishGroup:group withResult:res];
        return;
    }

    if (!urls.count) {
        TPHDImageResult *res = [TPHDImageResult new];
        res.error = [NSError errorWithDomain:kTPHDErrorDomain code:2 userInfo:@{ NSLocalizedDescriptionKey: TPL(@"No image found") }];
        [self finishGroup:group withResult:res];
        return;
    }
    [self downloadCandidates:urls index:0 forGroup:group];
}

#pragma mark Streaming Image Download & Off-Main Decode

- (void)downloadCandidates:(NSArray<NSURL *> *)urls index:(NSUInteger)idx forGroup:(TPHDLoadGroup *)group {
    if (group.cancelled || group.finished) return;
    if (idx >= urls.count) {
        TPHDImageResult *res = [TPHDImageResult new];
        res.error = [NSError errorWithDomain:kTPHDErrorDomain code:3 userInfo:@{ NSLocalizedDescriptionKey: TPL(@"Failed to load HD image") }];
        [self finishGroup:group withResult:res];
        return;
    }

    NSURL *url = urls[idx];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url
                                                       cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                   timeoutInterval:20];
    NSURLSessionDataTask *task = [_session dataTaskWithRequest:req];
    TPHDDownloadTransfer *transfer = [TPHDDownloadTransfer new];
    transfer.group = group;
    transfer.urls = urls;
    transfer.index = idx;
    transfer.url = url;
    _transfers[@(task.taskIdentifier)] = transfer;
    group.downloadTask = task;
    [task resume];
}

// All NSURLSessionDataDelegate callbacks run serially on _stateQueue via delegateQueue.underlyingQueue.
- (void)URLSession:(NSURLSession *)session
          dataTask:(NSURLSessionDataTask *)dataTask
didReceiveResponse:(NSURLResponse *)response
 completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {
    TPHDDownloadTransfer *transfer = _transfers[@(dataTask.taskIdentifier)];
    if (!transfer || transfer.group.cancelled || transfer.group.finished) {
        completionHandler(NSURLSessionResponseCancel);
        return;
    }
    NSHTTPURLResponse *http = [response isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)response : nil;
    NSInteger status = http ? http.statusCode : 0;
    transfer.httpStatus = status;

    if (status < 200 || status >= 300) {
        transfer.badResponse = YES;
        completionHandler(NSURLSessionResponseCancel);
        return;
    }
    if (response.expectedContentLength > (long long)kTPHDMaxImageBytes) {
        transfer.exceededLimit = YES;
        completionHandler(NSURLSessionResponseCancel);
        return;
    }
    NSString *mime = response.MIMEType.lowercaseString;
    if ([mime hasPrefix:@"text/"]) {
        transfer.badResponse = YES;
        completionHandler(NSURLSessionResponseCancel);
        return;
    }
    NSUInteger initialCap = (response.expectedContentLength > 0 && response.expectedContentLength <= 4 * 1024 * 1024)
        ? (NSUInteger)response.expectedContentLength
        : 0;
    transfer.data = initialCap ? [NSMutableData dataWithCapacity:initialCap] : [NSMutableData data];
    completionHandler(NSURLSessionResponseAllow);
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask didReceiveData:(NSData *)data {
    TPHDDownloadTransfer *transfer = _transfers[@(dataTask.taskIdentifier)];
    if (!transfer || transfer.group.cancelled || transfer.group.finished) {
        [dataTask cancel];
        return;
    }
    if (transfer.data.length + data.length > kTPHDMaxImageBytes) {
        transfer.exceededLimit = YES;
        transfer.data = nil;
        [dataTask cancel];
        return;
    }
    if (!transfer.data) transfer.data = [NSMutableData data];
    [transfer.data appendData:data];
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    NSNumber *tid = @(task.taskIdentifier);
    TPHDDownloadTransfer *transfer = _transfers[tid];
    [_transfers removeObjectForKey:tid];
    if (!transfer) return;

    TPHDLoadGroup *group = transfer.group;
    if (group.downloadTask == task) group.downloadTask = nil;
    if (group.cancelled || group.finished) return;

    NSInteger status = transfer.httpStatus;
    // Signed Meta CDN URLs can expire while held in the short page cache: refresh the page once on 403/410.
    if ((status == 403 || status == 410) && transfer.index == 0 && group.usedPageCache && !group.didRefreshPage && group.photo.postCode.length) {
        group.didRefreshPage = YES;
        TPHDDebugLog([NSString stringWithFormat:@"HTTP %ld on cached URL, refreshing %@", (long)status, group.photo.postCode]);
        [self resolveOriginalsForGroup:group forcePageRefresh:YES];
        return;
    }

    NSData *data = transfer.data;
    transfer.data = nil;
    if (error || transfer.badResponse || transfer.exceededLimit || status < 200 || status >= 300 || !data.length || data.length > kTPHDMaxImageBytes) {
        TPHDDebugLog([NSString stringWithFormat:@"candidate #%lu HTTP %ld %luB limit=%d %@",
                      (unsigned long)transfer.index, (long)status, (unsigned long)data.length, transfer.exceededLimit,
                      error.localizedDescription ?: @""]);
        [self downloadCandidates:transfer.urls index:transfer.index + 1 forGroup:group];
        return;
    }

    NSArray<NSURL *> *urls = transfer.urls;
    NSUInteger idx = transfer.index;
    NSURL *url = transfer.url;
    __weak typeof(self) weak = self;
    dispatch_async(_decodeQueue, ^{
        @autoreleasepool {
            typeof(self) s = weak;
            if (!s || group.cancelled) return;
            NSInteger pw = 0, ph = 0;
            BOOL hasAlpha = NO, isHDR = NO;
            UIImage *img = TPHDDecodeImageData(data, &pw, &ph, &hasAlpha, &isHDR);
            if (!img) {
                dispatch_async(s->_stateQueue, ^{
                    [s downloadCandidates:urls index:idx + 1 forGroup:group];
                });
                return;
            }

            CGSize nativePx = [TPHDLightboxHelper pixelSizeOfImage:group.photo.fallbackImage];
            double nativeArea = nativePx.width * nativePx.height;
            double decodedArea = (double)pw * (double)ph;
            BOOL upgraded = (nativeArea > 0)
                ? (decodedArea > nativeArea * 1.02)
                : (idx == 0 && group.upgradedURLMatched);

            TPHDImageResult *res = [TPHDImageResult new];
            res.image = img;
            res.resolvedURL = url;
            res.pixelWidth = pw;
            res.pixelHeight = ph;
            res.fileBytes = (unsigned long long)data.length;
            res.isUpgraded = upgraded;
            res.isHDR = isHDR;
            res.hasAlpha = hasAlpha;
            res.fromCache = NO;

            uint64_t expectedEpoch = group.cacheEpoch;
            if ([TPPrefs boolForKey:TPKeyHDCacheEnabled] && upgraded && atomic_load(&s->_cacheEpoch) == expectedEpoch) {
                NSUInteger bpp = isHDR ? 8 : 4;
                NSUInteger cost = (NSUInteger)MAX(1L, pw) * (NSUInteger)MAX(1L, ph) * bpp;
                [s->_memCache setObject:res forKey:group.cacheKey cost:cost];
                NSString *diskPath = [TPHDImageManager diskPathForKey:group.cacheKey];
                if (diskPath.length) {
                    dispatch_async(s->_ioQueue, ^{
                        if (atomic_load(&s->_cacheEpoch) != expectedEpoch || ![TPPrefs boolForKey:TPKeyHDCacheEnabled]) return;
                        NSString *dir = [TPHDImageManager cacheDirectory];
                        [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
                        [data writeToFile:diskPath atomically:YES];
                        [s scheduleThrottledTrim];
                    });
                }
            }
            TPHDDebugLog([NSString stringWithFormat:@"loaded %ldx%ld (%@, upgraded=%d, hdr=%d)",
                          (long)pw, (long)ph, TPHDFormatBytes(res.fileBytes), upgraded, isHDR]);
            [s finishGroup:group withResult:res];
        }
    });
}

@end

#pragma mark - Standalone HD Image Viewer

@interface TPHDImageViewerController () <UIScrollViewDelegate, UIGestureRecognizerDelegate>
@property (nonatomic, strong) TPHDPhotoDescriptor *photo;
@property (nonatomic) BOOL initialForceReload;
@property (nonatomic, copy) void (^onLoaded)(TPHDImageResult *result);
@end

@implementation TPHDImageViewerController {
    UIView *_backdropView;
    UIScrollView *_scrollView;
    UIImageView *_imageView;
    UIView *_topBar;
    UIButton *_closeBtn;
    UIButton *_reloadBtn;
    UIVisualEffectView *_statusPill;
    UIActivityIndicatorView *_spinner;
    UILabel *_statusLabel;
    UIButton *_retryBtn;
    NSUUID *_loadToken;
    NSUInteger _requestGeneration;
    BOOL _chromeHidden;
    BOOL _loading;
    BOOL _isDismissing;
    BOOL _hasLoadedResult;
    CGSize _lastLayoutSize;
    CGSize _currentImageAspect;
    CGFloat _fillZoomScale;
    TPHDImageResult *_latestResult;
}

+ (void)presentFrom:(UIViewController *)presenter
              photo:(TPHDPhotoDescriptor *)photo
        forceReload:(BOOL)forceReload
           onLoaded:(void (^)(TPHDImageResult *result))onLoaded {
    if (!photo) return;
    UIViewController *host = presenter ?: TPTopViewController();
    while (host.presentedViewController && !host.presentedViewController.isBeingDismissed) {
        if ([host.presentedViewController isKindOfClass:self]) return;
        host = host.presentedViewController;
    }
    if (!host) return;
    TPHDImageViewerController *vc = [TPHDImageViewerController new];
    vc.photo = photo;
    vc.initialForceReload = forceReload;
    vc.onLoaded = onLoaded;
    vc.modalPresentationStyle = UIModalPresentationOverFullScreen;
    vc.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    vc.modalPresentationCapturesStatusBarAppearance = YES;
    [host presentViewController:vc animated:YES completion:nil];
}

- (void)dealloc {
    [self cancelActiveLoad];
}

- (BOOL)prefersStatusBarHidden { return _chromeHidden; }
- (UIStatusBarStyle)preferredStatusBarStyle { return UIStatusBarStyleLightContent; }
- (UIStatusBarAnimation)preferredStatusBarUpdateAnimation { return UIStatusBarAnimationFade; }

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.clearColor;

    _backdropView = [[UIView alloc] initWithFrame:self.view.bounds];
    _backdropView.backgroundColor = UIColor.blackColor;
    _backdropView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:_backdropView];

    _scrollView = [[UIScrollView alloc] initWithFrame:self.view.bounds];
    _scrollView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _scrollView.delegate = self;
    _scrollView.minimumZoomScale = 1.0;
    _scrollView.maximumZoomScale = 5.0;
    _scrollView.bouncesZoom = YES;
    _scrollView.showsHorizontalScrollIndicator = NO;
    _scrollView.showsVerticalScrollIndicator = NO;
    _scrollView.decelerationRate = UIScrollViewDecelerationRateFast;
    _scrollView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    [self.view addSubview:_scrollView];

    _imageView = [UIImageView new];
    _imageView.contentMode = UIViewContentModeScaleAspectFit;
    _imageView.clipsToBounds = YES;
    TPHDSetPreferredDynamicRange(_imageView, TPHDImageIsHDR(self.photo.fallbackImage) ? kTPHDDynamicRangeHigh : kTPHDDynamicRangeUnspecified);
    _imageView.image = self.photo.fallbackImage;
    [_scrollView addSubview:_imageView];

    UITapGestureRecognizer *doubleTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleDoubleTap:)];
    doubleTap.numberOfTapsRequired = 2;
    [_scrollView addGestureRecognizer:doubleTap];

    UITapGestureRecognizer *singleTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleSingleTap:)];
    singleTap.numberOfTapsRequired = 1;
    [singleTap requireGestureRecognizerToFail:doubleTap];
    [_scrollView addGestureRecognizer:singleTap];

    UIPanGestureRecognizer *dismissPan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleDismissPan:)];
    dismissPan.delegate = self;
    [_scrollView addGestureRecognizer:dismissPan];
    [_scrollView.panGestureRecognizer requireGestureRecognizerToFail:dismissPan];

    [self buildChrome];

    // If the HD image is already warm in memory cache, show it synchronously on frame 0 with zero flash.
    NSString *ck = self.photo.cacheKey;
    TPHDImageResult *memHit = (!self.initialForceReload && ck.length)
        ? [[TPHDImageManager shared] cachedMemoryResultForPhotoKey:ck]
        : nil;
    if (memHit && memHit.image) {
        TPHDSetPreferredDynamicRange(_imageView, (memHit.isHDR || TPHDImageIsHDR(memHit.image)) ? kTPHDDynamicRangeHigh : kTPHDDynamicRangeUnspecified);
        _imageView.image = memHit.image;
        _latestResult = memHit;
        _hasLoadedResult = YES;
        [self layoutImageForCurrentBoundsResetZoom:YES];
        [self updateStatusForResult:memHit];
        if (self.onLoaded) self.onLoaded(memHit);
    } else {
        [self layoutImageForCurrentBoundsResetZoom:YES];
        [self startLoadingForceReload:self.initialForceReload];
    }
}

- (UIButton *)viewerCircleButtonWithSymbol:(NSString *)symbol action:(SEL)action accessibility:(NSString *)label {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
    b.frame = CGRectMake(0, 0, 36, 36);
    b.layer.cornerRadius = 18;
    b.layer.borderWidth = 0.5;
    b.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.25].CGColor;
    b.clipsToBounds = YES;
    UIVisualEffectView *blur = [[UIVisualEffectView alloc]
        initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark]];
    blur.frame = b.bounds;
    blur.userInteractionEnabled = NO;
    blur.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [b addSubview:blur];
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:14 weight:UIImageSymbolWeightSemibold];
    UIImage *img = [UIImage systemImageNamed:symbol withConfiguration:cfg];
    UIImageView *iv = [[UIImageView alloc] initWithFrame:b.bounds];
    iv.image = [img imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
    iv.tintColor = UIColor.whiteColor;
    iv.contentMode = UIViewContentModeCenter;
    iv.userInteractionEnabled = NO;
    [b addSubview:iv];
    b.accessibilityLabel = label;
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (void)buildChrome {
    _topBar = [UIView new];
    _topBar.backgroundColor = UIColor.clearColor;
    [self.view addSubview:_topBar];

    _closeBtn = [self viewerCircleButtonWithSymbol:@"xmark" action:@selector(closeTapped) accessibility:TPL(@"Close")];
    [_topBar addSubview:_closeBtn];

    _reloadBtn = [self viewerCircleButtonWithSymbol:@"arrow.clockwise" action:@selector(reloadTapped) accessibility:TPL(@"Reload HD Image")];
    [_topBar addSubview:_reloadBtn];

    _statusPill = [[UIVisualEffectView alloc]
        initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemMaterialDark]];
    _statusPill.layer.cornerRadius = 17;
    _statusPill.layer.cornerCurve = kCACornerCurveContinuous;
    _statusPill.clipsToBounds = YES;
    _statusPill.layer.borderWidth = 0.5;
    _statusPill.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.18].CGColor;
    [self.view addSubview:_statusPill];

    _spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    _spinner.color = UIColor.whiteColor;
    _spinner.transform = CGAffineTransformMakeScale(0.75, 0.75);
    _spinner.hidesWhenStopped = YES;
    [_statusPill.contentView addSubview:_spinner];

    _statusLabel = [UILabel new];
    _statusLabel.font = [UIFont monospacedDigitSystemFontOfSize:13 weight:UIFontWeightMedium];
    _statusLabel.textColor = UIColor.whiteColor;
    _statusLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [_statusPill.contentView addSubview:_statusLabel];

    _retryBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [_retryBtn setTitle:TPL(@"Retry") forState:UIControlStateNormal];
    _retryBtn.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    [_retryBtn setTitleColor:[TPUI accentOnDark] forState:UIControlStateNormal];
    [_retryBtn addTarget:self action:@selector(reloadTapped) forControlEvents:UIControlEventTouchUpInside];
    _retryBtn.hidden = YES;
    [_statusPill.contentView addSubview:_retryBtn];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    UIEdgeInsets safe = self.view.safeAreaInsets;
    CGFloat w = self.view.bounds.size.width;
    CGFloat h = self.view.bounds.size.height;

    _topBar.frame = CGRectMake(0, safe.top, w, 52);
    BOOL rtl = self.view.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft;
    if (rtl) {
        _closeBtn.frame = CGRectMake(w - 16 - 36, 8, 36, 36);
        _reloadBtn.frame = CGRectMake(16, 8, 36, 36);
    } else {
        _closeBtn.frame = CGRectMake(16, 8, 36, 36);
        _reloadBtn.frame = CGRectMake(w - 16 - 36, 8, 36, 36);
    }

    if (!CGSizeEqualToSize(_lastLayoutSize, _scrollView.bounds.size)) {
        _lastLayoutSize = _scrollView.bounds.size;
        _scrollView.transform = CGAffineTransformIdentity;
        if (!_isDismissing) _backdropView.alpha = 1.0;
        [self layoutImageForCurrentBoundsResetZoom:YES];
    }
    [self layoutStatusPill];
    (void)h;
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    if (self.isBeingDismissed) {
        [self cancelActiveLoad];
        self.onLoaded = nil;
    }
}

- (void)cancelActiveLoad {
    _requestGeneration++;
    if (_loadToken) {
        [[TPHDImageManager shared] cancelToken:_loadToken];
        _loadToken = nil;
    }
}

- (void)layoutImageForCurrentBoundsResetZoom:(BOOL)resetZoom {
    CGSize bounds = _scrollView.bounds.size;
    if (bounds.width <= 0 || bounds.height <= 0) return;

    UIImage *img = _imageView.image;
    CGSize px = [TPHDLightboxHelper pixelSizeOfImage:img];
    if (px.width <= 0 || px.height <= 0) {
        _imageView.frame = CGRectMake(0, 0, bounds.width, bounds.height);
        _scrollView.contentSize = bounds;
        _scrollView.zoomScale = 1.0;
        _scrollView.contentInset = UIEdgeInsetsZero;
        return;
    }

    CGFloat ratio = px.width / px.height;
    CGSize fit;
    if (bounds.width / bounds.height > ratio) {
        fit = CGSizeMake(bounds.height * ratio, bounds.height);
    } else {
        fit = CGSizeMake(bounds.width, bounds.width / ratio);
    }

    if (resetZoom) {
        _scrollView.zoomScale = 1.0;
        _imageView.frame = CGRectMake(0, 0, fit.width, fit.height);
        _scrollView.contentSize = fit;
    }
    _currentImageAspect = px;

    CGFloat screenScale = self.traitCollection.displayScale > 0 ? self.traitCollection.displayScale : UIScreen.mainScreen.scale;
    CGFloat nativeZoom = MAX(px.width / MAX(fit.width * screenScale, 1.0),
                             px.height / MAX(fit.height * screenScale, 1.0));
    CGFloat fillZoom = MAX(bounds.width / MAX(fit.width, 1.0),
                           bounds.height / MAX(fit.height, 1.0));
    _fillZoomScale = fillZoom;
    _scrollView.maximumZoomScale = MIN(MAX(MAX(nativeZoom * 2.0, fillZoom * 1.5), 4.0), 12.0);
    [self updateScrollViewInsets];
    if (resetZoom) {
        _scrollView.contentOffset = CGPointMake(-_scrollView.contentInset.left, -_scrollView.contentInset.top);
    }
}

- (void)updateScrollViewInsets {
    CGSize bounds = _scrollView.bounds.size;
    CGSize content = _scrollView.contentSize;
    CGFloat padX = MAX(0, (bounds.width - content.width) * 0.5);
    CGFloat padY = MAX(0, (bounds.height - content.height) * 0.5);
    _scrollView.contentInset = UIEdgeInsetsMake(padY, padX, padY, padX);
}

- (void)layoutStatusPill {
    CGFloat maxW = self.view.bounds.size.width - 32;
    CGFloat h = 34;
    CGFloat pad = 14;
    CGFloat x = pad;

    if (!_spinner.isHidden) {
        _spinner.frame = CGRectMake(x, (h - 18) / 2, 18, 18);
        x += 24;
    }
    CGFloat retryW = 0;
    if (!_retryBtn.hidden) {
        [_retryBtn sizeToFit];
        retryW = ceil(_retryBtn.bounds.size.width) + 12;
    }
    CGFloat availText = MAX(40, maxW - x - pad - retryW);
    CGSize ts = [_statusLabel sizeThatFits:CGSizeMake(availText, h)];
    CGFloat tw = MIN(ceil(ts.width), availText);
    _statusLabel.frame = CGRectMake(x, 0, tw, h);
    x += tw;

    if (!_retryBtn.hidden) {
        _retryBtn.frame = CGRectMake(x + 10, 0, retryW - 10, h);
        x += retryW;
    }
    CGFloat pw = MIN(maxW, x + pad);
    CGFloat y = self.view.bounds.size.height - self.view.safeAreaInsets.bottom - h - 20;
    _statusPill.frame = CGRectMake((self.view.bounds.size.width - pw) / 2, y, pw, h);
}

- (NSString *)indexPrefix {
    if (self.photo.photoCount > 1 && self.photo.photoIndex > 0) {
        return [NSString stringWithFormat:@"%ld/%ld · ", (long)self.photo.photoIndex, (long)self.photo.photoCount];
    }
    return @"";
}

- (void)updateStatusForLoading {
    _loading = YES;
    _reloadBtn.enabled = NO;
    _reloadBtn.alpha = 0.5;
    _retryBtn.hidden = YES;
    [_spinner startAnimating];

    CGSize px = [TPHDLightboxHelper pixelSizeOfImage:_imageView.image];
    NSString *prefix = [self indexPrefix];
    if (px.width > 0 && px.height > 0) {
        _statusLabel.text = [NSString stringWithFormat:@"%@%@ · %.0f × %.0f",
                             prefix, TPL(@"Loading HD…"), px.width, px.height];
    } else {
        _statusLabel.text = [NSString stringWithFormat:@"%@%@", prefix, TPL(@"Loading HD…")];
    }
    _statusLabel.textColor = UIColor.whiteColor;
    [self layoutStatusPill];
}

- (void)updateStatusForResult:(TPHDImageResult *)res {
    _loading = NO;
    _reloadBtn.enabled = YES;
    _reloadBtn.alpha = 1.0;
    [_spinner stopAnimating];

    NSString *prefix = [self indexPrefix];
    if (res.image) {
        _retryBtn.hidden = YES;
        NSString *tag = res.isUpgraded ? TPL(@"HD") : TPL(@"Original");
        NSString *hdrTag = res.isHDR ? @" · HDR" : @"";
        NSMutableString *text = [NSMutableString stringWithFormat:@"%@%@%@ · %ld × %ld",
                                 prefix, tag, hdrTag, (long)res.pixelWidth, (long)res.pixelHeight];
        if (res.fileBytes > 0) [text appendFormat:@" · %@", TPHDFormatBytes(res.fileBytes)];
        NSMutableAttributedString *attr = [[NSMutableAttributedString alloc]
            initWithString:text
                attributes:@{ NSFontAttributeName: _statusLabel.font,
                              NSForegroundColorAttributeName: UIColor.whiteColor }];
        if (res.isUpgraded) {
            NSRange r = [text rangeOfString:tag options:0 range:NSMakeRange(prefix.length, text.length - prefix.length)];
            if (r.location != NSNotFound) {
                [attr addAttribute:NSForegroundColorAttributeName value:[TPUI accentOnDark] range:r];
                [attr addAttribute:NSFontAttributeName value:[UIFont monospacedDigitSystemFontOfSize:13 weight:UIFontWeightBold] range:r];
            }
        }
        _statusLabel.attributedText = attr;
    } else {
        _retryBtn.hidden = NO;
        CGSize px = [TPHDLightboxHelper pixelSizeOfImage:_imageView.image];
        if (px.width > 0 && px.height > 0) {
            _statusLabel.text = [NSString stringWithFormat:@"%@%@ · %.0f × %.0f",
                                 prefix, TPL(@"HD unavailable"), px.width, px.height];
        } else {
            _statusLabel.text = [NSString stringWithFormat:@"%@%@", prefix, TPL(@"HD unavailable")];
        }
        _statusLabel.textColor = [UIColor colorWithWhite:1 alpha:0.85];
    }
    [self layoutStatusPill];
}

- (void)startLoadingForceReload:(BOOL)forceReload {
    [self cancelActiveLoad];
    NSUInteger gen = _requestGeneration;
    [self updateStatusForLoading];

    __weak typeof(self) weak = self;
    _loadToken = [[TPHDImageManager shared] loadHDForPhoto:self.photo forceReload:forceReload completion:^(TPHDImageResult *result) {
        typeof(self) s = weak;
        if (!s || s.isBeingDismissed || s->_isDismissing || s->_requestGeneration != gen) return;
        s->_loadToken = nil;
        s->_latestResult = result;
        if (result.image) {
            BOOL hadImage = s->_imageView.image != nil;
            CGSize oldPx = s->_currentImageAspect;
            CGSize newPx = CGSizeMake(result.pixelWidth, result.pixelHeight);
            BOOL sameAspect = hadImage && oldPx.width > 0 && oldPx.height > 0 && newPx.width > 0 && newPx.height > 0 &&
                              fabs((newPx.width / newPx.height) - (oldPx.width / oldPx.height)) / (oldPx.width / oldPx.height) < 0.05;
            NSInteger targetRange = (result.isHDR || TPHDImageIsHDR(result.image))
                ? kTPHDDynamicRangeHigh
                : kTPHDDynamicRangeUnspecified;
            if (sameAspect) {
                // Keep exact zoom scale and pan offset while crossfading to full resolution.
                TPHDSetPreferredDynamicRange(s->_imageView, targetRange);
                [UIView transitionWithView:s->_imageView
                                  duration:0.22
                                   options:UIViewAnimationOptionTransitionCrossDissolve | UIViewAnimationOptionAllowUserInteraction
                                animations:^{ s->_imageView.image = result.image; }
                                completion:nil];
                [s layoutImageForCurrentBoundsResetZoom:NO];
            } else {
                TPHDSetPreferredDynamicRange(s->_imageView, targetRange);
                s->_imageView.image = result.image;
                [s layoutImageForCurrentBoundsResetZoom:YES];
            }
            s->_hasLoadedResult = YES;
            if (s.onLoaded) s.onLoaded(result);
        }
        [s updateStatusForResult:result];
    }];
}

#pragma mark Actions & Gestures

- (void)closeTapped {
    if (_isDismissing) return;
    _isDismissing = YES;
    [self cancelActiveLoad];
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)reloadTapped {
    if (_loading || _isDismissing) return;
    [TPUI hapticLight];
    [self startLoadingForceReload:YES];
}

- (void)handleSingleTap:(UITapGestureRecognizer *)g {
    if (_isDismissing) return;
    _chromeHidden = !_chromeHidden;
    CGFloat alpha = _chromeHidden ? 0.0 : 1.0;
    [UIView animateWithDuration:0.2 animations:^{
        self->_topBar.alpha = alpha;
        self->_statusPill.alpha = alpha;
        [self setNeedsStatusBarAppearanceUpdate];
    }];
}

- (void)handleDoubleTap:(UITapGestureRecognizer *)g {
    if (!_imageView.image || _isDismissing) return;
    if (_scrollView.zoomScale > 1.05) {
        [_scrollView setZoomScale:1.0 animated:YES];
        return;
    }
    CGFloat preferred = MAX(2.75, MIN(_fillZoomScale > 1.2 ? _fillZoomScale : 2.75, 5.0));
    CGFloat target = MIN(_scrollView.maximumZoomScale, preferred);
    CGPoint pt = [g locationInView:_imageView];
    pt.x = MIN(MAX(0, pt.x), _imageView.bounds.size.width);
    pt.y = MIN(MAX(0, pt.y), _imageView.bounds.size.height);
    CGSize sz = CGSizeMake(_scrollView.bounds.size.width / target, _scrollView.bounds.size.height / target);
    CGRect rect = CGRectMake(pt.x - sz.width / 2, pt.y - sz.height / 2, sz.width, sz.height);
    [_scrollView zoomToRect:rect animated:YES];
}

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)g {
    if (_isDismissing) return NO;
    if (![g isKindOfClass:[UIPanGestureRecognizer class]]) return YES;
    if (_scrollView.zoomScale > 1.01) return NO;
    CGPoint v = [(UIPanGestureRecognizer *)g velocityInView:self.view];
    return v.y > 0 && fabs(v.y) > fabs(v.x);
}

- (void)handleDismissPan:(UIPanGestureRecognizer *)g {
    if (_isDismissing) return;
    CGPoint t = [g translationInView:self.view];
    CGPoint v = [g velocityInView:self.view];
    CGFloat progress = MIN(1.0, MAX(0.0, t.y / 280.0));

    if (g.state == UIGestureRecognizerStateBegan || g.state == UIGestureRecognizerStateChanged) {
        CGFloat scale = 1.0 - progress * 0.16;
        _scrollView.transform = CGAffineTransformConcat(CGAffineTransformMakeScale(scale, scale),
                                                        CGAffineTransformMakeTranslation(t.x * 0.5, MAX(0, t.y)));
        _backdropView.alpha = 1.0 - progress * 0.75;
        if (!_chromeHidden) {
            CGFloat chromeA = MAX(0.0, 1.0 - progress * 3.0);
            _topBar.alpha = chromeA;
            _statusPill.alpha = chromeA;
        }
    } else {
        if (g.state == UIGestureRecognizerStateEnded && (t.y > 110 || v.y > 700)) {
            _isDismissing = YES;
            [self cancelActiveLoad];
            [UIView animateWithDuration:0.2 animations:^{
                self->_scrollView.alpha = 0;
                self->_backdropView.alpha = 0;
                self->_topBar.alpha = 0;
                self->_statusPill.alpha = 0;
            } completion:^(BOOL f) {
                [self dismissViewControllerAnimated:NO completion:nil];
            }];
        } else {
            [UIView animateWithDuration:0.28 delay:0 usingSpringWithDamping:0.82 initialSpringVelocity:0.4 options:0 animations:^{
                self->_scrollView.transform = CGAffineTransformIdentity;
                self->_backdropView.alpha = 1.0;
                if (!self->_chromeHidden) {
                    self->_topBar.alpha = 1.0;
                    self->_statusPill.alpha = 1.0;
                }
            } completion:nil];
        }
    }
}

#pragma mark UIScrollViewDelegate

- (UIView *)viewForZoomingInScrollView:(UIScrollView *)scrollView { return _imageView; }
- (void)scrollViewDidZoom:(UIScrollView *)scrollView { [self updateScrollViewInsets]; }

@end

#pragma mark - Lightbox UI Helpers & Non-Destructive Overlay

@interface TPHDOverlayImageView : UIImageView
@end
@implementation TPHDOverlayImageView
@end

static const void *kTPHDBtnLabelKey = &kTPHDBtnLabelKey;
static const void *kTPHDBtnSpinnerKey = &kTPHDBtnSpinnerKey;
static const void *kTPHDOverlayViewKey = &kTPHDOverlayViewKey;
static const void *kTPHDOverlayPhotoKey = &kTPHDOverlayPhotoKey;
static const void *kTPHDResBadgeKey = &kTPHDResBadgeKey;

@implementation TPHDLightboxHelper

+ (BOOL)isImageHDR:(UIImage *)image {
    return TPHDImageIsHDR(image);
}

+ (CGSize)pixelSizeOfImage:(UIImage *)image {
    if (!image) return CGSizeZero;
    CGImageRef cg = image.CGImage;
    if (cg) {
        CGFloat w = (CGFloat)CGImageGetWidth(cg);
        CGFloat h = (CGFloat)CGImageGetHeight(cg);
        UIImageOrientation o = image.imageOrientation;
        if (o == UIImageOrientationLeft || o == UIImageOrientationRight ||
            o == UIImageOrientationLeftMirrored || o == UIImageOrientationRightMirrored) {
            return CGSizeMake(h, w);
        }
        return CGSizeMake(w, h);
    }
    return CGSizeMake(round(image.size.width * image.scale), round(image.size.height * image.scale));
}

+ (UIButton *)hdButtonWithDiameter:(CGFloat)diameter
                             onTap:(void (^)(void))tap
                         menuItems:(NSArray<TPMenuItem *> *)menuItems {
    UIView *glyph = [[UIView alloc] initWithFrame:CGRectMake(0, 0, diameter, diameter)];
    glyph.userInteractionEnabled = NO;

    UILabel *label = [[UILabel alloc] initWithFrame:glyph.bounds];
    label.text = @"HD";
    label.textAlignment = NSTextAlignmentCenter;
    label.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightHeavy];
    label.textColor = UIColor.whiteColor;
    label.userInteractionEnabled = NO;
    [glyph addSubview:label];

    UIActivityIndicatorView *sp = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    sp.color = UIColor.whiteColor;
    sp.transform = CGAffineTransformMakeScale(0.68, 0.68);
    sp.center = CGPointMake(diameter / 2, diameter / 2);
    sp.hidesWhenStopped = YES;
    sp.userInteractionEnabled = NO;
    [glyph addSubview:sp];

    UIButton *b = [TPUI circleButtonWithCustomView:glyph diameter:diameter onTap:tap menuItems:menuItems];
    b.accessibilityLabel = TPL(@"View HD Image");
    objc_setAssociatedObject(b, kTPHDBtnLabelKey, label, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(b, kTPHDBtnSpinnerKey, sp, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return b;
}

+ (void)setButton:(UIButton *)button state:(TPHDButtonState)state {
    if (!button) return;
    UILabel *label = objc_getAssociatedObject(button, kTPHDBtnLabelKey);
    UIActivityIndicatorView *sp = objc_getAssociatedObject(button, kTPHDBtnSpinnerKey);
    if (!label || !sp) return;
    if (state == TPHDButtonStateLoading) {
        label.hidden = YES;
        [sp startAnimating];
    } else if (state == TPHDButtonStateReady) {
        [sp stopAnimating];
        label.hidden = NO;
        label.textColor = [TPUI accentOnDark];
    } else {
        [sp stopAnimating];
        label.hidden = NO;
        label.textColor = UIColor.whiteColor;
    }
}

+ (BOOL)applyOverlayImage:(UIImage *)hdImage
                 hasAlpha:(BOOL)hasAlpha
                 photoKey:(NSString *)photoKey
          toNativeImgView:(UIImageView *)nativeImageView
                 animated:(BOOL)animated {
    if (!hdImage || !photoKey.length || !nativeImageView || !nativeImageView.window) return NO;
    CGFloat bw = nativeImageView.bounds.size.width, bh = nativeImageView.bounds.size.height;
    if ((bw < 50 && bh < 50) || MIN(bw, bh) < 12) return NO;
    if (hasAlpha) return NO;
    // Never downgrade a native HDR image to an SDR overlay.
    BOOL hdIsHDR = TPHDImageIsHDR(hdImage);
    if (TPHDImageIsHDR(nativeImageView.image) && !hdIsHDR) return NO;

    CGSize hdPx = [self pixelSizeOfImage:hdImage];
    if (hdPx.width <= 0 || hdPx.height <= 0) return NO;

    if (nativeImageView.image) {
        CGSize natPx = [self pixelSizeOfImage:nativeImageView.image];
        if (natPx.width > 0 && natPx.height > 0) {
            double natArea = natPx.width * natPx.height;
            double hdArea = hdPx.width * hdPx.height;
            if (hdArea <= natArea * 1.02) return NO;
            double natRatio = natPx.width / natPx.height;
            double hdRatio = hdPx.width / hdPx.height;
            if (fabs(hdRatio - natRatio) / MAX(natRatio, 0.01) > 0.04) return NO;
        }
    }

    UIImageView *overlay = objc_getAssociatedObject(nativeImageView, kTPHDOverlayViewKey);
    BOOL isNew = NO;
    if (!overlay) {
        overlay = [[TPHDOverlayImageView alloc] initWithFrame:nativeImageView.bounds];
        overlay.userInteractionEnabled = NO;
        overlay.backgroundColor = UIColor.clearColor;
        overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        objc_setAssociatedObject(nativeImageView, kTPHDOverlayViewKey, overlay, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        isNew = YES;
    }
    overlay.frame = nativeImageView.bounds;
    overlay.contentMode = nativeImageView.contentMode;
    overlay.clipsToBounds = nativeImageView.clipsToBounds;
    overlay.layer.contentsRect = nativeImageView.layer.contentsRect;
    overlay.layer.cornerRadius = nativeImageView.layer.cornerRadius;
    overlay.layer.cornerCurve = nativeImageView.layer.cornerCurve;
    TPHDSetPreferredDynamicRange(overlay, hdIsHDR ? kTPHDDynamicRangeHigh : kTPHDDynamicRangeUnspecified);
    if (overlay.superview != nativeImageView) {
        // Index 0 sits directly above IGImageView's backing image layer and beneath any Threads subviews.
        [nativeImageView insertSubview:overlay atIndex:0];
    }

    NSString *prevKey = objc_getAssociatedObject(nativeImageView, kTPHDOverlayPhotoKey);
    objc_setAssociatedObject(nativeImageView, kTPHDOverlayPhotoKey, photoKey, OBJC_ASSOCIATION_COPY_NONATOMIC);

    if (animated && (isNew || ![prevKey isEqualToString:photoKey] || overlay.alpha < 0.99)) {
        overlay.image = hdImage;
        overlay.alpha = 0;
        [UIView animateWithDuration:0.22
                              delay:0
                            options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionCurveEaseOut
                         animations:^{ overlay.alpha = 1.0; }
                         completion:nil];
    } else {
        overlay.image = hdImage;
        overlay.alpha = 1.0;
    }
    return YES;
}

+ (void)syncOverlayLayoutInNativeImgView:(UIImageView *)nativeImageView {
    if (!nativeImageView) return;
    UIImageView *overlay = objc_getAssociatedObject(nativeImageView, kTPHDOverlayViewKey);
    if (!overlay) return;
    if (!CGRectEqualToRect(overlay.frame, nativeImageView.bounds)) overlay.frame = nativeImageView.bounds;
    if (overlay.contentMode != nativeImageView.contentMode) overlay.contentMode = nativeImageView.contentMode;
    if (overlay.clipsToBounds != nativeImageView.clipsToBounds) overlay.clipsToBounds = nativeImageView.clipsToBounds;
    if (!CGRectEqualToRect(overlay.layer.contentsRect, nativeImageView.layer.contentsRect)) overlay.layer.contentsRect = nativeImageView.layer.contentsRect;
    if (fabs(overlay.layer.cornerRadius - nativeImageView.layer.cornerRadius) > 0.1) overlay.layer.cornerRadius = nativeImageView.layer.cornerRadius;
    if (overlay.layer.cornerCurve != nativeImageView.layer.cornerCurve) overlay.layer.cornerCurve = nativeImageView.layer.cornerCurve;
    NSInteger wantRange = TPHDImageIsHDR(overlay.image) ? kTPHDDynamicRangeHigh : kTPHDDynamicRangeUnspecified;
    if (TPHDGetPreferredDynamicRange(overlay) != wantRange) TPHDSetPreferredDynamicRange(overlay, wantRange);
}

+ (void)removeOverlayFromNativeImgView:(UIImageView *)nativeImageView {
    if (!nativeImageView) return;
    UIImageView *overlay = objc_getAssociatedObject(nativeImageView, kTPHDOverlayViewKey);
    if (overlay) {
        overlay.image = nil;
        [overlay removeFromSuperview];
        objc_setAssociatedObject(nativeImageView, kTPHDOverlayViewKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    objc_setAssociatedObject(nativeImageView, kTPHDOverlayPhotoKey, nil, OBJC_ASSOCIATION_COPY_NONATOMIC);
}

+ (BOOL)hasActiveOverlayForPhotoKey:(NSString *)photoKey inNativeImgView:(UIImageView *)nativeImageView {
    if (!photoKey.length || !nativeImageView) return NO;
    UIImageView *overlay = objc_getAssociatedObject(nativeImageView, kTPHDOverlayViewKey);
    NSString *key = objc_getAssociatedObject(nativeImageView, kTPHDOverlayPhotoKey);
    return overlay && overlay.superview == nativeImageView && overlay.image != nil && [key isEqualToString:photoKey];
}

+ (BOOL)isOverlayImageView:(UIView *)view {
    return [view isKindOfClass:[TPHDOverlayImageView class]];
}

+ (void)showResolutionBadgeInView:(UIView *)container
                           result:(TPHDImageResult *)result
                            photo:(TPHDPhotoDescriptor *)photo {
    if (!container || !container.window || !result || !result.image) return;
    UIView *old = objc_getAssociatedObject(container, kTPHDResBadgeKey);
    if (old) [old removeFromSuperview];

    UIVisualEffectView *pill = [[UIVisualEffectView alloc]
        initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemMaterialDark]];
    pill.userInteractionEnabled = NO;
    pill.layer.cornerRadius = 14;
    pill.layer.cornerCurve = kCACornerCurveContinuous;
    pill.clipsToBounds = YES;
    pill.layer.borderWidth = 0.5;
    pill.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.18].CGColor;

    NSString *prefix = (photo && photo.photoCount > 1 && photo.photoIndex > 0)
        ? [NSString stringWithFormat:@"%ld/%ld · ", (long)photo.photoIndex, (long)photo.photoCount]
        : @"";
    NSString *tag = result.isUpgraded ? TPL(@"HD") : TPL(@"Original");
    NSString *hdrTag = result.isHDR ? @" · HDR" : @"";
    NSMutableString *text = [NSMutableString stringWithFormat:@"%@%@%@ · %ld × %ld",
                             prefix, tag, hdrTag, (long)result.pixelWidth, (long)result.pixelHeight];
    if (result.fileBytes > 0) [text appendFormat:@" · %@", TPHDFormatBytes(result.fileBytes)];

    UILabel *l = [UILabel new];
    l.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightMedium];
    NSMutableAttributedString *attr = [[NSMutableAttributedString alloc]
        initWithString:text
            attributes:@{ NSFontAttributeName: l.font, NSForegroundColorAttributeName: UIColor.whiteColor }];
    if (result.isUpgraded) {
        NSRange r = [text rangeOfString:tag options:0 range:NSMakeRange(prefix.length, text.length - prefix.length)];
        if (r.location != NSNotFound) {
            [attr addAttribute:NSForegroundColorAttributeName value:[TPUI accentOnDark] range:r];
            [attr addAttribute:NSFontAttributeName value:[UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightBold] range:r];
        }
    }
    l.attributedText = attr;
    l.lineBreakMode = NSLineBreakByTruncatingTail;
    CGFloat maxW = MAX(80, container.bounds.size.width - 32);
    CGSize ts = [l sizeThatFits:CGSizeMake(MAX(40, maxW - 24), 28)];
    CGFloat w = MIN(maxW, ceil(ts.width) + 24), h = 28;
    l.frame = CGRectMake(12, 0, MAX(20, w - 24), h);
    [pill.contentView addSubview:l];

    CGFloat y = container.bounds.size.height - container.safeAreaInsets.bottom - h - 72;
    CGRect frame = CGRectMake((container.bounds.size.width - w) / 2, y, w, h);

    UIView *wrapper = pill;
    if ([TPPrefs boolForKey:TPKeyHideInCaptures]) {
        UIView *secure = TPCaptureProtectedView();
        if (secure) {
            secure.frame = frame;
            pill.frame = secure.bounds;
            [secure addSubview:pill];
            wrapper = secure;
        } else {
            pill.frame = frame;
        }
    } else {
        pill.frame = frame;
    }
    wrapper.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin | UIViewAutoresizingFlexibleTopMargin;

    wrapper.alpha = 0;
    wrapper.transform = CGAffineTransformMakeTranslation(0, 8);
    [container addSubview:wrapper];
    objc_setAssociatedObject(container, kTPHDResBadgeKey, wrapper, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    [UIView animateWithDuration:0.22 delay:0 options:UIViewAnimationOptionAllowUserInteraction animations:^{
        wrapper.alpha = 1.0;
        wrapper.transform = CGAffineTransformIdentity;
    } completion:nil];

    __weak UIView *weakWrap = wrapper;
    __weak UIView *weakContainer = container;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        UIView *w = weakWrap;
        if (!w || !w.superview) return;
        [UIView animateWithDuration:0.25 delay:0 options:UIViewAnimationOptionAllowUserInteraction animations:^{
            w.alpha = 0;
        } completion:^(BOOL f) {
            [w removeFromSuperview];
            UIView *c = weakContainer;
            if (c && objc_getAssociatedObject(c, kTPHDResBadgeKey) == w) {
                objc_setAssociatedObject(c, kTPHDResBadgeKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
        }];
    });
}

@end
