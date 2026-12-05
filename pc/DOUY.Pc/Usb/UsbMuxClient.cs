using System.Buffers.Binary;
using System.Net;
using System.Net.Sockets;
using System.Text;

namespace DOUY.Pc.Usb;

/// <summary>
/// Apple Mobile Device（usbmuxd）最小客户端。
///
/// usbmuxd 在 Windows 上由 Apple Mobile Device Support / Apple Devices 安装在
/// 127.0.0.1:27015（TCP）。协议：16 字节头（length/version/message/tag，均小端）+ plist XML 负载。
/// 这里只实现三件事：ListDevices、Connect（把 PC 的 TCP 隧道接到 iPhone 的某个端口）、Read。
///
/// 对照原版：douy-ios-usb-helper.exe 用同一套 plist（ProgName / BundleID /
/// kLibUSBMuxVersion=3 / MessageType / DeviceID / PortNumber）。
/// </summary>
public sealed class UsbMuxClient : IDisposable
{
    private const uint MessageResult = 1;
    private const uint MessageConnect = 2;
    private const uint MessagePlist = 8;

    private readonly TcpClient _client;
    private readonly NetworkStream _stream;
    private uint _tag = 1;

    private UsbMuxClient(TcpClient client)
    {
        _client = client;
        _stream = client.GetStream();
    }

    public static UsbMuxClient ConnectToService(string host = "127.0.0.1", int port = 27015, int timeoutMs = 3000)
    {
        var client = new TcpClient { NoDelay = true };
        var task = client.ConnectAsync(host, port);
        if (!task.Wait(timeoutMs))
        {
            client.Dispose();
            throw new TimeoutException($"连接 Apple Mobile Device 服务 {host}:{port} 超时。请安装 Apple Devices 或 iTunes。");
        }

        task.GetAwaiter().GetResult();
        return new UsbMuxClient(client);
    }

    public sealed record DeviceInfo(uint DeviceId, string Udid, string ConnectionType)
    {
        public override string ToString() => $"{Udid} ({ConnectionType})";
    }

    /// <summary>列出所有 iPhone（USB / 网络连接都算）。</summary>
    public List<DeviceInfo> ListDevices()
    {
        var tag = NextTag();
        SendPlist(tag,
            "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n" +
            "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n" +
            "<plist version=\"1.0\"><dict>" +
            "<key>MessageType</key><string>ListDevices</string>" +
            "<key>ProgName</key><string>DOUY.Pc</string>" +
            "<key>kLibUSBMuxVersion</key><integer>3</integer>" +
            "</dict></plist>");

        var devices = new List<DeviceInfo>();
        var deadline = Environment.TickCount64 + 3000;
        while (Environment.TickCount64 < deadline)
        {
            if (!TryReadMessage(out var message, out var payload, 2000))
            {
                break;
            }

            if (message == MessagePlist)
            {
                var xml = Encoding.UTF8.GetString(payload);
                devices.AddRange(ParseDeviceList(xml));
                break;
            }
        }

        return devices;
    }

