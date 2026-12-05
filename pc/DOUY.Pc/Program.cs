using System.Net;
using System.Net.Sockets;
using DOUY.Pc.Engines;
using DOUY.Pc.Media;
using DOUY.Pc.Rtmp;
using DOUY.Pc.Usb;

namespace DOUY.Pc;

internal static class Program
{
    [STAThread]
    private static int Main(string[] args)
    {
        // 日志统一 UTF-8，避免重定向到文件/CI 里中文变问号
        try
        {
            Console.OutputEncoding = System.Text.Encoding.UTF8;
        }
        catch
        {
            // WinExe 双击（无控制台）时设置会抛，忽略即可
        }

        var command = args.Length > 0 ? args[0].ToLowerInvariant() : "gui";
        EnsureWritableTemp();
        AppLog.Info($"==== DOUY.Pc 启动 · 模式 {command} · 日志 {AppLog.LogFilePath}");
        try
        {
            switch (command)
            {
                case "serve":
                case "headless":
                    return RequireSavedLicense() ? Headless(args) : 3;
                case "list":
                    return ListDevices();
                case "douyin-test":
                    return RequireSavedLicense() ? DouyinTest(args) : 3;
                case "usb-probe":
                    return RequireSavedLicense() ? UsbProbe(args) : 3;
                case "gui":
                case "":
                    // 界面初始化失败不该直接要命（某些环境下 .NET 会在临时目录建文件）
                    try
                    {
                        ApplicationConfiguration.Initialize();
                    }
                    catch (Exception ex)
                    {
                        AppLog.Warn("界面初始化失败（继续尝试启动）：" + ex.Message);
                    }

                    // 便携包约定：DOUY 与 OBS 同级，启动 DOUY 时顺带唤醒 OBS
                    using (var login = new PcLoginForm())
                    {
                        if (login.ShowDialog() != DialogResult.OK) return 0;
                    }
                    ObsBootstrap.TryLaunch();
                    RunGui();
                    return 0;
                default:
                    Console.Error.WriteLine("用法: DOUY.Pc [gui | list | serve ...]");
                    return 2;
            }
        }
        catch (Exception ex)
        {
            AppLog.Error("致命错误", ex);
            ShowFatal(ex);
            return 1;
        }
    }

    /// <summary>
    /// 跑主窗口。构造/初始化抛异常时绝不能静默退出——用户会看到"OBS 起来了但兜鱼没界面"，
    /// 却没有任何提示。这里把异常显示出来并写进日志。
    /// </summary>
    private static bool RequireSavedLicense()
    {
        try
        {
            using var license = new PcLicenseClient();
            if (license.RestoreAsync(CancellationToken.None).GetAwaiter().GetResult() == true) return true;
        }
        catch (Exception ex) when (ex is PcLicenseException or HttpRequestException or OperationCanceledException
            or System.Text.Json.JsonException or System.Security.Cryptography.CryptographicException)
        {
            AppLog.Warn("命令行授权核验失败，请打开兜鱼登录并核对卡密。");
        }
        Console.Error.WriteLine("请先打开兜鱼，登录并确认卡密有效。");
        return false;
    }

    private static void RunGui()
    {
        try
        {
            Application.Run(new MainForm());
        }
        catch (Exception ex)
        {
            AppLog.Error("图形界面启动失败", ex);
            ShowFatal(ex);
        }
    }

    private static void ShowFatal(Exception ex)
    {
        try
        {
            var text = "兜鱼启动失败：\n\n" + ex.Message +
                       "\n\n日志文件：\n" + AppLog.LogFilePath +
                       "\n\n把这份日志发出来就能定位问题。";
            MessageBox.Show(text, "兜鱼 DOUY", MessageBoxButtons.OK, MessageBoxIcon.Error);
        }
        catch
        {
            // 连弹窗都失败（无桌面会话等），只能靠日志
        }
    }

