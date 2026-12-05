//
//  FXHooks.mm —— 注入核心
//
//  手法与原型一致：method_exchangeImplementations 换掉
//    -[AVCaptureVideoDataOutput setSampleBufferDelegate:queue:]
//    -[AVCaptureAudioDataOutput setSampleBufferDelegate:queue:]
//  把宿主传入的 delegate 包进一个代理。替换打开时只改摄像头原缓冲里的像素，
//  再把宿主自己的 sample buffer 原样交回去。另造 CMSampleBuffer 会让抖音 CFRelease(NULL)。
//

#import "FXCommon.h"
#import <objc/runtime.h>
#import <CoreImage/CoreImage.h>
#import <Accelerate/Accelerate.h>

static volatile int64_t FXLastPresentedSeq = 0;

// ---------------------------------------------------------------- 视频替换

/// 按**指定像素格式**建 buffer（必须与摄像头原始帧一致，否则宿主编码器会崩）
static CVPixelBufferRef FXCreateBufferWithFormat(size_t width, size_t height, OSType format)
{
    if (width == 0 || height == 0)
    {
        return NULL;
    }
    if (format == 0)
    {
        format = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;
    }

    NSDictionary *attributes = @{
        (id)kCVPixelBufferIOSurfacePropertiesKey : @{},
    };
    CVPixelBufferRef buffer = NULL;
    CVReturn status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, format,
                                          (__bridge CFDictionaryRef)attributes, &buffer);
    return status == kCVReturnSuccess ? buffer : NULL;
}

static CVPixelBufferRef FXCreateBufferLike(CVPixelBufferRef like, size_t width, size_t height)
{
    OSType format = CVPixelBufferGetPixelFormatType(like);
    if (format == 0)
    {
        format = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;
    }

    NSDictionary *attributes = @{
        (id)kCVPixelBufferIOSurfacePropertiesKey : @{},
    };
    CVPixelBufferRef buffer = NULL;
    CVReturn status = CVPixelBufferCreate(kCFAllocatorDefault,
                                          width,
                                          height,
                                          format,
                                          (__bridge CFDictionaryRef)attributes,
                                          &buffer);
    return status == kCVReturnSuccess ? buffer : NULL;
}

/// 把目标像素 (x,y) 反算回源像素坐标（含旋转/镜像），全部整数运算。
static inline void FXMapPixel(size_t x, size_t y, size_t outW, size_t outH,
                              size_t srcW, size_t srcH, NSInteger rotation, BOOL mirror,
                              size_t *outX, size_t *outY)
{
    // 归一化坐标（像素中心）
    double u = ((double)x + 0.5) / (double)outW;
    double v = ((double)y + 0.5) / (double)outH;

    // 逆旋转
    switch (((rotation % 360) + 360) % 360)
    {
        case 90:  { double t = u; u = v;     v = 1.0 - t; break; }
        case 180: { u = 1.0 - u; v = 1.0 - v; break; }
        case 270: { double t = u; u = 1.0 - v; v = t;     break; }
        default:  break;
    }

    if (mirror)
    {
        u = 1.0 - u;
    }

    if (u < 0.0) u = 0.0;
    if (u > 1.0) u = 1.0;
    if (v < 0.0) v = 0.0;
    if (v > 1.0) v = 1.0;

    size_t sx = (size_t)(u * (double)(srcW - 1));
    size_t sy = (size_t)(v * (double)(srcH - 1));
    *outX = sx;
    *outY = sy;
}

/*
 * 缩放 + 旋转 + 镜像（查表，纯整数内层循环）。
 *
 * 映射可分离：
 *   rot 0:   su=u        sv=v
 *   rot 90:  su=v        sv=1-u
 *   rot 180: su=1-u      sv=1-v
 *   rot 270: su=1-v      sv=u
 * 所以 0/180 是「按行」映射（su 只依赖 x、sv 只依赖 y），
 * 90/270 是「按列」映射（su 只依赖 y、sv 只依赖 x）。
 *
 * 两个分支各自用**尺寸匹配**的表，避免 dstH > dstW（竖屏）时越界 —— 这正是之前
 * 旋转必崩的原因。
 */
static BOOL FXScalePlaneFast(const uint8_t *src, size_t srcStride, size_t srcW, size_t srcH,
                             uint8_t *dst, size_t dstStride, size_t dstW, size_t dstH,
                             int bytesPerPixel);

/*
 * 纯 90°/270° 旋转的快速路径。
 *
 * 映射关系（与下面标量实现一致）：dst(x,y) = src(y, 1-x)，即顺时针旋转。
 * 只有当尺寸正好互换（不涉及缩放）时才能用 vImage 的旋转，否则返回 NO 走标量。
 * 这里只处理 Y 平面（占数据量 3/4）；UV 平面只有 1/4，留给标量路径。
 */
static BOOL FXRotatePlaneFast(const uint8_t *src, size_t srcStride, size_t srcW, size_t srcH,
                              uint8_t *dst, size_t dstStride, size_t dstW, size_t dstH,
                              int rot)
{
    if (srcW != dstH || srcH != dstW)
    {
        return NO;
    }

    vImage_Buffer s = { (void *)src, srcH, srcW, srcStride };
    vImage_Buffer d = { (void *)dst, dstH, dstW, dstStride };

    if (rot == 90)
    {
        return vImageRotate90_Planar8(&s, &d, kRotate90DegreesClockwise, NULL, kvImageNoFlags) == kvImageNoError;
    }

    return vImageRotate90_Planar8(&s, &d, kRotate270DegreesClockwise, NULL, kvImageNoFlags) == kvImageNoError;
}

