#import "FXCommon.h"
#import <sys/socket.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <arpa/inet.h>
#import <unistd.h>
#import <poll.h>
#import <errno.h>
#include <stdlib.h>
#include <string.h>

static const uint32_t kFXMagic = 0x324D5944; // 'F''X''M''2'
static const int kFXHeaderSize = 28;
static const int kFXMaxPayload = 8 * 1024 * 1024;
static const int kDefaultListenPort = 28767;

enum
{
    FXFrameConfig = 0x01,
    FXFramePing = 0x02,
    FXFramePong = 0x03,
    FXFrameStop = 0x04,
    FXFrameRequestIdr = 0x05,
    FXFrameVideo = 0x10,
    FXFrameAudio = 0x11,
    FXFrameMeta = 0x12,
};

static BOOL FXReadExact(int fd, void *buffer, size_t length, int timeoutMs)
{
    uint8_t *cursor = (uint8_t *)buffer;
    size_t remaining = length;
    const int64_t deadline = (int64_t)(CFAbsoluteTimeGetCurrent() * 1000.0) + timeoutMs;

    while (remaining > 0)
    {
        struct pollfd pfd = { fd, POLLIN, 0 };
        int64_t left = deadline - (int64_t)(CFAbsoluteTimeGetCurrent() * 1000.0);
        if (left <= 0)
        {
            return NO;
        }

        int ready = poll(&pfd, 1, (int)left);
        if (ready <= 0)
        {
            return NO;
        }

        ssize_t n = recv(fd, cursor, remaining, 0);
        if (n <= 0)
        {
            return NO;
        }

        cursor += n;
        remaining -= (size_t)n;
    }

    return YES;
}

static uint32_t FXReadU32(const uint8_t *p) { return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24); }
static uint16_t FXReadU16(const uint8_t *p) { return (uint16_t)(p[0] | (p[1] << 8)); }
static int64_t FXReadI64(const uint8_t *p) { return (int64_t)((uint64_t)FXReadU32(p) | ((uint64_t)FXReadU32(p + 4) << 32)); }

/// 握手之前电脑可能已经把视频帧写进来。先攒着，跳到 DYH2/2 之后再按帧读。
typedef struct {
    int fd;
    uint8_t *bytes;
    size_t cap;
    size_t len;
    size_t pos;
} FXPending;

static void FXPendingInit(FXPending *pending, int fd)
{
    pending->fd = fd;
    pending->cap = 256 * 1024;
    pending->bytes = (uint8_t *)malloc(pending->cap);
    pending->len = 0;
    pending->pos = 0;
}

static void FXPendingFree(FXPending *pending)
{
    free(pending->bytes);
    pending->bytes = NULL;
}

static void FXPendingCompact(FXPending *pending)
{
    if (pending->pos == 0)
    {
        return;
    }
    if (pending->pos >= pending->len)
    {
        pending->pos = 0;
        pending->len = 0;
        return;
    }
    memmove(pending->bytes, pending->bytes + pending->pos, pending->len - pending->pos);
    pending->len -= pending->pos;
    pending->pos = 0;
}

static BOOL FXPendingMore(FXPending *pending, int timeoutMs)
{
    FXPendingCompact(pending);
    if (pending->bytes == NULL || pending->len >= pending->cap)
    {
        return NO;
    }
    size_t room = pending->cap - pending->len;
    if (room > 8192)
    {
        room = 8192;
    }
    struct pollfd pfd = { pending->fd, POLLIN, 0 };
    if (poll(&pfd, 1, timeoutMs) <= 0)
    {
        return NO;
    }
    ssize_t n = recv(pending->fd, pending->bytes + pending->len, room, 0);
    if (n <= 0)
    {
        return NO;
    }
    pending->len += (size_t)n;
    return YES;
}

static BOOL FXPendingRead(FXPending *pending, void *destination, size_t length, int timeoutMs)
{
    uint8_t *out = (uint8_t *)destination;
    while (length > 0)
    {
        if (pending->pos >= pending->len && !FXPendingMore(pending, timeoutMs))
        {
            return NO;
        }
        size_t have = pending->len - pending->pos;
        size_t take = have < length ? have : length;
        memcpy(out, pending->bytes + pending->pos, take);
        pending->pos += take;
        out += take;
        length -= take;
    }
    return YES;
}

