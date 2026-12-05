using System.Diagnostics;
using System.Text;
using System.Text.Json;
using Microsoft.Win32;

namespace DOUY.Pc;

/// <summary>
/// 启动 DOUY 时先把 OBS 的运行环境准备好，再把 OBS 唤醒（只针对图形界面模式）。
///   * 便携包布局：DOUY\DOUY.Pc.exe 与 OBS\bin\64bit\obs64.exe 同级
///   * 先检查 Microsoft Visual C++ 运行库，缺了/太旧就静默装包内自带的 VC_redist.x64.exe
///   * OBS 已经在跑就什么都不做（不重启、不抢焦点）
///   * 便携包（带 portable_config）用 --portable 启动，配置留在包内不写用户目录
///   * 任何一步失败都只记日志，绝不影响 DOUY 自身启动
/// </summary>
internal static class ObsBootstrap
{
    // OBS 32.x 需要较新的 VC++ 运行时；低于这个版本就判定为"太旧"
    private static readonly Version MinVcRuntime = new(14, 40);

    public static void TryLaunch()
    {
        try
        {
            EnsureVcRuntime();
        }
        catch (Exception ex)
        {
            AppLog.Warn("[OBS] 检查 VC++ 运行库时出错（继续尝试启动 OBS）：" + ex.Message);
        }

        try
        {
            var exe = FindObs();
            if (exe == null)
            {
                if (IsObsRunning())
                {
                    AppLog.Info("[OBS] 检测到 OBS 已在运行，跳过自动启动");
                }
                else
                {
                    AppLog.Info("[OBS] 未找到 OBS。请把免安装版放在 DOUY.Pc.exe 的上一级目录，例如 OBS-Studio\\bin\\64bit\\obs64.exe");
                }
                return;
            }

            var binDir = Path.GetDirectoryName(exe)!;
            var root = Path.GetFullPath(Path.Combine(binDir, "..", ".."));
            var portable = !IsUnderProgramFiles(exe);
            var (port, streamPath) = ReadStreamEndpoint();

            if (portable)
            {
                try
                {
                    PreparePortableObs(root, port, streamPath);
                }
                catch (Exception ex)
                {
                    AppLog.Warn("[OBS] 写入推流配置失败（仍会尝试启动 OBS）：" + ex.Message);
                }
            }
            else
            {
                AppLog.Info("[OBS] 这是安装到系统的 OBS，不改它的个人配置");
            }

            TryInstallVirtualCamDriver();

            if (IsObsExeRunning(exe))
            {
                AppLog.Info("[OBS] 兜鱼使用的这套 OBS 已在运行：" + exe);
                return;
            }

            if (IsObsRunning())
            {
                AppLog.Warn("[OBS] 机器上另有一套 OBS 在跑，和兜鱼这套不是同一个。"
                    + "虚拟摄像头是全局唯一的，点「电脑直播」会关掉其它 OBS，再打开这一套。");
            }

            ClearStaleSentinel(root);

            var psi = new ProcessStartInfo(exe)
            {
                WorkingDirectory = binDir,
                UseShellExecute = true,
            };
            if (portable)
            {
                psi.Arguments = "--portable";
            }

            Process.Start(psi);
            AppLog.Info($"[OBS] 已启动 OBS{(portable ? "（便携模式，配置在包内）" : "（使用系统安装的配置）")}：{exe}");
        }
        catch (Exception ex)
        {
            AppLog.Warn("[OBS] 自动启动失败（不影响 DOUY 使用）：" + ex.Message);
        }
    }

    // ───────────────────────── VC++ 运行库 ─────────────────────────

