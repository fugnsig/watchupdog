#!/usr/bin/env bash
# ============================================================
#  watchupdog — macOS launcher
#  Double-click this file in Finder to open in Terminal.
#  Compatible with: macOS 12+ (Intel & Apple Silicon)
#
#  To allow running: right-click > Open, or run once in
#  Terminal:  chmod +x watchupdog-macos.command
# ============================================================

MONITOR_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PYTHON=""
COMFYUI_PATH=""
# Leave URL empty — Python will auto-detect the live instance.
# Only set this if the TOML config specifies a URL or the user enters a port below.
COMFYUI_URL=""

# Detect architecture (arm64 = Apple Silicon, x86_64 = Intel)
ARCH=$(uname -m 2>/dev/null || echo "unknown")

# Tell Python to use UTF-8 for all I/O
export PYTHONUTF8=1

# ── 1. Find Python ───────────────────────────────────────────
_try_python() {
    local py="$1"
    if command -v "$py" &>/dev/null; then
        local ver
        ver=$("$py" -c "import sys; print(sys.version_info >= (3,10))" 2>/dev/null)
        if [ "$ver" = "True" ]; then
            PYTHON=$(command -v "$py")
            return 0
        fi
    fi
    return 1
}

# Active virtual environment or conda env — use it immediately
if [ -n "$VIRTUAL_ENV" ] && [ -f "$VIRTUAL_ENV/bin/python3" ]; then
    PYTHON="$VIRTUAL_ENV/bin/python3"
elif [ -n "$CONDA_PREFIX" ] && [ -f "$CONDA_PREFIX/bin/python3" ]; then
    PYTHON="$CONDA_PREFIX/bin/python3"
elif [ -n "$CONDA_EXE" ]; then
    _CONDA_BASE="$(dirname "$(dirname "$CONDA_EXE")")"
    [ -f "$_CONDA_BASE/bin/python3" ] && PYTHON="$_CONDA_BASE/bin/python3"
fi

# Reuse existing local launcher venv if present
if [ -z "$PYTHON" ] && [ -f "$MONITOR_DIR/.venv/bin/python3" ]; then
    PYTHON="$MONITOR_DIR/.venv/bin/python3"
fi

# PATH / Homebrew (Intel: /usr/local, Apple Silicon: /opt/homebrew)
if [ -z "$PYTHON" ]; then
for candidate in python3.16 python3.15 python3.14 python3.13 python3.12 python3.11 python3.10 python3 python; do
    _try_python "$candidate" && break
done
fi

# Homebrew explicit paths (when Homebrew not on PATH)
if [ -z "$PYTHON" ]; then
    for brew_py in \
        /opt/homebrew/bin/python3 \
        /opt/homebrew/bin/python3.16 /opt/homebrew/bin/python3.15 \
        /opt/homebrew/bin/python3.14 /opt/homebrew/bin/python3.13 \
        /opt/homebrew/bin/python3.12 /opt/homebrew/bin/python3.11 \
        /opt/homebrew/bin/python3.10 \
        /usr/local/bin/python3 \
        /usr/local/bin/python3.16 /usr/local/bin/python3.15 \
        /usr/local/bin/python3.14 /usr/local/bin/python3.13 \
        /usr/local/bin/python3.12 /usr/local/bin/python3.11 \
        /usr/local/bin/python3.10; do
        if [ -f "$brew_py" ]; then
            PYTHON="$brew_py"
            break
        fi
    done
fi

# Conda / Mamba / Miniforge (common macOS locations)
if [ -z "$PYTHON" ]; then
    for conda_base in \
        "$HOME/miniconda3" "$HOME/anaconda3" "$HOME/mambaforge" \
        "$HOME/miniforge3" "$HOME/opt/miniconda3" "$HOME/opt/anaconda3" \
        "/opt/miniconda3" "/opt/anaconda3" "/opt/miniforge3"; do
        for py_path in \
            "$conda_base/bin/python3" \
            "$conda_base/envs/comfyui/bin/python3"; do
            if [ -f "$py_path" ]; then
                PYTHON="$py_path"
                break 2
            fi
        done
    done
fi

# Pyenv
if [ -z "$PYTHON" ] && [ -f "$HOME/.pyenv/shims/python3" ]; then
    PYTHON="$HOME/.pyenv/shims/python3"
fi

# macOS system Python (last resort, often outdated)
if [ -z "$PYTHON" ] && [ -f "/usr/bin/python3" ]; then
    ver=$("/usr/bin/python3" -c "import sys; print(sys.version_info >= (3,10))" 2>/dev/null)
    [ "$ver" = "True" ] && PYTHON="/usr/bin/python3"
fi

if [ -z "$PYTHON" ]; then
    osascript -e 'display alert "Python 3.10+ not found" message "Install Python from https://python.org or via Homebrew:\n\nbrew install python3"' 2>/dev/null || true
    echo "[FAIL] Python 3.10+ not found."
    echo "       Install with:  brew install python3"
    echo "       Or download:   https://python.org"
    read -rp "Press Enter to exit..."
    exit 1
fi
echo "[OK] Python: $PYTHON  (arch: $ARCH)"

# Apple Silicon note: Rosetta Python (x86_64 running under arm64) works but
# native arm64 PyTorch gives better performance
if [ "$ARCH" = "arm64" ]; then
    _PY_ARCH=$("$PYTHON" -c "import platform; print(platform.machine())" 2>/dev/null)
    if [ "$_PY_ARCH" = "x86_64" ]; then
        echo "[INFO] Running x86_64 Python under Rosetta on Apple Silicon."
        echo "       For best performance install native arm64 Python via Homebrew:"
        echo "       brew install python3"
    fi