    /// <summary>
    /// 把当前连接变成到 iPhone 指定端口的字节隧道（成功后本对象即"管道"）。
    /// </summary>
    public void ConnectToDevice(uint deviceId, int devicePort, string progName = "DOUY.Pc")
    {
        // 协议要点（与 libusbmuxd / pymobiledevice3 的 plist 实现一致）：
        //   * header.message 用 8（PLIST），不是 2；version = 1
        //   * PortNumber 必须是 **网络字节序**（htons）
        //   * 响应也是 plist：{MessageType: Result, Number: N}
        var networkPort = ToNetworkByteOrder(devicePort);

        var tag = NextTag();
        SendPlist(tag,
            "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n" +
            "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n" +
            "<plist version=\"1.0\"><dict>" +
            $"<key>ClientVersionString</key><string>{progName}</string>" +
            $"<key>ProgName</key><string>{progName}</string>" +
            "<key>kLibUSBMuxVersion</key><integer>3</integer>" +
            "<key>MessageType</key><string>Connect</string>" +
            $"<key>DeviceID</key><integer>{deviceId}</integer>" +
            $"<key>PortNumber</key><integer>{networkPort}</integer>" +
            "</dict></plist>", MessagePlist);

        // 设备可能要 1~3 秒才接上，给足时间
        _client.ReceiveTimeout = 10000;
        var header = ReadExactly(16);
        if (header == null)
        {
            throw new IOException("Apple 服务没有回应（连接被关闭）。");
        }

        var length = BinaryPrimitives.ReadUInt32LittleEndian(header.AsSpan(0));
        if (length < 16 || length > 8 * 1024 * 1024)
        {
            throw new IOException($"Apple 服务返回了异常报文（len={length}）。");
        }

        var body = ReadExactly((int)length - 16) ?? Array.Empty<byte>();
        var text = Encoding.UTF8.GetString(body);

        var result = ExtractIntFromPlist(text, "Number");
        if (result == 0)
        {
            return; // 隧道已建立，后续是裸字节流
        }

        throw new IOException(result switch
        {
            1 => "Apple 服务不认识这条 Connect 请求（BADCOMMAND）。",
            2 => "设备已断开（BADDEV）。",
            3 => "手机上的端口没有在接受连接（CONNREFUSED）——请确认插件停在「USB 等待连接」。",
            4 => "设备上没有该服务（NOSUCHSERVICE）。",
            6 => "协议版本不匹配（BADVERSION）。",
            _ => $"usbmuxd Connect 失败，Number={result}",
        });
    }

    public NetworkStream Stream => _stream;
    public TcpClient Client => _client;

    private uint NextTag() => _tag++;

    /// <summary>16 位端口号转网络字节序（大端），等价于 htons()。</summary>
    private static int ToNetworkByteOrder(int port) =>
        ((port & 0xFF) << 8) | ((port >> 8) & 0xFF);

    /// <summary>从 plist XML 里取 &lt;key&gt;name&lt;/key&gt;&lt;integer&gt;值&lt;/integer&gt;。</summary>
    private static int ExtractIntFromPlist(string xml, string key)
    {
        var keyTag = $"<key>{key}</key>";
        var at = xml.IndexOf(keyTag, StringComparison.Ordinal);
        if (at < 0)
        {
            return -1;
        }

        var open = xml.IndexOf("<integer>", at, StringComparison.Ordinal);
        if (open < 0)
        {
            return -1;
        }

        var start = open + "<integer>".Length;
        var end = xml.IndexOf("</integer>", start, StringComparison.Ordinal);
        if (end < 0)
        {
            return -1;
        }

        return int.TryParse(xml[start..end].Trim(), out var value) ? value : -1;
    }

    private static string ExtractStringFromPlist(string xml, string key)
    {
        var keyTag = $"<key>{key}</key>";
        var at = xml.IndexOf(keyTag, StringComparison.Ordinal);
        if (at < 0)
        {
            return "?";
        }

        var open = xml.IndexOf("<string>", at, StringComparison.Ordinal);
        if (open < 0)
        {
            return "?";
        }

        var start = open + "<string>".Length;
        var end = xml.IndexOf("</string>", start, StringComparison.Ordinal);
        return end < 0 ? "?" : xml[start..end];
    }

    /// <summary>
    /// 发一个 plist 请求。
    /// header 里的 message 字段**必须按请求类型区分**：
    ///   ListDevices → 8 (Plist)；Connect → 2 (Connect)。
    /// 全部写 8 的话，Apple 服务端会把 Connect 当成普通 plist 并直接断开连接——
    /// 现象就是「列设备正常，但建立隧道立刻被关闭」。
    /// </summary>
    private void SendPlist(uint tag, string xml, uint messageType = MessagePlist, uint headerVersion = 1)
    {
        var payload = Encoding.UTF8.GetBytes(xml);
        var header = new byte[16];
        BinaryPrimitives.WriteUInt32LittleEndian(header.AsSpan(0), (uint)(16 + payload.Length));
        BinaryPrimitives.WriteUInt32LittleEndian(header.AsSpan(4), headerVersion);
        BinaryPrimitives.WriteUInt32LittleEndian(header.AsSpan(8), messageType);
        BinaryPrimitives.WriteUInt32LittleEndian(header.AsSpan(12), tag);
        _stream.Write(header);
        _stream.Write(payload);
        _stream.Flush();
    }