    private static void EnsureVcRuntime()
    {
        var (installed, version) = ReadVcRuntime();
        if (installed && version >= MinVcRuntime)
        {
            AppLog.Info($"[OBS] VC++ 运行库就绪：v{version}（要求 ≥ v{MinVcRuntime}）");
            return;
        }

        AppLog.Warn(installed
            ? $"[OBS] VC++ 运行库版本偏旧：v{version}（要求 ≥ v{MinVcRuntime}），准备安装包内的新版"
            : "[OBS] 未检测到 VC++ 运行库，准备安装包内的新版");

        var installer = FindVcInstaller();
        if (installer == null)
        {
            AppLog.Warn("[OBS] 包内没找到 VC_redist.x64.exe，请手动安装：https://aka.ms/vs/17/release/vc_redist.x64.exe");
            return;
        }

        try
        {
            // 需要管理员权限，会弹一次 UAC；用户拒绝就跳过
            var psi = new ProcessStartInfo(installer)
            {
                Arguments = "/install /quiet /norestart",
                UseShellExecute = true,
                Verb = "runas",
            };

            AppLog.Info("[OBS] 正在安装 VC++ 运行库（会弹一次权限确认）…");
            using var proc = Process.Start(psi);
            if (proc == null)
            {
                AppLog.Warn("[OBS] VC++ 安装器没能启动");
                return;
            }

            proc.WaitForExit(5 * 60 * 1000);
            var (ok, after) = ReadVcRuntime();
            if (ok && after >= MinVcRuntime)
            {
                AppLog.Info($"[OBS] VC++ 运行库安装完成：v{after}");
            }
            else
            {
                AppLog.Warn($"[OBS] VC++ 安装后仍未达标（退出码 {(proc.HasExited ? proc.ExitCode.ToString() : "超时")}，当前 v{after}）");
            }
        }
        catch (System.ComponentModel.Win32Exception)
        {
            // 用户点了"否"，或 UAC 不可用
            AppLog.Warn("[OBS] VC++ 运行库安装被取消（未授权管理员权限）");
        }
        catch (Exception ex)
        {
            AppLog.Warn("[OBS] VC++ 运行库安装失败：" + ex.Message);
        }
    }

    private static (bool Installed, Version Version) ReadVcRuntime()
    {
        try
        {
            // x64 运行时写在这两个位置之一（老系统在 WOW6432Node）
            var paths = new[]
            {
                @"SOFTWARE\Microsoft\VisualStudio\14.0\VC\Runtimes\x64",
                @"SOFTWARE\WOW6432Node\Microsoft\VisualStudio\14.0\VC\Runtimes\x64",
            };

            foreach (var path in paths)
            {
                using var key = Registry.LocalMachine.OpenSubKey(path);
                if (key == null)
                {
                    continue;
                }

                var installed = Convert.ToInt32(key.GetValue("Installed", 0)) == 1;
                var raw = key.GetValue("Version") as string ?? string.Empty;
                var parsed = Version.TryParse(raw.TrimStart('v', 'V'), out var v) ? v : new Version(0, 0);
                if (installed)
                {
                    return (true, parsed);
                }
            }
        }
        catch
        {
            // 读注册表失败当作"没装"
        }

        return (false, new Version(0, 0));
    }

    private static string? FindVcInstaller()
    {
        var baseDir = AppContext.BaseDirectory;
        var candidates = new[]
        {
            Path.Combine(baseDir, "..", "VC_redist.x64.exe"),
            Path.Combine(baseDir, "VC_redist.x64.exe"),
            Path.Combine(baseDir, "..", "..", "VC_redist.x64.exe"),
            Path.Combine(baseDir, "..", "redist", "VC_redist.x64.exe"),
        };

        foreach (var candidate in candidates)
        {
            try
            {
                var full = Path.GetFullPath(candidate);
                if (File.Exists(full))
                {
                    return full;
                }
            }
            catch
            {
                // 路径非法就跳过
            }
        }

        return null;
    }

    // ───────────────────────── OBS ─────────────────────────

    /// <summary>
    /// 清掉上次没正常关闭留下的 .sentinel。
    /// 不清的话 OBS 每次启动都会弹「检测到 OBS Studio 崩溃，是否以安全模式运行」，
    /// 而安全模式会禁用 WebSocket —— 抖音直推就废了。
    /// 只在"确认 OBS 没在运行、马上要启动它"时调用，所以这里的一定是陈旧标记。
    /// </summary>
    /// <summary>
    /// 高级输出模式如果没写音频编码器，OBS 可能只把画面推进直播。
    /// 缺了就补上 AAC、音轨 1。OBS 已经开着时，要重启 OBS 才吃到这份配置。
    /// </summary>
    private static void EnsureLiveAudioTrack(string obsRoot)
    {
        var dirs = new[]
        {
            Path.Combine(obsRoot, "config", "obs-studio", "basic", "profiles"),
            Path.Combine(obsRoot, "portable_config", "basic", "profiles"),
        };

        foreach (var dir in dirs)
        {
            if (!Directory.Exists(dir))
            {
                continue;
            }

            foreach (var ini in Directory.GetFiles(dir, "basic.ini", SearchOption.AllDirectories))
            {
                try
                {
                    PatchAdvOutAudio(ini);
                }
                catch (Exception ex)
                {
                    AppLog.Warn("[OBS] 补直播音轨失败：" + ex.Message);
                }
            }
        }
    }

