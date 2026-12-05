using System.Globalization;
using System.Net.Http.Headers;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace DOUY.Pc;

internal sealed class PcLicenseClient : IDisposable
{
    private const string Protocol = "douy-ios-proof-v1";
    private const string KeyId = "ec-p256-1";
    private const string KeyName = "DOUY.Pc.Device.v1";
    private const string PluginPath = "/api/ios/plugin";
    private readonly HttpClient _http = new(new HttpClientHandler { AllowAutoRedirect = false })
    {
        BaseAddress = new Uri("https://douy.gmai.ws"),
        Timeout = TimeSpan.FromSeconds(15),
    };
    private ECDsaCng? _device;
    private string? _session;

    public bool HasSavedSession => PcSessionStore.Read() is { Length: > 0 };

    public async Task<bool?> RestoreAsync(CancellationToken cancellationToken)
    {
        _session = PcSessionStore.Read();
        if (string.IsNullOrEmpty(_session)) return null;
        _device ??= OpenDeviceKey();
        try
        {
            return await CheckStatusAsync(cancellationToken);
        }
        catch (PcLicenseException ex) when (ex.Code == "IOS_LOGIN_REQUIRED")
        {
            ClearSession();
            return null;
        }
    }

    public void ClearSession()
    {
        _session = null;
        PcSessionStore.Clear();
    }

    public async Task<bool> LoginAsync(string username, string password, CancellationToken cancellationToken)
    {
        _session = null;
        _device ??= OpenDeviceKey();
        var publicKey = _device.ExportSubjectPublicKeyInfo();
        var deviceId = Hash(publicKey)[..40];
        await PostAsync(PluginPath + "/device/register", new
        {
            device_id = deviceId,
            key_id = KeyId,
            public_key = Convert.ToBase64String(publicKey),
            platform = "windows",
            bundle_id = "DOUY.Pc",
        }, cancellationToken);

        var login = await PostAsync(PluginPath + "/login", new { username, password }, cancellationToken);
        var challenge = ReadRequiredString(login, "challenge");
        var session = await PostAsync(PluginPath + "/login_session", new
        {
            username,
            challenge,
            challenge_response = Sign(challenge),
        }, cancellationToken);
        _session = ReadRequiredString(session, "session_token");

        var active = await CheckStatusAsync(cancellationToken);
        if (!PcSessionStore.Write(_session))
            throw new PcLicenseException("Windows 无法保存登录状态，请检查凭据管理器后重试。");
        return active;
    }

    private async Task<bool> CheckStatusAsync(CancellationToken cancellationToken)
    {
        var status = await PostAsync("/api/pc/account/status", new { }, cancellationToken);
        return ReadRequiredString(status, "license_state") switch
        {
            "active" when HasExpiry(status) => true,
            "activation_required" => false,
            _ => throw new PcLicenseException("授权服务返回了未知状态，请稍后重试。"),
        };
    }

    public async Task ActivateAsync(string keyCode, CancellationToken cancellationToken)
    {
        var result = await PostAsync("/api/pc/activate", new { key_code = keyCode }, cancellationToken);
        if (ReadRequiredString(result, "license_state") != "active" || !HasExpiry(result)
            || !await CheckStatusAsync(cancellationToken))
        {
            throw new PcLicenseException("授权尚未生效，请重新登录核实。");
        }
    }

    private static bool HasExpiry(JsonElement result) =>
        result.TryGetProperty("expires_ms", out var expires) && expires.TryGetInt64(out var expiry) && expiry > 0;

    private static ECDsaCng OpenDeviceKey()
    {
        using var key = CngKey.Exists(KeyName)
            ? CngKey.Open(KeyName)
            : CngKey.Create(CngAlgorithm.ECDsaP256, KeyName, new CngKeyCreationParameters
            {
                KeyUsage = CngKeyUsages.Signing,
            });
        return new ECDsaCng(key);
    }

    private static string Hash(byte[] bytes) => Convert.ToHexString(SHA256.HashData(bytes)).ToLowerInvariant();

    private string Sign(string value) => Convert.ToBase64String(_device!.SignData(
        Encoding.UTF8.GetBytes(value), HashAlgorithmName.SHA256, DSASignatureFormat.Rfc3279DerSequence));

    private async Task<JsonElement> PostAsync(string path, object value, CancellationToken cancellationToken)
    {
        byte[] bytes = JsonSerializer.SerializeToUtf8Bytes(value);
        string timestamp = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds().ToString(CultureInfo.InvariantCulture);
        string nonce = Convert.ToHexString(RandomNumberGenerator.GetBytes(16)).ToLowerInvariant();
        string deviceId = Hash(_device!.ExportSubjectPublicKeyInfo())[..40];
        string canonical = string.Join("\n", Protocol, "POST", path, timestamp, nonce, Hash(bytes), deviceId, KeyId);
        using var request = new HttpRequestMessage(HttpMethod.Post, path) { Content = new ByteArrayContent(bytes) };
        request.Content.Headers.ContentType = new MediaTypeHeaderValue("application/json");
        request.Headers.Add("X-DOUY-IOS-Proof", Protocol);
        request.Headers.Add("X-DOUY-IOS-Role", "child");
        request.Headers.Add("X-DOUY-IOS-Key", KeyId);
        request.Headers.Add("X-DOUY-IOS-Time", timestamp);
        request.Headers.Add("X-DOUY-IOS-Nonce", nonce);
        request.Headers.Add("X-DOUY-IOS-Device", deviceId);
        request.Headers.Add("X-DOUY-IOS-Signature", Sign(canonical));
        if (_session != null)
            request.Headers.Authorization = new AuthenticationHeaderValue("Frame-Session", _session);

        using var response = await _http.SendAsync(request, cancellationToken);
        if (response.StatusCode == System.Net.HttpStatusCode.NotFound && path.StartsWith("/api/pc/", StringComparison.Ordinal))
            throw new PcLicenseException("授权服务尚未启用 Windows 登录，请联系管理员。");
        using var json = JsonDocument.Parse(await response.Content.ReadAsByteArrayAsync(cancellationToken));
        var result = json.RootElement;
        if (result.ValueKind != JsonValueKind.Object)
            throw new PcLicenseException("授权服务响应无效，请稍后重试。");
        if (!response.IsSuccessStatusCode || !result.TryGetProperty("success", out var success) || success.ValueKind != JsonValueKind.True)
        {
            var message = result.TryGetProperty("message", out var item) && item.ValueKind == JsonValueKind.String
                ? item.GetString() : null;
            var code = result.TryGetProperty("code", out var errorCode) && errorCode.ValueKind == JsonValueKind.String
                ? errorCode.GetString() : null;
            throw new PcLicenseException(message ?? "授权请求失败，请稍后重试。", code);
        }
        return result.Clone();
    }

    private static string ReadRequiredString(JsonElement result, string key)
    {
        if (result.TryGetProperty(key, out var item) && item.ValueKind == JsonValueKind.String
            && item.GetString() is { Length: > 0 } value)
            return value;
        throw new PcLicenseException("授权服务响应不完整，请稍后重试。");
    }

    public void Dispose()
    {
        _device?.Dispose();
        _http.Dispose();
    }
}

internal sealed class PcLicenseException : Exception
{
    public PcLicenseException(string message, string? code = null) : base(message) => Code = code;
    public string? Code { get; }
}
