//
//  FXCommon.h —— 兜鱼复刻版 iOS 注入插件 · 公共定义
//
//  设计要点：
//   * 本插件被注入到宿主（直播类）App，hook AVCaptureVideoDataOutput /
//     AVCaptureAudioDataOutput 的 delegate，实现"替换摄像头/麦克风"。
//   * 帧源（USB / RTMP / 本地视频）解码后的画面与 PCM 都放进 FXMediaStore。
//     替换时按采集顺序取帧，只改摄像头原缓冲里的像素，sample buffer 原样交回。
//     不改采集会话的帧率。上传画面的时钟是抖音自己的。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <CoreVideo/CoreVideo.h>
#import <CoreMedia/CoreMedia.h>
#import <AudioToolbox/AudioToolbox.h>
#import <AVFoundation/AVFoundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, FXSourceMode) {
    FXSourceModeRealCamera = 0, // 恢复真实摄像头/麦克风
    FXSourceModeUSB = 1,        // USB 直连（PC 通过 usbmuxd 推过来）
    FXSourceModeRTMP = 2,       // RTMP 拉流
    FXSourceModeLocalFile = 3,  // 本地视频
};

extern NSString *const FXStatusDidChangeNotification;

/// 全局媒体仓库：解码结果 → hook 消费。
@interface FXMediaStore : NSObject

+ (instancetype)shared;

@property (atomic, assign) FXSourceMode mode;
@property (atomic, assign) BOOL audioReplaceEnabled;
/// YES：不把手机麦克风送进直播，只使用推流里的声音。默认就是 YES。
@property (atomic, assign) BOOL micMuted;
@property (atomic, assign) NSInteger rotation;   // 0 / 90 / 180 / 270
@property (atomic, assign) BOOL mirror;
@property (atomic, assign) BOOL paused;          // 本地视频暂停
@property (atomic, copy, nullable) NSDictionary *videoMeta; // width/height/fps

- (BOOL)isReplacingVideo;
- (BOOL)isReplacingAudio;

// ---- 视频 ----
- (void)setVideoBuffer:(CVPixelBufferRef)buffer ptsMs:(int64_t)ptsMs;
/// 取最新一帧（CFRetain 过，调用方负责 CFRelease）；无帧返回 NULL。
- (nullable CVPixelBufferRef)copyLatestVideoBufferWithPts:(int64_t *)outPtsMs;

/// 按先进先出取下一帧（每帧只呈现一次）。队列空返回 NULL。
/// 用 FIFO 而不是"最新"：相机回调与解码是两个独立时钟，
/// 取"最新"会导致周期性重复帧/跳帧 —— 30/30 的帧率下画面依然抖。
- (nullable CVPixelBufferRef)copyNextVideoBufferWithPts:(int64_t *)outPtsMs;

/// 同上，但额外返回该帧的序号（诊断重复/跳帧用）
- (nullable CVPixelBufferRef)copyNextVideoBufferWithSequence:(int64_t *)outSeq;
- (void)invalidateVideo;

// ---- 音频（48kHz / 2ch / int16 交织）----
- (void)appendAudio:(NSData *)pcm ptsMs:(int64_t)ptsMs;

/// 当前缓冲里有多少已解码的 PCM（用于诊断音频是否在到达）
- (NSUInteger)audioBufferedBytes;
/// 这次推流里是否已经解出过 PCM。
- (BOOL)audioArrived;
/// 取最多 maxBytes 字节的 PCM；不足时返回已积累的部分。
- (nullable NSData *)dequeueAudioBytes:(NSUInteger)maxBytes;
/// 拷进调用方缓冲并消费。给麦克风回调用，避免在音频线程上再分配 NSData。
- (NSUInteger)copyAudioBytes:(void *)destination maxBytes:(NSUInteger)maxBytes;
/// 锁正被解码线程占用时立刻返回 0，绝不在音频线程上等待。
- (NSUInteger)tryCopyAudioBytes:(void *)destination maxBytes:(NSUInteger)maxBytes;
/// 够一整块才拷走。不够就返回 0，数据留在缓冲里，避免把半块声音配上静音。
- (NSUInteger)copyExactAudioBytes:(void *)destination bytes:(NSUInteger)bytes;
/// 外放单独吃一份，不从直播麦那条缓冲里取。
- (void)setMonitorEnabled:(BOOL)enabled;
- (NSUInteger)copyMonitorBytes:(void *)destination maxBytes:(NSUInteger)maxBytes;
- (void)resetAudio;

// ---- 状态 ----
- (void)setStatus:(NSString *)text;
@property (atomic, copy, readonly) NSString *statusText;

@end

/// H.264 Annex-B → CVPixelBuffer（VideoToolbox 硬解）。
/// 解码回调计数（诊断用：每秒重置一次）
extern volatile int FXDecodedFrameCounter;
extern volatile int FXPresentDup;
extern volatile int FXPresentSkip;
extern volatile int FXPresentOk;
extern volatile int FXCameraGapMaxMs;
extern volatile int FXMaxGapMs;
extern volatile int FXBigGapCount;
extern volatile int FXCameraDropLate;
extern volatile int FXCameraDropNoBuffer;
extern volatile int FXCameraDropOther;