    private static void PatchAdvOutAudio(string path)
    {
        var lines = File.ReadAllLines(path).ToList();
        var adv = lines.FindIndex(line => line.Trim().Equals("[AdvOut]", StringComparison.Ordinal));
        if (adv < 0)
        {
            return;
        }

        var end = lines.Count;
        for (var i = adv + 1; i < lines.Count; i++)
        {
            var trimmed = lines[i].Trim();
            if (trimmed.StartsWith("[", StringComparison.Ordinal) && trimmed.EndsWith("]", StringComparison.Ordinal))
            {
                end = i;
                break;
            }
        }

        var hasEncoder = false;
        var hasFlv = false;
        var hasBitrate = false;
        for (var i = adv + 1; i < end; i++)
        {
            var trimmed = lines[i].Trim();
            if (trimmed.StartsWith("AudioEncoder=", StringComparison.Ordinal))
            {
                hasEncoder = true;
            }
            else if (trimmed.StartsWith("FLVTrack=", StringComparison.Ordinal))
            {
                hasFlv = true;
            }
            else if (trimmed.StartsWith("Track1Bitrate=", StringComparison.Ordinal))
            {
                hasBitrate = true;
            }
        }

        if (hasEncoder && hasFlv && hasBitrate)
        {
            return;
        }

        var insert = new List<string>();
        if (!hasEncoder)
        {
            insert.Add("AudioEncoder=ffmpeg_aac");
        }
        if (!hasFlv)
        {
            insert.Add("FLVTrack=1");
        }
        if (!hasBitrate)
        {
            insert.Add("Track1Bitrate=160");
        }

        lines.InsertRange(adv + 1, insert);
        File.WriteAllLines(path, lines);
        AppLog.Info("[OBS] 已为直播输出补上 AAC 音轨（音轨 1）。OBS 如果已经开着，重启 OBS 后生效。");
    }

    private static void ClearStaleSentinel(string obsRoot)
    {
        try
        {
            var dir = Path.Combine(obsRoot, "config", "obs-studio", ".sentinel");
            if (!Directory.Exists(dir))
            {
                return;
            }

            Directory.Delete(dir, recursive: true);
            AppLog.Info("[OBS] 已清理上次未正常关闭留下的崩溃标记（避免弹出安全模式提示）");
        }
        catch (Exception ex)
        {
            AppLog.Warn("[OBS] 清理崩溃标记失败：" + ex.Message);
        }
    }

    internal static bool IsObsRunning()
    {
        try
        {
            return Process.GetProcessesByName("obs64").Length > 0;
        }
        catch
        {
            return false;
        }
    }

    internal static bool IsObsExeRunning(string? exe)
    {
        if (string.IsNullOrWhiteSpace(exe))
        {
            return false;
        }

        try
        {
            var want = Path.GetFullPath(exe);
            foreach (var proc in Process.GetProcessesByName("obs64"))
            {
                try
                {
                    var path = proc.MainModule?.FileName;
                    if (!string.IsNullOrWhiteSpace(path)
                        && string.Equals(Path.GetFullPath(path), want, StringComparison.OrdinalIgnoreCase))
                    {
                        return true;
                    }
                }
                catch
                {
                    // 权限不够读不到路径就跳过
                }
            }
        }
        catch
        {
            // 枚举失败当没在跑
        }

        return false;
    }

    internal static string? FindObs()
    {
        var found = new List<string>();
        foreach (var candidate in ObsCandidates())
        {
            try
            {
                var full = Path.GetFullPath(candidate);
                if (File.Exists(full))
                {
                    found.Add(full);
                }
            }
            catch
            {
                // 路径非法就跳过
            }
        }

        if (found.Count == 0)
        {
            return null;
        }

        // 只跟软件走：先用本包旁边的免安装 OBS，绝不因为别处有更新的 OBS 就换一套。
        return found
            .Distinct(StringComparer.OrdinalIgnoreCase)
            .OrderBy(ObsProximityRank)
            .ThenBy(path => path, StringComparer.OrdinalIgnoreCase)
            .First();
    }

