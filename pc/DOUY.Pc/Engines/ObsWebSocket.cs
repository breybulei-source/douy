using System.IO;
using System.Net.WebSockets;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json.Nodes;

namespace DOUY.Pc.Engines;

/// <summary>obs-websocket 请求失败（对方回了 result=false）。</summary>
internal sealed class ObsRequestException : Exception
{
    public ObsRequestException(string requestType, int code, string? comment)
        : base($"{requestType} 失败（code {code}）{(string.IsNullOrEmpty(comment) ? "" : "：" + comment)}")
    {
        RequestType = requestType;
        Code = code;
    }

    public string RequestType { get; }
    public int Code { get; }
}

/// <summary>
/// obs-websocket 5.x 的最小客户端：连接 → 认证 → 发请求。
/// 只实现抖音直推需要的几个请求，不引第三方库。
///
/// 线程模型：所有"发一个请求 + 等它的响应"在同一把锁里完成，OBS 主动推来的事件（op=5）
/// 直接丢弃——否则会把事件当成响应，拿错结果。
/// </summary>
internal sealed class ObsWebSocket : IAsyncDisposable
{
    private readonly ClientWebSocket _socket = new();
    private readonly SemaphoreSlim _gate = new(1, 1);
    private int _requestId;
    private bool _disposed;

    public string ServerVersion { get; private set; } = "";

    public static async Task<ObsWebSocket> ConnectAsync(
        string host, int port, string password, TimeSpan timeout, CancellationToken ct = default)
    {
        var client = new ObsWebSocket();
        using var cts = CancellationTokenSource.CreateLinkedTokenSource(ct);
        cts.CancelAfter(timeout);

        try
        {
            await client._socket.ConnectAsync(new Uri($"ws://{host}:{port}"), cts.Token).ConfigureAwait(false);

            // Hello
            var hello = await client.ReceiveAsync(cts.Token).ConfigureAwait(false);
            var helloData = hello["d"] as JsonObject;
            client.ServerVersion = helloData?["obsWebSocketVersion"]?.GetValue<string>() ?? "";

            // Identify（有 authentication 就要算挑战应答）
            var identify = new JsonObject { ["rpcVersion"] = 1 };
            if (helloData?["authentication"] is JsonObject auth)
            {
                var salt = auth["salt"]?.GetValue<string>() ?? string.Empty;
                var challenge = auth["challenge"]?.GetValue<string>() ?? string.Empty;
                identify["authentication"] = ComputeAuth(password, salt, challenge);
            }

            await client.SendAsync(new JsonObject { ["op"] = 1, ["d"] = identify }, cts.Token).ConfigureAwait(false);

            var identified = await client.ReceiveAsync(cts.Token).ConfigureAwait(false);
            if ((identified["op"]?.GetValue<int>() ?? -1) != 2)
            {
                throw new IOException("OBS websocket 认证未通过（密码不对，或 obs-websocket 未开启）");
            }

            return client;
        }
        catch (OperationCanceledException) when (!ct.IsCancellationRequested)
        {
            throw new IOException("连接 OBS websocket 超时（OBS 没启动，或 4455 端口没开）");
        }
        catch
        {
            await client.DisposeAsync().ConfigureAwait(false);
            throw;
        }
    }

    /// <summary>发一个请求并等它的响应；事件消息自动跳过。</summary>
    public async Task<JsonObject> RequestAsync(string requestType, JsonObject? data = null, CancellationToken ct = default)
    {
        await _gate.WaitAsync(ct).ConfigureAwait(false);
        try
        {
            var id = $"r{Interlocked.Increment(ref _requestId)}";
            var message = new JsonObject
            {
                ["op"] = 6,
                ["d"] = new JsonObject
                {
                    ["requestType"] = requestType,
                    ["requestId"] = id,
                },
            };

            if (data != null)
            {
                message["d"]!["requestData"] = data;
            }

            await SendAsync(message, ct).ConfigureAwait(false);

            while (true)
            {
                var reply = await ReceiveAsync(ct).ConfigureAwait(false);
                var op = reply["op"]?.GetValue<int>() ?? -1;

                if (op != 7)
                {
                    continue; // 0/2/5 都不是本次请求的响应
                }

                if (reply["d"]?["requestId"]?.GetValue<string>() != id)
                {
                    continue; // 别的请求的响应，丢掉
                }

                var status = reply["d"]?["requestStatus"];
                if (status?["result"]?.GetValue<bool>() != true)
                {
                    var code = status?["code"]?.GetValue<int>() ?? 0;
                    var comment = status?["comment"]?.GetValue<string>();
                    throw new ObsRequestException(requestType, code, comment);
                }

                return reply["d"]?["responseData"] as JsonObject ?? new JsonObject();
            }
        }
        finally
        {
            _gate.Release();
        }
    }