static void FXConvertPlane(const uint8_t *src, size_t srcStride, size_t srcW, size_t srcH,
                           uint8_t *dst, size_t dstStride, size_t dstW, size_t dstH,
                           size_t bytesPerPixel, NSInteger rotation, BOOL mirror)
{
    if (src == NULL || dst == NULL || srcW == 0 || srcH == 0 || dstW == 0 || dstH == 0)
    {
        return;
    }

    // 快速路径：不需要旋转/镜像时，交给 memcpy / vImage（SIMD）。
    // 旧实现即使尺寸完全相同也要做逐像素散列访问，是卡顿的主要来源。
    if ((((rotation % 360) + 360) % 360) == 0 && !mirror &&
        FXScalePlaneFast(src, srcStride, srcW, srcH, dst, dstStride, dstW, dstH, (int)bytesPerPixel))
    {
        return;
    }

    // 旋转 90°/270° 且尺寸正好互换：用 vImage 的 NEON 实现（Y 平面）
    int rotFast = (int)(((rotation % 360) + 360) % 360);
    if ((rotFast == 90 || rotFast == 270) && !mirror && bytesPerPixel == 1 &&
        FXRotatePlaneFast(src, srcStride, srcW, srcH, dst, dstStride, dstW, dstH, rotFast))
    {
        return;
    }

    int rot = (int)(((rotation % 360) + 360) % 360);

    if (rot == 0 || rot == 180)
    {
        size_t *sxTab = (size_t *)malloc(sizeof(size_t) * dstW);
        size_t *syTab = (size_t *)malloc(sizeof(size_t) * dstH);
        if (sxTab == NULL || syTab == NULL)
        {
            free(sxTab);
            free(syTab);
            return;
        }

        for (size_t x = 0; x < dstW; x++)
        {
            double u = ((double)x + 0.5) / (double)dstW;
            double su = (rot == 180) ? (1.0 - u) : u;
            if (mirror)
            {
                su = 1.0 - su;
            }
            if (su < 0.0) su = 0.0;
            if (su > 1.0) su = 1.0;
            sxTab[x] = (size_t)(su * (double)(srcW - 1));
        }

        for (size_t y = 0; y < dstH; y++)
        {
            double v = ((double)y + 0.5) / (double)dstH;
            double sv = (rot == 180) ? (1.0 - v) : v;
            if (sv < 0.0) sv = 0.0;
            if (sv > 1.0) sv = 1.0;
            syTab[y] = (size_t)(sv * (double)(srcH - 1));
        }

        for (size_t y = 0; y < dstH; y++)
        {
            const uint8_t *srcRow = src + syTab[y] * srcStride;
            uint8_t *dstRow = dst + y * dstStride;

            if (bytesPerPixel == 1)
            {
                for (size_t x = 0; x < dstW; x++) dstRow[x] = srcRow[sxTab[x]];
            }
            else if (bytesPerPixel == 2)
            {
                uint16_t *d = (uint16_t *)dstRow;
                const uint16_t *s = (const uint16_t *)srcRow;
                for (size_t x = 0; x < dstW; x++) d[x] = s[sxTab[x]];
            }
            else
            {
                uint32_t *d = (uint32_t *)dstRow;
                const uint32_t *s = (const uint32_t *)srcRow;
                for (size_t x = 0; x < dstW; x++) d[x] = s[sxTab[x]];
            }
        }

        free(sxTab);
        free(syTab);
        return;
    }

    // ---- 90 / 270：按列映射，源的 X 由输出 y 决定，源的 Y 由输出 x 决定 ----
    size_t *suTab = (size_t *)malloc(sizeof(size_t) * dstH);   // 索引是 y
    size_t *svTab = (size_t *)malloc(sizeof(size_t) * dstW);   // 索引是 x
    if (suTab == NULL || svTab == NULL)
    {
        free(suTab);
        free(svTab);
        return;
    }

    for (size_t y = 0; y < dstH; y++)
    {
        double v = ((double)y + 0.5) / (double)dstH;
        double su = (rot == 90) ? v : (1.0 - v);
        if (mirror)
        {
            su = 1.0 - su;
        }
        if (su < 0.0) su = 0.0;
        if (su > 1.0) su = 1.0;
        suTab[y] = (size_t)(su * (double)(srcW - 1));
    }

    for (size_t x = 0; x < dstW; x++)
    {
        double u = ((double)x + 0.5) / (double)dstW;
        double sv = (rot == 90) ? (1.0 - u) : u;
        if (sv < 0.0) sv = 0.0;
        if (sv > 1.0) sv = 1.0;
        svTab[x] = (size_t)(sv * (double)(srcH - 1));
    }

    for (size_t y = 0; y < dstH; y++)
    {
        size_t sx = suTab[y];
        uint8_t *dstRow = dst + y * dstStride;

        if (bytesPerPixel == 1)
        {
            for (size_t x = 0; x < dstW; x++)
            {
                dstRow[x] = src[svTab[x] * srcStride + sx];
            }
        }
        else if (bytesPerPixel == 2)
        {
            uint16_t *d = (uint16_t *)dstRow;
            for (size_t x = 0; x < dstW; x++)
            {
                d[x] = *(const uint16_t *)(src + svTab[x] * srcStride + sx * 2);
            }
        }
        else
        {
            uint32_t *d = (uint32_t *)dstRow;
            for (size_t x = 0; x < dstW; x++)
            {
                d[x] = *(const uint32_t *)(src + svTab[x] * srcStride + sx * 4);
            }
        }
    }

    free(suTab);
    free(svTab);
}

