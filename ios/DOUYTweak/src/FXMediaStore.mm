#import "FXCommon.h"
#import "FXLicense.h"
#import <string.h>

@interface FXMediaStore (AudioCopy)
- (NSUInteger)copyAudioBytesLocked:(void *)destination maxBytes:(NSUInteger)maxBytes;
@end

NSString *const FXStatusDidChangeNotification = @"FXStatusDidChangeNotification";

/// 直播麦大约 40ms。再短会卡；整段丢掉会有杂音。真正追赶用轻微变速，不在这里跳切。
static const NSUInteger kLiveMaxBytes = 48000 * 4 * 80 / 1000;
static const NSUInteger kLiveKeepBytes = 48000 * 4 * 40 / 1000;
static const NSUInteger kMonitorMaxBytes = 48000 * 4 / 2;

static void FXTrimLiveAudioLocked(NSMutableData *audio, int64_t *audioPtsMs)
{
    if (audio == NULL || audioPtsMs == NULL || audio.length <= kLiveMaxBytes)
    {
        return;
    }
    NSUInteger drop = audio.length - kLiveKeepBytes;
    drop -= (drop % 4);
    if (drop > 0 && drop <= audio.length)
    {
        [audio replaceBytesInRange:NSMakeRange(0, drop) withBytes:NULL length:0];
        *audioPtsMs += (int64_t)(drop / 4) * 1000 / 48000;
    }
}

@implementation FXMediaStore
{
    NSLock *_lock;
    CVPixelBufferRef _videoBuffer;
    CVPixelBufferRef _videoQueue[4];
    int64_t _videoPtsQueue[4];
    int64_t _videoSeqQueue[4];
    int64_t _videoSeqCounter;   // FIFO 环形缓冲：每帧只呈现一次（纯 C，避免 CF 对象走 ARC 桥接）
    int _videoQueueCount;
    int64_t _videoPtsMs;
    NSLock *_audioLock;
    NSMutableData *_audio;
    NSMutableData *_monitor;
    BOOL _monitorEnabled;
    int64_t _audioPtsMs;
    BOOL _announcedAudio;
    NSString *_statusText;
}

+ (instancetype)shared
{
    static FXMediaStore *store = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        store = [[FXMediaStore alloc] init];
    });
    return store;
}

- (instancetype)init
{
    if ((self = [super init]))
    {
        _lock = [[NSLock alloc] init];
        _audioLock = [[NSLock alloc] init];
        _audio = [[NSMutableData alloc] initWithCapacity:64 * 1024];
        _monitor = [[NSMutableData alloc] initWithCapacity:64 * 1024];
        _mode = FXSourceModeRealCamera;
        _micMuted = YES;
        _statusText = @"兜鱼 · 真实摄像头";
        _rotation = 0;
    }
    return self;
}

- (void)dealloc
{
    if (_videoBuffer)
    {
        CVPixelBufferRelease(_videoBuffer);
        _videoBuffer = NULL;
    }
}

- (BOOL)isReplacingVideo
{
    return self.mode != FXSourceModeRealCamera && [[FXLicense shared] isAuthorized];
}

- (BOOL)isReplacingAudio
{
    // 麦克风开关默认是关。关着的时候，不管是不是真实摄像头，都不把手机麦送进直播。
    return (self.micMuted || self.audioReplaceEnabled) && [[FXLicense shared] isAuthorized];
}

static BOOL FXCopyRows(const uint8_t *source, size_t sourceStride,
                        uint8_t *destination, size_t destinationStride,
                        size_t width, size_t height, size_t bytesPerPixel)
{
    if (source == NULL || destination == NULL || width == 0 || height == 0 || bytesPerPixel == 0)
    {
        return NO;
    }

    size_t row = width * bytesPerPixel;
    if (row > sourceStride)
    {
        row = sourceStride;
    }
    if (row > destinationStride)
    {
        row = destinationStride;
    }
    for (size_t y = 0; y < height; y++)
    {
        memcpy(destination + y * destinationStride, source + y * sourceStride, row);
    }
    return YES;
}

