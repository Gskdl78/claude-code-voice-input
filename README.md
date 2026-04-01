# Claude Code Voice Input (Windows)

[English](README_EN.md) | 繁體中文

> 在 Claude Code CLI 中用語音輸入指令。按下快捷鍵開始錄音，鬆開後自動辨識，文字直接貼到輸入框。

## 功能特色

- **一鍵錄音**：按右 Ctrl 開始錄音，再按一次停止並辨識
- **浮動 Overlay**：螢幕底部顯示深色半透明視窗，顯示錄音狀態和辨識結果
- **自動貼上**：辨識完成後文字自動貼到 Claude Code 輸入框，按 Enter 即可送出
- **自動啟動**：透過 SessionStart hook，開啟 Claude Code 時自動在背景執行
- **遠端 / 本地 STT**：支援任何符合 API 介面的 STT 服務（SenseVoice、Whisper 等）

## 運作原理

```
按右 Ctrl                        按右 Ctrl
   │                                │
   ▼                                ▼
開始錄音 ──────────────────────► 停止錄音
(Overlay 顯示 🎤 錄音中...)      │
                                  ▼
                           送音檔到 STT API
                                  │
                                  ▼
                           Overlay 顯示結果
                                  │
                                  ▼
                           自動 Ctrl+V 貼上
                           (使用者按 Enter 送出)
```

本地 Windows 錄音（NAudio）→ SSH Tunnel → 遠端 STT API（SenseVoice）→ 辨識結果 → 剪貼簿 + 自動貼上

## 快速開始

### 1. 複製設定檔

```bash
cp config.example.json config.json
```

編輯 `config.json`，填入你的 STT 伺服器資訊：

```json
{
  "ssh_user": "your-username",
  "ssh_host": "your-server-ip",
  "ssh_port": 22,
  "api_port": 5501,
  "hotkey": "RCtrl",
  "record_interval_sec": 2,
  "sample_rate": 16000,
  "max_record_sec": 120
}
```

### 2. 下載 NAudio DLL

手動下載或用 PowerShell：

```powershell
# 在專案目錄下執行
mkdir lib
$pkgs = @("NAudio", "NAudio.Core", "NAudio.WinMM")
foreach ($pkg in $pkgs) {
    $url = "https://www.nuget.org/api/v2/package/$pkg/2.2.1"
    $zip = "$env:TEMP\$pkg.zip"; $ext = "$env:TEMP\${pkg}_ext"
    Invoke-WebRequest -Uri $url -OutFile $zip
    Expand-Archive -Path $zip -DestinationPath $ext -Force
    Get-ChildItem -Path $ext -Filter "*.dll" -Recurse |
        Where-Object { $_.DirectoryName -like "*net472*" -or $_.DirectoryName -like "*netstandard*" } |
        Select-Object -First 1 | ForEach-Object { Copy-Item $_.FullName "lib\" -Force }
    Remove-Item $zip, $ext -Recurse -Force -EA SilentlyContinue
}
```

### 3. 部署 STT 伺服器