static CVPixelBufferRef FXTransformBuffer(CVPixelBufferRef source, size_t outWidth, size_t outHeight,
                                          OSType outFormat, NSInteger rotation, BOOL mirror)
{
    if (source == NULL || outWidth == 0 || outHeight == 0)
    {
        return NULL;
    }

    CVPixelBufferRef destination = FXCreateBufferWithFormat(outWidth, outHeight, outFormat);
    if (destination == NULL)
    {
        return NULL;
    }

    if (CVPixelBufferLockBaseAddress(source, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess)
    {
        CVPixelBufferRelease(destination);
        return NULL;
    }

    if (CVPixelBufferLockBaseAddress(destination, 0) != kCVReturnSuccess)
    {
        CVPixelBufferUnlockBaseAddress(source, kCVPixelBufferLock_ReadOnly);
        CVPixelBufferRelease(destination);
        return NULL;
    }

    BOOL ok = NO;
    size_t planeCount = CVPixelBufferGetPlaneCount(source);

    if (planeCount >= 2)
    {
        // NV12 / 420f / 420v：Y 平面 + 交错的 UV 平面
        const uint8_t *srcY = (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(source, 0);
        uint8_t *dstY = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(destination, 0);
        const uint8_t *srcUV = (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(source, 1);
        uint8_t *dstUV = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(destination, 1);

        if (srcY && dstY && srcUV && dstUV)
        {
            size_t srcW = CVPixelBufferGetWidthOfPlane(source, 0);
            size_t srcH = CVPixelBufferGetHeightOfPlane(source, 0);
            size_t srcYStride = CVPixelBufferGetBytesPerRowOfPlane(source, 0);
            size_t dstYStride = CVPixelBufferGetBytesPerRowOfPlane(destination, 0);

            FXConvertPlane(srcY, srcYStride, srcW, srcH,
                           dstY, dstYStride, outWidth, outHeight,
                           1, rotation, mirror);

            size_t srcUvW = CVPixelBufferGetWidthOfPlane(source, 1);
            size_t srcUvH = CVPixelBufferGetHeightOfPlane(source, 1);
            size_t srcUvStride = CVPixelBufferGetBytesPerRowOfPlane(source, 1);
            size_t dstUvStride = CVPixelBufferGetBytesPerRowOfPlane(destination, 1);

            FXConvertPlane(srcUV, srcUvStride, srcUvW, srcUvH,
                           dstUV, dstUvStride, outWidth / 2, outHeight / 2,
                           2, rotation, mirror);
            ok = YES;
        }
    }
    else if (planeCount == 0)
    {
        // BGRA / 其它 packed 格式
        const uint8_t *srcP = (const uint8_t *)CVPixelBufferGetBaseAddress(source);
        uint8_t *dstP = (uint8_t *)CVPixelBufferGetBaseAddress(destination);
        if (srcP && dstP)
        {
            size_t bpp = outFormat == kCVPixelFormatType_32BGRA ? 4 : 4;
            FXConvertPlane(srcP, CVPixelBufferGetBytesPerRow(source),
                           CVPixelBufferGetWidth(source), CVPixelBufferGetHeight(source),
                           dstP, CVPixelBufferGetBytesPerRow(destination),
                           outWidth, outHeight, bpp, rotation, mirror);
            ok = YES;
        }
    }

    CVPixelBufferUnlockBaseAddress(destination, 0);
    CVPixelBufferUnlockBaseAddress(source, kCVPixelBufferLock_ReadOnly);

    if (!ok)
    {
        CVPixelBufferRelease(destination);
        return NULL;
    }

    return destination;
}

static CMSampleBufferRef FXCreateVideoSampleBuffer(CVPixelBufferRef pixelBuffer, CMTime pts, CMTime duration)
{
    if (pixelBuffer == NULL)
    {
        return NULL;
    }

    CMVideoFormatDescriptionRef format = NULL;
    if (CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault, pixelBuffer, &format) != noErr || format == NULL)
    {
        return NULL;
    }

    if (!CMTIME_IS_VALID(duration) || CMTIME_IS_INDEFINITE(duration) ||
        CMTIME_COMPARE_INLINE(duration, <=, kCMTimeZero))
    {
        duration = CMTimeMake(1, 30);   // 时长缺失时给个合理值，避免 VT 侧异常
    }

    CMSampleTimingInfo timing = { duration, pts, kCMTimeInvalid };
    CMSampleBufferRef sample = NULL;
    OSStatus status = CMSampleBufferCreateReadyWithImageBuffer(kCFAllocatorDefault,
                                                               pixelBuffer,
                                                               format,
                                                               &timing,
                                                               &sample);
    CFRelease(format);
    return status == noErr ? sample : NULL;
}

/// 曾用来另造一帧交给抖音。抖音会 CFRelease(NULL) 闪退，所以调用点已去掉，函数先留着。
__attribute__((unused))
static CMSampleBufferRef FXMakeReplacementVideoSample(CMSampleBufferRef original, AVCaptureOutput *output)
{
    FXMediaStore *store = [FXMediaStore shared];
    if (![store isReplacingVideo])
    {
        return NULL;
    }

    int64_t sourcePts = 0;
    int64_t seq = 0;
    CVPixelBufferRef decoded = [store copyNextVideoBufferWithSequence:&seq];
    if (decoded != NULL && seq > 0)
    {
        int64_t lastSeq = FXLastPresentedSeq;
        if (lastSeq > 0)
        {
            int64_t step = seq - lastSeq;
            if (step <= 0)
            {
                FXPresentDup += 1;
            }
            else if (step == 1)
            {
                FXPresentOk += 1;
            }
            else
            {
                FXPresentSkip += 1;
            }
        }
        FXLastPresentedSeq = seq;
    }
    if (decoded == NULL)
    {
        decoded = [store copyLatestVideoBufferWithPts:&sourcePts];
    }
    if (decoded == NULL)
    {
        return NULL;
    }

    CVImageBufferRef originalImage = CMSampleBufferGetImageBuffer(original);
    size_t targetWidth = originalImage ? CVPixelBufferGetWidth(originalImage) : CVPixelBufferGetWidth(decoded);
    size_t targetHeight = originalImage ? CVPixelBufferGetHeight(originalImage) : CVPixelBufferGetHeight(decoded);
    size_t decodedWidth = CVPixelBufferGetWidth(decoded);
    size_t decodedHeight = CVPixelBufferGetHeight(decoded);

    // 关键：输出帧的像素格式必须和摄像头原始帧完全一致（420f/420v/BGRA 混用会让宿主编码器崩溃）
    OSType targetFormat = originalImage ? CVPixelBufferGetPixelFormatType(originalImage) : 0;
    OSType decodedFormat = CVPixelBufferGetPixelFormatType(decoded);
    if (targetFormat == 0)
    {
        targetFormat = decodedFormat;
    }

    NSInteger rotation = store.rotation;
    BOOL mirror = store.mirror;
    BOOL needsTransform = (rotation % 360) != 0 || mirror || decodedWidth != targetWidth ||
                          decodedHeight != targetHeight || decodedFormat != targetFormat;

    CVPixelBufferRef finalBuffer = NULL;
    if (needsTransform)
    {
        finalBuffer = FXTransformBuffer(decoded, targetWidth, targetHeight, targetFormat, rotation, mirror);
    }
    else
    {
        finalBuffer = (CVPixelBufferRef)CFRetain(decoded);
    }

    CVPixelBufferRelease(decoded);
    if (finalBuffer == NULL)
    {
        return NULL;
    }

    // 兜底：格式仍然不一致就放弃替换，让真实画面过去（宁可没效果，也不能让宿主崩）
    if (CVPixelBufferGetPixelFormatType(finalBuffer) != targetFormat)
    {
        NSLog(@"[DOUY] 替换帧格式不匹配（%u != %u），放弃替换",
              (unsigned)CVPixelBufferGetPixelFormatType(finalBuffer), (unsigned)targetFormat);
        CVPixelBufferRelease(finalBuffer);
        return NULL;
    }

    CMTime pts = CMSampleBufferGetPresentationTimeStamp(original);
    CMTime duration = CMSampleBufferGetDuration(original);
    if (!CMTIME_IS_VALID(pts))
    {
        pts = CMTimeMake(sourcePts, 1000);
    }

    CMSampleBufferRef replacement = FXCreateVideoSampleBuffer(finalBuffer, pts, duration);
    CVPixelBufferRelease(finalBuffer);
    return replacement;
}

// ---------------------------------------------------------------- 音频替换

static const int kFXInputRate = 48000;
static const int kFXInputChannels = 2;

static AudioConverterRef FXAudioConverterForASBD(const AudioStreamBasicDescription *target)
{
    static AudioConverterRef converter = NULL;
    static AudioStreamBasicDescription cached = {0};
    static NSLock *lock = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        lock = [[NSLock alloc] init];
    });

    [lock lock];
    if (converter != NULL &&
        cached.mSampleRate == target->mSampleRate &&
        cached.mFormatID == target->mFormatID &&
        cached.mChannelsPerFrame == target->mChannelsPerFrame &&
        cached.mBitsPerChannel == target->mBitsPerChannel &&
        cached.mFormatFlags == target->mFormatFlags)
    {
        [lock unlock];
        return converter;
    }

    if (converter != NULL)
    {
        AudioConverterDispose(converter);
        converter = NULL;
    }

    AudioStreamBasicDescription source = {0};
    source.mSampleRate = kFXInputRate;
    source.mFormatID = kAudioFormatLinearPCM;
    source.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked;
    source.mChannelsPerFrame = kFXInputChannels;
    source.mFramesPerPacket = 1;
    source.mBitsPerChannel = 16;
    source.mBytesPerFrame = kFXInputChannels * 2;
    source.mBytesPerPacket = source.mBytesPerFrame;

    if (AudioConverterNew(&source, target, &converter) != noErr)
    {
        converter = NULL;
    }
    else
    {
        cached = *target;
    }

    [lock unlock];
    return converter;
}

