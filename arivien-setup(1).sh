#!/usr/bin/env bash
# All-in-one Linux setup & launcher for Arivien Vision (live-screen branch).
# Safe to run again: skips steps that are already installed and verified.
#
# Usage:
#   chmod +x arivien-setup.sh
#   ./arivien-setup.sh
#
# Optional environment variables:
#   ARIVIEN_DIR    Repo location   (default: $HOME/projects/arivien-vision)
#   ARIVIEN_RUN    Runtime folder  (default: $HOME/arivien-run)
#   ARIVIEN_HOME   Data & models   (default: $HOME/arivien-webcam)
#   ARIVIEN_BRANCH Git branch      (default: live-screen)
#   ARIVIEN_MODE   cpu or gpu      (default: cpu)
#   ARIVIEN_UPDATE Set to 1 to run git pull before starting
set -euo pipefail

REPO_URL="https://github.com/txrunx/arivien-vision.git"
BRANCH="${ARIVIEN_BRANCH:-live-screen}"
REPO="${ARIVIEN_DIR:-$HOME/projects/arivien-vision}"
RUN="${ARIVIEN_RUN:-$HOME/arivien-run}"
DATA="${ARIVIEN_HOME:-$HOME/arivien-webcam}"
MODE="${ARIVIEN_MODE:-cpu}"

step() { printf '\n==> %s\n' "$1"; }
die()  { printf '\nSTOPPED: %s\n' "$1" >&2; exit 1; }

command -v curl >/dev/null || die "curl is required. Install it with: sudo apt install curl"
command -v git  >/dev/null || die "git is required. Install it with: sudo apt install git"
command -v dpkg >/dev/null || die "This script expects Ubuntu/Debian (dpkg)."

mkdir -p "$(dirname "$REPO")" "$RUN/debs" "$RUN/broker" "$RUN/data" "$DATA/models" "$DATA/runner/bin"

# 1. Clone (or optionally update) repository
if [ ! -d "$REPO/.git" ]; then
  step "Cloning $REPO_URL (branch: $BRANCH)"
  git clone -b "$BRANCH" "$REPO_URL" "$REPO"
elif [ "${ARIVIEN_UPDATE:-0}" = "1" ]; then
  step "Updating $REPO ($BRANCH)"
  git -C "$REPO" pull --ff-only
else
  step "Repository already present at $REPO"
fi

# 2. Apply minimal Linux compatibility fixes if upstream still has Windows-only lines
step "Ensuring Linux compatibility"
python3 - "$REPO" <<'PY'
import sys
from pathlib import Path

repo = Path(sys.argv[1])

app = repo / "local/vision/app.py"
txt = app.read_text()
old_cam = "cap = cv2.VideoCapture(self.source, cv2.CAP_DSHOW)"
new_cam = 'backend = cv2.CAP_DSHOW if os.name == "nt" else cv2.CAP_V4L2\n            cap = cv2.VideoCapture(self.source, backend)'
if old_cam in txt:
    app.write_text(txt.replace(old_cam, new_cam, 1))
    print("Patched app.py for Linux V4L2 webcam backend.")

brain = repo / "local/vision/brain.py"
btxt = brain.read_text()
old_llama = '''    def __init__(self, home, port=9931):
        exe = next((home / "runner").rglob("llama-server.exe"))
        self.url, self.key, self.lock = f"http://127.0.0.1:{port}", secrets.token_hex(16), threading.Lock()
        self.log = open(home / "minicpm.log", "w")
        self.proc = subprocess.Popen(
            [str(exe), "-m", str(home / "models/minicpm/model.gguf"), "--mmproj", str(home / "models/minicpm/eyes.gguf"),
             "--host", "127.0.0.1", "--port", str(port), "-ngl", "99", "-c", "4096", "-np", "1"],
            stdout=self.log, stderr=self.log, env={**os.environ, "LLAMA_API_KEY": self.key},
            creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))'''