    /// <summary>
    /// 诊断用：按指定参数发 Connect，并把**收到的原始响应**描述出来（不抛异常）。
    /// 用来一次性试出到底哪组参数才能被 Apple 服务接受。
    /// </summary>
    public bool ConnectRaw(uint deviceId, int devicePort, uint messageType, uint headerVersion,
        bool networkByteOrder, bool minimalPlist, out string report)
    {
        report = string.Empty;
        var port = networkByteOrder ? ToNetworkByteOrder(devicePort) : devicePort;
        var tag = NextTag();

        // libusbmuxd 的 Connect 只发这三个键。多出来的键（ProgName/BundleID/…）
        // 某些版本的 Apple 服务会判成 BADCOMMAND。
        var xml = minimalPlist
            ? "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n" +
              "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n" +
              "<plist version=\"1.0\"><dict>" +
              "<key>MessageType</key><string>Connect</string>" +
              $"<key>DeviceID</key><integer>{deviceId}</integer>" +
              $"<key>PortNumber</key><integer>{port}</integer>" +
              "</dict></plist>"
            : "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n" +
              "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n" +
              "<plist version=\"1.0\"><dict>" +
              "<key>MessageType</key><string>Connect</string>" +
              $"<key>DeviceID</key><integer>{deviceId}</integer>" +
              $"<key>PortNumber</key><integer>{port}</integer>" +
              "<key>ProgName</key><string>DOUY.Pc</string>" +
              "<key>ClientVersionString</key><string>DOUY 1.0</string>" +
              "<key>kLibUSBMuxVersion</key><integer>3</integer>" +
              "</dict></plist>";

        SendPlist(tag, xml, messageType, headerVersion);

        var sw = System.Diagnostics.Stopwatch.StartNew();
        try
        {
            _client.ReceiveTimeout = 4000;
            var header = ReadExactly(16);
            if (header == null)
            {
                report = $"对端关闭连接（{sw.ElapsedMilliseconds}ms，0 字节）";
                return false;
            }

            var length = BinaryPrimitives.ReadUInt32LittleEndian(header.AsSpan(0));
            var version = BinaryPrimitives.ReadUInt32LittleEndian(header.AsSpan(4));
            var message = BinaryPrimitives.ReadUInt32LittleEndian(header.AsSpan(8));

            if (length < 16 || length > 8 * 1024 * 1024)
            {
                report = $"响应头异常：len={length} version={version} message={message}";
                return false;
            }

            var body = ReadExactly((int)length - 16) ?? Array.Empty<byte>();
            var text = Encoding.UTF8.GetString(body).Replace("\n", " ").Replace("\r", " ");

            // Apple 服务把结果包在 plist 里返回（header.message = 8），
            // 真正的结果码在 <key>Number</key><integer>N</integer>。
            var number = ExtractIntFromPlist(text, "Number");
            var plistType = ExtractStringFromPlist(text, "MessageType");

            if (text.Length > 400)
            {
                text = text[..400] + "…";
            }

            report = $"{sw.ElapsedMilliseconds}ms hdr={message}/{version} len={length} " +
                     $"type={plistType} Number={number} 原文={text}";
            return number == 0;
        }
        catch (Exception ex)
        {
            report = $"{sw.ElapsedMilliseconds}ms 读取异常：{ex.GetType().Name} {ex.Message}";
            return false;
        }
    }