static BOOL FXSameAsCanonical(const AudioStreamBasicDescription *asbd)
{
    return asbd != NULL &&
           asbd->mFormatID == kAudioFormatLinearPCM &&
           asbd->mSampleRate == kFXInputRate &&
           asbd->mChannelsPerFrame == kFXInputChannels &&
           asbd->mBitsPerChannel == 16 &&
           (asbd->mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0 &&
           (asbd->mFormatFlags & kAudioFormatFlagIsFloat) == 0;
}

typedef struct
{
    const void *data;
    UInt32 length;
} FXConvertFeed;

static OSStatus FXConvertInputProc(AudioConverterRef converter,
                                   UInt32 *ioNumberDataPackets,
                                   AudioBufferList *ioData,
                                   AudioStreamPacketDescription **outDataPacketDescription,
                                   void *inUserData)
{
    FXConvertFeed *feed = (FXConvertFeed *)inUserData;
    if (feed == NULL || feed->length == 0)
    {
        *ioNumberDataPackets = 0;
        return noErr;
    }

    ioData->mNumberBuffers = 1;
    ioData->mBuffers[0].mNumberChannels = kFXInputChannels;
    ioData->mBuffers[0].mData = (void *)feed->data;
    ioData->mBuffers[0].mDataByteSize = feed->length;
    *ioNumberDataPackets = feed->length / (kFXInputChannels * 2);
    feed->length = 0;

    if (outDataPacketDescription)
    {
        *outDataPacketDescription = NULL;
    }
    return noErr;
}

static NSData *FXConvertPCM(NSData *input, const AudioStreamBasicDescription *target)
{
    if (input.length == 0 || target == NULL)
    {
        return nil;
    }

    AudioConverterRef converter = FXAudioConverterForASBD(target);
    if (converter == NULL)
    {
        return nil;
    }

    const UInt32 inputFrames = (UInt32)(input.length / (kFXInputChannels * 2));
    if (inputFrames == 0)
    {
        return nil;
    }

    UInt32 outputCapacity = (UInt32)((double)inputFrames * target->mSampleRate / (double)kFXInputRate) + 64;
    UInt32 outputSize = outputCapacity * (target->mBytesPerFrame > 0 ? target->mBytesPerFrame : 4);
    NSMutableData *output = [NSMutableData dataWithLength:outputSize];

    AudioBufferList outputList = {0};
    outputList.mNumberBuffers = 1;
    outputList.mBuffers[0].mNumberChannels = target->mChannelsPerFrame;
    outputList.mBuffers[0].mDataByteSize = outputSize;
    outputList.mBuffers[0].mData = output.mutableBytes;

    FXConvertFeed feed = { input.bytes, (UInt32)input.length };
    UInt32 packets = outputCapacity;
    OSStatus status = AudioConverterFillComplexBuffer(converter,
                                                      FXConvertInputProc,
                                                      &feed,
                                                      &packets,
                                                      &outputList,
                                                      NULL);
    if (status != noErr)
    {
        return nil;
    }

    UInt32 produced = outputList.mBuffers[0].mDataByteSize;
    if (produced == 0)
    {
        return nil;
    }

    return [output subdataWithRange:NSMakeRange(0, produced)];
}

static CMSampleBufferRef FXCreateAudioSampleBuffer(NSData *pcm, CMFormatDescriptionRef format, CMTime pts, CMItemCount frames)
{
    if (pcm.length == 0 || format == NULL)
    {
        return NULL;
    }

    CMBlockBufferRef block = NULL;
    if (CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, NULL, pcm.length, kCFAllocatorDefault, NULL,
                                           0, pcm.length, kCMBlockBufferAssureMemoryNowFlag, &block) != noErr ||
        block == NULL)
    {
        return NULL;
    }

    if (CMBlockBufferReplaceDataBytes(pcm.bytes, block, 0, pcm.length) != kCMBlockBufferNoErr)
    {
        CFRelease(block);
        return NULL;
    }

    CMSampleBufferRef sample = NULL;
    OSStatus status = CMAudioSampleBufferCreateReadyWithPacketDescriptions(kCFAllocatorDefault,
                                                                          block,
                                                                          format,
                                                                          frames,
                                                                          pts,
                                                                          NULL,
                                                                          &sample);
    CFRelease(block);
    return status == noErr ? sample : NULL;
}

static CMSampleBufferRef FXMakeReplacementAudioSample(CMSampleBufferRef original)
{
    FXMediaStore *store = [FXMediaStore shared];
    if (![store isReplacingAudio])
    {
        return NULL;
    }

    CMFormatDescriptionRef format = CMSampleBufferGetFormatDescription(original);
    if (format == NULL || CMFormatDescriptionGetMediaType(format) != kCMMediaType_Audio)
    {
        return NULL;
    }

    const AudioStreamBasicDescription *asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format);
    if (asbd == NULL || asbd->mSampleRate <= 0 || asbd->mChannelsPerFrame == 0)
    {
        return NULL;
    }

    CMItemCount wantedFrames = CMSampleBufferGetNumSamples(original);
    if (wantedFrames <= 0)
    {
        wantedFrames = 1024;
    }

    UInt32 inputFrames = (UInt32)llround((double)wantedFrames * (double)kFXInputRate / asbd->mSampleRate);
    NSUInteger neededBytes = (NSUInteger)inputFrames * kFXInputChannels * 2;
    NSData *pcm = [store dequeueAudioBytes:neededBytes];
    if (pcm.length < neededBytes)
    {
        return NULL; // 音频还没攒够，先让真实麦克风过去
    }

    NSData *payload = nil;
    if (FXSameAsCanonical(asbd))
    {
        payload = pcm;
    }
    else
    {
        payload = FXConvertPCM(pcm, asbd);
    }

    if (payload.length == 0)
    {
        return NULL;
    }

    CMTime pts = CMSampleBufferGetPresentationTimeStamp(original);
    CMItemCount frames = (CMItemCount)(payload.length / (asbd->mBytesPerFrame > 0 ? asbd->mBytesPerFrame : 4));
    return FXCreateAudioSampleBuffer(payload, format, pts, frames);
}