new_llama = '''    def __init__(self, home, port=9931):
        name = "llama-server.exe" if os.name == "nt" else "llama-server"
        exe = next((home / "runner").rglob(name))
        self.url, self.key, self.lock = f"http://127.0.0.1:{port}", secrets.token_hex(16), threading.Lock()
        self.log = open(home / "minicpm.log", "w")
        env = {**os.environ, "LLAMA_API_KEY": self.key}
        if os.name != "nt":
            lib_dir = str(exe.parent)
            env["LD_LIBRARY_PATH"] = f"{lib_dir}:{env['LD_LIBRARY_PATH']}" if env.get("LD_LIBRARY_PATH") else lib_dir
        self.proc = subprocess.Popen(
            [str(exe), "-m", str(home / "models/minicpm/model.gguf"), "--mmproj", str(home / "models/minicpm/eyes.gguf"),
             "--host", "127.0.0.1", "--port", str(port), "-ngl", "99", "-c", "4096", "-np", "1"],
            stdout=self.log, stderr=self.log, env=env,
            creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))'''
if old_llama in btxt:
    brain.write_text(btxt.replace(old_llama, new_llama, 1))
    print("Patched brain.py for Linux llama-server binary.")
PY

# 3. Local Mosquitto (no sudo)
if [ ! -x "$RUN/broker/usr/sbin/mosquitto" ]; then
  step "Downloading and extracting Mosquitto broker"
  (
    cd "$RUN/debs"
    pkgs="$(apt-get install -s --no-install-recommends mosquitto 2>/dev/null | awk '/^Inst/{print $2}')"
    [ -n "$pkgs" ] || die "Could not resolve mosquitto packages. Run: sudo apt-get update"
    apt-get download $pkgs
    for d in ./*.deb; do dpkg -x "$d" "$RUN/broker"; done
  )
fi

# 4. C compiler for Rust crates (uses system cc/gcc if present, else local dpkg extract)
CC_BIN=""
if command -v cc >/dev/null; then
  CC_BIN="$(command -v cc)"
elif command -v gcc >/dev/null; then
  CC_BIN="$(command -v gcc)"
elif [ -x "$RUN/gcc-bin/gcc" ]; then
  CC_BIN="$RUN/gcc-bin/gcc"
else
  step "Downloading local gcc (no sudo)"
  mkdir -p "$RUN/gcc-debs" "$RUN/gcc" "$RUN/gcc-bin"
  (
    cd "$RUN/gcc-debs"
    pkgs="$(apt-get install -s --no-install-recommends gcc 2>/dev/null | awk '/^Inst/{print $2}')"
    [ -n "$pkgs" ] || die "Could not resolve gcc packages. Run: sudo apt-get update"
    apt-get download $pkgs
    for d in ./*.deb; do dpkg -x "$d" "$RUN/gcc"; done
  )
  GCC_REAL="$(find "$RUN/gcc/usr/bin" -regextype posix-extended -regex '.*/x86_64-linux-gnu-gcc-[0-9]+' -type f | sort -V | tail -n 1)"
  [ -n "$GCC_REAL" ] || die "Could not locate extracted gcc binary."
  GCC_VER="${GCC_REAL##*-}"
  cat > "$RUN/gcc-bin/gcc" <<EOF
#!/usr/bin/env bash
G="$RUN/gcc"
export LD_LIBRARY_PATH="\$G/usr/lib/x86_64-linux-gnu\${LD_LIBRARY_PATH:+:\$LD_LIBRARY_PATH}"
exec "$GCC_REAL" \\
  -B/usr/libexec/gcc/x86_64-linux-gnu/$GCC_VER \\
  -B"\$G/usr/libexec/gcc/x86_64-linux-gnu/$GCC_VER" \\
  -B"\$G/usr/lib/gcc/x86_64-linux-gnu/$GCC_VER" \\
  -B"\$G/usr/bin" \\
  -isystem "\$G/usr/lib/gcc/x86_64-linux-gnu/$GCC_VER/include" \\
  -L"\$G/usr/lib/gcc/x86_64-linux-gnu/$GCC_VER" \\
  -L"\$G/usr/lib/x86_64-linux-gnu" \\
  "\$@"
EOF
  chmod +x "$RUN/gcc-bin/gcc"
  ln -sf "$RUN/gcc-bin/gcc" "$RUN/gcc-bin/cc"
  CC_BIN="$RUN/gcc-bin/gcc"
fi

# 5. Rust toolchain
if [ ! -x "$HOME/.cargo/bin/cargo" ]; then
  step "Installing Rust (minimal profile)"
  curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal --no-modify-path
fi

# 6. Build Rust alert engine (skips rebuild if binary already exists unless ARIVIEN_UPDATE=1)
if [ ! -x "$RUN/target/release/arivien-engine" ] || [ "${ARIVIEN_UPDATE:-0}" = "1" ]; then
  step "Building Arivien alert engine (release)"
  (
    cd "$REPO/engine"
    PATH="$(dirname "$CC_BIN"):$HOME/.cargo/bin:$PATH" \
      CC="$CC_BIN" \
      CARGO_TARGET_DIR="$RUN/target" \
      "$HOME/.cargo/bin/cargo" build --release --locked
  )
fi

# 7. uv + Python 3.13 + packages (Linux CPU onnxruntime instead of Windows DirectML)
UV="$HOME/.local/bin/uv"
if [ ! -x "$UV" ]; then
  step "Installing uv"
  curl -LsSf https://astral.sh/uv/install.sh | sh
fi
if [ ! -x "$DATA/venv/bin/python" ]; then
  step "Installing Python 3.13 and creating venv"
  "$UV" python install 3.13
  "$UV" venv --python 3.13 "$DATA/venv"
fi
if ! "$DATA/venv/bin/python" -c "import onnxruntime, cv2, numpy, paho.mqtt.client, flask, waitress, tokenizers, av, segno" >/dev/null 2>&1; then
  step "Installing Python dependencies"
  "$UV" pip install --python "$DATA/venv/bin/python" \
    onnxruntime opencv-python numpy "paho-mqtt>=2" flask waitress \
    "tokenizers==0.22.2" "av==19.1.0" "segno==1.6.6"
fi

# 8. AI models + Linux llama-server (with SHA-256 verification and resume)
step "Checking AI models and llama-server (~2.5 GB on first run)"
python3 - "$DATA" <<'PY'
import hashlib, subprocess, sys, tarfile
from pathlib import Path

DATA = Path(sys.argv[1])
HF = "https://huggingface.co"
CLIP = f"{HF}/Xenova/clip-vit-base-patch16/resolve/main"
MINI = f"{HF}/openbmb/MiniCPM-V-4.7-1B-gguf/resolve/main"

FILES = [
    ("models/rfdetr_m.onnx", f"{HF}/onnx-community/rfdetr_medium-ONNX/resolve/main/onnx/model.onnx", "768928acf337ac86d069c9d55a929e11e563c1e1d272a3ffc9366248d66b2654"),
    ("models/clip/vision.onnx", f"{CLIP}/onnx/vision_model_fp16.onnx", "3e261924f7d66d04f10bb131f7f212162d9ee82199544771aa2dd318bb7e2b7b"),
    ("models/clip/text.onnx", f"{CLIP}/onnx/text_model_fp16.onnx", "9e423931894ecbfc018894006883082edf010fce63f9cba02ffb6659582d8101"),
    ("models/clip/tokenizer.json", f"{CLIP}/tokenizer.json", "72ed5c96db5729294468543e4bc75fce14ca63f58e37300290189ba1c1e52b85"),
    ("models/face/find.onnx", f"{HF}/opencv/face_detection_yunet/resolve/main/face_detection_yunet_2023mar.onnx", "8f2383e4dd3cfbb4553ea8718107fc0423210dc964f9f4280604804ed2552fa4"),
    ("models/face/know.onnx", f"{HF}/opencv/face_recognition_sface/resolve/main/face_recognition_sface_2021dec.onnx", "0ba9fbfa01b5270c96627c4ef784da859931e02f04419c829e83484087c34e79"),
    ("models/seek/model.onnx", f"{HF}/onnx-community/owlv2-base-patch16-ensemble-ONNX/resolve/main/onnx/model_fp16.onnx", "694e2ae55306381ec0643edeb272ba6a4987820cb578ff38323210bc89fdb96d"),
    ("models/seek/tokenizer.json", f"{HF}/onnx-community/owlv2-base-patch16-ensemble-ONNX/resolve/main/tokenizer.json", "e277946093d72c7748281a6a344d6c79a5226c48954d6797dc36984aea23ac60"),
    ("models/minicpm/model.gguf", f"{MINI}/MiniCPM-V-4_7-1B-Q4_K_M.gguf", "f18f594747e5317ab490cff9c06339c9cfb89acbe2f02ebc48a4e167bc23576d"),
    ("models/minicpm/eyes.gguf", f"{MINI}/mmproj-model-f16.gguf", "fb9cc047a3cdad5317fd8433a4aeda2d22f00f02ca4bd93b34ad84165b25a900"),
]

def sha256(p):
    h = hashlib.sha256()
    with open(p, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()

for rel, url, expected in FILES:
    to = DATA / rel
    if to.exists() and sha256(to) == expected:
        print(f"OK (cached): {rel}", flush=True)
        continue
    to.parent.mkdir(parents=True, exist_ok=True)
    part = to.with_suffix(to.suffix + ".part")
    print(f"Downloading: {rel}", flush=True)
    r = subprocess.run(["curl", "-fL", "--retry", "5", "--retry-all-errors", "--retry-delay", "3", "-C", "-", "-#", "-o", str(part), url])
    if r.returncode != 0:
        sys.exit(f"Failed to download {rel}")
    if sha256(part) != expected:
        part.unlink(missing_ok=True)
        sys.exit(f"Checksum mismatch for {rel}; deleted partial file. Re-run script.")
    part.replace(to)

runner_bin = DATA / "runner" / "bin"
if not any(runner_bin.rglob("llama-server")):
    tgz = DATA / "runner" / "llama.tar.gz"
    url = "https://github.com/ggml-org/llama.cpp/releases/download/b13368/llama-b13368-bin-ubuntu-x64.tar.gz"
    print("Downloading: llama-server (Linux x64)", flush=True)
    r = subprocess.run(["curl", "-fL", "--retry", "5", "--retry-all-errors", "--retry-delay", "3", "-C", "-", "-#", "-o", str(tgz), url])
    if r.returncode != 0:
        sys.exit("Failed to download llama-server")
    runner_bin.mkdir(parents=True, exist_ok=True)
    with tarfile.open(tgz, "r:gz") as tf:
        tf.extractall(runner_bin)
    tgz.unlink()
else:
    print("OK (cached): llama-server", flush=True)
PY

# 9. Configure and start all three services
step "Starting Arivien Vision"
sed "s#__DB__#$RUN/data/vision.db#" "$REPO/local/vision/engine.yml" > "$RUN/arivien.local.yml"
printf 'listener 1883 127.0.0.1\nallow_anonymous true\npersistence false\n' > "$RUN/mosquitto.conf"
BROKER_LIBS="$(find "$RUN/broker" -name '*.so*' -printf '%h\n' | sort -u | paste -sd:)"

trap 'kill $(jobs -p) 2>/dev/null || true; wait 2>/dev/null || true' EXIT INT TERM HUP

LD_LIBRARY_PATH="$BROKER_LIBS" "$RUN/broker/usr/sbin/mosquitto" -c "$RUN/mosquitto.conf" &
sleep 1

"$RUN/target/release/arivien-engine" --config "$RUN/arivien.local.yml" --host 127.0.0.1 --port 8080 &
sleep 1

echo "Alert engine dashboard: http://localhost:8080"
echo "Arivien live screen:    http://localhost:8090"
echo "Press Ctrl+C to stop."

EXTRA_ARGS=()
[ "$MODE" = "cpu" ] && EXTRA_ARGS+=(--cpu)
"$DATA/venv/bin/python" "$REPO/local/vision/app.py" --home "$DATA" "${EXTRA_ARGS[@]}"
