#!/bin/bash
set -e

# ── zPulse installer ─────────────────────────────────────────────────────────
# Usage: curl -sSL https://raw.githubusercontent.com/bmatiasruben/zPulse/main/install_zpulse.sh | sudo bash
# Run as root on a fresh Pynq/Ubuntu board
# The board is auto-detected. To force it, pass it as an argument (zcu102 or pz_zu7ev):
#   curl -sSL .../install_zpulse.sh | sudo bash -s pz_zu7ev

REPO="https://github.com/bmatiasruben/zPulse"
BRANCH="${ZPULSE_BRANCH:-main}"

# ── Board detection ───────────────────────────────────────────────────────────
detect_board() {
    # sudo drops the BOARD variable that Pynq sets, so it is read back from its profile script
    if [ -z "$BOARD" ] && [ -f /etc/profile.d/boardname.sh ]; then
        . /etc/profile.d/boardname.sh
    fi

    local id
    id=$(echo "$BOARD $(cat /proc/device-tree/model 2>/dev/null | tr -d '\0')" | tr 'A-Z' 'a-z')
    case "$id" in
        *zcu102*)  echo "zcu102" ;;
        *zu7ev*)   echo "pz_zu7ev" ;;
    esac
}

ZPULSE_BOARD="${1:-$(detect_board)}"

# ASSET_PREFIX: name of the release assets of the board, followed by the line rate (zPulse_zcu102_16.bit).
#               The files keep that name on the board, the GUIs only list the ones of the board
# HAS_SI570:    the GT reference clock comes from a Si570 that has to be programmed at boot
# BOARD_HOME:   home of the default user of the Pynq image
# JUPYTER_ROOT: directory served by Jupyter
# PYTHON:       interpreter with pynq installed
# ENV_SETUP:    command that prepares the environment of that interpreter
case "$ZPULSE_BOARD" in
    zcu102)
        ASSET_PREFIX="zPulse_zcu102_"
        HAS_SI570=1
        BOARD_HOME="/home/ubuntu"
        JUPYTER_ROOT="/home/root/jupyter_notebooks"
        PYTHON="/usr/local/share/pynq-venv/bin/python3"
        ENV_SETUP="source /etc/profile.d/pynq_venv.sh"
        ;;
    pz_zu7ev)
        ASSET_PREFIX="zPulse_pz_zu7ev_"
        HAS_SI570=0
        BOARD_HOME="/home/xilinx"
        JUPYTER_ROOT="/home/xilinx/jupyter_notebooks"
        # older Pynq image, pynq is installed in the system Python instead of a venv
        PYTHON="$(command -v python3 || echo python3)"
        ENV_SETUP=""
        ;;
    *)
        echo "ERROR: Could not determine the board ('$ZPULSE_BOARD')." >&2
        echo "  BOARD='$BOARD', device tree model='$(cat /proc/device-tree/model 2>/dev/null | tr -d '\0')'" >&2
        echo "  Select it by hand, the supported boards are zcu102 and pz_zu7ev:" >&2
        echo "  curl -sSL <installer url> | sudo bash -s pz_zu7ev" >&2
        exit 1
        ;;
esac

# ── Target directories ────────────────────────────────────────────────────────
CLONE_DIR="$BOARD_HOME/zPulse_src"
WEBSERVER_DIR="$BOARD_HOME/Webserver"
JUPYTER_ZPULSE="$JUPYTER_ROOT/zPulse"

if ! ( $ENV_SETUP; "$PYTHON" -c "import pynq" ); then
    echo "ERROR: pynq cannot be imported with $PYTHON." >&2
    exit 1
fi

echo "══════════════════════════════════════"
echo "  zPulse Installer"
echo "  Board: $ZPULSE_BOARD"
echo "══════════════════════════════════════"

# ── 1. Dependencies ───────────────────────────────────────────────────────────
echo "[1/7] Installing dependencies..."
apt-get update -qq
apt-get install -y -qq git build-essential i2c-tools curl jq

