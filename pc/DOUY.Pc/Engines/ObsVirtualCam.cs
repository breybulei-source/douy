using System.Text.Json.Nodes;

namespace DOUY.Pc.Engines;

/// <summary>
/// 电脑直播：把 OBS 自带虚拟摄像头交给直播伴侣当普通摄像头。
/// 设备名仍是 OBS Virtual Camera，官方教程就是这条路，不伪装品牌。
/// </summary>
internal static class ObsVirtualCam
{
    public static async Task<string> StartAsync(CancellationToken ct = default)
    {
        var health = ObsBootstrap.DiagnoseVirtualCam();
        AppLog.Info("[OBS]\n" + health.Report());

        if (!ObsBootstrap.TryInstallVirtualCamDriver())
        {
            throw new InvalidOperationException(
                health.Report()
                + "\n\n请在弹出的权限窗口点「是」，让虚拟摄像头改绑到兜鱼正在用的那套 OBS。");
        }

        var target = ObsBootstrap.FindObs();
        if (string.IsNullOrWhiteSpace(target))
        {
            throw new InvalidOperationException("没有找到 OBS。请把免安装版放在兜鱼程序旁边。");
        }

        if (ObsBootstrap.IsObsRunning() && !ObsBootstrap.IsObsExeRunning(target))
        {
            AppLog.Warn("[OBS] 正在运行的不是兜鱼这套 OBS，将关掉后重开。");
            ObsBootstrap.RestartObs();
            await Task.Delay(2500, ct).ConfigureAwait(false);
        }
        else if (!ObsBootstrap.IsObsExeRunning(target))
        {
            ObsBootstrap.TryLaunch();
            await Task.Delay(1500, ct).ConfigureAwait(false);
        }

        return await StartOnceAsync(restarted: false, ct).ConfigureAwait(false);
    }

    private static async Task<string> StartOnceAsync(bool restarted, CancellationToken ct)
    {
        var endpoint = ObsWebSocket.TryReadEndPoint();
        if (!endpoint.Enabled)
        {
            throw new InvalidOperationException(
                "OBS 的 WebSocket 还没打开。请先完全退出 OBS，再重新打开兜鱼。");
        }

        ObsWebSocket? obs = null;
        Exception? last = null;
        for (var i = 0; i < 24; i++)
        {
            ct.ThrowIfCancellationRequested();
            try
            {
                obs = await ObsWebSocket.ConnectAsync(
                    "127.0.0.1",
                    endpoint.Port,
                    endpoint.Password,
                    TimeSpan.FromSeconds(2),
                    ct).ConfigureAwait(false);
                last = null;
                break;
            }
            catch (Exception ex)
            {
                last = ex;
                await Task.Delay(500, ct).ConfigureAwait(false);
            }
        }

        if (obs == null)
        {
            throw new InvalidOperationException(
                "连不上 OBS。" + (last?.Message ?? "请确认 OBS 已打开。"));
        }

        try
        {
            var status = await obs.RequestAsync("GetVirtualCamStatus", null, ct).ConfigureAwait(false);
            var active = status["outputActive"]?.GetValue<bool>() ?? false;
            if (!active)
            {
                await obs.RequestAsync("StartVirtualCam", null, ct).ConfigureAwait(false);
            }
        }
        catch (ObsRequestException ex) when (ex.Code == 604 && !restarted)
        {
            await obs.DisposeAsync().ConfigureAwait(false);
            obs = null;
            AppLog.Warn("[OBS] 虚拟摄像头驱动尚未被 OBS 加载，正在改绑并重开 OBS…");
            ObsBootstrap.TryInstallVirtualCamDriver();
            ObsBootstrap.RestartObs();
            await Task.Delay(2500, ct).ConfigureAwait(false);
            return await StartOnceAsync(restarted: true, ct).ConfigureAwait(false);
        }
        finally
        {
            if (obs != null)
            {
                await obs.DisposeAsync().ConfigureAwait(false);
            }
        }

        AppLog.Info("[OBS] 虚拟摄像头已打开。直播伴侣请把摄像头选成 OBS Virtual Camera。");
        return "虚拟摄像头已打开。\n\n直播伴侣：添加素材 → 外接设备 → 摄像头 → 选「OBS Virtual Camera」。\n"
            + "这是抖音官方支持的做法，设备名就是 OBS Virtual Camera。";
    }
}