/// 可选监听：从扬声器放一份推流声音。直播用的声音不走这里，
/// 而是写进宿主的 AudioUnit 麦克风缓冲（见 FXAudioUnit.mm）。
@interface FXAudioOut : NSObject
+ (instancetype)shared;
@property (atomic, readonly) BOOL running;
/// 最近一次启动失败的原因。成功或关闭后为空。直接显示在浮窗上，不依赖系统日志。
@property (atomic, copy, readonly, nullable) NSString *lastError;
- (BOOL)start;
- (void)stop;
@end

@interface FXVideoDecoder : NSObject
/// 用 AVCDecoderConfigurationRecord（FLV sequence header）配置。
- (BOOL)configureWithAVCConfig:(NSData *)avcConfig;
/// 用 SPS/PPS 原始字节配置。
- (BOOL)configureWithSPS:(NSData *)sps pps:(NSData *)pps;
/// 解码一个 Annex-B 访问单元。失败次数过多会自动要求关键帧。
- (void)decodeAnnexB:(NSData *)annexB ptsMs:(int64_t)ptsMs keyframe:(BOOL)keyframe;
- (void)reset;
@property (atomic, assign) BOOL needsKeyframe;
@property (atomic, readonly) int lastWidth;
@property (atomic, readonly) int lastHeight;

@end

/// AAC → PCM（48kHz / 2ch / int16 交织）。
@interface FXAudioDecoder : NSObject

/// AudioSpecificConfig（FLV AAC sequence header）。
- (BOOL)configureWithAudioSpecificConfig:(NSData *)asc;
/// 由 ADTS 头推导（USB 模式直接收 ADTS）。
- (BOOL)configureWithADTSHeader:(NSData *)adts;
/// 裸 AAC 访问单元（一个 AAC frame，1024 samples）。
- (void)decodeRawAAC:(NSData *)rawAac ptsMs:(int64_t)ptsMs;
/// ADTS 帧（含 7/9 字节头）。
- (void)decodeADTS:(NSData *)adts ptsMs:(int64_t)ptsMs;

@property (atomic, readonly) int sampleRate;
@property (atomic, readonly) int channels;

@end

/// USB 帧源：监听 28767，解析 FXP/2。
@interface FXUSBSource : NSObject

+ (instancetype)shared;
- (void)start;
- (void)stop;
@property (atomic, readonly) BOOL running;
@property (atomic, readonly) int listenPort;
- (void)setListenPort:(int)port;

@end

/// 本地视频源：AVAssetReader 循环播放。
@interface FXFileSource : NSObject

+ (instancetype)shared;
- (BOOL)openURL:(NSURL *)url error:(NSError **)error;
- (void)start;
- (void)stop;
@property (atomic, readonly, nullable) NSURL *currentURL;

@end

/// RTMP 源：转发到 FXRtmpClient（见 FXRtmpClient.h）。
@interface FXRTMPSource : NSObject

+ (instancetype)shared;
- (void)connectURL:(NSURL *)url;
- (void)stop;
@property (atomic, copy, readonly, nullable) NSString *currentURLString;

@end

/// 安装 hook（幂等）。
void FXInstallHooks(void);

typedef struct {
    void *target;
    void *replacement;
    int stubsTotal;
    int stubsMatched;
    int stubsPatched;
    int imagesScanned;
    void *firstPatchedAt;
    void *original;
    NSString *note;
} FXStubHookResult;

FXStubHookResult FXStubHookInstall(const char *name, void *replacement, BOOL dryRun);

/// 直播麦在 AudioUnitRender 的输入通道里取走。输出通道保持原样。
void FXInstallAudioUnitHook(void);
/// 最近 2 秒内是否已经在往宿主麦克风缓冲写推流声音。
BOOL FXAudioUnitActive(void);
/// 进后台 / 结束直播时先停写麦克风，避免取麦线程和宿主析构互相等。
void FXPauseMicReplace(BOOL pause);
/// 丢掉过时 PCM 后，麦克风侧的残留窗也要清空，否则旧声音还会再播一遍。
void FXRequestMicSourceFlush(void);
/// 显示/隐藏浮窗。
void FXShowOverlay(BOOL show);
/// 把浮窗挂到指定 windowScene（主线程内部派发）。
void FXAttachOverlayToScene(UIWindowScene *scene);

/// 创建「账号与卡包」面板（由 FXAccountPanel.mm 实现，调用方负责 present）。
UIViewController *FXCreateAccountPanel(void);

/// 内置品牌 logo（由 FXLogoAsset.mm 提供；dylib 无资源包，PNG 以 base64 编入）。
UIImage *FXLogoImage(void);

NS_ASSUME_NONNULL_END
