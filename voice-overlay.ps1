# voice-overlay.ps1
# Claude Code 語音輸入工具 — CapsLock 開始/停止錄音，浮動視窗即時顯示辨識結果
# 參考：https://github.com/yetone/voice-input-dist

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

# ── 1. STA 模式檢查 ──
if ([System.Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') {
    Write-Host "錯誤：需要 STA 模式（使用 powershell.exe）" -ForegroundColor Red
    exit 1
}

# ── 2. 單一實例 ──
$mutex = New-Object System.Threading.Mutex($false, "Global\ClaudeVoiceOverlay")
try {
    if (-not $mutex.WaitOne(0)) { $mutex.Dispose(); exit 0 }
} catch [System.Threading.AbandonedMutexException] {}

# ── 3. 載入設定 ──
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$configPath = Join-Path $scriptDir "config.json"
if (-not (Test-Path $configPath)) {
    Write-Host "錯誤：找不到 config.json" -ForegroundColor Red
    $mutex.ReleaseMutex(); $mutex.Dispose(); exit 1
}
$config = Get-Content $configPath -Raw -Encoding UTF8 | ConvertFrom-Json
$apiPort = $config.api_port
$sampleRate = $config.sample_rate
$tempDir = Join-Path $env:TEMP "claude-voice-input"
if (-not (Test-Path $tempDir)) { New-Item -ItemType Directory -Path $tempDir -Force | Out-Null }
$stopFile = Join-Path $tempDir ".stop"
if (Test-Path $stopFile) { Remove-Item $stopFile -Force -ErrorAction SilentlyContinue }

# ── 3.5 SSH Tunnel 管理 ──
$script:sshProcess = $null

function Test-SshTunnel {
    try {
        $tcp = New-Object System.Net.Sockets.TcpClient
        $tcp.Connect("127.0.0.1", $apiPort)
        $tcp.Close()
        return $true
    } catch {
        return $false
    }
}

function Start-SshTunnel {
    # 如果已有本工具啟動的 SSH 程序，先清除
    if ($script:sshProcess -and -not $script:sshProcess.HasExited) {
        try { $script:sshProcess.Kill() } catch {}
    }

    $sshArgs = @(
        "-o", "StrictHostKeyChecking=no",
        "-o", "ServerAliveInterval=30",
        "-o", "ServerAliveCountMax=3",
        "-o", "ExitOnForwardFailure=yes",
        "-N",
        "-L", "${apiPort}:127.0.0.1:${apiPort}",
        "-p", "$($config.ssh_port)",
        "$($config.ssh_user)@$($config.ssh_host)"
    )
    $script:sshProcess = Start-Process ssh -ArgumentList $sshArgs -PassThru -WindowStyle Hidden

    # 等待 tunnel 就緒
    for ($i = 0; $i -lt 20; $i++) {
        Start-Sleep -Milliseconds 500
        if (Test-SshTunnel) { return $true }
        if ($script:sshProcess.HasExited) { return $false }
    }
    return $false
}

function Ensure-SshTunnel {
    if (Test-SshTunnel) { return $true }
    return Start-SshTunnel
}

# 啟動時自動建立 SSH tunnel
if (-not (Ensure-SshTunnel)) {
    Write-Host "警告：SSH tunnel 建立失敗，語音辨識可能無法使用" -ForegroundColor Yellow
}

# ── 4. NAudio 載入 ──
$libDir = Join-Path $scriptDir "lib"
$coreDll = Join-Path $libDir "NAudio.Core.dll"
$winmmDll = Join-Path $libDir "NAudio.WinMM.dll"
$naudioDll = Join-Path $libDir "NAudio.dll"
if (-not (Test-Path $naudioDll)) {
    Write-Host "錯誤：找不到 NAudio.dll" -ForegroundColor Red
    $mutex.ReleaseMutex(); $mutex.Dispose(); exit 1
}
if (Test-Path $coreDll) { Add-Type -Path $coreDll }
if (Test-Path $winmmDll) { Add-Type -Path $winmmDll }
Add-Type -Path $naudioDll

# ── 5. C# 類別：CapsLock 低階鍵盤 Hook + 浮動 Overlay ──
Add-Type -TypeDefinition @"
using System;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Runtime.InteropServices;
using System.Windows.Forms;

// ─── 右 Ctrl 低階鍵盤攔截 ───
// Hook callback 必須在幾毫秒內返回，否則 Windows 會移除 hook。
// 因此 callback 只設 flag，不做任何耗時操作。
public class VoiceKeyHook : IDisposable {
    private const int WH_KEYBOARD_LL = 13;
    private const int WM_KEYDOWN = 0x0100;
    private const int VK_RCONTROL = 0xA3;

    // 用 volatile flag 代替 event，避免在 callback 裡執行耗時操作
    public volatile bool Triggered = false;
    private IntPtr hookId = IntPtr.Zero;
    private HookProc hookProcDelegate;

    private delegate IntPtr HookProc(int nCode, IntPtr wParam, IntPtr lParam);

    [DllImport("user32.dll")] static extern IntPtr SetWindowsHookEx(int idHook, HookProc lpfn, IntPtr hMod, uint dwThreadId);
    [DllImport("user32.dll")] static extern bool UnhookWindowsHookEx(IntPtr hhk);
    [DllImport("user32.dll")] static extern IntPtr CallNextHookEx(IntPtr hhk, int nCode, IntPtr wParam, IntPtr lParam);

    [StructLayout(LayoutKind.Sequential)]
    private struct KBDLLHOOKSTRUCT {
        public uint vkCode; public uint scanCode; public uint flags; public uint time; public IntPtr dwExtraInfo;
    }

    public bool IsInstalled { get { return hookId != IntPtr.Zero; } }

    public void Install() {
        if (hookId != IntPtr.Zero) return;
        hookProcDelegate = HookCallback;
        hookId = SetWindowsHookEx(WH_KEYBOARD_LL, hookProcDelegate, IntPtr.Zero, 0);
    }

    public void Reinstall() {
        if (hookId != IntPtr.Zero) { UnhookWindowsHookEx(hookId); hookId = IntPtr.Zero; }
        Install();
    }

    private IntPtr HookCallback(int nCode, IntPtr wParam, IntPtr lParam) {
        if (nCode >= 0 && (int)wParam == WM_KEYDOWN) {
            var kbd = (KBDLLHOOKSTRUCT)Marshal.PtrToStructure(lParam, typeof(KBDLLHOOKSTRUCT));
            if (kbd.vkCode == VK_RCONTROL) {
                Triggered = true;  // 只設 flag，立即返回
                return (IntPtr)1;
            }
        }
        return CallNextHookEx(hookId, nCode, wParam, lParam);
    }

    public void Dispose() {
        if (hookId != IntPtr.Zero) { UnhookWindowsHookEx(hookId); hookId = IntPtr.Zero; }
    }
}

// ─── 浮動 Overlay 視窗 ───
public class VoiceOverlay : Form {
    private Label statusLabel;
    private Label textLabel;

    public VoiceOverlay() {
        this.FormBorderStyle = FormBorderStyle.None;
        this.TopMost = true;
        this.ShowInTaskbar = false;
        this.StartPosition = FormStartPosition.Manual;
        this.BackColor = Color.FromArgb(25, 25, 25);
        this.Opacity = 0.92;
        this.Size = new Size(700, 90);
        this.Visible = false;

        // 圓角
        int r = 18;
        var path = new GraphicsPath();
        path.AddArc(0, 0, r*2, r*2, 180, 90);
        path.AddArc(Width-r*2, 0, r*2, r*2, 270, 90);
        path.AddArc(Width-r*2, Height-r*2, r*2, r*2, 0, 90);
        path.AddArc(0, Height-r*2, r*2, r*2, 90, 90);
        path.CloseFigure();
        this.Region = new Region(path);

        // 底部置中
        var scr = Screen.PrimaryScreen.WorkingArea;
        this.Location = new Point((scr.Width - this.Width) / 2, scr.Height - this.Height - 60);

        // 狀態標籤
        statusLabel = new Label();
        statusLabel.Text = "\U0001F3A4 \u9304\u97F3\u4E2D...";
        statusLabel.ForeColor = Color.FromArgb(255, 90, 90);
        statusLabel.BackColor = Color.Transparent;
        statusLabel.Font = new Font("Segoe UI Emoji", 11f);
        statusLabel.AutoSize = true;
        statusLabel.Location = new Point(20, 8);
        this.Controls.Add(statusLabel);

        // 文字標籤
        textLabel = new Label();
        textLabel.Text = "";
        textLabel.ForeColor = Color.White;
        textLabel.BackColor = Color.Transparent;
        textLabel.Font = new Font("Microsoft JhengHei UI", 14f);
        textLabel.AutoSize = false;
        textLabel.Size = new Size(660, 45);
        textLabel.Location = new Point(20, 38);
        this.Controls.Add(textLabel);
    }

    public void SetText(string text) {
        if (this.InvokeRequired)
            this.Invoke(new Action<string>(SetText), text);
        else
            textLabel.Text = text;
    }

    public void ShowOverlay() {
        if (this.InvokeRequired) this.Invoke(new Action(ShowOverlay));
        else { textLabel.Text = ""; this.Visible = true; }
    }

    public void HideOverlay() {
        if (this.InvokeRequired) this.Invoke(new Action(HideOverlay));
        else this.Visible = false;
    }

    // 不搶焦點、不可被點擊
    protected override CreateParams CreateParams {
        get {
            var cp = base.CreateParams;
            cp.ExStyle |= 0x80 | 0x08000000 | 0x00000020;
            // WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE | WS_EX_TRANSPARENT
            return cp;
        }
    }

    protected override bool ShowWithoutActivation { get { return true; } }
}
"@ -ReferencedAssemblies @("System.Windows.Forms", "System.Drawing")

# ── 6. 錄音狀態 ──
$script:recording = $false
$script:lastTranscription = ""
$script:recorderPid = $null
$pcmFile = Join-Path $tempDir "recording.pcm"
$recorderStopFile = Join-Path $tempDir "recorder.stop"
$recorderDoneFile = Join-Path $tempDir "recorder.done"

# ── 7. Helper Functions ──

Add-Type -AssemblyName System.Net.Http

function ConvertTo-Wav {
    param([byte[]]$PcmData)
    $ms = New-Object System.IO.MemoryStream
    $bw = New-Object System.IO.BinaryWriter($ms)
    $bw.Write([System.Text.Encoding]::ASCII.GetBytes("RIFF"))
    $bw.Write([int](36 + $PcmData.Length))
    $bw.Write([System.Text.Encoding]::ASCII.GetBytes("WAVE"))
    $bw.Write([System.Text.Encoding]::ASCII.GetBytes("fmt "))
    $bw.Write([int]16); $bw.Write([int16]1); $bw.Write([int16]1)
    $bw.Write([int]$sampleRate); $bw.Write([int]($sampleRate * 2))
    $bw.Write([int16]2); $bw.Write([int16]16)
    $bw.Write([System.Text.Encoding]::ASCII.GetBytes("data"))
    $bw.Write([int]$PcmData.Length)
    $bw.Write($PcmData)
    $bw.Flush()
    $result = $ms.ToArray()
    $bw.Dispose(); $ms.Dispose()
    return $result
}

function Send-AudioForTranscription {
    param([byte[]]$WavBytes)
    # 嘗試兩次：第一次失敗時重建 SSH tunnel 再試
    for ($attempt = 0; $attempt -lt 2; $attempt++) {
        try {
            $client = New-Object System.Net.Http.HttpClient
            $client.Timeout = [TimeSpan]::FromSeconds(10)
            $content = New-Object System.Net.Http.MultipartFormDataContent
            $fileContent = New-Object System.Net.Http.ByteArrayContent(,$WavBytes)
            $fileContent.Headers.ContentType = [System.Net.Http.Headers.MediaTypeHeaderValue]::Parse("audio/wav")
            $content.Add($fileContent, "file", "audio.wav")
            $response = $client.PostAsync("http://localhost:$apiPort/transcribe", $content).Result
            $json = $response.Content.ReadAsStringAsync().Result
            $client.Dispose()
            $result = ConvertFrom-Json $json
            return $result.text
        } catch {
            $client.Dispose()
            if ($attempt -eq 0) { Ensure-SshTunnel | Out-Null }
        }
    }
    return $null
}

function Paste-Text {
    param([string]$Text)
    # 備份剪貼簿
    $saved = $null
    try {
        if ([System.Windows.Forms.Clipboard]::ContainsText()) {
            $saved = [System.Windows.Forms.Clipboard]::GetText()
        }
    } catch {}

    # 貼上文字
    [System.Windows.Forms.Clipboard]::SetText($Text)
    Start-Sleep -Milliseconds 100
    [System.Windows.Forms.SendKeys]::SendWait("^v")

    # 還原剪貼簿
    Start-Sleep -Milliseconds 300
    try {
        if ($saved) { [System.Windows.Forms.Clipboard]::SetText($saved) }
    } catch {}
}

# ── 8. 建立 Overlay 和隱藏主表單 ──
$overlay = New-Object VoiceOverlay

$form = New-Object System.Windows.Forms.Form
$form.ShowInTaskbar = $false
$form.WindowState = [System.Windows.Forms.FormWindowState]::Minimized
$form.Opacity = 0
$form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedToolWindow
$form.Size = New-Object System.Drawing.Size(1, 1)

# ── 9. 錄音控制（使用獨立背景程序，跟 voice-hook.ps1 相同的已驗證方式） ──

function Start-VoiceRecording {
    if ($script:recording) { return }

    # 清理舊檔案
    Remove-Item $pcmFile -Force -ErrorAction SilentlyContinue
    Remove-Item $recorderStopFile -Force -ErrorAction SilentlyContinue
    Remove-Item $recorderDoneFile -Force -ErrorAction SilentlyContinue

    # 寫入 recorder 腳本
    $recorderScriptPath = Join-Path $tempDir "recorder.ps1"
    $recorderScript = @"
try {
    `$libDir = '$($libDir -replace "'","''")'
    `$coreDll = Join-Path `$libDir 'NAudio.Core.dll'
    `$winmmDll = Join-Path `$libDir 'NAudio.WinMM.dll'
    `$naudioDll = Join-Path `$libDir 'NAudio.dll'
    if (Test-Path `$coreDll) { Add-Type -Path `$coreDll }
    if (Test-Path `$winmmDll) { Add-Type -Path `$winmmDll }
    Add-Type -Path `$naudioDll

    `$pcmPath = '$($pcmFile -replace "'","''")'
    `$stopPath = '$($recorderStopFile -replace "'","''")'
    `$donePath = '$($recorderDoneFile -replace "'","''")'

    `$fs = [System.IO.FileStream]::new(`$pcmPath, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::Read)
    `$waveIn = New-Object NAudio.Wave.WaveInEvent
    `$waveIn.WaveFormat = New-Object NAudio.Wave.WaveFormat($sampleRate, 16, 1)

    Register-ObjectEvent -InputObject `$waveIn -EventName DataAvailable -Action {
        `$stream = `$Event.MessageData
        if (`$stream -and `$EventArgs.BytesRecorded -gt 0) {
            `$stream.Write(`$EventArgs.Buffer, 0, `$EventArgs.BytesRecorded)
        }
    } -MessageData `$fs | Out-Null

    `$waveIn.StartRecording()

    while (-not (Test-Path `$stopPath)) { Start-Sleep -Milliseconds 200 }

    `$waveIn.StopRecording()
    Start-Sleep -Milliseconds 300
    `$fs.Flush(); `$fs.Close(); `$fs.Dispose()
    `$waveIn.Dispose()

    'done' | Set-Content `$donePath -Force
} catch {
    `$_ | Out-File (Join-Path '$($tempDir -replace "'","''")' 'recorder-error.log')
    'done' | Set-Content '$($recorderDoneFile -replace "'","''")' -Force
}
"@
    [System.IO.File]::WriteAllText($recorderScriptPath, $recorderScript, [System.Text.UTF8Encoding]::new($true))

    # 啟動背景錄音程序
    $proc = Start-Process powershell.exe -ArgumentList "-Sta -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$recorderScriptPath`"" -PassThru -WindowStyle Hidden
    $script:recorderPid = $proc.Id

    Start-Sleep -Milliseconds 500
    if ($proc.HasExited) {
        $overlay.SetText("錄音啟動失敗")
        $overlay.ShowOverlay()
        Start-Sleep -Milliseconds 1500
        $overlay.HideOverlay()
        return
    }

    $script:recording = $true
    $script:lastTranscription = ""
    $overlay.ShowOverlay()
}

function Stop-VoiceRecording {
    if (-not $script:recording) { return }
    $script:recording = $false

    $overlay.SetText("辨識中...")

    # 發送 stop signal
    "stop" | Set-Content $recorderStopFile -Force

    # 等待錄音程序完成
    $waited = 0
    while ($waited -lt 50) {
        if (Test-Path $recorderDoneFile) { break }
        Start-Sleep -Milliseconds 100
        $waited++
    }

    # 強制終止（如果還沒完成）
    if (-not (Test-Path $recorderDoneFile)) {
        try { Stop-Process -Id $script:recorderPid -Force -ErrorAction SilentlyContinue } catch {}
    }

    # 清理信號檔
    Remove-Item $recorderStopFile -Force -ErrorAction SilentlyContinue
    Remove-Item $recorderDoneFile -Force -ErrorAction SilentlyContinue

    # 辨識
    if ((Test-Path $pcmFile) -and (Get-Item $pcmFile).Length -gt 1600) {
        $pcmBytes = [System.IO.File]::ReadAllBytes($pcmFile)
        $wavBytes = ConvertTo-Wav -PcmData $pcmBytes
        $text = Send-AudioForTranscription -WavBytes $wavBytes
        if ($text) {
            $script:lastTranscription = $text
            $overlay.SetText($text)
            Start-Sleep -Milliseconds 1200
            $overlay.HideOverlay()
            Paste-Text -Text $text
        } else {
            $overlay.SetText("辨識失敗")
            Start-Sleep -Milliseconds 1000
            $overlay.HideOverlay()
        }
    } else {
        $overlay.SetText("錄音太短")
        Start-Sleep -Milliseconds 800
        $overlay.HideOverlay()
    }

    Remove-Item $pcmFile -Force -ErrorAction SilentlyContinue
}

# ── 11. Hook + 主計時器 ──
$voiceHook = New-Object VoiceKeyHook
$script:toggleBusy = $false
$script:hookCheckCount = 0

# 主計時器：每 50ms 檢查 hook flag + 每 60 秒重新安裝 hook 防止被 Windows 移除
$mainTimer = New-Object System.Windows.Forms.Timer
$mainTimer.Interval = 50
$mainTimer.add_Tick({
    # 檢查 hotkey flag
    if ($voiceHook.Triggered) {
        $voiceHook.Triggered = $false
        if (-not $script:toggleBusy) {
            $script:toggleBusy = $true
            try {
                if ($script:recording) {
                    Stop-VoiceRecording
                } else {
                    Start-VoiceRecording
                }
            } finally {
                $script:toggleBusy = $false
            }
        }
    }

    # 每 60 秒（1200 次 × 50ms）重新安裝 hook + 檢查 SSH tunnel
    $script:hookCheckCount++
    if ($script:hookCheckCount -ge 1200) {
        $script:hookCheckCount = 0
        if (-not $voiceHook.IsInstalled) {
            $voiceHook.Reinstall()
        }
        # 背景檢查 SSH tunnel，斷了就自動重連
        if (-not (Test-SshTunnel)) {
            Ensure-SshTunnel | Out-Null
        }
    }

    # 檢查 stop signal
    if (Test-Path $stopFile) {
        Remove-Item $stopFile -Force -ErrorAction SilentlyContinue
        $overlay.HideOverlay()
        [System.Windows.Forms.Application]::Exit()
    }
})
$mainTimer.Start()

# ── 12. 安裝 Hook 並啟動 ──
$voiceHook.Install()
Write-Host "語音輸入工具已啟動（按右 Ctrl 開始/停止錄音）" -ForegroundColor Green

$form.add_FormClosing({
    $voiceHook.Dispose()
    $mainTimer.Stop(); $mainTimer.Dispose()
    # 關閉 SSH tunnel 程序
    if ($script:sshProcess -and -not $script:sshProcess.HasExited) {
        try { $script:sshProcess.Kill() } catch {}
    }
    if ($script:recording) {
        "stop" | Set-Content $recorderStopFile -Force
        try { Stop-Process -Id $script:recorderPid -Force -ErrorAction SilentlyContinue } catch {}
    }
    $overlay.Dispose()
    $mutex.ReleaseMutex(); $mutex.Dispose()
})

[System.Windows.Forms.Application]::Run($form)