    /// <summary>
    /// 数字越小越靠近 DOUY.Pc.exe。客户包布局是：插件根\DOUY.Pc\ 与 插件根\OBS-Studio-*\ 同级。
    /// </summary>
    private static int ObsProximityRank(string exe)
    {
        try
        {
            var full = Path.GetFullPath(exe);
            var baseDir = Path.GetFullPath(AppContext.BaseDirectory);
            var parent = Path.GetFullPath(Path.Combine(baseDir, ".."));
            var grand = Path.GetFullPath(Path.Combine(baseDir, "..", ".."));
            if (IsUnderDirectory(full, baseDir))
            {
                return 0;
            }

            if (IsUnderDirectory(full, parent))
            {
                return 1;
            }

            if (IsUnderDirectory(full, grand))
            {
                return 2;
            }

            if (IsUnderProgramFiles(full))
            {
                return 90;
            }
        }
        catch
        {
            // 路径异常排到最后
        }

        return 50;
    }

    private static bool IsUnderDirectory(string path, string root)
    {
        var a = Path.GetFullPath(path);
        var b = Path.GetFullPath(root).TrimEnd('\\', '/') + Path.DirectorySeparatorChar;
        return a.StartsWith(b, StringComparison.OrdinalIgnoreCase);
    }

    private static IEnumerable<string> ObsCandidates()
    {
        var baseDir = AppContext.BaseDirectory;
        var parents = new[]
        {
            Path.GetFullPath(Path.Combine(baseDir, "..")),
            Path.GetFullPath(baseDir),
            Path.GetFullPath(Path.Combine(baseDir, "..", "..")),
        };

        foreach (var parent in parents.Distinct(StringComparer.OrdinalIgnoreCase))
        {
            if (!Directory.Exists(parent))
            {
                continue;
            }

            string[] dirs;
            try
            {
                dirs = Directory.GetDirectories(parent);
            }
            catch
            {
                continue;
            }

            foreach (var dir in dirs)
            {
                yield return Path.Combine(dir, "bin", "64bit", "obs64.exe");
            }
        }

        yield return Path.Combine(baseDir, "..", "OBS", "bin", "64bit", "obs64.exe");
        yield return Path.Combine(baseDir, "OBS", "bin", "64bit", "obs64.exe");
        yield return @"C:\Program Files\obs-studio\bin\64bit\obs64.exe";
        yield return @"C:\Program Files (x86)\obs-studio\bin\64bit\obs64.exe";
    }

