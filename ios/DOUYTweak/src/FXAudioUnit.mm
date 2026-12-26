//
//  FXAudioUnit.mm
//
//  抖音开播时自己调用 AudioUnitRender 的输入通道把麦拉进它的缓冲。
//  只改这一次拉到的内容：先走系统原函数，再写成推流声音或静音。
//  输出通道原样返回，播放和上传的时钟不动。
//

#import "FXCommon.h"
#import <dlfcn.h>
#import <mach-o/dyld.h>
#import <os/lock.h>
#import <math.h>
#import <string.h>
#import <time.h>

extern "C" OSStatus FXHookedAudioOutputUnitStart(AudioUnit unit);

static const UInt32 kMaxFrames = 4096;

typedef OSStatus (*FXOutputStartFn)(AudioUnit);

static FXOutputStartFn gRealStart = NULL;
static os_unfair_lock gUnitLock = OS_UNFAIR_LOCK_INIT;
static AudioUnit gUnits[8];
static int gUnitCount = 0;
static volatile int64_t gLastReplaceMs = 0;
static volatile int gAnnounced = 0;
static volatile int gLoggedLookup = 0;
static __thread int gStartDepth = 0;

static BOOL FXSafeModeEnabled(void)
{
    return [[NSUserDefaults standardUserDefaults] boolForKey:@"FXSafeMode"];
}

static int64_t FXNowMs(void)
{
    return (int64_t)(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000000ULL);
}

BOOL FXAudioUnitActive(void)
{
    int64_t last = gLastReplaceMs;
    return last != 0 && FXNowMs() - last < 2000;
}

static BOOL FXMicInputEnabled(AudioUnit unit)
{
    UInt32 enable = 0;
    UInt32 size = sizeof(enable);
    OSStatus status = AudioUnitGetProperty(unit,
                                           kAudioOutputUnitProperty_EnableIO,
                                           kAudioUnitScope_Input,
                                           1,
                                           &enable,
                                           &size);
    return status == noErr && enable != 0;
}

static void *FXLookupStart(void)
{
    void *next = dlsym(RTLD_NEXT, "AudioOutputUnitStart");
    if (next != NULL && next != (void *)FXHookedAudioOutputUnitStart)
    {
        return next;
    }

    const char *fixed = "/System/Library/Frameworks/AudioToolbox.framework/AudioToolbox";
    void *handle = dlopen(fixed, RTLD_NOLOAD | RTLD_LAZY);
    if (handle == NULL)
    {
        handle = dlopen(fixed, RTLD_NOW);
    }
    void *sym = handle != NULL ? dlsym(handle, "AudioOutputUnitStart") : NULL;
    if (sym != NULL && sym != (void *)FXHookedAudioOutputUnitStart)
    {
        return sym;
    }

    uint32_t count = _dyld_image_count();
    for (uint32_t i = 0; i < count; i++)
    {
        const char *image = _dyld_get_image_name(i);
        if (image == NULL || strstr(image, "AudioToolbox") == NULL)
        {
            continue;
        }
        void *imageHandle = dlopen(image, RTLD_NOLOAD | RTLD_LAZY);
        sym = imageHandle != NULL ? dlsym(imageHandle, "AudioOutputUnitStart") : NULL;
        if (sym != NULL && sym != (void *)FXHookedAudioOutputUnitStart)
        {
            return sym;
        }
    }
    return NULL;
}

static BOOL FXIsVoiceIO(AudioUnit unit)
{
    if (unit == NULL)
    {
        return NO;
    }
    AudioComponent component = AudioComponentInstanceGetComponent(unit);
    if (component == NULL)
    {
        return NO;
    }
    AudioComponentDescription desc;
    memset(&desc, 0, sizeof(desc));
    if (AudioComponentGetDescription(component, &desc) != noErr)
    {
        return NO;
    }
    if (desc.componentType != kAudioUnitType_Output)
    {
        return NO;
    }
    return desc.componentSubType == kAudioUnitSubType_RemoteIO
        || desc.componentSubType == kAudioUnitSubType_VoiceProcessingIO;
}

