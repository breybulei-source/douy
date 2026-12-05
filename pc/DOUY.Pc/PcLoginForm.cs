namespace DOUY.Pc;

internal sealed class PcLoginForm : Form
{
    private readonly PcLicenseClient _license = new();
    private readonly CancellationTokenSource _closing = new();
    private readonly TextBox _username = new() { MaxLength = 128, Dock = DockStyle.Fill };
    private readonly TextBox _password = new() { MaxLength = 256, Dock = DockStyle.Fill, UseSystemPasswordChar = true };
    private readonly TextBox _card = new() { MaxLength = 128, Dock = DockStyle.Fill, UseSystemPasswordChar = true };
    private readonly Label _cardLabel = new() { Text = "卡密", AutoSize = true };
    private readonly Label _status = new() { AutoSize = true, MaximumSize = new Size(340, 0) };
    private readonly Button _submit = new() { Text = "登录", AutoSize = true };
    private readonly Button _switch = new() { Text = "换账号", AutoSize = true, Visible = false };
    private bool _activation;
    private bool _restore;

    public PcLoginForm()
    {
        Text = "兜鱼 · 登录";
        StartPosition = FormStartPosition.CenterScreen;
        FormBorderStyle = FormBorderStyle.FixedDialog;
        MaximizeBox = false;
        MinimizeBox = false;
        AutoSize = true;
        AutoSizeMode = AutoSizeMode.GrowAndShrink;
        var fields = new TableLayoutPanel
        {
            Padding = new Padding(18),
            MinimumSize = new Size(380, 0),
            ColumnCount = 2,
            AutoSize = true,
            Dock = DockStyle.Fill,
        };
        fields.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
        fields.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        fields.Controls.Add(new Label { Text = "账号", AutoSize = true }, 0, 0);
        fields.Controls.Add(_username, 1, 0);
        fields.Controls.Add(new Label { Text = "密码", AutoSize = true }, 0, 1);
        fields.Controls.Add(_password, 1, 1);
        fields.Controls.Add(_cardLabel, 0, 2);
        fields.Controls.Add(_card, 1, 2);
        fields.Controls.Add(_status, 0, 3);
        fields.SetColumnSpan(_status, 2);
        var controls = new FlowLayoutPanel { AutoSize = true, Dock = DockStyle.Fill };
        var cancel = new Button { Text = "退出", AutoSize = true, DialogResult = DialogResult.Cancel };
        controls.Controls.AddRange(new Control[] { _submit, _switch, cancel });
        fields.Controls.Add(controls, 1, 4);
        Controls.Add(fields);
        AcceptButton = _submit;
        CancelButton = cancel;
        _submit.Click += async (_, _) => await SubmitAsync();
        _switch.Click += (_, _) =>
        {
            _license.ClearSession();
            _restore = false;
            SetActivation(false);
        };
        SetActivation(false);
        _restore = _license.HasSavedSession;
        if (_restore) Shown += async (_, _) => await SubmitAsync();
    }

    private void SetActivation(bool activation)
    {
        _activation = activation;
        _card.Visible = _cardLabel.Visible = _switch.Visible = activation;
        _username.Enabled = _password.Enabled = !activation;
        _password.Clear();
        _card.Clear();
        _submit.Text = activation ? "激活" : "登录";
        _status.Text = activation ? "卡密已过期或尚无有效卡密。请输入新卡密。" : "";
        if (activation) _card.Focus();
        else _username.Focus();
    }

    private async Task SubmitAsync()
    {
        var username = _username.Text.Trim();
        if (!_restore && (_activation ? string.IsNullOrWhiteSpace(_card.Text) : username.Length == 0 || _password.Text.Length == 0))
        {
            _status.Text = _activation ? "请输入卡密。" : "请输入账号和密码。";
            return;
        }

        _submit.Enabled = _switch.Enabled = false;
        _status.Text = "正在核实授权…";
        try
        {
            if (_restore)
            {
                _submit.Text = "重试核验";
                _username.Enabled = _password.Enabled = false;
                var active = await _license.RestoreAsync(_closing.Token);
                _restore = false;
                if (active != true)
                {
                    if (!IsDisposed) SetActivation(active == false);
                    return;
                }
            }
            else if (_activation)
            {
                await _license.ActivateAsync(_card.Text.Trim(), _closing.Token);
            }
            else if (!await _license.LoginAsync(username, _password.Text, _closing.Token))
            {
                if (!IsDisposed) SetActivation(true);
                return;
            }

            if (!IsDisposed)
            {
                _password.Clear();
                _card.Clear();
                DialogResult = DialogResult.OK;
            }
        }
        catch (PcLicenseException ex)
        {
            if (!IsDisposed)
            {
                if (ex.Code == "IOS_LOGIN_REQUIRED")
                {
                    _license.ClearSession();
                    _restore = false;
                    SetActivation(false);
                }
                _status.Text = ex.Message;
            }
        }
        catch (Exception ex) when (ex is HttpRequestException or OperationCanceledException or System.Text.Json.JsonException)
        {
            if (!IsDisposed) _status.Text = "无法连接授权服务，请检查网络后重试。";
        }
        catch (System.Security.Cryptography.CryptographicException)
        {
            if (!IsDisposed) _status.Text = "无法读取本机安全身份，请联系管理员。";
        }
        finally
        {
            if (!IsDisposed) _submit.Enabled = _switch.Enabled = true;
        }
    }

    protected override void Dispose(bool disposing)
    {
        if (disposing)
        {
            _closing.Cancel();
            _license.Dispose();
            _closing.Dispose();
        }
        base.Dispose(disposing);
    }
}
