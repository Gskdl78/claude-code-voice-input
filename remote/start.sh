#!/bin/bash
cd "$(dirname "$0")"

# Check if already running
if [ -f stt_api.pid ]; then
    PID=$(cat stt_api.pid)
    if kill -0 "$PID" 2>/dev/null; then
        echo "Already running (PID $PID)"
        exit 0
    fi
    rm -f stt_api.pid
fi

source venv/bin/activate
nohup uvicorn stt_api:app --host 127.0.0.1 --port 5501 > stt_api.log 2>&1 &
echo $! > stt_api.pid
echo "Started (PID $!)"