static void FXSilenceList(AudioBufferList *list)
{
    if (list == NULL)
    {
        return;
    }
    for (UInt32 i = 0; i < list->mNumberBuffers; i++)
    {
        if (list->mBuffers[i].mData != NULL && list->mBuffers[i].mDataByteSize > 0)
        {
            memset(list->mBuffers[i].mData, 0, list->mBuffers[i].mDataByteSize);
        }
    }
}

static BOOL FXCanFillMic(const AudioBufferList *list, UInt32 frames)
{
    if (list == NULL || frames == 0)
    {
        return NO;
    }
    if (list->mNumberBuffers == 1 && list->mBuffers[0].mData != NULL)
    {
        UInt32 bytes = list->mBuffers[0].mDataByteSize;
        return bytes == frames * 4 || bytes == frames * 8 || bytes == frames * 2;
    }
    if (list->mNumberBuffers >= 2 &&
        list->mBuffers[0].mData != NULL &&
        list->mBuffers[1].mData != NULL &&
        list->mBuffers[0].mDataByteSize == list->mBuffers[1].mDataByteSize)
    {
        UInt32 bytes = list->mBuffers[0].mDataByteSize;
        return bytes == frames * 2 || bytes == frames * 4;
    }
    return NO;
}

static void FXNoteMicFormat(const AudioBufferList *list, UInt32 frames)
{
    static int noted = 0;
    if (noted || list == NULL)
    {
        return;
    }
    noted = 1;
    UInt32 bytes = list->mNumberBuffers > 0 ? list->mBuffers[0].mDataByteSize : 0;
    NSString *text = [NSString stringWithFormat:@"麦格式 缓冲=%u 字节=%u 帧=%u",
                      (unsigned)list->mNumberBuffers, (unsigned)bytes, (unsigned)frames];
    dispatch_async(dispatch_get_main_queue(), ^{
        [[FXMediaStore shared] setStatus:text];
    });
}

static volatile int gPauseMic = 0;
static AudioUnit gFmtUnit = NULL;
static AudioStreamBasicDescription gFmt;
static int gFmtOk = 0;
static int gPrimed = 0;
static int gEmptyPulls = 0;
static int16_t gSrcWin[(kMaxFrames + 8) * 2];
static UInt32 gSrcFrames = 0;
static double gSrcPos = 0;
static Float64 gDupSampleTime = -1;
static UInt32 gDupFrames = 0;
static UInt32 gDupBuffers = 0;
static UInt32 gDupBytes[2];
static uint8_t gDupData[2][kMaxFrames * 8];

static BOOL FXReadMicASBD(AudioUnit unit, AudioStreamBasicDescription *asbd)
{
    if (unit == NULL || asbd == NULL)
    {
        return NO;
    }
    memset(asbd, 0, sizeof(*asbd));
    UInt32 size = sizeof(*asbd);
    if (AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat,
                             kAudioUnitScope_Output, 1, asbd, &size) == noErr &&
        asbd->mSampleRate > 8000 && asbd->mChannelsPerFrame > 0)
    {
        return YES;
    }
    size = sizeof(*asbd);
    memset(asbd, 0, sizeof(*asbd));
    if (AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat,
                             kAudioUnitScope_Input, 1, asbd, &size) == noErr &&
        asbd->mSampleRate > 8000 && asbd->mChannelsPerFrame > 0)
    {
        return YES;
    }
    return NO;
}

static void FXCacheMicFormat(AudioUnit unit)
{
    if (unit == NULL || (gFmtOk && gFmtUnit == unit))
    {
        return;
    }
    AudioStreamBasicDescription asbd;
    if (FXReadMicASBD(unit, &asbd))
    {
        gFmt = asbd;
        gFmtUnit = unit;
        gFmtOk = 1;
        NSLog(@"[DOUY] 麦格式 rate=%.0f ch=%u bits=%u float=%d nonint=%d",
              asbd.mSampleRate,
              (unsigned)asbd.mChannelsPerFrame,
              (unsigned)asbd.mBitsPerChannel,
              (asbd.mFormatFlags & kAudioFormatFlagIsFloat) ? 1 : 0,
              (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) ? 1 : 0);
    }
}

void FXPauseMicReplace(BOOL pause)
{
    gPauseMic = pause ? 1 : 0;
    if (pause)
    {
        gPrimed = 0;
        gSrcFrames = 0;
        gSrcPos = 0;
        gAnnounced = 0;
    }
}