# ── 2. Clone repo ─────────────────────────────────────────────────────────────
echo "[2/7] Cloning repository..."
if [ -d "$CLONE_DIR" ]; then
    echo "  Directory exists, updating to latest $BRANCH..."
    # The clone is only a source to copy from: force it to match the remote branch,
    # even if it was left on another (possibly deleted) branch or has local changes.
    git -C "$CLONE_DIR" remote set-url origin "$REPO"
    git -C "$CLONE_DIR" fetch --prune origin "$BRANCH"
    git -C "$CLONE_DIR" checkout -B "$BRANCH" "origin/$BRANCH"
    git -C "$CLONE_DIR" reset --hard "origin/$BRANCH"
    git -C "$CLONE_DIR" branch --set-upstream-to="origin/$BRANCH" "$BRANCH"
else
    # no submodules: Hog and tx_phase_aligner are only needed to build the bitstream
    git clone --branch "$BRANCH" "$REPO" "$CLONE_DIR"
fi

# ── 3. Download latest bitstream release assets ───────────────────────────────
echo "[3/7] Downloading latest bitstream release..."
mkdir -p "$WEBSERVER_DIR/zPulse/Bitstream"
mkdir -p "$JUPYTER_ZPULSE/Bitstream"

RELEASE=$(curl -s "https://api.github.com/repos/bmatiasruben/zPulse/releases/latest")
LATEST_TAG=$(echo "$RELEASE" | jq -r '.tag_name')
echo "  Latest release: $LATEST_TAG"

ASSETS=$(echo "$RELEASE" | jq -r --arg prefix "$ASSET_PREFIX" \
    '.assets[] | select(.name | test("^" + $prefix + "[0-9].*\\.(bit|hwh)$")) | .browser_download_url')

if [ -z "$ASSETS" ]; then
    echo "  WARNING: No .bit/.hwh files for $ZPULSE_BOARD found in latest release."
else
    for URL in $ASSETS; do
        FILENAME=$(basename "$URL")
        echo "  Downloading $FILENAME..."
        curl -L --progress-bar "$URL" -o "/tmp/$FILENAME"
        cp "/tmp/$FILENAME" "$WEBSERVER_DIR/zPulse/Bitstream/$FILENAME"
        cp "/tmp/$FILENAME" "$JUPYTER_ZPULSE/Bitstream/$FILENAME"
    done
fi

# ── 4. Deploy web server ──────────────────────────────────────────────────────
echo "[4/7] Deploying web server to $WEBSERVER_DIR..."
cp -r "$CLONE_DIR/Webserver/." "$WEBSERVER_DIR/"

# Copy the authoritative overlay into the webserver's zPulse package
mkdir -p "$WEBSERVER_DIR/zPulse"
cp "$CLONE_DIR/Pynq/zPulse_overlay.py" "$WEBSERVER_DIR/zPulse/zPulse_overlay.py"

# ── 5. Deploy Jupyter files ───────────────────────────────────────────────────
echo "[5/7] Deploying Jupyter files to $JUPYTER_ROOT..."
mkdir -p "$JUPYTER_ZPULSE/Clocking"

cp "$CLONE_DIR/Pynq/zPulse_overlay.py" "$JUPYTER_ZPULSE/zPulse_overlay.py"
cp "$CLONE_DIR/Pynq/zPulse_GUI.ipynb"  "$JUPYTER_ROOT/zPulse_GUI.ipynb"

if [ "$HAS_SI570" = 1 ]; then
    cp "$CLONE_DIR/Pynq/si570_usr_mgt_100mhz.c" "$JUPYTER_ZPULSE/Clocking/si570_usr_mgt_100mhz.c"

    echo "  Compiling Si570 clock utility..."
    gcc -Wall -O2 \
        -o "$JUPYTER_ZPULSE/Clocking/si570_usr_mgt_100mhz" \
        "$JUPYTER_ZPULSE/Clocking/si570_usr_mgt_100mhz.c"
