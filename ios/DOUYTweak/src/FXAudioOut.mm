//
//  FXAudioOut.mm —— 可选的扬声器监听
//
//  不用 AVAudioEngine。抖音自己的音频图已经占着总线，再去 connect 会在
//  busArray 上抛异常。这里改用 AudioQueue，另外吃一份推流声音，不抢走直播麦。
//

#import "FXCommon.h"
#import <AudioToolbox/AudioToolbox.h>

@interface FXAudioOut ()
@property (atomic, copy, readwrite, nullable) NSString *lastError;
@end

static const UInt32 kMonitorBytes = 9600;   // 50ms @48k/2ch/int16

static void FXMonitorProc(void *user, AudioQueueRef queue, AudioQueueBufferRef buffer)
{
    (void)user;
    if (buffer == NULL || buffer->mAudioData == NULL || queue == NULL)
    {
        return;
    }
    NSUInteger got = [[FXMediaStore shared] copyMonitorBytes:buffer->mAudioData maxBytes:kMonitorBytes];
    if (got < kMonitorBytes)
    {
        memset((uint8_t *)buffer->mAudioData + got, 0, kMonitorBytes - got);
    }
    buffer->mAudioDataByteSize = kMonitorBytes;
    AudioQueueEnqueueBuffer(queue, buffer, 0, NULL);
}

@implementation FXAudioOut
{
    AudioQueueRef _queue;
}

+ (instancetype)shared
{
    static FXAudioOut *out = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        out = [[FXAudioOut alloc] init];
    });
    return out;
}

- (BOOL)running
{
    return _queue != NULL;
}

- (void)fail:(NSString *)reason
{
    self.lastError = reason.length > 0 ? reason : @"声音外放启动失败";
    NSLog(@"[DOUY] %@", self.lastError);
}

- (BOOL)start
{
    if (_queue != NULL)
    {
        return YES;
    }

    [[FXMediaStore shared] setMonitorEnabled:YES];

    AudioStreamBasicDescription format;
    memset(&format, 0, sizeof(format));
    format.mSampleRate = 48000;
    format.mFormatID = kAudioFormatLinearPCM;
    format.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked;
    format.mFramesPerPacket = 1;
    format.mChannelsPerFrame = 2;
    format.mBitsPerChannel = 16;
    format.mBytesPerFrame = 4;
    format.mBytesPerPacket = 4;

    AudioQueueRef queue = NULL;
    OSStatus status = AudioQueueNewOutput(&format, FXMonitorProc, NULL, NULL, NULL, 0, &queue);
    if (status != noErr || queue == NULL)
    {
        [[FXMediaStore shared] setMonitorEnabled:NO];
        [self fail:[NSString stringWithFormat:@"声音外放失败：播放队列没有建立 (%d)", (int)status]];
        return NO;
    }

    for (int i = 0; i < 3; i++)
    {
        AudioQueueBufferRef buffer = NULL;
        status = AudioQueueAllocateBuffer(queue, kMonitorBytes, &buffer);
        if (status != noErr || buffer == NULL)
        {
            AudioQueueDispose(queue, true);
            [[FXMediaStore shared] setMonitorEnabled:NO];
            [self fail:[NSString stringWithFormat:@"声音外放失败：播放缓冲没有准备好 (%d)", (int)status]];
            return NO;
        }
        FXMonitorProc(NULL, queue, buffer);
    }

    AudioQueueSetParameter(queue, kAudioQueueParam_Volume, 1.0f);
    status = AudioQueueStart(queue, NULL);
    if (status != noErr)
    {
        AudioQueueDispose(queue, true);
        [[FXMediaStore shared] setMonitorEnabled:NO];
        [self fail:[NSString stringWithFormat:@"声音外放失败：播放队列没有启动 (%d)", (int)status]];
        return NO;
    }

    _queue = queue;
    self.lastError = nil;
    NSLog(@"[DOUY] 声音外放已开启");
    return YES;
}

- (void)stop
{
    AudioQueueRef queue = _queue;
    _queue = NULL;
    if (queue != NULL)
    {
        AudioQueueStop(queue, true);
        AudioQueueDispose(queue, true);
    }
    [[FXMediaStore shared] setMonitorEnabled:NO];
    self.lastError = nil;
    NSLog(@"[DOUY] 声音外放已关闭");
}

@end