void FXRequestMicSourceFlush(void)
{
    gSrcFrames = 0;
    gSrcPos = 0;
}

static BOOL FXKnownVoice(AudioUnit unit)
{
    if (unit == NULL)
    {
        return NO;
    }
    os_unfair_lock_lock(&gUnitLock);
    BOOL seen = NO;
    for (int i = 0; i < gUnitCount; i++)
    {
        if (gUnits[i] == unit)
        {
            seen = YES;
            break;
        }
    }
    os_unfair_lock_unlock(&gUnitLock);
    return seen;
}

static void FXSaveDup(const AudioBufferList *list, UInt32 frames, const AudioTimeStamp *timeStamp)
{
    gDupFrames = frames;
    gDupSampleTime = (timeStamp != NULL && (timeStamp->mFlags & kAudioTimeStampSampleTimeValid))
        ? timeStamp->mSampleTime : -1;
    gDupBuffers = 0;
    if (list == NULL)
    {
        return;
    }
    UInt32 n = list->mNumberBuffers;
    if (n > 2)
    {
        n = 2;
    }
    for (UInt32 i = 0; i < n; i++)
    {
        UInt32 bytes = list->mBuffers[i].mDataByteSize;
        if (bytes > sizeof(gDupData[i]) || list->mBuffers[i].mData == NULL)
        {
            continue;
        }
        memcpy(gDupData[i], list->mBuffers[i].mData, bytes);
        gDupBytes[i] = bytes;
        gDupBuffers++;
    }
}

static BOOL FXReplayDup(AudioBufferList *list, UInt32 frames, const AudioTimeStamp *timeStamp)
{
    if (list == NULL || gDupBuffers == 0 || frames != gDupFrames)
    {
        return NO;
    }
    if (timeStamp == NULL || (timeStamp->mFlags & kAudioTimeStampSampleTimeValid) == 0)
    {
        return NO;
    }
    if (timeStamp->mSampleTime != gDupSampleTime)
    {
        return NO;
    }
    UInt32 n = list->mNumberBuffers;
    if (n > gDupBuffers)
    {
        n = gDupBuffers;
    }
    for (UInt32 i = 0; i < n; i++)
    {
        if (list->mBuffers[i].mData == NULL || gDupBytes[i] == 0)
        {
            continue;
        }
        UInt32 bytes = list->mBuffers[i].mDataByteSize;
        if (bytes > gDupBytes[i])
        {
            bytes = gDupBytes[i];
        }
        memcpy(list->mBuffers[i].mData, gDupData[i], bytes);
    }
    return YES;
}

static void FXCompactSource(void)
{
    UInt32 used = (UInt32)gSrcPos;
    if (used == 0 || used > gSrcFrames)
    {
        return;
    }
    UInt32 left = gSrcFrames - used;
    if (left > 0)
    {
        memmove(gSrcWin, gSrcWin + (used * 2), (size_t)left * 4);
    }
    gSrcFrames = left;
    gSrcPos -= (double)used;
    if (gSrcPos < 0)
    {
        gSrcPos = 0;
    }
}