// ---------------------------------------------------------------- 代理

/*
 * 就地改写摄像头自己的像素缓冲区。
 *
 * 为什么这样做（血泪教训）：
 *  1) 旧做法是新建一个 CMSampleBuffer 交给宿主 → 宿主按它自己的所有权规则 CFRelease，
 *     结果释放到非法对象，EXC_BREAKPOINT(SIGTRAP) 直接崩；
 *  2) 新建 buffer 还要对齐像素格式/尺寸/时间戳，任何一处不一致都会让宿主编码器崩或黑屏。
 * 改为「覆盖摄像头原始缓冲区、原样转发原始 sample buffer」后：
 *  不新建任何 CF 对象、不改时间戳、不动格式描述，宿主看到的永远是"它自己的帧"。
 *
 * 返回 YES 表示已经写入；NO 表示放弃替换（调用方仍然转发原帧）。
 */
/*
 * 把一帧画面搬进摄像头缓冲。
 *
 * 旧实现无论尺寸是否相同，都走「逐像素 + 跨行随机读」的标量循环：
 * 每帧要对 2~3MB 做散列访问，还要锁两个 IOSurface（硬件解码帧在 GPU 内存里，
 * 锁它等于强制回读）。这就是 USB / 局域网都卡的原因 —— 与网络无关。
 *
 * 现在分级处理：
 *   ① 尺寸相同            → 逐行 memcpy（线性访问，几乎零成本）
 *   ② 尺寸不同、无旋转镜像 → Accelerate vImage（SIMD 缩放）
 *   ③ 需要旋转/镜像        → 退回标量实现
 */
static BOOL FXScalePlaneFast(const uint8_t *src, size_t srcStride, size_t srcW, size_t srcH,
                             uint8_t *dst, size_t dstStride, size_t dstW, size_t dstH,
                             int bytesPerPixel)
{
    if (src == NULL || dst == NULL || srcW == 0 || srcH == 0 || dstW == 0 || dstH == 0)
    {
        return NO;
    }

    if (srcW == dstW && srcH == dstH)
    {
        size_t rowBytes = srcW * (size_t)bytesPerPixel;
        if (rowBytes > srcStride) rowBytes = srcStride;
        if (rowBytes > dstStride) rowBytes = dstStride;
        for (size_t y = 0; y < srcH; y++)
        {
            memcpy(dst + y * dstStride, src + y * srcStride, rowBytes);
        }
        return YES;
    }

    vImage_Buffer s = { (void *)src, srcH, srcW, srcStride };
    vImage_Buffer d = { (void *)dst, dstH, dstW, dstStride };

    if (bytesPerPixel == 1)
    {
        return vImageScale_Planar8(&s, &d, NULL, kvImageNoFlags) == kvImageNoError;
    }
    if (bytesPerPixel == 2)
    {
        return vImageScale_CbCr8(&s, &d, NULL, kvImageNoFlags) == kvImageNoError;
    }

    return NO;
}

// 诊断：最近一帧的搬运耗时与尺寸（供悬浮窗状态显示）
static volatile double FXBlitLastMs = 0;
volatile int FXPresentDup = 0;
volatile int FXPresentSkip = 0;
volatile int FXPresentOk = 0;
volatile int FXCameraGapMaxMs = 0;
static volatile double FXCameraLastAtMs = 0;
static volatile int FXBlitCamWidth = 0;
static volatile int FXBlitCamHeight = 0;
static volatile int FXBlitSrcWidth = 0;
static volatile int FXBlitSrcHeight = 0;

