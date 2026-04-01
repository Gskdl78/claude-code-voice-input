"""Claude Code STT API — SenseVoiceSmall on FastAPI.

Standalone service, completely isolated from ~/voice_server/.
Binds to 127.0.0.1:5501, accessed via SSH tunnel only.
"""

import asyncio
import io
import logging
import re
import time
from contextlib import asynccontextmanager

import numpy as np
import soundfile as sf
from fastapi import FastAPI, File, UploadFile
from fastapi.responses import JSONResponse

logger = logging.getLogger("claude-stt-api")
logging.basicConfig(level=logging.INFO, format="%(asctime)s [%(name)s] %(message)s")

# SenseVoice tag pattern: <|zh|><|NEUTRAL|><|Speech|><|woitn|>
_TAG_RE = re.compile(r"<\|[^|]*\|>")

# Globals set during lifespan
_asr_model = None
_gpu_semaphore = None
_s2t_converter = None


def _init_opencc():
    import opencc
    return opencc.OpenCC("s2t")


@asynccontextmanager
async def lifespan(app: FastAPI):
    global _asr_model, _gpu_semaphore, _s2t_converter

    logger.info("Loading SenseVoiceSmall...")
    t0 = time.time()

    def _load():
        from funasr import AutoModel
        return AutoModel(
            model="iic/SenseVoiceSmall",
            device="cuda:0",
            disable_update=True,
        )

    _asr_model = await asyncio.to_thread(_load)
    logger.info("SenseVoice loaded in %.1fs", time.time() - t0)

    _gpu_semaphore = asyncio.Semaphore(1)
    _s2t_converter = _init_opencc()
    logger.info("opencc s2t converter ready")

    yield

    logger.info("Shutting down")


app = FastAPI(title="Claude STT API", lifespan=lifespan)


@app.get("/health")
async def health():
    return {
        "status": "ok",
        "model": "SenseVoiceSmall",
        "device": "cuda:0",
    }


@app.post("/transcribe")
async def transcribe(file: UploadFile = File(...)):
    t0 = time.perf_counter()

    # Read uploaded WAV
    content = await file.read()
    try:
        audio_data, sample_rate = sf.read(io.BytesIO(content), dtype="float32")
    except Exception as e:
        return JSONResponse(status_code=400, content={"error": f"Invalid audio: {e}"})

    # Convert stereo to mono if needed
    if audio_data.ndim > 1:
        audio_data = audio_data.mean(axis=1)

    # Resample to 16kHz if needed
    if sample_rate != 16000:
        return JSONResponse(status_code=400, content={
            "error": f"Expected 16kHz, got {sample_rate}Hz"
        })

    duration_ms = int(len(audio_data) * 1000 / sample_rate)

    if len(audio_data) < 800:
        return {"text": "", "duration_ms": duration_ms, "infer_ms": 0}

    # Run inference with GPU semaphore
    def _infer():
        res = _asr_model.generate(
            input=audio_data,
            language="auto",
            use_itn=True,
            batch_size_s=300,
        )
        if res and len(res) > 0 and res[0].get("text", ""):
            return res[0]["text"]
        return ""

    async with _gpu_semaphore:
        text = await asyncio.to_thread(_infer)

    infer_ms = int((time.perf_counter() - t0) * 1000)

    if text:
        text = _TAG_RE.sub("", text).strip()
        if text:
            text = _s2t_converter.convert(text)

    logger.info("Transcribe: %d ms audio, %d ms infer, result: %s",
                duration_ms, infer_ms, (text or "")[:80])

    return {"text": text or "", "duration_ms": duration_ms, "infer_ms": infer_ms}