static BOOL FXPendingHandshake(FXPending *pending)
{
    const char mark[6] = {'D', 'Y', 'H', '2', '/', '2'};
    int64_t deadline = (int64_t)(CFAbsoluteTimeGetCurrent() * 1000.0) + 8000;
    while ((int64_t)(CFAbsoluteTimeGetCurrent() * 1000.0) < deadline)
    {
        const uint8_t *bytes = pending->bytes + pending->pos;
        size_t count = pending->len - pending->pos;
        BOOL needMore = YES;
        for (size_t i = 0; i + 6 <= count; i++)
        {
            if (memcmp(bytes + i, mark, 6) != 0)
            {
                continue;
            }
            int newlines = 0;
            for (size_t j = i + 6; j < count; j++)
            {
                if (bytes[j] != '\n')
                {
                    continue;
                }
                newlines++;
                if (newlines >= 2)
                {
                    pending->pos += j + 1;
                    return YES;
                }
            }
            needMore = YES;
            break;
        }
        if (!needMore)
        {
            continue;
        }
        if (!FXPendingMore(pending, 500))
        {
            if (pending->len > pending->cap - 4096)
            {
                return NO;
            }
        }
        if (pending->pos == 0 && pending->len > pending->cap - 4096)
        {
            size_t keep = 32;
            memmove(pending->bytes, pending->bytes + pending->len - keep, keep);
            pending->len = keep;
        }
    }
    return NO;
}

@interface FXUSBSource ()
- (void)acceptLoop;
- (void)sessionLoop:(int)fd;
@end

@implementation FXUSBSource
{
    int _listenFd;
    int _port;
    BOOL _running;
    NSThread *_acceptThread;
    NSLock *_sessionLock;
    int _sessionFd;
}

+ (instancetype)shared
{
    static FXUSBSource *source = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        source = [[FXUSBSource alloc] init];
    });
    return source;
}

- (instancetype)init
{
    if ((self = [super init]))
    {
        _listenFd = -1;
        _sessionFd = -1;
        _port = kDefaultListenPort;
        _sessionLock = [[NSLock alloc] init];
    }
    return self;
}

- (BOOL)running
{
    return _running;
}

- (int)listenPort
{
    return _port;
}

- (void)setListenPort:(int)port
{
    if (port > 0 && port < 65536)
    {
        _port = port;
    }
}

- (void)start
{
    if (_running)
    {
        return;
    }

    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0)
    {
        [[FXMediaStore shared] setStatus:@"USB 无法创建监听套接字"];
        return;
    }

    int reuse = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, sizeof(reuse));

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons((uint16_t)_port);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK); // 只接受本机（usbmuxd 在设备侧回环）

    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0 || listen(fd, 4) < 0)
    {
        close(fd);
        [[FXMediaStore shared] setStatus:@"USB 端口 28767 被占用"];
        return;
    }

    _listenFd = fd;
    _running = YES;
    [[FXMediaStore shared] setMode:FXSourceModeUSB];
    [[FXMediaStore shared] setMicMuted:YES];
    [[FXMediaStore shared] setStatus:@"USB 等待连接 · 麦克风替换开"];

    _acceptThread = [[NSThread alloc] initWithTarget:self selector:@selector(acceptLoop) object:nil];
    _acceptThread.name = @"fx-usb-accept";
    _acceptThread.qualityOfService = NSQualityOfServiceUtility;
    [_acceptThread start];
}

- (void)stop
{
    _running = NO;

    if (_listenFd >= 0)
    {
        close(_listenFd);
        _listenFd = -1;
    }

    [_sessionLock lock];
    if (_sessionFd >= 0)
    {
        close(_sessionFd);
        _sessionFd = -1;
    }
    [_sessionLock unlock];

    [[FXMediaStore shared] invalidateVideo];
    [[FXMediaStore shared] resetAudio];
    [[FXMediaStore shared] setStatus:@"USB 已关闭"];
}

- (void)acceptLoop
{
    while (_running)
    {
        struct pollfd pfd = { _listenFd, POLLIN, 0 };
        int ready = poll(&pfd, 1, 500);
        if (!_running)
        {
            break;
        }

        if (ready <= 0)
        {
            continue;
        }

        int fd = accept(_listenFd, NULL, NULL);
        if (fd < 0)
        {
            continue;
        }

        int nodelay = 1;
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &nodelay, sizeof(nodelay));
        int nosigpipe = 1;
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosigpipe, sizeof(nosigpipe));

        [_sessionLock lock];
        if (_sessionFd >= 0)
        {
            close(_sessionFd); // 新会话顶掉旧会话
        }
        _sessionFd = fd;
        [_sessionLock unlock];

        [[FXMediaStore shared] setStatus:@"USB 已连接 · 等待画面"];
        [NSThread detachNewThreadWithBlock:^{
            [self sessionLoop:fd];
        }];
    }
}

