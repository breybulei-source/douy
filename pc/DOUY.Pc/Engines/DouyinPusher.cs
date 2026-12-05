using System.Text.Json.Nodes;

namespace DOUY.Pc.Engines;

/// <summary>抖音侧推流状态（数据来自 OBS，因为直推时 DOUY 不碰画面）。</summary>
internal readonly record struct DouyinStatus(bool Active, long DurationMs, long Bytes, bool Reconnecting);

/// <summary>
/// 抖音直推：OBS 直接把画面推到抖音，不经手机、不经本机 RTMP 服务。
/// DOUY 只做三件事：拆地址 → 通过 obs-websocket 写进 OBS → 开播/停播。
/// 停止时会把用户原来在 OBS 里的推流设置还回去（否则下次在 OBS 里直接开播会推到抖音）。
/// </summary>
internal sealed class DouyinPusher : IAsyncDisposable
{
    private readonly ObsWebSocket _obs;
    private string? _prevServer;
    private string? _prevKey;
    private bool _hasPrevious;

    private DouyinPusher(ObsWebSocket obs)
    {
        _obs = obs;
    }

    public string ObsVersion => _obs.ServerVersion;

    public static async Task<DouyinPusher> ConnectAsync(
        string host, int port, string password, TimeSpan timeout, CancellationToken ct = default)
    {
        var obs = await ObsWebSocket.ConnectAsync(host, port, password, timeout, ct).ConfigureAwait(false);
        return new DouyinPusher(obs);
    }

    /// <summary>
    /// 把抖音给的整条推流地址拆成 OBS 需要的「服务器 + 推流码」。
    /// 抖音的地址形如：rtmp://push-xxx.douyincdn.com/third/stream-123456?key=abcdef
    ///   → 服务器 rtmp://push-xxx.douyincdn.com/third
    ///   → 推流码 stream-123456?key=abcdef
    /// 如果用户另外单独填了推流码，就整条当地址、不再拆。
    /// </summary>
    public static bool TrySplitUrl(string? url, string? explicitKey, out string server, out string key, out string error)
    {
        server = string.Empty;
        key = string.Empty;
        error = string.Empty;

        var text = (url ?? string.Empty).Trim().Trim('"');
        if (text.Length == 0)
        {
            error = "请填写抖音的推流地址";
            return false;
        }

        if (!text.StartsWith("rtmp://", StringComparison.OrdinalIgnoreCase)
            && !text.StartsWith("rtmps://", StringComparison.OrdinalIgnoreCase))
        {
            error = "推流地址要以 rtmp:// 或 rtmps:// 开头";
            return false;
        }

        var extraKey = (explicitKey ?? string.Empty).Trim();
        if (extraKey.Length > 0)
        {
            server = text.TrimEnd('/');
            key = extraKey;
            return true;
        }

        // 整条地址 → 拆最后一个 '/'
        var schemeEnd = text.IndexOf("://", StringComparison.Ordinal) + 3;
        var slash = text.LastIndexOf('/');
        if (slash <= schemeEnd || slash >= text.Length - 1)
        {
            error = "地址里找不到推流码，请粘贴抖音给的完整地址（或单独填推流码）";
            return false;
        }

        server = text[..slash];
        key = text[(slash + 1)..];
        return true;
    }

    /// <summary>备份 OBS 原有推流设置 → 写入抖音地址 → 开播。</summary>
    public async Task StartAsync(string server, string key, CancellationToken ct = default)
    {
        // 只在第一次启动时备份，避免二次点击把"抖音地址"自己也备份进去
        if (!_hasPrevious)
        {
            try
            {
                var current = await _obs.RequestAsync("GetStreamServiceSettings", null, ct).ConfigureAwait(false);
                if (current["streamServiceSettings"] is JsonObject settings)
                {
                    _prevServer = settings["server"]?.GetValue<string>();
                    _prevKey = settings["key"]?.GetValue<string>();
                    _hasPrevious = true;
                }
            }
            catch (Exception ex)
            {
                AppLog.Warn("[抖音直推] 读取 OBS 原推流设置失败（停止时可能无法还原）：" + ex.Message);
            }
        }

        await _obs.RequestAsync("SetStreamServiceSettings", new JsonObject
        {
            ["streamServiceType"] = "rtmp_custom",
            ["streamServiceSettings"] = new JsonObject
            {
                ["server"] = server,
                ["key"] = key,
            },
        }, ct).ConfigureAwait(false);

        await _obs.RequestAsync("StartStream", null, ct).ConfigureAwait(false);
    }

    public async Task<DouyinStatus> GetStatusAsync(CancellationToken ct = default)
    {
        var data = await _obs.RequestAsync("GetStreamStatus", null, ct).ConfigureAwait(false);
        return new DouyinStatus(
            Active: data["outputActive"]?.GetValue<bool>() ?? false,
            DurationMs: data["outputDuration"]?.GetValue<long>() ?? 0,
            Bytes: data["outputBytes"]?.GetValue<long>() ?? 0,
            Reconnecting: data["outputReconnecting"]?.GetValue<bool>() ?? false);
    }

    /// <summary>停播并还原 OBS 原来的推流设置。</summary>
    public async Task StopAsync(CancellationToken ct = default)
    {
        try
        {
            await _obs.RequestAsync("StopStream", null, ct).ConfigureAwait(false);
        }
        catch (ObsRequestException ex)
        {
            // 500 = 本来就没在推流，不算错误
            AppLog.Warn("[抖音直推] 停止推流：" + ex.Message);
        }

        // OBS 的 StopStream 是异步的：还在 streaming 时改设置会报
        // "You cannot change stream service settings while streaming"（code 500），
        // 所以要等 outputActive 变成 false 再还原。
        await WaitUntilStoppedAsync(ct).ConfigureAwait(false);

        if (!_hasPrevious)
        {
            return;
        }

        try
        {
            await _obs.RequestAsync("SetStreamServiceSettings", new JsonObject
            {
                ["streamServiceType"] = "rtmp_custom",
                ["streamServiceSettings"] = new JsonObject
                {
                    ["server"] = _prevServer ?? string.Empty,
                    ["key"] = _prevKey ?? string.Empty,
                },
            }, ct).ConfigureAwait(false);
            AppLog.Info("[抖音直推] 已还原 OBS 原有推流设置");
        }
        catch (Exception ex)
        {
            AppLog.Warn("[抖音直推] 还原 OBS 推流设置失败：" + ex.Message);
        }
        finally
        {
            _hasPrevious = false;
        }
    }

    /// <summary>等 OBS 真正停播（最多 5 秒）。</summary>
    private async Task WaitUntilStoppedAsync(CancellationToken ct)
    {
        for (var i = 0; i < 25; i++)
        {
            try
            {
                var status = await GetStatusAsync(ct).ConfigureAwait(false);
                if (!status.Active)
                {
                    return;
                }
            }
            catch
            {
                return;
            }

            try
            {
                await Task.Delay(200, ct).ConfigureAwait(false);
            }
            catch (OperationCanceledException)
            {
                return;
            }
        }

        AppLog.Warn("[抖音直推] 等 OBS 停播超时，仍尝试还原推流设置");
    }

    public ValueTask DisposeAsync() => _obs.DisposeAsync();
}