fi

# Warn on 32-bit Python
_PYBITS=$("$PYTHON" -c "import struct; print(struct.calcsize('P') * 8)" 2>/dev/null)
if [ "$_PYBITS" = "32" ]; then
    echo ""
    echo "[WARN] 32-bit Python detected. PyTorch and ComfyUI require 64-bit Python."
    echo "       Install via Homebrew: brew install python3"
    echo ""
fi

# ── 2. pip available? ────────────────────────────────────────
"$PYTHON" -m pip --version &>/dev/null || {
    echo "[INFO] pip not found — running ensurepip..."
    "$PYTHON" -m ensurepip --upgrade 2>/dev/null || {
        echo "[FAIL] pip unavailable. Install with: brew install python3"
        read -rp "Press Enter to exit..."
        exit 1
    }
}

# Detect pre-downloaded offline wheels if present
_PIP_OFFLINE=()
if compgen -G "$MONITOR_DIR/offline/packages/*.whl" >/dev/null 2>&1; then
    _PIP_OFFLINE=(--no-index --find-links "$MONITOR_DIR/offline/packages")
fi

# ── 3. Core deps ─────────────────────────────────────────────
"$PYTHON" -c "import rich, click, httpx, pydantic, psutil" 2>/dev/null || {
    echo "[INFO] Installing core packages..."
    if ! "$PYTHON" -m pip install "${_PIP_OFFLINE[@]}" rich click "httpx>=0.27" "pydantic>=2.0" psutil tomli --quiet 2>/dev/null \
        && ! "$PYTHON" -m pip install "${_PIP_OFFLINE[@]}" rich click "httpx>=0.27" "pydantic>=2.0" psutil tomli --user --quiet 2>/dev/null; then
        # PEP 668 externally-managed Python (Homebrew 3.12+): bootstrap a local .venv
        echo "[INFO] Creating local virtual environment at $MONITOR_DIR/.venv..."
        "$PYTHON" -m venv "$MONITOR_DIR/.venv" 2>/dev/null && PYTHON="$MONITOR_DIR/.venv/bin/python3"
        "$PYTHON" -m pip install "${_PIP_OFFLINE[@]}" rich click "httpx>=0.27" "pydantic>=2.0" psutil tomli --quiet 2>/dev/null || true
    fi
}

# ── 4. Install watchupdog ─────────────────────────────────
"$PYTHON" -c "import watchupdog" 2>/dev/null || {
    echo "[INFO] Installing watchupdog..."
    "$PYTHON" -m pip install "${_PIP_OFFLINE[@]}" --no-build-isolation -e "$MONITOR_DIR" --quiet 2>/dev/null \
    || "$PYTHON" -m pip install "${_PIP_OFFLINE[@]}" -e "$MONITOR_DIR" --quiet 2>/dev/null \
    || "$PYTHON" -m pip install "${_PIP_OFFLINE[@]}" -e "$MONITOR_DIR" --user --quiet 2>/dev/null
}
"$PYTHON" -c "import watchupdog" 2>/dev/null || {
    echo "[FAIL] Could not install watchupdog. Check your internet connection."
    read -rp "Press Enter to exit..."
    exit 1
}

# ── 5. Find ComfyUI ───────────────────────────────────────────
COMFYUI_PATH=$("$PYTHON" "$MONITOR_DIR/find_comfyui.py" 2>/dev/tty || true)
if [ -z "$COMFYUI_PATH" ]; then
    echo ""
    echo "[WARN] ComfyUI not found automatically."
    echo "       Tip: folder must contain main.py or server.py"
    echo ""
    read -rp "Enter full path to your ComfyUI folder (or Enter to skip): " COMFYUI_PATH
    echo ""
    read -rp "Enter ComfyUI port if different from 8188 (or Enter to skip): " _PORTINPUT
    [ -n "$_PORTINPUT" ] && COMFYUI_URL="http://127.0.0.1:$_PORTINPUT"
fi

# ── 6. Read URL from config ───────────────────────────────────
TOML="$MONITOR_DIR/watchupdog.toml"
if [ -f "$TOML" ] && [ -z "$COMFYUI_URL" ]; then
    _CFG_URL=$("$PYTHON" -c "
import pathlib, sys
p = pathlib.Path(sys.argv[1])
if sys.version_info >= (3, 11):
    import tomllib as tl
else:
    import tomli as tl
d = tl.loads(p.read_text('utf-8')) if p.exists() else {}
print(d.get('url', '') if isinstance(d.get('url'), str) else '')
" "$TOML" 2>/dev/null || true)
    [ -n "$_CFG_URL" ] && COMFYUI_URL="$_CFG_URL"
fi

# ── Launch interactive menu ───────────────────────────────────
_LAUNCHER="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
while true; do
    "$PYTHON" -m watchupdog.interactive_menu \
        --url "$COMFYUI_URL" \
        --monitor-dir "$MONITOR_DIR" \
        --comfyui-path "$COMFYUI_PATH" \
        --launcher "$_LAUNCHER"
    echo ""
    read -rp "  R = Relaunch   X = Exit: " _choice
    case "$_choice" in
        [Rr]) continue ;;
        *) break ;;
    esac
done