    private bool TryReadMessage(out uint message, out byte[] payload, int timeoutMs)
    {
        message = 0;
        payload = Array.Empty<byte>();
        try
        {
            _client.ReceiveTimeout = timeoutMs;
            var header = ReadExactly(16);
            if (header == null)
            {
                return false;
            }

            var length = BinaryPrimitives.ReadUInt32LittleEndian(header.AsSpan(0));
            message = BinaryPrimitives.ReadUInt32LittleEndian(header.AsSpan(8));
            if (length < 16 || length > 8 * 1024 * 1024)
            {
                return false;
            }

            var body = ReadExactly((int)length - 16);
            payload = body ?? Array.Empty<byte>();
            return true;
        }
        catch
        {
            return false;
        }
    }

    private byte[]? ReadExactly(int count)
    {
        if (count == 0)
        {
            return Array.Empty<byte>();
        }

        var buffer = new byte[count];
        var read = 0;
        while (read < count)
        {
            var n = _stream.Read(buffer, read, count - read);
            if (n <= 0)
            {
                return null;
            }

            read += n;
        }

        return buffer;
    }

    /// <summary>Result 消息负载：plist 里 &lt;key&gt;Number&lt;/key&gt;&lt;integer&gt;N&lt;/integer&gt;。</summary>
    private static int ParseResultNumber(byte[] payload)
    {
        if (payload.Length == 0)
        {
            return 0;
        }

        if (payload.Length >= 4 && payload[0] == (byte)'b' && payload[1] == (byte)'p')
        {
            return 0; // 二进制 plist，按成功处理
        }

        var xml = Encoding.UTF8.GetString(payload);
        var idx = xml.IndexOf("<key>Number</key>", StringComparison.Ordinal);
        if (idx < 0)
        {
            return 0;
        }

        var start = xml.IndexOf("<integer>", idx, StringComparison.Ordinal);
        var end = start >= 0 ? xml.IndexOf("</integer>", start, StringComparison.Ordinal) : -1;
        if (start < 0 || end < 0)
        {
            return 0;
        }

        start += "<integer>".Length;
        return int.TryParse(xml[start..end], out var value) ? value : 0;
    }

    private static IEnumerable<DeviceInfo> ParseDeviceList(string xml)
    {
        // 逐个 <dict> 抓 Properties/DeviceID/SerialNumber/ConnectionType
        var pos = 0;
        while (true)
        {
            var dictStart = xml.IndexOf("<dict>", pos, StringComparison.Ordinal);
            if (dictStart < 0)
            {
                yield break;
            }

            var dictEnd = xml.IndexOf("</dict>", dictStart, StringComparison.Ordinal);
            if (dictEnd < 0)
            {
                yield break;
            }

            var chunk = xml[dictStart..dictEnd];
            pos = dictEnd + 7;

            var deviceId = ReadInt(chunk, "DeviceID");
            var udid = ReadString(chunk, "SerialNumber");
            var connection = ReadString(chunk, "ConnectionType");
            if (deviceId > 0 && !string.IsNullOrEmpty(udid))
            {
                yield return new DeviceInfo((uint)deviceId, udid!, connection ?? "USB");
            }
        }
    }

    private static string? ReadString(string xml, string key)
    {
        var k = xml.IndexOf($"<key>{key}</key>", StringComparison.Ordinal);
        if (k < 0)
        {
            return null;
        }

        var s = xml.IndexOf("<string>", k, StringComparison.Ordinal);
        var e = s >= 0 ? xml.IndexOf("</string>", s, StringComparison.Ordinal) : -1;
        if (s < 0 || e < 0)
        {
            return null;
        }

        return xml[(s + "<string>".Length)..e];
    }

    private static int ReadInt(string xml, string key)
    {
        var k = xml.IndexOf($"<key>{key}</key>", StringComparison.Ordinal);
        if (k < 0)
        {
            return 0;
        }

        var s = xml.IndexOf("<integer>", k, StringComparison.Ordinal);
        var e = s >= 0 ? xml.IndexOf("</integer>", s, StringComparison.Ordinal) : -1;
        if (s < 0 || e < 0)
        {
            return 0;
        }

        return int.TryParse(xml[(s + "<integer>".Length)..e], out var value) ? value : 0;
    }

    public void Dispose()
    {
        try
        {
            _stream.Dispose();
        }
        catch
        {
            // ignore
        }

        _client.Dispose();
    }
}