static BOOL FXTakeDeviceFrames(int16_t *dst, UInt32 frames, double deviceRate)
{
    if (dst == NULL || frames == 0 || frames > kMaxFrames)
    {
        return NO;
    }
    if (deviceRate < 8000)
    {
        deviceRate = 48000;
    }
    // 队列偏多就稍微播快一点，偏少就稍微放慢，不要整段丢掉（那样会杂音、失真）。
    double queuedMs = ((double)gSrcFrames - gSrcPos) * 1000.0 / 48000.0;
    queuedMs += (double)[[FXMediaStore shared] audioBufferedBytes] * 1000.0 / (48000.0 * 4.0);
    double corr = 1.0;
    if (queuedMs > 70.0)
    {
        corr = 1.012;
    }
    else if (queuedMs > 50.0)
    {
        corr = 1.004;
    }
    else if (queuedMs < 18.0 && queuedMs > 0.0)
    {
        corr = 0.997;
    }
    const double step = (48000.0 / deviceRate) * corr;
    const double last = gSrcPos + ((double)(frames - 1) * step) + 1.0;
    const UInt32 need = (UInt32)last + 2;
    if (need > gSrcFrames)
    {
        UInt32 room = (UInt32)(sizeof(gSrcWin) / 4) - gSrcFrames;
        UInt32 want = need - gSrcFrames;
        if (want > room)
        {
            want = room;
        }
        if (want > 0)
        {
            NSUInteger got = [[FXMediaStore shared] copyAudioBytes:gSrcWin + (gSrcFrames * 2)
                                                          maxBytes:(NSUInteger)want * 4];
            gSrcFrames += (UInt32)(got / 4);
        }
    }
    if (gSrcPos + ((double)(frames - 1) * step) + 1.0 > (double)gSrcFrames - 0.5)
    {
        return NO;
    }
    for (UInt32 i = 0; i < frames; i++)
    {
        double p = gSrcPos + ((double)i * step);
        UInt32 i0 = (UInt32)p;
        UInt32 i1 = i0 + 1;
        if (i1 >= gSrcFrames)
        {
            i1 = i0;
        }
        float t = (float)(p - (double)i0);
        int16_t l0 = gSrcWin[i0 * 2];
        int16_t r0 = gSrcWin[i0 * 2 + 1];
        int16_t l1 = gSrcWin[i1 * 2];
        int16_t r1 = gSrcWin[i1 * 2 + 1];
        dst[i * 2] = (int16_t)((1.0f - t) * (float)l0 + t * (float)l1);
        dst[i * 2 + 1] = (int16_t)((1.0f - t) * (float)r0 + t * (float)r1);
    }
    gSrcPos += (double)frames * step;
    FXCompactSource();
    return YES;
}