參見下方「[自建 STT 伺服器](#自建-stt-伺服器)」章節。

### 4. 建立 SSH Tunnel

```bash
ssh -f -N -L 5501:127.0.0.1:5501 your-user@your-server-ip
```

### 5. 啟動語音輸入

```powershell
powershell.exe -Sta -ExecutionPolicy Bypass -File voice-overlay.ps1
```

或加入 Claude Code 的 SessionStart hook 自動啟動（見下方說明）。

## 使用方式

| 操作 | 效果 |
|------|------|
| 按**右 Ctrl** | 開始錄音，Overlay 出現 |
| 說話 | 對麥克風說出指令 |
| 再按**右 Ctrl** | 停止錄音，送出辨識，結果貼上輸入框 |
| 按 **Enter** | 送出指令給 Claude |

## 自動啟動設定

在 `~/.claude/settings.json` 中加入 SessionStart hook：

```json
{
  "hooks": {
    "SessionStart": [
      {
        "hooks": [
          {
            "type": "command",
            "command": "powershell.exe -Sta -ExecutionPolicy Bypass -WindowStyle Hidden -File \"D:/path/to/voice-overlay.ps1\"",
            "timeout": 5,
            "async": true
          }
        ]
      }
    ]
  }
}
```

請將路徑改為你的實際安裝路徑。

## 自建 STT 伺服器

語音輸入工具透過 HTTP API 與 STT 伺服器溝通。你可以使用任何符合以下介面的 STT 服務：

### API 介面規格

```
POST /transcribe
  Content-Type: multipart/form-data
  Body: file=<WAV 音檔，16kHz mono 16-bit PCM>
  Response: {"text": "辨識結果"}

GET /health
  Response: {"status": "ok"}
```

### 方案一：SenseVoice（推薦，需 NVIDIA GPU）

SenseVoice 是阿里巴巴開源的語音辨識模型，支援中英日韓等 50+ 語言，辨識速度快、品質高。

**環境需求：**
- Linux 主機 + NVIDIA GPU（建議 8GB+ VRAM）
- Python 3.10+
- CUDA 12.1+

**步驟：**

1. 在伺服器上建立目錄和虛擬環境：

```bash
mkdir ~/claude-stt-api && cd ~/claude-stt-api
python3 -m venv venv
source venv/bin/activate
```

2. 安裝依賴：

```bash
pip install torch torchaudio --index-url https://download.pytorch.org/whl/cu121
pip install fastapi uvicorn[standard] python-multipart soundfile numpy opencc-python-reimplemented funasr
```

3. 建立 `stt_api.py`（已包含在 `remote/` 目錄中）：

將本專案 `remote/stt_api.py` 上傳到伺服器 `~/claude-stt-api/`。

4. 啟動服務：

```bash
# 只綁定本地，透過 SSH Tunnel 存取
uvicorn stt_api:app --host 127.0.0.1 --port 5501
```

或使用 `remote/start.sh`：

```bash
chmod +x start.sh stop.sh
bash start.sh   # 背景啟動
bash stop.sh    # 停止
```

5. 在本地建立 SSH Tunnel：

```bash
ssh -f -N -L 5501:127.0.0.1:5501 user@your-server-ip
```

6. 測試：

```bash
curl http://localhost:5501/health
# {"status":"ok","model":"SenseVoiceSmall","device":"cuda:0"}
```

### 方案二：Whisper（替代方案）

如果你想用 OpenAI Whisper：

```python
# stt_api.py (Whisper 版)
import io, whisper, soundfile as sf
from fastapi import FastAPI, File, UploadFile

app = FastAPI()
model = whisper.load_model("medium")  # 或 large-v3

@app.get("/health")
async def health():
    return {"status": "ok"}

@app.post("/transcribe")
async def transcribe(file: UploadFile = File(...)):
    content = await file.read()
    audio, sr = sf.read(io.BytesIO(content), dtype="float32")
    result = model.transcribe(audio, language="zh")
    return {"text": result["text"]}
```

```bash
pip install openai-whisper fastapi uvicorn python-multipart soundfile
uvicorn stt_api:app --host 127.0.0.1 --port 5501
```

### 方案三：本地直連（無需 SSH Tunnel）

如果 STT 伺服器在同一台電腦或區域網路內，可以直接連線：

1. STT 服務改為綁定 `0.0.0.0`（注意安全性）
2. `config.json` 不需要 `ssh_user` / `ssh_host`，直接設定 `api_port` 指向 STT 服務
3. 不需要建立 SSH Tunnel

## 檔案結構

```
claude-code-voice-input/
├── voice-overlay.ps1      # 主程式（CapsLock/右Ctrl + Overlay + 錄音 + 貼上）
├── config.json            # 使用者設定（gitignored，含伺服器 IP）
├── config.example.json    # 設定範本（推上 GitHub）
├── .gitignore
├── lib/                   # NAudio DLL（gitignored，自動下載）
│   ├── NAudio.dll
│   ├── NAudio.Core.dll
│   └── NAudio.WinMM.dll
└── remote/                # STT API 伺服器端檔案
    ├── stt_api.py         # FastAPI + SenseVoice
    ├── requirements.txt
    ├── start.sh
    └── stop.sh
```

## 系統需求

### 本地（Windows）

- Windows 10 / 11
- PowerShell 5.1（Windows 內建）
- Claude Code CLI
- 麥克風

### 遠端 STT 伺服器

- Linux（建議 Ubuntu 22.04+）
- Python 3.10+
- NVIDIA GPU + CUDA（SenseVoice / Whisper 需要）
- 或任何符合 API 介面的 STT 服務

## 安全性

- `config.json` 包含伺服器 IP，已在 `.gitignore` 中排除
- STT API 建議綁定 `127.0.0.1`，透過 SSH Tunnel 存取
- 所有音訊資料透過 SSH 加密傳輸

## License

MIT