    private static bool IsUnderProgramFiles(string path)
    {
        var full = Path.GetFullPath(path);
        var roots = new[]
        {
            Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles),
            Environment.GetFolderPath(Environment.SpecialFolder.ProgramFilesX86),
        };
        return roots.Any(root =>
            root.Length > 0 &&
            full.StartsWith(root.TrimEnd('\\') + "\\", StringComparison.OrdinalIgnoreCase));
    }

    private static (int Port, string Path) ReadStreamEndpoint()
    {
        try
        {
            var file = Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData),
                "DOUY",
                "settings.json");
            if (File.Exists(file))
            {
                var settings = JsonSerializer.Deserialize<DouyStreamSettings>(
                    File.ReadAllText(file),
                    new JsonSerializerOptions { PropertyNameCaseInsensitive = true });
                if (settings != null && settings.Port is >= 1 and <= 65535)
                {
                    var path = string.IsNullOrWhiteSpace(settings.Path) ? "live/douy" : settings.Path.Trim().Trim('/');
                    return (settings.Port, path);
                }
            }
        }
        catch (Exception ex)
        {
            AppLog.Warn("[OBS] 读取兜鱼端口失败，改用默认 19350 / live/douy：" + ex.Message);
        }

        return (19350, "live/douy");
    }

    /// <summary>
    /// 免安装 OBS 的配置写在自己的 config 目录。这里补上：
    /// 跳过首次向导、推流到兜鱼，编码跟不卡的测试版一致。
    /// 已经有的场景不动。
    /// </summary>
    private static void PreparePortableObs(string obsRoot, int port, string streamPath)
    {
        File.WriteAllText(Path.Combine(obsRoot, "portable_mode.txt"), string.Empty);
        File.WriteAllText(Path.Combine(obsRoot, "disable_updater.txt"), string.Empty);

        var configRoot = Path.Combine(obsRoot, "config", "obs-studio");
        Directory.CreateDirectory(configRoot);

        var globalPath = Path.Combine(configRoot, "global.ini");
        var global = File.Exists(globalPath)
            ? File.ReadAllLines(globalPath).ToList()
            : new List<string>();
        SetIni(global, "General", "FirstRun", "false");
        SetIni(global, "General", "EnableAutoUpdates", "false");
        if (GetIni(global, "Basic", "ProfileDir") == null)
        {
            SetIni(global, "Basic", "Profile", "兜鱼");
            SetIni(global, "Basic", "ProfileDir", "兜鱼");
        }

        var profileDir = GetIni(global, "Basic", "ProfileDir") ?? "兜鱼";
        File.WriteAllLines(globalPath, global, new UTF8Encoding(encoderShouldEmitUTF8Identifier: false));

        // OBS 33 的当前配置档和「自动配置向导」看的是 user.ini，不是 global.ini。
        var userPath = Path.Combine(configRoot, "user.ini");
        var user = File.Exists(userPath)
            ? File.ReadAllLines(userPath).ToList()
            : new List<string>();
        SetIni(user, "General", "FirstRun", "false");
        SetIni(user, "Basic", "Profile", profileDir);
        SetIni(user, "Basic", "ProfileDir", profileDir);
        File.WriteAllLines(userPath, user, new UTF8Encoding(false));

        var profile = Path.Combine(configRoot, "basic", "profiles", profileDir);
        Directory.CreateDirectory(profile);

        var basicPath = Path.Combine(profile, "basic.ini");
        var lines = File.Exists(basicPath)
            ? File.ReadAllLines(basicPath).ToList()
            : new List<string>();
        // 与不卡的测试版同一套：高级输出、720p、每秒一个关键帧、不要 B 帧。
        // 简单输出的默认关键帧间隔更长，手机端会看成一卡一卡。
        var lowLoad = Environment.GetEnvironmentVariable("DOUY_OBS_LOW_LOAD") == "1";
        var width = lowLoad ? "640" : "1280";
        var height = lowLoad ? "360" : "720";
        SetIni(lines, "Output", "Mode", "Advanced");
        SetIni(lines, "Video", "BaseCX", "1920");
        SetIni(lines, "Video", "BaseCY", "1080");
        SetIni(lines, "Video", "OutputCX", width);
        SetIni(lines, "Video", "OutputCY", height);
        SetIni(lines, "Video", "FPSType", "0");
        SetIni(lines, "Video", "FPSCommon", lowLoad ? "15" : "30");
        SetIni(lines, "Audio", "SampleRate", "48000");
        SetIni(lines, "Audio", "ChannelSetup", "Stereo");
        SetIni(lines, "Output", "LowLatencyEnable", "true");
        SetIni(lines, "AdvOut", "Encoder", "obs_x264");
        SetIni(lines, "AdvOut", "Rescale", "true");
        SetIni(lines, "AdvOut", "RescaleRes", $"{width}x{height}");
        SetIni(lines, "AdvOut", "TrackIndex", "1");
        SetIni(lines, "AdvOut", "VodTrackIndex", "2");
        SetIni(lines, "AdvOut", "AudioEncoder", "ffmpeg_aac");
        SetIni(lines, "AdvOut", "FLVTrack", "1");
        SetIni(lines, "AdvOut", "Track1Bitrate", "160");
        File.WriteAllLines(basicPath, lines, new UTF8Encoding(false));
        File.WriteAllText(
            Path.Combine(profile, "streamEncoder.json"),
            JsonSerializer.Serialize(new { bitrate = lowLoad ? 800 : 2800, keyint_sec = 1, preset = "veryfast", x264opts = "bframes=0", profile = "high", rate_control = "CBR" }),
            new UTF8Encoding(false));

        var slash = streamPath.LastIndexOf('/');
        var app = slash > 0 ? streamPath[..slash] : "live";
        var key = slash >= 0 && slash < streamPath.Length - 1 ? streamPath[(slash + 1)..] : streamPath;
        if (key.Length == 0)
        {
            key = "douy";
        }

        var server = $"rtmp://127.0.0.1:{port}/{app}";
        var json = JsonSerializer.Serialize(new
        {
            type = "rtmp_custom",
            settings = new
            {
                server,
                key,
                use_auth = false,
            },
        }, new JsonSerializerOptions { WriteIndented = true });
        File.WriteAllText(Path.Combine(profile, "service.json"), json, new UTF8Encoding(false));
        AppLog.Info($"[OBS] 推流已设为 {server} ，推流码 {key}。采样率 48000、立体声、AAC 160kbps，低延迟输出。");
        EnsureWebsocketEnabled(configRoot);
    }

    /// <summary>打开 obs-websocket，方便兜鱼去开虚拟摄像头给直播伴侣用。</summary>
    private static void EnsureWebsocketEnabled(string configRoot)
    {
        var dir = Path.Combine(configRoot, "plugin_config", "obs-websocket");
        Directory.CreateDirectory(dir);
        var path = Path.Combine(dir, "config.json");
        File.WriteAllText(path,
            """
            {
              "alerts_enabled": false,
              "auth_required": false,
              "first_load": false,
              "server_enabled": true,
              "server_password": "",
              "server_port": 4455
            }
            """,
            new UTF8Encoding(false));
        AppLog.Info("[OBS] 已打开 obs-websocket（本机 4455，无密码），用来控制虚拟摄像头。");
    }

    private static string? GetIni(List<string> lines, string section, string key)
    {
        var sectionIndex = FindSection(lines, section);
        if (sectionIndex < 0)
        {
            return null;
        }

        var end = SectionEnd(lines, sectionIndex);
        var prefix = key + "=";
        for (var i = sectionIndex + 1; i < end; i++)
        {
            var trimmed = lines[i].Trim();
            if (trimmed.StartsWith(prefix, StringComparison.Ordinal))
            {
                return trimmed[prefix.Length..];
            }
        }

        return null;
    }

    private static void SetIni(List<string> lines, string section, string key, string value)
    {
        var sectionIndex = FindSection(lines, section);
        if (sectionIndex < 0)
        {
            if (lines.Count > 0 && lines[^1].Length > 0)
            {
                lines.Add(string.Empty);
            }

            lines.Add("[" + section + "]");
            lines.Add(key + "=" + value);
            return;
        }

        var end = SectionEnd(lines, sectionIndex);
        var prefix = key + "=";
        for (var i = sectionIndex + 1; i < end; i++)
        {
            if (lines[i].TrimStart().StartsWith(prefix, StringComparison.Ordinal))
            {
                lines[i] = prefix + value;
                return;
            }
        }

        lines.Insert(end, prefix + value);
    }

    private static int FindSection(List<string> lines, string section)
    {
        var header = "[" + section + "]";
        return lines.FindIndex(line => line.Trim().Equals(header, StringComparison.Ordinal));
    }

    private static int SectionEnd(List<string> lines, int sectionIndex)
    {
        for (var i = sectionIndex + 1; i < lines.Count; i++)
        {
            var trimmed = lines[i].Trim();
            if (trimmed.StartsWith('[') && trimmed.EndsWith(']'))
            {
                return i;
            }
        }

        return lines.Count;
    }

    internal const string VirtualCamClsid = "{A3FCE0F5-3493-419F-958A-ABA1250EC20B}";

    internal static bool IsVirtualCamDriverInstalled()
    {
        return !string.IsNullOrWhiteSpace(ReadRegisteredVirtualCamDll());
    }

    internal static string? ReadRegisteredVirtualCamDll()
    {
        try
        {
            using var key = Registry.ClassesRoot.OpenSubKey(@"CLSID\" + VirtualCamClsid + @"\InprocServer32");
            var value = key?.GetValue(null) as string;
            return string.IsNullOrWhiteSpace(value) ? null : value.Trim().Trim('"');
        }
        catch
        {
            return null;
        }
    }

    internal static string? FindVirtualCamModule64()
    {
        var exe = FindObs();
        return exe == null ? null : FindVirtualCamModule64ForExe(exe);
    }

    internal static string? FindVirtualCamModule64ForExe(string exe)
    {
        try
        {
            var root = Path.GetFullPath(Path.Combine(Path.GetDirectoryName(exe)!, "..", ".."));
            foreach (var rel in new[]
            {
                Path.Combine("core", "win-dshow", "data", "obs-virtualcam-module64.dll"),
                Path.Combine("data", "obs-plugins", "win-dshow", "obs-virtualcam-module64.dll"),
            })
            {
                var dll = Path.Combine(root, rel);
                if (File.Exists(dll))
                {
                    return dll;
                }
            }
        }
        catch
        {
            // 路径异常就当没找到
        }

        return null;
    }

    internal static bool SamePath(string? a, string? b)
    {
        if (string.IsNullOrWhiteSpace(a) || string.IsNullOrWhiteSpace(b))
        {
            return false;
        }

        try
        {
            return string.Equals(Path.GetFullPath(a), Path.GetFullPath(b), StringComparison.OrdinalIgnoreCase);
        }
        catch
        {
            return string.Equals(a.Trim(), b.Trim(), StringComparison.OrdinalIgnoreCase);
        }
    }

    internal static VirtualCamHealth DiagnoseVirtualCam()
    {
        var installs = ListObsInstalls();
        var targetExe = FindObs();
        var target = installs.FirstOrDefault(x => SamePath(x.Exe, targetExe))
            ?? (targetExe == null ? null : DescribeObs(targetExe));
        var registered = ReadRegisteredVirtualCamDll();
        var bound = target != null && SamePath(registered, target.Module64);
        return new VirtualCamHealth(installs, target, registered, bound);
    }

    internal static IReadOnlyList<ObsInstall> ListObsInstalls()
    {
        var map = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        foreach (var candidate in ObsCandidates())
        {
            try
            {
                var full = Path.GetFullPath(candidate);
                if (File.Exists(full))
                {
                    map[full] = full;
                }
            }
            catch
            {
                // 跳过
            }
        }

        try
        {
            foreach (var proc in Process.GetProcessesByName("obs64"))
            {
                try
                {
                    var path = proc.MainModule?.FileName;
                    if (!string.IsNullOrWhiteSpace(path) && File.Exists(path))
                    {
                        map[Path.GetFullPath(path)] = Path.GetFullPath(path);
                    }
                }
                catch
                {
                    // 读不到路径就跳过
                }
            }
        }
        catch
        {
            // 枚举失败忽略
        }

        return map.Values
            .Select(DescribeObs)
            .Where(x => x != null)
            .Cast<ObsInstall>()
            .OrderBy(x => x.Root, StringComparer.OrdinalIgnoreCase)
            .ToList();
    }

    internal static ObsInstall? DescribeObs(string exe)
    {
        try
        {
            var full = Path.GetFullPath(exe);
            if (!File.Exists(full))
            {
                return null;
            }

            var root = Path.GetFullPath(Path.Combine(Path.GetDirectoryName(full)!, "..", ".."));
            var version = "未知";
            try
            {
                var info = FileVersionInfo.GetVersionInfo(full);
                version = info.ProductVersion ?? info.FileVersion ?? version;
            }
            catch
            {
                // 读版本失败就写未知
            }

            return new ObsInstall(
                full,
                root,
                version,
                FindVirtualCamModule64ForExe(full),
                IsObsExeRunning(full));
        }
        catch
        {
            return null;
        }
    }

    /// <summary>
    /// 便携 OBS 不会自动往系统注册虚拟摄像头。
    /// 已注册但指向另一套 OBS 时也会重绑，不能只看 CLSID 在不在。
    /// </summary>
    internal static bool TryInstallVirtualCamDriver()
    {
        var health = DiagnoseVirtualCam();
        if (health.BoundToTarget)
        {
            AppLog.Info("[OBS] 虚拟摄像头已绑定兜鱼这套 OBS：" + health.Target!.Module64);
            return true;
        }

        if (health.Target?.Module64 == null)
        {
            AppLog.Warn("[OBS] 兜鱼使用的 OBS 里没有 obs-virtualcam-module64.dll，无法注册虚拟摄像头");
            return false;
        }

        if (!string.IsNullOrWhiteSpace(health.RegisteredDll))
        {
            AppLog.Warn("[OBS] 虚拟摄像头目前绑在另一套 OBS：" + health.RegisteredDll
                + " → 将改绑到 " + health.Target.Module64);
        }

        return RebindVirtualCam(health.RegisteredDll, health.Target.Module64);
    }

    private static bool RebindVirtualCam(string? oldDll, string newDll)
    {
        try
        {
            AppLog.Info("[OBS] 正在把虚拟摄像头改绑到兜鱼这套 OBS（会弹一次权限确认）…");
            if (!string.IsNullOrWhiteSpace(oldDll) && File.Exists(oldDll) && !SamePath(oldDll, newDll))
            {
                try
                {
                    UnregisterVirtualCamDll(oldDll);
                }
                catch (Exception ex)
                {
                    AppLog.Warn("[OBS] 卸载旧虚拟摄像头模块失败（继续注册新的）：" + ex.Message);
                }
            }

            RegisterVirtualCamDll(newDll);
            var dll32 = Path.Combine(Path.GetDirectoryName(newDll)!, "obs-virtualcam-module32.dll");
            if (File.Exists(dll32))
            {
                RegisterVirtualCamDll(dll32);
            }
        }
        catch (System.ComponentModel.Win32Exception)
        {
            AppLog.Warn("[OBS] 注册虚拟摄像头被取消（未授权管理员权限）");
            return false;
        }
        catch (Exception ex)
        {
            AppLog.Warn("[OBS] 注册虚拟摄像头失败：" + ex.Message);
            return false;
        }

        var bound = SamePath(ReadRegisteredVirtualCamDll(), newDll);
        AppLog.Info(bound ? "[OBS] 虚拟摄像头已改绑：" + newDll : "[OBS] 虚拟摄像头改绑后注册表仍未指向目标模块");
        return bound;
    }

    internal static void RestartObs()
    {
        try
        {
            foreach (var proc in Process.GetProcessesByName("obs64"))
            {
                try
                {
                    proc.CloseMainWindow();
                    if (!proc.WaitForExit(4000))
                    {
                        proc.Kill(entireProcessTree: true);
                    }
                }
                catch
                {
                    // 关不掉就继续
                }
            }
        }
        catch (Exception ex)
        {
            AppLog.Warn("[OBS] 关闭 OBS 失败：" + ex.Message);
        }

        TryLaunch();
    }

    private static void UnregisterVirtualCamDll(string dll)
    {
        RunRegsvr32("/u /s \"" + dll + "\"");
    }

    private static void RegisterVirtualCamDll(string dll)
    {
        RunRegsvr32("/i /s \"" + dll + "\"");
    }

    private static void RunRegsvr32(string arguments)
    {
        var psi = new ProcessStartInfo("regsvr32.exe")
        {
            Arguments = arguments,
            UseShellExecute = true,
            Verb = "runas",
        };
        using var proc = Process.Start(psi);
        if (proc == null)
        {
            throw new InvalidOperationException("regsvr32 没能启动");
        }

        proc.WaitForExit(60 * 1000);
        if (proc.ExitCode != 0)
        {
            throw new InvalidOperationException("regsvr32 退出码 " + proc.ExitCode);
        }
    }

    private sealed class DouyStreamSettings
    {
        public int Port { get; set; } = 19350;
        public string? Path { get; set; }
    }
}

