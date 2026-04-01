# Claude Code Voice Input (Windows)

English | [繁體中文](README.md)

> Voice input for Claude Code CLI. Press a hotkey to start recording, release to transcribe, text auto-pastes into the input box.

## Features

- **One-key recording**: Press Right Ctrl to start, press again to stop and transcribe
- **Floating overlay**: Dark semi-transparent window at the bottom of the screen shows recording status and transcription result
- **Auto-paste**: Transcribed text is automatically pasted into Claude Code's input box — just press Enter to send
- **Auto-start**: Launches automatically via Claude Code's SessionStart hook
- **Flexible STT backend**: Works with any STT service that implements the API interface (SenseVoice, Whisper, etc.)
- **Auto SSH tunnel management**: Automatically creates SSH tunnel on startup, health-checks every 60s, and reconnects on failure

## How It Works

```
Press Right Ctrl                  Press Right Ctrl
      │                                │
      ▼                                ▼
Start recording ──────────────► Stop recording
(Overlay shows 🎤 Recording...)  │
                                  ▼
                           Send audio to STT API
                                  │
                                  ▼
                           Overlay shows result
                                  │
                                  ▼
                           Auto Ctrl+V paste
                           (User presses Enter to send)
```

Local Windows recording (NAudio) → SSH Tunnel (auto-managed) → Remote STT API (SenseVoice) → Transcription → Clipboard + Auto-paste

## Quick Start

### 1. Copy config file

```bash
cp config.example.json config.json
```

Edit `config.json` with your STT server info:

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

### 2. Download NAudio DLLs

```powershell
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

### 3. Deploy STT Server

See [Setting Up Your Own STT Server](#setting-up-your-own-stt-server) below.

### 4. Set Up SSH Key Authentication

The tool automatically creates the SSH tunnel on startup, so password-less SSH login is required:

```bash
# Generate SSH key (if you don't have one)
ssh-keygen -t ed25519

# Copy public key to server
ssh-copy-id -p 22 your-user@your-server-ip
```

> **Note**: You do NOT need to manually run `ssh -f -N -L ...` — the tool manages the SSH tunnel automatically.

### 5. Launch

```powershell
powershell.exe -Sta -ExecutionPolicy Bypass -File voice-overlay.ps1
```

Or add to Claude Code's SessionStart hook for auto-launch (see below).

## Usage

| Action | Result |
|--------|--------|
| Press **Right Ctrl** | Start recording, overlay appears |
| Speak | Say your command into the microphone |
| Press **Right Ctrl** again | Stop recording, transcribe, paste into input |
| Press **Enter** | Send the command to Claude |

## Auto-Start Setup

Add a SessionStart hook in `~/.claude/settings.json`:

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

Replace the path with your actual installation path.

## Setting Up Your Own STT Server

The voice input tool communicates with an STT server via HTTP API. You can use any service that implements the following interface:

### API Specification

```
POST /transcribe
  Content-Type: multipart/form-data
  Body: file=<WAV file, 16kHz mono 16-bit PCM>
  Response: {"text": "transcription result"}

GET /health
  Response: {"status": "ok"}
```

### Option 1: SenseVoice (Recommended, requires NVIDIA GPU)

SenseVoice is an open-source speech recognition model by Alibaba, supporting 50+ languages including Chinese, English, Japanese, and Korean. Fast inference and high accuracy.

**Requirements:**
- Linux server + NVIDIA GPU (8GB+ VRAM recommended)
- Python 3.10+
- CUDA 12.1+

**Steps:**

1. Create directory and virtual environment:

```bash
mkdir ~/claude-stt-api && cd ~/claude-stt-api
python3 -m venv venv
source venv/bin/activate
```

2. Install dependencies:

```bash
pip install torch torchaudio --index-url https://download.pytorch.org/whl/cu121
pip install fastapi uvicorn[standard] python-multipart soundfile numpy opencc-python-reimplemented funasr
```

3. Upload `remote/stt_api.py` from this project to `~/claude-stt-api/` on your server.

4. Start the service:

```bash
# Bind to localhost only, access via SSH Tunnel
uvicorn stt_api:app --host 127.0.0.1 --port 5501
```

Or use the provided scripts:

```bash
chmod +x start.sh stop.sh
bash start.sh   # Start in background
bash stop.sh    # Stop
```

5. Test:

```bash
curl http://localhost:5501/health
# {"status":"ok","model":"SenseVoiceSmall","device":"cuda:0"}
```

### Option 2: Whisper (Alternative)

If you prefer OpenAI Whisper:

```python
# stt_api.py (Whisper version)
import io, whisper, soundfile as sf
from fastapi import FastAPI, File, UploadFile

app = FastAPI()
model = whisper.load_model("medium")  # or large-v3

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

### Option 3: Local Connection (No SSH Tunnel)

If your STT server is on the same machine or local network:

1. Bind the STT service to `0.0.0.0` (be mindful of security)
2. Set `api_port` in `config.json` to point directly to the STT service
3. No SSH Tunnel needed

## File Structure

```
claude-code-voice-input/
├── voice-overlay.ps1      # Main script (Right Ctrl + Overlay + Recording + Paste)
├── config.json            # User config (gitignored, contains server IP)
├── config.example.json    # Config template (committed to git)
├── .gitignore
├── lib/                   # NAudio DLLs (gitignored, downloaded on setup)
│   ├── NAudio.dll
│   ├── NAudio.Core.dll
│   └── NAudio.WinMM.dll
└── remote/                # STT API server files
    ├── stt_api.py         # FastAPI + SenseVoice
    ├── requirements.txt
    ├── start.sh
    └── stop.sh
```

## System Requirements

### Local (Windows)

- Windows 10 / 11
- PowerShell 5.1 (built into Windows)
- Claude Code CLI
- Microphone

### Remote STT Server

- Linux (Ubuntu 22.04+ recommended)
- Python 3.10+
- NVIDIA GPU + CUDA (for SenseVoice / Whisper)
- Or any STT service implementing the API interface

## Auto SSH Tunnel Management

The tool automatically manages the SSH tunnel — no manual setup needed:

- **On startup**: Checks if `localhost:5501` is reachable; if not, creates an SSH tunnel
- **Every 60 seconds**: Background health check; auto-reconnects if the tunnel is down
- **On transcription failure**: Rebuilds the tunnel and retries once
- **On exit**: Cleans up the SSH process

The SSH connection uses `ServerAliveInterval=30` to send heartbeat packets and prevent idle disconnections.

**Prerequisite**: SSH key authentication must be configured (see [Quick Start](#4-set-up-ssh-key-authentication)).

## Security

- `config.json` contains server IP and is excluded via `.gitignore`
- STT API should bind to `127.0.0.1`, accessed only via SSH Tunnel
- All audio data is encrypted through SSH

## License

MIT