    private async Task SendAsync(JsonObject message, CancellationToken ct)
    {
        var bytes = Encoding.UTF8.GetBytes(message.ToJsonString());
        await _socket.SendAsync(bytes, WebSocketMessageType.Text, true, ct).ConfigureAwait(false);
    }

    private async Task<JsonObject> ReceiveAsync(CancellationToken ct)
    {
        var buffer = new byte[64 * 1024];
        using var ms = new MemoryStream();

        while (true)
        {
            var result = await _socket.ReceiveAsync(buffer, ct).ConfigureAwait(false);
            if (result.MessageType == WebSocketMessageType.Close)
            {
                throw new IOException("OBS 关闭了 websocket 连接");
            }

            ms.Write(buffer, 0, result.Count);
            if (result.EndOfMessage)
            {
                break;
            }
        }

        var text = Encoding.UTF8.GetString(ms.ToArray());
        if (JsonNode.Parse(text) is not JsonObject obj)
        {
            throw new IOException("无法解析 OBS 的 websocket 消息");
        }

        return obj;
    }

    private static string ComputeAuth(string password, string salt, string challenge)
    {
        using var sha = SHA256.Create();
        var stage1 = Convert.ToBase64String(sha.ComputeHash(Encoding.UTF8.GetBytes(password + salt)));
        return Convert.ToBase64String(sha.ComputeHash(Encoding.UTF8.GetBytes(stage1 + challenge)));
    }

    /// <summary>
    /// 从 OBS 的 obs-websocket 配置里读端口和密码。
    /// 便携包路径：OBS\config\obs-studio\plugin_config\obs-websocket\config.json
    /// 系统安装路径：%APPDATA%\obs-studio\plugin_config\obs-websocket\config.json
    /// </summary>
    public static (bool Enabled, int Port, string Password) TryReadEndPoint(string? fallbackPassword = null)
    {
        var relative = Path.Combine("config", "obs-studio", "plugin_config", "obs-websocket", "config.json");
        var candidates = new List<string>();
        var parents = new[]
        {
            Path.GetFullPath(Path.Combine(AppContext.BaseDirectory, "..")),
            Path.GetFullPath(AppContext.BaseDirectory),
            Path.GetFullPath(Path.Combine(AppContext.BaseDirectory, "..", "..")),
        };
        foreach (var parent in parents.Distinct(StringComparer.OrdinalIgnoreCase))
        {
            if (!Directory.Exists(parent))
            {
                continue;
            }

            try
            {
                foreach (var dir in Directory.GetDirectories(parent))
                {
                    candidates.Add(Path.Combine(dir, relative));
                }
            }
            catch
            {
                // 列目录失败就换下一层
            }

            candidates.Add(Path.Combine(parent, "OBS", relative));
        }

        candidates.Add(Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData),
            "obs-studio", "plugin_config", "obs-websocket", "config.json"));

        foreach (var candidate in candidates)
        {
            try
            {
                var full = Path.GetFullPath(candidate);
                if (!File.Exists(full))
                {
                    continue;
                }

                if (JsonNode.Parse(File.ReadAllText(full)) is JsonObject cfg)
                {
                    var enabled = cfg["server_enabled"]?.GetValue<bool>() ?? false;
                    var port = cfg["server_port"]?.GetValue<int>() ?? 4455;
                    var authRequired = cfg["auth_required"]?.GetValue<bool>() ?? true;
                    var password = authRequired
                        ? cfg["server_password"]?.GetValue<string>() ?? string.Empty
                        : string.Empty;
                    if (password.Length == 0 && !string.IsNullOrEmpty(fallbackPassword))
                    {
                        password = fallbackPassword!;
                    }

                    return (enabled, port, password);
                }
            }
            catch
            {
                // 换下一个候选路径
            }
        }

        return (false, 4455, fallbackPassword ?? string.Empty);
    }

    public async ValueTask DisposeAsync()
    {
        if (_disposed)
        {
            return;
        }

        _disposed = true;
        try
        {
            if (_socket.State == WebSocketState.Open)
            {
                using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(2));
                await _socket.CloseAsync(WebSocketCloseStatus.NormalClosure, "bye", cts.Token).ConfigureAwait(false);
            }
        }
        catch
        {
            // 关闭失败无所谓
        }
        finally
        {
            _socket.Dispose();
            _gate.Dispose();
        }
    }
}