fi

# ── 6. Find I2C bus and set up Si570 service ──────────────────────────────────
echo "[6/7] Setting up Si570 clock service..."
if [ "$HAS_SI570" = 1 ]; then
    BUS_MGT=$(i2cdetect -l 2>/dev/null | grep "i2c-1-mux (chan_id 3)" | awk '{print $1}' | sed 's/i2c-//')

    if [ -z "$BUS_MGT" ]; then
        echo "  WARNING: Could not auto-detect I2C bus for Si570."
        echo "  After install, run: i2cdetect -l"
        echo "  Find 'i2c-1-mux (chan_id 3)' and update BUS_MGT in:"
        echo "  /etc/systemd/system/si570-mgt-100mhz.service"
        echo "  Then: systemctl daemon-reload && systemctl restart si570-mgt-100mhz"
        BUS_MGT="CHANGE_ME"
    fi

    SI570_BIN="$JUPYTER_ZPULSE/Clocking/si570_usr_mgt_100mhz"

    cat > /etc/systemd/system/si570-mgt-100mhz.service << EOF
[Unit]
Description=Set USER MGT Si570 (U56) to 100 MHz after boot
# no After=multi-user.target: the unit is WantedBy it, so that would be an ordering cycle and
# systemd would drop zpulse.service (ordered after this one) at boot

[Service]
Type=oneshot
ExecStart=$SI570_BIN $BUS_MGT

[Install]
WantedBy=multi-user.target
EOF
else
    echo "  Not needed on $ZPULSE_BOARD."
fi

# ── 7. Install Flask and set up web server service ────────────────────────────
echo "[7/7] Installing Flask and setting up web server..."
"$PYTHON" -m pip install flask --quiet

cat > "$BOARD_HOME/start_zpulse.sh" << EOF
#!/bin/bash
$ENV_SETUP
# the web server only lists the bitstreams of this board (zPulse_${ZPULSE_BOARD}_<rate>.bit)
export ZPULSE_BOARD=$ZPULSE_BOARD
cd $WEBSERVER_DIR
exec $PYTHON app.py
EOF

chmod +x "$BOARD_HOME/start_zpulse.sh"

cat > /etc/systemd/system/zpulse.service << EOF
[Unit]
Description=zPulse Web Server
After=network-online.target si570-mgt-100mhz.service
Wants=network-online.target

[Service]
Type=simple
User=root
ExecStartPre=/bin/sleep 30
ExecStart=$BOARD_HOME/start_zpulse.sh
Restart=on-failure
RestartSec=5
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
if [ "$HAS_SI570" = 1 ]; then
    systemctl enable si570-mgt-100mhz.service
    systemctl start si570-mgt-100mhz.service
fi
systemctl enable zpulse.service
systemctl start zpulse.service

# ── Done ──────────────────────────────────────────────────────────────────────
IP=$(hostname -I | awk '{print $1}')
echo ""
echo "══════════════════════════════════════"
echo "  Installation complete!"
echo ""
echo "  Web UI:    http://$IP:5000"
echo "  Jupyter:   http://$IP:9090"
echo ""
echo "  Web server: $WEBSERVER_DIR"
echo "  Jupyter:    $JUPYTER_ROOT"
if [ "$BUS_MGT" = "CHANGE_ME" ]; then
echo ""
echo "  ⚠  ACTION REQUIRED: Si570 bus not detected."
echo "  Run: i2cdetect -l"
echo "  Find the line with 'i2c-1-mux (chan_id 3)'"
echo "  Edit /etc/systemd/system/si570-mgt-100mhz.service"
echo "  Then: systemctl daemon-reload && systemctl restart si570-mgt-100mhz"
fi
echo "══════════════════════════════════════"