static BOOL FXBlitIntoCameraBuffer(CMSampleBufferRef sampleBuffer)
{
    FXMediaStore *store = [FXMediaStore shared];
    if (![store isReplacingVideo])
    {
        return NO;
    }

    const CFAbsoluteTime blitStart = CFAbsoluteTimeGetCurrent();
    CVImageBufferRef camera = CMSampleBufferGetImageBuffer(sampleBuffer);
    if (camera == NULL)
    {
        return NO;
    }

    int64_t sourcePts = 0;
    // 关键：按 FIFO 取下一帧，而不是「最新」。
    // 相机回调与解码是两个独立时钟，取最新会造成周期性重复/跳帧，
    // 即使双边都稳定 30fps，画面依然抖。
    static CVPixelBufferRef lastShown = NULL;
    int64_t seq = 0;
    CVPixelBufferRef decoded = [store copyNextVideoBufferWithSequence:&seq];
    if (decoded != NULL && seq > 0)
    {
        int64_t lastSeq = FXLastPresentedSeq;
        if (lastSeq > 0)
        {
            int64_t step = seq - lastSeq;
            if (step <= 0)
            {
                FXPresentDup += 1;      // 同一帧又显示一次
            }
            else if (step == 1)
            {
                FXPresentOk += 1;       // 正常前进一帧
            }
            else
            {
                FXPresentSkip += 1;     // 中间被跳过了 (step-1) 帧
            }
        }
        FXLastPresentedSeq = seq;
    }

    // 兜底 1：队列一时空（解码略慢于相机）→ 用最新帧，避免整帧不替换
    if (decoded == NULL)
    {
        decoded = [store copyLatestVideoBufferWithPts:&sourcePts];
    }

    // 兜底 2：连最新帧都没有 → 复用上一帧，画面保持而不是回落真实摄像头
    BOOL held = NO;
    if (decoded == NULL)
    {
        if (lastShown != NULL)
        {
            decoded = (CVPixelBufferRef)CFRetain(lastShown);
            held = YES;
        }
    }
    else
    {
        if (lastShown != NULL)
        {
            CVPixelBufferRelease(lastShown);
        }
        lastShown = (CVPixelBufferRef)CFRetain(decoded);
    }
    (void)held;

    if (decoded == NULL)
    {
        return NO;
    }

    BOOL done = NO;

    size_t camPlanes = CVPixelBufferGetPlaneCount(camera);
    size_t srcPlanes = CVPixelBufferGetPlaneCount(decoded);

    if (camPlanes >= 2 && srcPlanes >= 2)
    {
        // 摄像头与解码帧都是 NV12 家族（420f/420v 布局一致，只有色彩范围标记不同）
        if (CVPixelBufferLockBaseAddress(camera, 0) != kCVReturnSuccess)
        {
            CVPixelBufferRelease(decoded);
            return NO;
        }

        if (CVPixelBufferLockBaseAddress(decoded, kCVPixelBufferLock_ReadOnly) == kCVReturnSuccess)
        {
            const uint8_t *srcY = (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(decoded, 0);
            const uint8_t *srcUV = (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(decoded, 1);
            uint8_t *dstY = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(camera, 0);
            uint8_t *dstUV = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(camera, 1);

            if (srcY && srcUV && dstY && dstUV)
            {
                size_t srcW = CVPixelBufferGetWidthOfPlane(decoded, 0);
                size_t srcH = CVPixelBufferGetHeightOfPlane(decoded, 0);
                size_t dstW = CVPixelBufferGetWidthOfPlane(camera, 0);
                size_t dstH = CVPixelBufferGetHeightOfPlane(camera, 0);

                NSInteger rotation = store.rotation;
                BOOL mirror = store.mirror;

                FXConvertPlane(srcY, CVPixelBufferGetBytesPerRowOfPlane(decoded, 0), srcW, srcH,
                               dstY, CVPixelBufferGetBytesPerRowOfPlane(camera, 0), dstW, dstH,
                               1, rotation, mirror);

                FXConvertPlane(srcUV, CVPixelBufferGetBytesPerRowOfPlane(decoded, 1),
                               CVPixelBufferGetWidthOfPlane(decoded, 1),
                               CVPixelBufferGetHeightOfPlane(decoded, 1),
                               dstUV, CVPixelBufferGetBytesPerRowOfPlane(camera, 1),
                               CVPixelBufferGetWidthOfPlane(camera, 1),
                               CVPixelBufferGetHeightOfPlane(camera, 1),
                               2, rotation, mirror);
                done = YES;
            }

            CVPixelBufferUnlockBaseAddress(decoded, kCVPixelBufferLock_ReadOnly);
        }

        CVPixelBufferUnlockBaseAddress(camera, 0);
    }

    FXBlitSrcWidth = (int)CVPixelBufferGetWidth(decoded);
    FXBlitSrcHeight = (int)CVPixelBufferGetHeight(decoded);
    FXBlitCamWidth = (int)CVPixelBufferGetWidth(camera);
    FXBlitCamHeight = (int)CVPixelBufferGetHeight(camera);
    FXBlitLastMs = (CFAbsoluteTimeGetCurrent() - blitStart) * 1000.0;

    CVPixelBufferRelease(decoded);
    return done;
}


/// 每秒刷新一次诊断信息，便于远端定位卡顿：
/// 相机回调帧率 / 实际替换帧率 / 单帧搬运耗时 / 源尺寸 → 相机尺寸
static void FXUpdateDiagStatus(BOOL replaced)
{
    // V21：诊断数据默认隐藏，不再覆盖正常状态文案。
    // 需要排查时：defaults write <宿主BundleId> FXShowStats -bool YES
    if (![[NSUserDefaults standardUserDefaults] boolForKey:@"FXShowStats"])
    {
        return;
    }

    static CFAbsoluteTime lastAt = 0;
    static int camFrames = 0;
    static int replacedFrames = 0;

    camFrames += 1;
    if (replaced)
    {
        replacedFrames += 1;
    }

    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();

    // 相机回调本身的节拍抖动：即使平均 30fps，间隔忽长忽短也会看着卡
    {
        double nowMs = now * 1000.0;
        double prevMs = FXCameraLastAtMs;
        if (prevMs > 0.0)
        {
            int gap = (int)(nowMs - prevMs);
            if (gap > 0 && gap < 500 && gap > FXCameraGapMaxMs)
            {
                FXCameraGapMaxMs = gap;
            }
        }
        FXCameraLastAtMs = nowMs;
    }
    if (lastAt == 0.0)
    {
        lastAt = now;
        return;
    }
    if (now - lastAt < 1.0)
    {
        return;
    }

    NSTimeInterval span = now - lastAt;
    int camFps = (int)(camFrames / span + 0.5);
    int repFps = (int)(replacedFrames / span + 0.5);
    int decFrames = FXDecodedFrameCounter;
    FXDecodedFrameCounter = 0;
    int decFps = (int)(decFrames / span + 0.5);

    NSString *text = [NSString stringWithFormat:
                        @"相%d 替%d 解%d · 逐帧 好%d/重%d/跳%d · 相机节拍峰%dms · 搬运%.1fms · 丢帧 晚%d/无缓冲%d",
                        camFps, repFps, decFps,
                        FXPresentOk, FXPresentDup, FXPresentSkip,
                        FXCameraGapMaxMs, FXBlitLastMs,
                        FXCameraDropLate, FXCameraDropNoBuffer];
      [[FXMediaStore shared] setStatus:text];

      FXMaxGapMs = 0;
      FXBigGapCount = 0;
      FXPresentOk = 0;
      FXPresentDup = 0;
      FXPresentSkip = 0;
      FXCameraGapMaxMs = 0;
      FXCameraDropLate = 0;
      FXCameraDropNoBuffer = 0;
      FXCameraDropOther = 0;

    lastAt = now;
    camFrames = 0;
    replacedFrames = 0;
}

@interface FXVideoDelegateProxy : NSObject <AVCaptureVideoDataOutputSampleBufferDelegate>
@property (nonatomic, weak) id<AVCaptureVideoDataOutputSampleBufferDelegate> original;
@end

@interface FXAudioDelegateProxy : NSObject <AVCaptureAudioDataOutputSampleBufferDelegate>
@property (nonatomic, weak) id<AVCaptureAudioDataOutputSampleBufferDelegate> original;
@end

static char kFXVideoProxyKey;
static char kFXAudioProxyKey;

// ─────────────── 崩溃防御 ───────────────
// 替换链路里任何一步不可靠时，都必须把「原始样本」原样交给宿主，绝不能让宿主崩。

static volatile int FXVideoReplaceFailures = 0;
static volatile int FXAudioReplaceFailures = 0;

/// 安全模式：在 App 里执行 defaults write <bundle> FXSafeMode -bool YES 即可完全关闭替换（只做转发）
static BOOL FXSafeModeEnabled(void)
{
    return [[NSUserDefaults standardUserDefaults] boolForKey:@"FXSafeMode"];
}

/// 把替换帧交给宿主前的最后一道校验：尺寸/格式/时间戳任何一项对不上就放弃替换
/*
 * 就地改写麦克风缓冲区（和视频同样的思路：不新建 CMSampleBuffer，只覆盖原始缓冲区）。
 *
 * 只有宿主用「16bit 有符号整数 / 48kHz / 2 声道 PCM」时才能这么干：
 * 字节率一致，覆盖后帧数、时间戳、格式全都不用动。
 * 其它格式（float32、44.1k、单声道…）直接放弃，并把真实格式打到日志里 —— 不假装能用。
 */
static BOOL FXBlitIntoAudioBuffer(CMSampleBufferRef sampleBuffer)
{
    FXMediaStore *store = [FXMediaStore shared];
    if (![store isReplacingAudio])
    {
        return NO;
    }

    CMFormatDescriptionRef format = CMSampleBufferGetFormatDescription(sampleBuffer);
    const AudioStreamBasicDescription *asbd =
        format ? CMAudioFormatDescriptionGetStreamBasicDescription(format) : NULL;
    if (asbd == NULL)
    {
        return NO;
    }

    BOOL compatible =
        asbd->mFormatID == kAudioFormatLinearPCM &&
        (asbd->mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0 &&
        (asbd->mFormatFlags & kAudioFormatFlagIsFloat) == 0 &&
        asbd->mBitsPerChannel == 16 &&
        asbd->mChannelsPerFrame == 2 &&
        (int)asbd->mSampleRate == kFXInputRate;

    if (!compatible)
    {
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            NSLog(@"[DOUY] 麦克风格式不是 16bit/48k/2ch：fmtID=%u flags=0x%x bits=%u ch=%u rate=%.0f",
                  (unsigned)asbd->mFormatID, (unsigned)asbd->mFormatFlags,
                  (unsigned)asbd->mBitsPerChannel, (unsigned)asbd->mChannelsPerFrame,
                  asbd->mSampleRate);
        });

        // 格式对不上也不能把真麦克风放出去。能转码就写入推流声音，否则写成静音。
        if (asbd->mFormatID != kAudioFormatLinearPCM ||
            (asbd->mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0)
        {
            return NO;
        }

        CMBlockBufferRef other = CMSampleBufferGetDataBuffer(sampleBuffer);
        size_t otherLength = 0;
        char *otherBytes = NULL;
        if (other == NULL ||
            CMBlockBufferGetDataPointer(other, 0, NULL, &otherLength, &otherBytes) != kCMBlockBufferNoErr ||
            otherBytes == NULL || otherLength == 0 || asbd->mBytesPerFrame == 0)
        {
            return NO;
        }

        // 直播麦不走这条采集回调。这里只静音，不能把推流声音取走。
        memset(otherBytes, 0, otherLength);
        return YES;
    }

    CMBlockBufferRef block = CMSampleBufferGetDataBuffer(sampleBuffer);
    if (block == NULL)
    {
        return NO;
    }

    size_t length = 0;
    char *bytes = NULL;
    if (CMBlockBufferGetDataPointer(block, 0, NULL, &length, &bytes) != kCMBlockBufferNoErr
        || bytes == NULL || length == 0)
    {
        return NO;
    }

    // 推流声音只交给直播麦的拉取回调。这条采集缓冲只静音，避免把声音提前取走。
    memset(bytes, 0, length);
    return YES;
}

static BOOL FXVideoSampleLooksValid(CMSampleBufferRef sample)
{
    if (sample == NULL || !CMSampleBufferIsValid(sample))
    {
        return NO;
    }
    if (CMSampleBufferGetNumSamples(sample) < 1)
    {
        return NO;
    }
    CVImageBufferRef image = CMSampleBufferGetImageBuffer(sample);
    if (image == NULL)
    {
        return NO;
    }
    CMFormatDescriptionRef format = CMSampleBufferGetFormatDescription(sample);
    if (format == NULL)
    {
        return NO;
    }
    CMVideoDimensions dim = CMVideoFormatDescriptionGetDimensions(format);
    if (dim.width <= 0 || dim.height <= 0)
    {
        return NO;
    }
    if ((size_t)dim.width != CVPixelBufferGetWidth(image) ||
        (size_t)dim.height != CVPixelBufferGetHeight(image))
    {
        return NO;
    }
    CMTime pts = CMSampleBufferGetPresentationTimeStamp(sample);
    if (!CMTIME_IS_VALID(pts))
    {
        return NO;
    }
    return YES;
}

static BOOL FXAudioSampleLooksValid(CMSampleBufferRef sample)
{
    if (sample == NULL || !CMSampleBufferIsValid(sample))
    {
        return NO;
    }
    if (CMSampleBufferGetNumSamples(sample) < 1)
    {
        return NO;
    }
    if (CMSampleBufferGetFormatDescription(sample) == NULL)
    {
        return NO;
    }
    return YES;
}

@implementation FXVideoDelegateProxy

- (void)captureOutput:(AVCaptureOutput *)output
    didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer
           fromConnection:(AVCaptureConnection *)connection
{
    id<AVCaptureVideoDataOutputSampleBufferDelegate> target = self.original;
    if (target == nil)
    {
        return;
    }

    BOOL replaced = NO;
    if (!FXSafeModeEnabled() && FXVideoReplaceFailures < 5)
    {
        @try
        {
            replaced = FXBlitIntoCameraBuffer(sampleBuffer);
        }
        @catch (NSException *exception)
        {
            __sync_add_and_fetch(&FXVideoReplaceFailures, 1);
            NSLog(@"[DOUY] 画面覆盖异常，本次跳过: %@", exception);
        }
    }

    FXUpdateDiagStatus(replaced);

    // 必须交回宿主自己的 sample buffer。另造一帧时，抖音里会 CFRelease(NULL) 闪退。
    [target captureOutput:output
        didOutputSampleBuffer:sampleBuffer
               fromConnection:connection];
}

- (void)captureOutput:(AVCaptureOutput *)output didDropSampleBuffer:(CMSampleBufferRef)sampleBuffer fromConnection:(AVCaptureConnection *)connection
{
    // 按 Apple TN2445：丢帧原因写在 kCMSampleBufferAttachmentKey_DroppedFrameReason 里。
    // FrameWasLate  = 我们/宿主处理太慢（alwaysDiscardsLateVideoFrames=YES 时丢）
    // OutOfBuffers  = 缓冲池被占光（有人持有 CMSampleBuffer 太久）
    // Discontinuity = 采集管道重置
    if (sampleBuffer != NULL)
    {
        CFTypeRef reason = CMGetAttachment(sampleBuffer,
                                           kCMSampleBufferAttachmentKey_DroppedFrameReason,
                                           NULL);
        if (reason != NULL)
        {
            if (CFEqual(reason, kCMSampleBufferDroppedFrameReason_FrameWasLate))
            {
                __sync_add_and_fetch(&FXCameraDropLate, 1);
            }
            else if (CFEqual(reason, kCMSampleBufferDroppedFrameReason_OutOfBuffers))
            {
                __sync_add_and_fetch(&FXCameraDropNoBuffer, 1);
            }
            else
            {
                __sync_add_and_fetch(&FXCameraDropOther, 1);
            }
        }
        else
        {
            __sync_add_and_fetch(&FXCameraDropOther, 1);
        }
    }

    id target = self.original;
    if ([target respondsToSelector:_cmd])
    {
        [target captureOutput:output didDropSampleBuffer:sampleBuffer fromConnection:connection];
    }
}

- (BOOL)respondsToSelector:(SEL)selector
{
    if ([super respondsToSelector:selector])
    {
        return YES;
    }
    return [self.original respondsToSelector:selector];
}

- (id)forwardingTargetForSelector:(SEL)selector
{
    id target = self.original;
    if ([target respondsToSelector:selector])
    {
        return target;
    }
    return nil;
}

@end

@implementation FXAudioDelegateProxy

- (void)captureOutput:(AVCaptureOutput *)output
    didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer
           fromConnection:(AVCaptureConnection *)connection
{
    id<AVCaptureAudioDataOutputSampleBufferDelegate> target = self.original;
    if (target == nil)
    {
        return;
    }

    // 和视频一致：就地覆盖麦克风缓冲区，然后把**原始 sample buffer** 原样转发。
    // 不再新建/释放任何 CMSampleBuffer（那是 SIGTRAP 的来源）。
    if (!FXSafeModeEnabled() && FXAudioReplaceFailures < 5)
    {
        @try
        {
            FXBlitIntoAudioBuffer(sampleBuffer);
        }
        @catch (NSException *exception)
        {
            __sync_add_and_fetch(&FXAudioReplaceFailures, 1);
            NSLog(@"[DOUY] 音频覆盖异常，本次跳过: %@", exception);
        }
    }

    [target captureOutput:output
        didOutputSampleBuffer:sampleBuffer
               fromConnection:connection];
}

- (BOOL)respondsToSelector:(SEL)selector
{
    if ([super respondsToSelector:selector])
    {
        return YES;
    }
    return [self.original respondsToSelector:selector];
}

- (id)forwardingTargetForSelector:(SEL)selector
{
    id target = self.original;
    if ([target respondsToSelector:selector])
    {
        return target;
    }
    return nil;
}

@end

// ---------------------------------------------------------------- swizzling

static void FXSwizzle(Class cls, SEL originalSelector, SEL replacementSelector)
{
    Method original = class_getInstanceMethod(cls, originalSelector);
    Method replacement = class_getInstanceMethod(cls, replacementSelector);
    if (original != NULL && replacement != NULL)
    {
        method_exchangeImplementations(original, replacement);
    }
}

@implementation AVCaptureVideoDataOutput (DOUY)

- (void)douy_douy_setSampleBufferDelegate:(id<AVCaptureVideoDataOutputSampleBufferDelegate>)sampleBufferDelegate
                                        queue:(dispatch_queue_t)sampleBufferCallbackQueue
{
    id<AVCaptureVideoDataOutputSampleBufferDelegate> target = sampleBufferDelegate;
    if (target != nil && ![target isKindOfClass:[FXVideoDelegateProxy class]])
    {
        FXVideoDelegateProxy *proxy = [[FXVideoDelegateProxy alloc] init];
        proxy.original = target;
        objc_setAssociatedObject(self, &kFXVideoProxyKey, proxy, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        target = (id<AVCaptureVideoDataOutputSampleBufferDelegate>)proxy;
    }

    [self douy_douy_setSampleBufferDelegate:target queue:sampleBufferCallbackQueue];
}

- (id<AVCaptureVideoDataOutputSampleBufferDelegate>)douy_douy_sampleBufferDelegate
{
    id delegate = [self douy_douy_sampleBufferDelegate];
    if ([delegate isKindOfClass:[FXVideoDelegateProxy class]])
    {
        return ((FXVideoDelegateProxy *)delegate).original;
    }
    return delegate;
}

@end

@implementation AVCaptureAudioDataOutput (DOUY)

- (void)douy_douy_audio_setSampleBufferDelegate:(id<AVCaptureAudioDataOutputSampleBufferDelegate>)sampleBufferDelegate
                                              queue:(dispatch_queue_t)sampleBufferCallbackQueue
{
    id<AVCaptureAudioDataOutputSampleBufferDelegate> target = sampleBufferDelegate;
    if (target != nil && ![target isKindOfClass:[FXAudioDelegateProxy class]])
    {
        FXAudioDelegateProxy *proxy = [[FXAudioDelegateProxy alloc] init];
        proxy.original = target;
        objc_setAssociatedObject(self, &kFXAudioProxyKey, proxy, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        target = (id<AVCaptureAudioDataOutputSampleBufferDelegate>)proxy;
    }

    [self douy_douy_audio_setSampleBufferDelegate:target queue:sampleBufferCallbackQueue];
}

- (id<AVCaptureAudioDataOutputSampleBufferDelegate>)douy_douy_audio_sampleBufferDelegate
{
    id delegate = [self douy_douy_audio_sampleBufferDelegate];
    if ([delegate isKindOfClass:[FXAudioDelegateProxy class]])
    {
        return ((FXAudioDelegateProxy *)delegate).original;
    }
    return delegate;
}

@end

void FXInstallHooks(void)
{
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        FXSwizzle([AVCaptureVideoDataOutput class],
                  @selector(setSampleBufferDelegate:queue:),
                  @selector(douy_douy_setSampleBufferDelegate:queue:));
        FXSwizzle([AVCaptureVideoDataOutput class],
                  @selector(sampleBufferDelegate),
                  @selector(douy_douy_sampleBufferDelegate));

        FXSwizzle([AVCaptureAudioDataOutput class],
                  @selector(setSampleBufferDelegate:queue:),
                  @selector(douy_douy_audio_setSampleBufferDelegate:queue:));
        FXSwizzle([AVCaptureAudioDataOutput class],
                  @selector(sampleBufferDelegate),
                  @selector(douy_douy_audio_sampleBufferDelegate));

        FXInstallAudioUnitHook();
    });
}