- (void)sessionLoop:(int)fd
{
    // 握手文字前面可能已经排着视频帧。跳到 DYH2/2 再开始按帧读，避免整条 USB 对不齐。
    FXPending pending;
    FXPendingInit(&pending, fd);
    if (pending.bytes == NULL || !FXPendingHandshake(&pending))
    {
        FXPendingFree(&pending);
        close(fd);
        return;
    }

    NSDictionary *meta = [FXMediaStore shared].videoMeta;
    NSString *ack = [NSString stringWithFormat:@"DYA2/2\n{\"status\":\"ok\",\"app\":\"DOUY iOS\",\"version\":\"V36\",\"width\":%d,\"height\":%d}\n",
                                               [meta[@"width"] intValue], [meta[@"height"] intValue]];
    NSData *ackData = [ack dataUsingEncoding:NSUTF8StringEncoding];
    send(fd, ackData.bytes, ackData.length, 0);

    FXVideoDecoder *video = [[FXVideoDecoder alloc] init];
    FXAudioDecoder *audio = [[FXAudioDecoder alloc] init];
    [[FXMediaStore shared] resetAudio];
    [[FXMediaStore shared] setStatus:@"USB 已连接 · 等待视频参数"];

    uint8_t header[kFXHeaderSize];
    BOOL stopping = NO;
    BOOL playingHintShown = NO;
    while (_running && !stopping)
    {
        if (!FXPendingRead(&pending, header, kFXHeaderSize, 6000))
        {
            break;
        }

        uint32_t magic = FXReadU32(header);
        if (magic != kFXMagic)
        {
            break;
        }

        uint8_t type = header[4];
        uint8_t flags = header[5];
        uint16_t channel = FXReadU16(header + 6);
        int64_t ptsMs = FXReadI64(header + 8) / 1000;
        int64_t dtsMs = FXReadI64(header + 16) / 1000;
        uint32_t length = FXReadU32(header + 24);

        (void)channel;
        (void)dtsMs;

        if (length > (uint32_t)kFXMaxPayload)
        {
            break;
        }

        NSMutableData *payload = length > 0 ? [NSMutableData dataWithLength:length] : nil;
        if (length > 0 && !FXPendingRead(&pending, payload.mutableBytes, length, 6000))
        {
            break;
        }

        switch (type)
        {
            case FXFrameVideo:
            {
                BOOL keyframe = (flags & 0x01) != 0;
                [video decodeAnnexB:payload ptsMs:ptsMs keyframe:keyframe];

                // 第一次真正解出画面后更新状态，否则界面会一直停在"等待视频参数"
                if (!playingHintShown && [video lastWidth] > 0)
                {
                    playingHintShown = YES;
                    FXMediaStore *store = [FXMediaStore shared];
                    [store setStatus:
                        [NSString stringWithFormat:@"USB 播放中 %dx%d · %@ · %@",
                            [video lastWidth], [video lastHeight],
                            store.micMuted ? @"麦克风替换开" : @"手机麦开",
                            [store audioArrived] ? @"推流声音已进入" : @"等待推流声音"]];
                }
                break;
            }
            case FXFrameAudio:
            {
                [audio decodeADTS:payload ptsMs:ptsMs];
                break;
            }
            case FXFrameConfig:
            {
                // ⚠️ 关键修复：USB 路径以前把配置帧直接丢弃，导致 FXVideoDecoder 的
                // _format 永远为 NULL，decodeAnnexB 首行就 return —— 一帧都解不出来，
                // 钩子只能放行真实摄像头（表现就是"等待视频参数"+原相机画面）。
                BOOL ok = [video configureWithAVCConfig:payload];
                [[FXMediaStore shared] setStatus:
                    ok ? @"USB 已连接 · 等待画面" : @"USB 视频参数无效"];
                break;
            }
            case FXFrameMeta:
            {
                // 元信息（分辨率/编码）只影响状态显示，真正的解码由 Config 帧初始化
                break;
            }
            case FXFramePing:
            {
                uint8_t pong[kFXHeaderSize] = {0};
                pong[0] = (uint8_t)(kFXMagic & 0xFF);
                pong[1] = (uint8_t)((kFXMagic >> 8) & 0xFF);
                pong[2] = (uint8_t)((kFXMagic >> 16) & 0xFF);
                pong[3] = (uint8_t)((kFXMagic >> 24) & 0xFF);
                pong[4] = FXFramePong;
                send(fd, pong, sizeof(pong), 0);
                break;
            }
            case FXFrameStop:
            {
                stopping = YES;
                break;
            }
            default:
                break;
        }
    }

    FXPendingFree(&pending);
    close(fd);
    [_sessionLock lock];
    if (_sessionFd == fd)
    {
        _sessionFd = -1;
    }
    [_sessionLock unlock];

    [[FXMediaStore shared] setStatus:@"USB 等待连接"];
}

@end