    /// <summary>
    /// 抖音直推自测：用本机 RTMP 服务器冒充抖音，验证「拆地址 → 写进 OBS → 开播 → 查状态 → 停播还原」。
    /// 用法：DOUY.Pc.exe douyin-test [--url rtmp://127.0.0.1:19355/live/douy] [--seconds 8]
    /// 前置：OBS 已用便携包启动，且 obs-websocket 已开启。
    /// </summary>
    private static int DouyinTest(string[] args)
    {
        var url = Arg(args, "--url") ?? "rtmp://127.0.0.1:19355/live/douy";
        var seconds = int.TryParse(Arg(args, "--seconds"), out var parsed) ? parsed : 8;

        if (!DouyinPusher.TrySplitUrl(url, null, out var server, out var key, out var error))
        {
            Console.Error.WriteLine("推流地址无效：" + error);
            return 2;
        }

        Console.WriteLine($"服务器: {server}");
        Console.WriteLine($"推流码: {key}");

        var endpoint = ObsWebSocket.TryReadEndPoint();
        Console.WriteLine($"websocket: enabled={endpoint.Enabled} port={endpoint.Port} password={(endpoint.Password.Length > 0 ? "已设置" : "无")}");
        if (!endpoint.Enabled)
        {
            Console.Error.WriteLine("OBS 的 obs-websocket 没有开启，无法继续");
            return 3;
        }

        try
        {
            using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(60));
            var pusher = DouyinPusher.ConnectAsync(
                "127.0.0.1", endpoint.Port, endpoint.Password, TimeSpan.FromSeconds(5), cts.Token)
                .GetAwaiter().GetResult();

            Console.WriteLine("已连接 OBS websocket · 版本 " + pusher.ObsVersion);
            pusher.StartAsync(server, key, cts.Token).GetAwaiter().GetResult();
            Console.WriteLine("已写入推流地址并 StartStream");

            for (var i = 0; i < seconds; i++)
            {
                Thread.Sleep(1000);
                var status = pusher.GetStatusAsync(cts.Token).GetAwaiter().GetResult();
                Console.WriteLine($"  {i + 1}s  active={status.Active}  duration={status.DurationMs}ms  bytes={status.Bytes}");
            }

            pusher.StopAsync(cts.Token).GetAwaiter().GetResult();
            Console.WriteLine("已 StopStream 并还原 OBS 原有推流设置");
            pusher.DisposeAsync().AsTask().GetAwaiter().GetResult();
            return 0;
        }
        catch (Exception ex)
        {
            Console.Error.WriteLine("抖音直推自测失败：" + ex.Message);
            return 1;
        }
    }

    /// <summary>
    /// .NET 运行时/界面库会往临时目录写文件。C 盘只剩几百 MB 或临时目录不可写时，
    /// 程序会在真正干活的代码之前就异常退出（现象就是"点了没反应"）。
    /// 这里提前探测，不可写就换到程序自己目录下的 temp/。
    /// </summary>
    private static void EnsureWritableTemp()
    {
        try
        {
            var current = Path.GetTempPath();
            if (IsWritable(current))
            {
                return;
            }

            var fallback = Path.Combine(AppContext.BaseDirectory, "temp");
            Directory.CreateDirectory(fallback);
            if (!IsWritable(fallback))
            {
                return;
            }

            Environment.SetEnvironmentVariable("TEMP", fallback);
            Environment.SetEnvironmentVariable("TMP", fallback);
            AppLog.Warn($"[临时目录] {current} 不可写，已改用 {fallback}");
        }
        catch (Exception ex)
        {
            try
            {
                AppLog.Warn("[临时目录] 检查失败：" + ex.Message);
            }
            catch
            {
                // 连日志都写不了，只能放弃
            }
        }
    }

    private static bool IsWritable(string dir)
    {
        try
        {
            var probe = Path.Combine(dir, "duoy-" + Guid.NewGuid().ToString("N")[..8] + ".tmp");
            File.WriteAllText(probe, "ok");
            File.Delete(probe);
            return true;
        }
        catch
        {
            return false;
        }
    }

    /// <summary>
    /// USB 链路自检：连 Apple 服务 → 列设备 → 建隧道，每一步都打印结果。
    /// 用法：DOUY.Pc.exe usb-probe [--device-port 28767]
    /// </summary>
    /// <summary>扫描一段设备端口，找出手机上有程序在监听的那个（Number=3 表示没人监听）。</summary>
    private static int UsbScan(string range)
    {
        var parts = range.Split('-', 2);
        if (parts.Length != 2 || !int.TryParse(parts[0], out var from) || !int.TryParse(parts[1], out var to))
        {
            Console.Error.WriteLine("用法：usb-probe --scan 28750-28790");
            return 2;
        }

        try
        {
            using var probe = UsbMuxClient.ConnectToService();
            var devices = probe.ListDevices();
            if (devices.Count == 0)
            {
                Console.Error.WriteLine("没有可用设备");
                return 2;
            }

            Console.WriteLine($"设备 DeviceID={devices[0].DeviceId}，扫描端口 {from}-{to} …");
        }
        catch (Exception ex)
        {
            Console.Error.WriteLine("连接 Apple 服务失败：" + ex.Message);
            return 1;
        }

        var found = new List<int>();
        for (var port = from; port <= to; port++)
        {
            try
            {
                using var mux = UsbMuxClient.ConnectToService();
                var list = mux.ListDevices();
                if (list.Count == 0)
                {
                    continue;
                }

                var ok = mux.ConnectRaw(list[0].DeviceId, port, 8, 1, true, true, out var report);
                if (ok)
                {
                    Console.WriteLine($"  ✓ 端口 {port} 可连接");
                    found.Add(port);
                }
                else if (!report.Contains("Number=3", StringComparison.Ordinal))
                {
                    Console.WriteLine($"  ? 端口 {port} 非拒绝响应 — {report}");
                    found.Add(port);
                }
            }
            catch
            {
                // 跳过异常端口
            }
        }

        if (found.Count == 0)
        {
            Console.Error.WriteLine($"  ✗ {from}-{to} 全部 CONNREFUSED —— 手机上的插件没在监听");
            return 1;
        }

        Console.WriteLine($"找到 {found.Count} 个：{string.Join(", ", found)}");
        return 0;
    }

    private static int UsbProbe(string[] args)
    {
        var devicePort = int.TryParse(Arg(args, "--device-port"), out var p) ? p : 28767;

        // --scan 28000-29000：扫描端口范围，找出手机插件实际在监听哪个端口
        var scan = Arg(args, "--scan");
        if (!string.IsNullOrWhiteSpace(scan))
        {
            return UsbScan(scan!);
        }

        Console.WriteLine($"== USB 链路自检（设备端口 {devicePort}）==");

        List<UsbMuxClient.DeviceInfo> devices;
        try
        {
            using var probe = UsbMuxClient.ConnectToService();
            Console.WriteLine("✓ 1/3 已连接 Apple Mobile Device 服务 (127.0.0.1:27015)");

            devices = probe.ListDevices();
            Console.WriteLine($"✓ 2/3 设备列表：{devices.Count} 台");
            foreach (var d in devices)
            {
                Console.WriteLine($"      DeviceID={d.DeviceId}  UDID={d.Udid}  方式={d.ConnectionType}");
            }
        }
        catch (Exception ex)
        {
            Console.Error.WriteLine("✗ 连接 Apple 服务失败：" + ex.Message);
            return 1;
        }

        if (devices.Count == 0)
        {
            Console.Error.WriteLine("✗ 没有可用设备：检查数据线（要能传数据）、换 USB 口、手机解锁并信任");
            return 2;
        }

        var deviceId = devices[0].DeviceId;

        // 先走生产代码路径（msg=8 + plist + htons），这是按参考实现修正后的写法
        Console.WriteLine($"→ 3/3 用生产代码建立隧道（DeviceID={deviceId} :{devicePort}）");
        try
        {
            using var mux = UsbMuxClient.ConnectToService();
            var list = mux.ListDevices();
            if (list.Count > 0)
            {
                mux.ConnectToDevice(list[0].DeviceId, devicePort);
                Console.WriteLine("✓✓ 隧道建立成功！生产代码路径可用");
                return 0;
            }
        }
        catch (Exception ex)
        {
            Console.WriteLine($"✗ 生产路径失败：{ex.Message}");
            Console.WriteLine();
            Console.WriteLine("→ 继续穷举各种组合，供排查：");
        }

        // 穷举 header.message × header.version，找出 Apple 服务真正接受的组合
        var variants = new List<(string Name, uint Msg, uint Ver, bool Net, bool Minimal)>();
        foreach (var msg in new uint[] { 8, 2, 3 })
        {
            foreach (var ver in new uint[] { 1, 0 })
            {
                variants.Add(($"msg={msg} ver={ver} 大端 精简", msg, ver, true, true));
            }
        }

        // 端口不发字节序的写法（万一设备端自己做转换）
        variants.Add(("msg=8 ver=1 原始端口 精简", 8, 1, false, true));
        variants.Add(("msg=8 ver=1 原始端口 完整", 8, 1, false, false));

        foreach (var v in variants)
        {
            try
            {
                using var mux = UsbMuxClient.ConnectToService();
                var list = mux.ListDevices();
                if (list.Count == 0)
                {
                    Console.WriteLine($"  [{v.Name}] 设备列表变空，跳过");
                    continue;
                }

                var ok = mux.ConnectRaw(list[0].DeviceId, devicePort, v.Msg, v.Ver, v.Net, v.Minimal, out var report);
                Console.WriteLine($"  [{v.Name}] {(ok ? "✓ 成功" : "✗ 失败")} — {report}");
                if (ok)
                {
                    Console.WriteLine();
                    Console.WriteLine("✓✓ 找到可用组合，把这一行发我即可");
                    return 0;
                }
            }
            catch (Exception ex)
            {
                Console.WriteLine($"  [{v.Name}] 异常：{ex.Message}");
            }
        }

        Console.Error.WriteLine();
        Console.Error.WriteLine("✗ 所有组合都失败 —— 把上面几行发我");
        return 1;
    }

    private static string? Arg(string[] args, string name)
    {
        for (var i = 0; i < args.Length - 1; i++)
        {
            if (string.Equals(args[i], name, StringComparison.OrdinalIgnoreCase))
            {
                return args[i + 1];
            }
        }

        return null;
    }

    private static bool HasFlag(string[] args, string name) =>
        args.Any(a => string.Equals(a, name, StringComparison.OrdinalIgnoreCase));

    private static int ListDevices()    {
        try
        {
            using var mux = UsbMuxClient.ConnectToService();
            var devices = mux.ListDevices();
            Console.WriteLine($"{{\"devices\":[{string.Join(",", devices.Select(d => $"{{\"udid\":\"{d.Udid}\",\"connection\":\"{d.ConnectionType}\"}}"))}]}}");
            return 0;
        }
        catch (Exception ex)
        {
            AppLog.Error("无法连接 Apple Mobile Device 服务", ex);
            return 1;
        }
    }

    /// <summary>
    /// 无界面模式（自动化测试 / 服务器部署）：
    ///   serve --port 19350 [--path live/douy] [--phone 127.0.0.1:28767]
    ///         [--usb] [--device-port 28767] [--udid XXX] [--dump out_prefix]
    /// </summary>
    private static int Headless(string[] args)
    {
        var port = int.TryParse(Arg(args, "--port"), out var p) ? p : 19350;
        var path = Arg(args, "--path") ?? "live/douy";
        var phone = Arg(args, "--phone");
        var dump = Arg(args, "--dump");
        var useUsb = HasFlag(args, "--usb") || phone == null;
        var devicePort = int.TryParse(Arg(args, "--device-port"), out var dp) ? dp : 28767;
        var udid = Arg(args, "--udid");

        using var server = new RtmpServer();
        using var hub = new MediaHub();
        hub.Attach(server);
        server.Start(port, path);

        FileStream? videoDump = null;
        FileStream? audioDump = null;
        if (!string.IsNullOrEmpty(dump))
        {
            videoDump = File.Create($"{dump}.h264");
            audioDump = File.Create($"{dump}.aac");
            long videoBytes = 0;
            long audioBytes = 0;
            hub.Subscribe(frame =>
            {
                if (frame.Kind == MediaKind.Video && videoDump != null)
                {
                    videoDump.Write(frame.Payload);
                    videoDump.Flush();
                    videoBytes += frame.Payload.Length;
                    if (hub.VideoFrames % 60 == 0)
                    {
                        AppLog.Info($"已写出 {hub.VideoFrames} 帧视频 / {videoBytes / 1024} KiB");
                    }
                }
                else if (frame.Kind == MediaKind.Audio && audioDump != null)
                {
                    audioDump.Write(frame.Payload);
                    audioDump.Flush();
                    audioBytes += frame.Payload.Length;
                }
            });
        }

        UsbBridge? bridge = null;
        if (useUsb || phone != null)
        {
            bridge = new UsbBridge(hub, udid, devicePort, phone);
            bridge.StateChanged += (state, message) => AppLog.Info($"[状态] {state} · {message}");
            bridge.Start();
        }

        AppLog.Info("=== 兜鱼复刻版 · 无界面模式 ===");
        AppLog.Info($"RTMP: rtmp://127.0.0.1:{port}/{path}");
        foreach (var ip in LocalAddresses())
        {
            AppLog.Info($"局域网: rtmp://{ip}:{port}/{path}");
        }

        var stop = false;
        Console.CancelKeyPress += (_, e) =>
        {
            e.Cancel = true;
            stop = true;
        };

        // 无控制台（被重定向 / 服务方式）时 Console.KeyAvailable 会抛异常
        var canReadKeys = true;
        try
        {
            _ = Console.KeyAvailable;
        }
        catch (InvalidOperationException)
        {
            canReadKeys = false;
        }

        while (!stop && !(canReadKeys && Console.KeyAvailable))
        {
            Thread.Sleep(500);
        }

        AppLog.Info($"结束：视频 {hub.VideoFrames} 帧 / 音频 {hub.AudioFrames} 帧" +
                    (bridge != null ? $" / USB 发送 {bridge.FramesSent} 帧 {bridge.BytesSent / 1024} KiB" : string.Empty));
        bridge?.Stop();
        videoDump?.Dispose();
        audioDump?.Dispose();
        return 0;
    }

    public static IEnumerable<string> LocalAddresses()
    {
        var results = new List<string>();
        try
        {
            foreach (var ni in System.Net.NetworkInformation.NetworkInterface.GetAllNetworkInterfaces())
            {
                if (ni.OperationalStatus != System.Net.NetworkInformation.OperationalStatus.Up)
                {
                    continue;
                }

                if (ni.NetworkInterfaceType is System.Net.NetworkInformation.NetworkInterfaceType.Loopback)
                {
                    continue;
                }

                foreach (var addr in ni.GetIPProperties().UnicastAddresses)
                {
                    if (addr.Address.AddressFamily == AddressFamily.InterNetwork)
                    {
                        results.Add(addr.Address.ToString());
                    }
                }
            }
        }
        catch
        {
            // ignore
        }

        return results;
    }
}