static void FXPutDevicePCM(AudioBufferList *list, UInt32 frames, const int16_t *src, const AudioStreamBasicDescription *asbd)
{
    BOOL isFloat = asbd != NULL && (asbd->mFormatFlags & kAudioFormatFlagIsFloat) != 0;
    BOOL nonInterleaved = asbd != NULL && (asbd->mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0;
    UInt32 channels = (asbd != NULL && asbd->mChannelsPerFrame > 0) ? asbd->mChannelsPerFrame : 2;

    if (list->mNumberBuffers == 1 && list->mBuffers[0].mData != NULL)
    {
        AudioBuffer *buffer = &list->mBuffers[0];
        if (isFloat && buffer->mDataByteSize == frames * 4 && (channels == 1 || nonInterleaved))
        {
            float *dst = (float *)buffer->mData;
            for (UInt32 i = 0; i < frames; i++)
            {
                dst[i] = ((float)src[i * 2] + (float)src[i * 2 + 1]) / (2.0f * 32768.0f);
            }
            return;
        }
        if (isFloat && buffer->mDataByteSize >= frames * 8)
        {
            float *dst = (float *)buffer->mData;
            for (UInt32 i = 0; i < frames; i++)
            {
                dst[i * 2] = (float)src[i * 2] / 32768.0f;
                dst[i * 2 + 1] = (float)src[i * 2 + 1] / 32768.0f;
            }
            return;
        }
        if (!isFloat && buffer->mDataByteSize == frames * 2)
        {
            int16_t *dst = (int16_t *)buffer->mData;
            for (UInt32 i = 0; i < frames; i++)
            {
                dst[i] = (int16_t)(((int32_t)src[i * 2] + (int32_t)src[i * 2 + 1]) / 2);
            }
            return;
        }
        if (buffer->mDataByteSize >= frames * 4)
        {
            memcpy(buffer->mData, src, (size_t)frames * 4);
            return;
        }
        return;
    }
    if (list->mNumberBuffers >= 2 &&
        list->mBuffers[0].mData != NULL &&
        list->mBuffers[1].mData != NULL)
    {
        if ((isFloat || asbd == NULL) && list->mBuffers[0].mDataByteSize == frames * sizeof(float))
        {
            float *left = (float *)list->mBuffers[0].mData;
            float *right = (float *)list->mBuffers[1].mData;
            for (UInt32 i = 0; i < frames; i++)
            {
                left[i] = (float)src[i * 2] / 32768.0f;
                right[i] = (float)src[i * 2 + 1] / 32768.0f;
            }
            return;
        }
        if (!isFloat && list->mBuffers[0].mDataByteSize >= frames * sizeof(int16_t))
        {
            int16_t *left = (int16_t *)list->mBuffers[0].mData;
            int16_t *right = (int16_t *)list->mBuffers[1].mData;
            for (UInt32 i = 0; i < frames; i++)
            {
                left[i] = src[i * 2];
                right[i] = src[i * 2 + 1];
            }
        }
    }
}

static void FXWriteMic(AudioUnit unit, AudioBufferList *list, UInt32 frames, const AudioTimeStamp *timeStamp)
{
    if (list == NULL || frames == 0 || frames > kMaxFrames)
    {
        return;
    }
    if (FXReplayDup(list, frames, timeStamp))
    {
        gLastReplaceMs = FXNowMs();
        return;
    }
    if (!FXCanFillMic(list, frames))
    {
        FXSilenceList(list);
        FXNoteMicFormat(list, frames);
        return;
    }

    BOOL haveASBD = (gFmtOk && gFmtUnit == unit);
    AudioStreamBasicDescription asbd = gFmt;
    double deviceRate = haveASBD ? asbd.mSampleRate : 48000;
    if (deviceRate < 8000 || deviceRate > 96000)
    {
        deviceRate = 48000;
    }

    const NSUInteger primeBytes = 48000 * 4 * 40 / 1000;
    if (!gPrimed)
    {
        if ([[FXMediaStore shared] audioBufferedBytes] + (gSrcFrames * 4) < primeBytes)
        {
            FXSilenceList(list);
            return;
        }
        gPrimed = 1;
        gEmptyPulls = 0;
    }

    int16_t device[kMaxFrames * 2];
    if (!FXTakeDeviceFrames(device, frames, deviceRate))
    {
        gEmptyPulls++;
        if (gEmptyPulls > 80)
        {
            gPrimed = 0;
            gSrcFrames = 0;
            gSrcPos = 0;
        }
        FXSilenceList(list);
        return;
    }
    gEmptyPulls = 0;
    FXPutDevicePCM(list, frames, device, haveASBD ? &asbd : NULL);
    FXSaveDup(list, frames, timeStamp);
    gLastReplaceMs = FXNowMs();
    if (gAnnounced == 0)
    {
        gAnnounced = 1;
        dispatch_async(dispatch_get_main_queue(), ^{
            [[FXMediaStore shared] setStatus:@"已接入直播麦克风 · 使用推流声音"];
        });
    }
}

static OSStatus FXMicNotify(void *refCon,
                            AudioUnitRenderActionFlags *flags,
                            const AudioTimeStamp *timeStamp,
                            UInt32 bus,
                            UInt32 frames,
                            AudioBufferList *data)
{
    (void)refCon;
    (void)timeStamp;
    if (flags == NULL || (*flags & kAudioUnitRenderAction_PostRender) == 0 || bus != 1)
    {
        return noErr;
    }
    if (data == NULL || frames == 0 || frames > kMaxFrames || FXSafeModeEnabled())
    {
        return noErr;
    }
    return noErr;
}

static BOOL FXRemember(AudioUnit unit)
{
    BOOL fresh = NO;
    os_unfair_lock_lock(&gUnitLock);
    BOOL seen = NO;
    for (int i = 0; i < gUnitCount; i++)
    {
        if (gUnits[i] == unit)
        {
            seen = YES;
            break;
        }
    }
    if (!seen && gUnitCount < 8)
    {
        gUnits[gUnitCount++] = unit;
        fresh = YES;
    }
    os_unfair_lock_unlock(&gUnitLock);
    return fresh;
}

static void FXAttach(AudioUnit unit)
{
    // 播放视频用的 RemoteIO 没有打开输入。挂上去会把正常播放的时钟弄乱。
    if (!FXIsVoiceIO(unit) || !FXMicInputEnabled(unit) || !FXRemember(unit))
    {
        return;
    }
    FXCacheMicFormat(unit);
    NSLog(@"[DOUY] 已记住直播麦克风格式（不在取麦线程里查属性）");
}

extern "C" OSStatus FXHookedAudioOutputUnitStart(AudioUnit unit)
{
    if (gRealStart == NULL)
    {
        gRealStart = (FXOutputStartFn)FXLookupStart();
    }
    if (gRealStart == NULL || gRealStart == FXHookedAudioOutputUnitStart)
    {
        if (gLoggedLookup == 0)
        {
            gLoggedLookup = 1;
            NSLog(@"[DOUY] 找不到 AudioOutputUnitStart 原函数");
        }
        return kAudioUnitErr_Uninitialized;
    }

    if (gStartDepth > 0)
    {
        return gRealStart(unit);
    }

    gStartDepth++;
    OSStatus status = gRealStart(unit);
    gStartDepth--;
    if (status == noErr)
    {
        FXAttach(unit);
    }
    return status;
}

typedef OSStatus (*FXStartFn)(AudioUnit);
typedef OSStatus (*FXSetPropertyFn)(AudioUnit, AudioUnitPropertyID, AudioUnitScope, AudioUnitElement, const void *, UInt32);
typedef OSStatus (*FXInputProc)(void *, AudioUnitRenderActionFlags *, const AudioTimeStamp *, UInt32, UInt32, AudioBufferList *);

typedef struct {
    AudioUnit unit;
    FXInputProc proc;
    void *ctx;
} FXPullSlot;

static FXStartFn gOrigStart = NULL;
static FXSetPropertyFn gOrigSetProperty = NULL;
static FXPullSlot gPulls[8];
static int gPullCount = 0;

static volatile int gRenderPatched = 0;
static __thread int gInPull = 0;

static OSStatus FXPullInput(void *refCon,
                            AudioUnitRenderActionFlags *flags,
                            const AudioTimeStamp *timeStamp,
                            UInt32 bus,
                            UInt32 frames,
                            AudioBufferList *data)
{
    FXPullSlot *slot = (FXPullSlot *)refCon;
    if (gInPull > 0)
    {
        return noErr;
    }
    // 声音只在 AudioUnitRender 返回后写一次。这里只把抖音自己的回调放回去。
    if (gRenderPatched && slot != NULL && slot->proc != NULL && slot->proc != FXPullInput)
    {
        gInPull++;
        OSStatus status = slot->proc(slot->ctx, flags, timeStamp, bus, frames, data);
        gInPull--;
        return status;
    }
    if ([[FXMediaStore shared] isReplacingAudio] && data != NULL && frames > 0 && frames <= kMaxFrames)
    {
        FXWriteMic(slot != NULL ? slot->unit : NULL, data, frames, timeStamp);
    }
    return noErr;
}

static FXPullSlot *FXRememberPull(AudioUnit unit, FXInputProc proc, void *ctx)
{
    for (int i = 0; i < gPullCount; i++)
    {
        if (gPulls[i].unit == unit)
        {
            if (proc != NULL && proc != FXPullInput)
            {
                gPulls[i].proc = proc;
                gPulls[i].ctx = ctx;
            }
            return &gPulls[i];
        }
    }
    if (gPullCount >= 8)
    {
        return NULL;
    }
    gPulls[gPullCount].unit = unit;
    gPulls[gPullCount].proc = proc == FXPullInput ? NULL : proc;
    gPulls[gPullCount].ctx = ctx;
    gPullCount++;
    return &gPulls[gPullCount - 1];
}

static void FXWrapCallback(AudioUnit unit, AudioUnitPropertyID prop, AudioUnitScope scope, AudioUnitElement element)
{
    if (gOrigSetProperty == NULL || !FXIsVoiceIO(unit) || !FXMicInputEnabled(unit))
    {
        return;
    }

    AURenderCallbackStruct current;
    memset(&current, 0, sizeof(current));
    UInt32 size = sizeof(current);
    if (AudioUnitGetProperty(unit, prop, scope, element, &current, &size) != noErr || current.inputProc == NULL)
    {
        return;
    }
    // The iOS 26 SDK can mark AURenderCallback nonblocking. Compare using
    // the same callback type that FXRememberPull already stores.
    const FXInputProc currentProc = current.inputProc;
    if (currentProc == FXPullInput)
    {
        return;
    }

    FXPullSlot *slot = FXRememberPull(unit, currentProc, current.inputProcRefCon);
    if (slot == NULL)
    {
        return;
    }
    AURenderCallbackStruct ours;
    ours.inputProc = FXPullInput;
    ours.inputProcRefCon = slot;
    gOrigSetProperty(unit, prop, scope, element, &ours, sizeof(ours));
}

static OSStatus FXSetPropertyHook(AudioUnit unit,
                                  AudioUnitPropertyID prop,
                                  AudioUnitScope scope,
                                  AudioUnitElement element,
                                  const void *data,
                                  UInt32 dataSize)
{
    BOOL micCallback = FXIsVoiceIO(unit) && data != NULL && dataSize >= sizeof(AURenderCallbackStruct) &&
                       (prop == kAudioOutputUnitProperty_SetInputCallback ||
                        (prop == kAudioUnitProperty_SetRenderCallback &&
                         scope == kAudioUnitScope_Input && element == 1));
    if (micCallback)
    {
        AURenderCallbackStruct incoming;
        memcpy(&incoming, data, sizeof(incoming));
        const FXInputProc incomingProc = incoming.inputProc;
        if (incomingProc != NULL && incomingProc != FXPullInput)
        {
            FXPullSlot *slot = FXRememberPull(unit, incomingProc, incoming.inputProcRefCon);
            if (slot != NULL)
            {
                AURenderCallbackStruct ours;
                ours.inputProc = FXPullInput;
                ours.inputProcRefCon = slot;
                if (gOrigSetProperty != NULL)
                {
                    return gOrigSetProperty(unit, prop, scope, element, &ours, sizeof(ours));
                }
            }
        }
    }
    if (gOrigSetProperty == NULL)
    {
        return noErr;
    }
    return gOrigSetProperty(unit, prop, scope, element, data, dataSize);
}

static OSStatus FXStartHook(AudioUnit unit)
{
    OSStatus status = gOrigStart != NULL ? gOrigStart(unit) : noErr;
    if (status != noErr)
    {
        return status;
    }
    FXWrapCallback(unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 1);
    FXWrapCallback(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 1);
    return status;
}

typedef OSStatus (*FXRenderFn)(AudioUnit, AudioUnitRenderActionFlags *, const AudioTimeStamp *,
                               UInt32, UInt32, AudioBufferList *);
static FXRenderFn gOrigRender = NULL;

static OSStatus FXRenderHook(AudioUnit unit,
                             AudioUnitRenderActionFlags *flags,
                             const AudioTimeStamp *timeStamp,
                             UInt32 bus,
                             UInt32 frames,
                             AudioBufferList *data)
{
    OSStatus status = gOrigRender != NULL
        ? gOrigRender(unit, flags, timeStamp, bus, frames, data)
        : noErr;
    if (bus != 1 || status != noErr || data == NULL || frames == 0 || frames > kMaxFrames)
    {
        return status;
    }
    if (gPauseMic)
    {
        if ([[FXMediaStore shared] isReplacingAudio])
        {
            FXSilenceList(data);
        }
        return status;
    }
    if (![[FXMediaStore shared] isReplacingAudio])
    {
        return status;
    }
    if (!FXKnownVoice(unit) && !FXIsVoiceIO(unit))
    {
        return status;
    }
    FXWriteMic(unit, data, frames, timeStamp);
    return status;
}

void FXInstallAudioUnitHook(void)
{
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_async(dispatch_get_main_queue(), ^{
            gOrigStart = (FXStartFn)dlsym(RTLD_DEFAULT, "AudioOutputUnitStart");
            gOrigSetProperty = (FXSetPropertyFn)dlsym(RTLD_DEFAULT, "AudioUnitSetProperty");
            gOrigRender = (FXRenderFn)dlsym(RTLD_DEFAULT, "AudioUnitRender");
            FXStubHookResult start = FXStubHookInstall("AudioOutputUnitStart", (void *)FXStartHook, NO);
            FXStubHookResult setProp = FXStubHookInstall("AudioUnitSetProperty", (void *)FXSetPropertyHook, NO);
            FXStubHookResult render = FXStubHookInstall("AudioUnitRender", (void *)FXRenderHook, NO);
            gRenderPatched = render.stubsPatched > 0;
            NSString *hookStatus = [NSString stringWithFormat:@"麦克风拉取 start=%d set=%d render=%d",
                                    start.stubsPatched, setProp.stubsPatched, render.stubsPatched];
            [[FXMediaStore shared] setStatus:hookStatus];
            NSLog(@"[DOUY] %@", hookStatus);
        });
    });
}