internal sealed record ObsInstall(
    string Exe,
    string Root,
    string Version,
    string? Module64,
    bool Running);

internal sealed record VirtualCamHealth(
    IReadOnlyList<ObsInstall> Installs,
    ObsInstall? Target,
    string? RegisteredDll,
    bool BoundToTarget)
{
    public string Report()
    {
        var sb = new StringBuilder();
        sb.AppendLine("电脑直播体检");
        sb.AppendLine("注册表 CLSID {A3FCE0F5-3493-419F-958A-ABA1250EC20B} 指向：");
        sb.AppendLine("  " + (string.IsNullOrWhiteSpace(RegisteredDll) ? "（未注册）" : RegisteredDll));
        sb.AppendLine("兜鱼将使用的 OBS：");
        if (Target == null)
        {
            sb.AppendLine("  （未找到）");
        }
        else
        {
            sb.AppendLine("  " + Target.Exe);
            sb.AppendLine("  版本 " + Target.Version + (Target.Running ? " · 正在运行" : " · 未运行"));
            sb.AppendLine("  模块 " + (Target.Module64 ?? "（没有 virtualcam dll）"));
        }

        sb.AppendLine(BoundToTarget
            ? "结论：虚拟摄像头已绑到兜鱼这套 OBS。"
            : "结论：虚拟摄像头没有绑到兜鱼这套 OBS，需要管理员权限改绑。");

        if (Installs.Count > 0)
        {
            sb.AppendLine("本机扫到的 OBS：");
            var i = 1;
            foreach (var obs in Installs)
            {
                sb.AppendLine("  " + i + ". v" + obs.Version
                    + (obs.Running ? " [运行中]" : "")
                    + "  " + obs.Root);
                i++;
            }
        }

        return sb.ToString().TrimEnd();
    }
}