/// 解码帧在 GPU 上。采集回调里再锁它，会把摄像头节拍拖乱。
/// 在解码线程上先抄进一块普通内存，采集回调只做内存拷贝。
static CVPixelBufferRef FXMaterializeReadable(CVPixelBufferRef source)
{
    if (source == NULL)
    {
        return NULL;
    }

    size_t width = CVPixelBufferGetWidth(source);
    size_t height = CVPixelBufferGetHeight(source);
    OSType format = CVPixelBufferGetPixelFormatType(source);
    if (width == 0 || height == 0 || format == 0)
    {
        return NULL;
    }

    NSDictionary *attributes = @{
        (id)kCVPixelBufferCGImageCompatibilityKey : @YES,
        (id)kCVPixelBufferCGBitmapContextCompatibilityKey : @YES,
    };
    CVPixelBufferRef destination = NULL;
    if (CVPixelBufferCreate(kCFAllocatorDefault, width, height, format,
                            (__bridge CFDictionaryRef)attributes, &destination) != kCVReturnSuccess ||
        destination == NULL)
    {
        return NULL;
    }

    CVReturn sourceLock = CVPixelBufferLockBaseAddress(source, kCVPixelBufferLock_ReadOnly);
    CVReturn destinationLock = CVPixelBufferLockBaseAddress(destination, 0);
    if (sourceLock != kCVReturnSuccess || destinationLock != kCVReturnSuccess)
    {
        if (sourceLock == kCVReturnSuccess)
        {
            CVPixelBufferUnlockBaseAddress(source, kCVPixelBufferLock_ReadOnly);
        }
        if (destinationLock == kCVReturnSuccess)
        {
            CVPixelBufferUnlockBaseAddress(destination, 0);
        }
        CVPixelBufferRelease(destination);
        return NULL;
    }

    BOOL copied = NO;
    size_t sourcePlanes = CVPixelBufferGetPlaneCount(source);
    size_t destinationPlanes = CVPixelBufferGetPlaneCount(destination);
    if (sourcePlanes == 0 && destinationPlanes == 0)
    {
        copied = FXCopyRows((const uint8_t *)CVPixelBufferGetBaseAddress(source),
                            CVPixelBufferGetBytesPerRow(source),
                            (uint8_t *)CVPixelBufferGetBaseAddress(destination),
                            CVPixelBufferGetBytesPerRow(destination),
                            width, height, 4);
    }
    else if (sourcePlanes > 0 && sourcePlanes == destinationPlanes)
    {
        copied = YES;
        for (size_t plane = 0; plane < sourcePlanes; plane++)
        {
            size_t planeWidth = CVPixelBufferGetWidthOfPlane(source, plane);
            size_t sourceStride = CVPixelBufferGetBytesPerRowOfPlane(source, plane);
            size_t bytesPerPixel = planeWidth > 0 ? sourceStride / planeWidth : 1;
            if (bytesPerPixel == 0)
            {
                bytesPerPixel = 1;
            }
            if (!FXCopyRows((const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(source, plane),
                            sourceStride,
                            (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(destination, plane),
                            CVPixelBufferGetBytesPerRowOfPlane(destination, plane),
                            planeWidth,
                            CVPixelBufferGetHeightOfPlane(source, plane),
                            bytesPerPixel))
            {
                copied = NO;
                break;
            }
        }
    }

    CVPixelBufferUnlockBaseAddress(destination, 0);
    CVPixelBufferUnlockBaseAddress(source, kCVPixelBufferLock_ReadOnly);
    if (!copied)
    {
        CVPixelBufferRelease(destination);
        return NULL;
    }
    return destination;
}

- (void)setVideoBuffer:(CVPixelBufferRef)buffer ptsMs:(int64_t)ptsMs
{
    if (buffer == NULL)
    {
        return;
    }

    CVPixelBufferRef stored = FXMaterializeReadable(buffer);
    if (stored == NULL)
    {
        stored = (CVPixelBufferRef)CFRetain(buffer);
    }

    CVPixelBufferRef dropped = NULL;
    CVPixelBufferRef oldLatest = NULL;

    [_lock lock];

    // 队列满：丢掉最旧的一帧，保证延迟有上限（≈100ms）
    if (_videoQueueCount >= 4)
    {
        dropped = _videoQueue[0];
        for (int i = 1; i < _videoQueueCount; i++)
        {
            _videoQueue[i - 1] = _videoQueue[i];
            _videoSeqQueue[i - 1] = _videoSeqQueue[i];
            _videoPtsQueue[i - 1] = _videoPtsQueue[i];
        }
        _videoQueueCount -= 1;
    }

    _videoQueue[_videoQueueCount] = (CVPixelBufferRef)CFRetain(stored);
    _videoSeqCounter += 1;
    _videoSeqQueue[_videoQueueCount] = _videoSeqCounter;
    _videoPtsQueue[_videoQueueCount] = ptsMs;
    _videoQueueCount += 1;

    oldLatest = _videoBuffer;
    _videoBuffer = (CVPixelBufferRef)CFRetain(stored);
    _videoPtsMs = ptsMs;

    [_lock unlock];

    CVPixelBufferRelease(stored);

    if (oldLatest)
    {
        CVPixelBufferRelease(oldLatest);
    }
    if (dropped)
    {
        CVPixelBufferRelease(dropped);
    }
}

- (CVPixelBufferRef)copyNextVideoBufferWithSequence:(int64_t *)outSeq
{
    CVPixelBufferRef result = NULL;
    int64_t poppedSeq = 0;

    [_lock lock];
    if (_videoQueueCount > 0)
    {
        result = _videoQueue[0];
        poppedSeq = _videoSeqQueue[0];
        for (int i = 1; i < _videoQueueCount; i++)
        {
            _videoQueue[i - 1] = _videoQueue[i];
            _videoSeqQueue[i - 1] = _videoSeqQueue[i];
            _videoPtsQueue[i - 1] = _videoPtsQueue[i];
        }
        _videoQueueCount -= 1;
        _videoQueue[_videoQueueCount] = NULL;
    }
    [_lock unlock];

    if (outSeq)
    {
        *outSeq = poppedSeq;
    }
    return result;
}

- (CVPixelBufferRef)copyNextVideoBufferWithPts:(int64_t *)outPtsMs
{
    CVPixelBufferRef result = NULL;
    int64_t poppedPtsMs = 0;

    [_lock lock];
    if (_videoQueueCount > 0)
    {
        result = _videoQueue[0];          // 队列里已持有 +1，直接转移所有权
        poppedPtsMs = _videoPtsQueue[0];
        for (int i = 1; i < _videoQueueCount; i++)
        {
            _videoQueue[i - 1] = _videoQueue[i];
            _videoSeqQueue[i - 1] = _videoSeqQueue[i];
            _videoPtsQueue[i - 1] = _videoPtsQueue[i];
        }
        _videoQueueCount -= 1;
        _videoQueue[_videoQueueCount] = NULL;
    }
    if (outPtsMs)
    {
        *outPtsMs = poppedPtsMs;
    }
    [_lock unlock];

    return result;
}

- (CVPixelBufferRef)copyLatestVideoBufferWithPts:(int64_t *)outPtsMs
{
    [_lock lock];
    CVPixelBufferRef buffer = _videoBuffer;
    if (buffer)
    {
        CFRetain(buffer);
    }
    if (outPtsMs)
    {
        *outPtsMs = _videoPtsMs;
    }
    [_lock unlock];
    return buffer;
}

- (void)invalidateVideo
{
    CVPixelBufferRef buffered[4] = {NULL, NULL, NULL, NULL};
    int bufferedCount = 0;
    CVPixelBufferRef oldLatest = NULL;

    [_lock lock];
    for (int i = 0; i < _videoQueueCount && i < 4; i++)
    {
        buffered[bufferedCount++] = _videoQueue[i];
        _videoQueue[i] = NULL;
    }
    _videoQueueCount = 0;

    oldLatest = _videoBuffer;
    _videoBuffer = NULL;
    [_lock unlock];

    for (int i = 0; i < bufferedCount; i++)
    {
        if (buffered[i])
        {
            CVPixelBufferRelease(buffered[i]);
        }
    }
    if (oldLatest)
    {
        CVPixelBufferRelease(oldLatest);
    }
}

- (void)appendAudio:(NSData *)pcm ptsMs:(int64_t)ptsMs
{
    if (pcm.length == 0)
    {
        return;
    }

    BOOL announce = NO;
    [_audioLock lock];
    if (_audio.length == 0)
    {
        _audioPtsMs = ptsMs;
        if (!_announcedAudio && self.mode != FXSourceModeRealCamera)
        {
            _announcedAudio = YES;
            announce = YES;
        }
    }
    [_audio appendData:pcm];
    FXTrimLiveAudioLocked(_audio, &_audioPtsMs);
    if (_monitorEnabled)
    {
        [_monitor appendData:pcm];
        if (_monitor.length > kMonitorMaxBytes)
        {
            NSUInteger drop = _monitor.length - kMonitorMaxBytes / 2;
            drop -= (drop % 4);
            [_monitor replaceBytesInRange:NSMakeRange(0, drop) withBytes:NULL length:0];
        }
    }
    [_audioLock unlock];

    if (announce)
    {
        [self setStatus:self.micMuted ? @"推流声音已进入 · 麦克风替换开" : @"推流声音已进入 · 麦克风开"];
    }
}

- (NSUInteger)audioBufferedBytes
{
    if (![_audioLock tryLock])
    {
        return 0;
    }
    NSUInteger n = _audio.length;
    [_audioLock unlock];
    return n;
}

- (BOOL)audioArrived
{
    BOOL arrived = NO;
    [_audioLock lock];
    arrived = _announcedAudio;
    [_audioLock unlock];
    return arrived;
}

- (NSUInteger)tryCopyAudioBytes:(void *)destination maxBytes:(NSUInteger)maxBytes
{
    if (destination == NULL || maxBytes < 4 || ![_audioLock tryLock])
    {
        return 0;
    }
    NSUInteger n = [self copyAudioBytesLocked:destination maxBytes:maxBytes];
    [_audioLock unlock];
    return n;
}

- (NSUInteger)copyAudioBytesLocked:(void *)destination maxBytes:(NSUInteger)maxBytes
{
    FXTrimLiveAudioLocked(_audio, &_audioPtsMs);
    NSUInteger n = _audio.length;
    if (n > maxBytes)
    {
        n = maxBytes;
    }
    n -= (n % 4);
    if (n >= 4)
    {
        memcpy(destination, _audio.bytes, n);
        [_audio replaceBytesInRange:NSMakeRange(0, n) withBytes:NULL length:0];
        _audioPtsMs += (int64_t)(n / 4) * 1000 / 48000;
        return n;
    }
    return 0;
}

- (NSUInteger)copyAudioBytes:(void *)destination maxBytes:(NSUInteger)maxBytes
{
    if (destination == NULL || maxBytes < 4)
    {
        return 0;
    }

    if (![_audioLock tryLock])
    {
        return 0;
    }
    NSUInteger n = [self copyAudioBytesLocked:destination maxBytes:maxBytes];
    [_audioLock unlock];
    return n;
}

- (NSUInteger)copyExactAudioBytes:(void *)destination bytes:(NSUInteger)bytes
{
    if (destination == NULL || bytes < 4)
    {
        return 0;
    }
    bytes -= (bytes % 4);

    [_audioLock lock];
    FXTrimLiveAudioLocked(_audio, &_audioPtsMs);
    if (_audio.length < bytes)
    {
        [_audioLock unlock];
        return 0;
    }
    memcpy(destination, _audio.bytes, bytes);
    [_audio replaceBytesInRange:NSMakeRange(0, bytes) withBytes:NULL length:0];
    _audioPtsMs += (int64_t)(bytes / 4) * 1000 / 48000;
    [_audioLock unlock];
    return bytes;
}

- (void)setMonitorEnabled:(BOOL)enabled
{
    [_audioLock lock];
    _monitorEnabled = enabled;
    if (!enabled)
    {
        [_monitor setLength:0];
    }
    [_audioLock unlock];
}

- (NSUInteger)copyMonitorBytes:(void *)destination maxBytes:(NSUInteger)maxBytes
{
    if (destination == NULL || maxBytes < 4)
    {
        return 0;
    }

    [_audioLock lock];
    NSUInteger n = _monitor.length;
    if (n > maxBytes)
    {
        n = maxBytes;
    }
    n -= (n % 4);
    if (n >= 4)
    {
        memcpy(destination, _monitor.bytes, n);
        [_monitor replaceBytesInRange:NSMakeRange(0, n) withBytes:NULL length:0];
    }
    else
    {
        n = 0;
    }
    [_audioLock unlock];
    return n;
}

- (NSData *)dequeueAudioBytes:(NSUInteger)maxBytes
{
    if (maxBytes == 0)
    {
        return nil;
    }

    [_audioLock lock];
    NSUInteger n = _audio.length;
    if (n > maxBytes)
    {
        n = maxBytes;
    }
    n -= (n % 4);
    NSData *result = nil;
    if (n >= 4)
    {
        result = [_audio subdataWithRange:NSMakeRange(0, n)];
        [_audio replaceBytesInRange:NSMakeRange(0, n) withBytes:NULL length:0];
        _audioPtsMs += (int64_t)(n / 4) * 1000 / 48000;
    }
    [_audioLock unlock];
    return result;
}

- (void)resetAudio
{
    [_audioLock lock];
    [_audio setLength:0];
    [_monitor setLength:0];
    _announcedAudio = NO;
    [_audioLock unlock];
}

- (void)setStatus:(NSString *)text
{
    if (text.length == 0)
    {
        return;
    }

    @synchronized (self)
    {
        _statusText = [text copy];
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:FXStatusDidChangeNotification
                                                            object:nil
                                                          userInfo:@{@"text": text}];
    });
}

- (NSString *)statusText
{
    @synchronized (self)
    {
        return _statusText ?: @"";
    }
}

@end
