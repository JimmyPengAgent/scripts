#!/usr/bin/env bash
set -euo pipefail

# ============================================================
# DeepFilterNet + PipeWire full installer for LeLamp / Pi 5
# Dynamic ReSpeaker detection + robust PipeWire restart retries
# ============================================================

PLUGIN_URL="https://github.com/Rikorose/DeepFilterNet/releases/download/v0.5.6/libdeep_filter_ladspa-0.5.6-aarch64-unknown-linux-gnu.so"

LADSPA_DIR="${HOME}/.ladspa"
PIPEWIRE_CONF_DIR="${HOME}/.config/pipewire/pipewire.conf.d"
SYSTEMD_USER_DIR="${HOME}/.config/systemd/user"

PLUGIN_PATH="${LADSPA_DIR}/libdeep_filter_ladspa.so"
PIPEWIRE_CONF="${PIPEWIRE_CONF_DIR}/99-deepfilter-mic.conf"
CONNECT_SCRIPT="${HOME}/connect-deepfilter.sh"
SERVICE_FILE="${SYSTEMD_USER_DIR}/connect-deepfilter.service"

echo "============================================================"
echo " DeepFilterNet + PipeWire full installer"
echo "============================================================"
echo "User:         $(whoami)"
echo "Home:         ${HOME}"
echo "Architecture: $(uname -m)"
echo ""

if [ "$(uname -m)" != "aarch64" ]; then
  echo "WARNING: This script downloads the aarch64 DeepFilterNet plugin."
  echo "This is correct for Raspberry Pi 5 64-bit OS."
  echo "If your OS is 32-bit, use the armv7 plugin instead."
  echo ""
fi

echo "Installing required packages..."
sudo apt update
sudo apt install -y \
  pipewire \
  wireplumber \
  pipewire-pulse \
  pipewire-bin \
  wget \
  libasound2-plugins

echo ""
echo "Creating directories..."
mkdir -p "${LADSPA_DIR}"
mkdir -p "${PIPEWIRE_CONF_DIR}"
mkdir -p "${SYSTEMD_USER_DIR}"

echo ""
echo "Downloading DeepFilterNet LADSPA plugin..."
wget -O "${PLUGIN_PATH}" "${PLUGIN_URL}"
chmod 755 "${PLUGIN_PATH}"

echo ""
echo "Writing PipeWire DeepFilterNet config..."
cat > "${PIPEWIRE_CONF}" <<EOF
context.modules = [
  {
    name = libpipewire-module-filter-chain
    args = {
      node.description = "DeepFilterNet Microphone"
      media.name       = "DeepFilterNet Microphone"

      filter.graph = {
        nodes = [
          {
            type   = ladspa
            name   = deepfilter
            plugin = "${PLUGIN_PATH}"
            label  = deep_filter_mono
          }
        ]
      }

      capture.props = {
        node.name      = "deepfilter_input"
        media.class    = "Audio/Sink"
        audio.channels = 1
        audio.rate     = 48000
      }

      playback.props = {
        node.name      = "deepfilter_mic"
        media.class    = "Audio/Source"
        node.passive   = true
        audio.channels = 1
        audio.rate     = 48000
      }
    }
  }
]
EOF

echo ""
echo "Removing old duplicate configs/services if present..."
rm -f "${HOME}/.config/pipewire/filter-chain.conf.d/deepfilter-mic.conf" || true
systemctl --user disable --now deepfilter-pipewire.service 2>/dev/null || true
systemctl --user disable --now connect-deepfilter.service 2>/dev/null || true

echo ""
echo "Writing dynamic connect script..."
cat > "${CONNECT_SCRIPT}" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

DEEPFILTER_INPUT_PORT="deepfilter_input:playback_MONO"

echo "============================================================"
echo " Connect ReSpeaker -> DeepFilterNet"
echo "============================================================"

echo "Waiting for PipeWire audio devices..."

RESPEAKER_INPUT_PORT=""

for i in {1..90}; do
  RESPEAKER_INPUT_PORT="$(
    pw-link -io 2>/dev/null \
      | grep -E 'alsa_input\.usb-Seeed_Studio_reSpeaker_XVF3800_4-Mic_Array_.*analog-stereo:capture_FL' \
      | head -n 1 || true
  )"

  if pw-link -io 2>/dev/null | grep -q "$DEEPFILTER_INPUT_PORT" && [ -n "$RESPEAKER_INPUT_PORT" ]; then
    break
  fi

  if [ "$i" -eq 90 ]; then
    echo "ERROR: Required PipeWire ports not found."
    echo ""
    echo "Available ports:"
    pw-link -io || true
    exit 1
  fi

  sleep 1
done

echo ""
echo "Found ReSpeaker input port:"
echo "  ${RESPEAKER_INPUT_PORT}"

echo ""
echo "Connecting ReSpeaker microphone to DeepFilterNet..."

EXISTING_LINKS="$(
  pw-link -l 2>/dev/null \
    | awk '
      $0 ~ /deepfilter_input:playback_MONO/ {inside=1; next}
      inside && $0 ~ /\|<-/ {
        gsub(/^[[:space:]]*\|<-[[:space:]]*/, "", $0);
        print $0;
        next
      }
      inside && $0 !~ /\|<-/ {inside=0}
    ' || true
)"

if [ -n "$EXISTING_LINKS" ]; then
  echo "$EXISTING_LINKS" | while read -r OLD_SRC; do
    if [ -n "$OLD_SRC" ] && [ "$OLD_SRC" != "$RESPEAKER_INPUT_PORT" ]; then
      echo "Removing old link: $OLD_SRC -> $DEEPFILTER_INPUT_PORT"
      pw-link -d "$OLD_SRC" "$DEEPFILTER_INPUT_PORT" 2>/dev/null || true
    fi
  done
fi

if pw-link -l | grep -A4 -B1 "$DEEPFILTER_INPUT_PORT" | grep -q "$RESPEAKER_INPUT_PORT"; then
  echo "Correct DeepFilterNet input link already exists."
else
  pw-link "$RESPEAKER_INPUT_PORT" "$DEEPFILTER_INPUT_PORT" 2>/dev/null || true
fi

echo ""
echo "Finding deepfilter_mic source ID..."

DEEPFILTER_ID="$(
  wpctl status \
    | sed -nE 's/.*[[:space:]]([0-9]+)\.[[:space:]]+deepfilter_mic.*/\1/p' \
    | head -n 1
)"

if [ -n "$DEEPFILTER_ID" ]; then
  echo "Setting default microphone to deepfilter_mic: ID ${DEEPFILTER_ID}"
  wpctl set-default "$DEEPFILTER_ID"
else
  echo "ERROR: deepfilter_mic not found."
  wpctl status || true
  exit 1
fi

echo ""
echo "Finding ReSpeaker speaker/sink ID..."

RESPEAKER_SINK_ID="$(
  wpctl status \
    | sed -nE 's/.*[[:space:]]([0-9]+)\.[[:space:]]+reSpeaker XVF3800 4-Mic Array Analog Stereo.*/\1/p' \
    | head -n 1
)"

if [ -n "$RESPEAKER_SINK_ID" ]; then
  echo "Setting default speaker to ReSpeaker: ID ${RESPEAKER_SINK_ID}"
  wpctl set-default "$RESPEAKER_SINK_ID"
else
  echo "WARNING: ReSpeaker sink not found. Speaker default unchanged."
fi

echo ""
echo "Current PipeWire status:"
wpctl status

echo ""
echo "DeepFilterNet links:"
pw-link -l | grep -A3 -B3 deepfilter || true

echo ""
echo "Done."
EOF

chmod +x "${CONNECT_SCRIPT}"

echo ""
echo "Writing systemd user service..."
cat > "${SERVICE_FILE}" <<EOF
[Unit]
Description=Connect ReSpeaker microphone to DeepFilterNet and set default audio devices
After=pipewire.service wireplumber.service pipewire-pulse.service
Wants=pipewire.service wireplumber.service pipewire-pulse.service

[Service]
Type=oneshot
ExecStart=${CONNECT_SCRIPT}
RemainAfterExit=yes
Restart=on-failure
RestartSec=5

[Install]
WantedBy=default.target
EOF

restart_pipewire_with_retry() {
  echo ""
  echo "Restarting PipeWire with retry..."

  systemctl --user daemon-reload || true

  for attempt in 1 2 3 4 5; do
    echo ""
    echo "PipeWire restart attempt ${attempt}/5..."

    systemctl --user restart pipewire pipewire-pulse wireplumber 2>/dev/null || true

    sleep 3

    if wpctl status >/dev/null 2>&1; then
      echo "PipeWire is responding."
      return 0
    fi

    echo "PipeWire not ready yet. Resetting failed units and trying again..."
    systemctl --user reset-failed pipewire pipewire-pulse wireplumber 2>/dev/null || true
    sleep 2
  done

  echo ""
  echo "WARNING: PipeWire did not become ready after retries."
  echo "Recent PipeWire status:"
  systemctl --user status pipewire --no-pager || true
  echo ""
  echo "Recent PipeWire logs:"
  journalctl --user -u pipewire -n 80 --no-pager || true

  return 1
}

wait_for_deepfilter_port() {
  echo ""
  echo "Waiting for DeepFilterNet PipeWire ports..."

  for i in {1..60}; do
    if pw-link -io 2>/dev/null | grep -q "deepfilter_input:playback_MONO"; then
      echo "DeepFilterNet ports are available."
      return 0
    fi
    sleep 1
  done

  echo "WARNING: DeepFilterNet port did not appear."
  pw-link -io || true
  return 1
}

restart_pipewire_with_retry || true
wait_for_deepfilter_port || true

echo ""
echo "Running connect script now..."
"${CONNECT_SCRIPT}" || {
  echo ""
  echo "Connect script failed once. Retrying after 5 seconds..."
  sleep 5
  "${CONNECT_SCRIPT}"
}

echo ""
echo "Enabling systemd user service..."
systemctl --user daemon-reload
systemctl --user enable connect-deepfilter.service
systemctl --user restart connect-deepfilter.service || {
  echo ""
  echo "Service start failed once. Retrying after 5 seconds..."
  sleep 5
  systemctl --user restart connect-deepfilter.service
}

echo ""
echo "Enabling linger so the user service can start after boot..."
sudo loginctl enable-linger "$(whoami)" || true

echo ""
echo "============================================================"
echo " Installation complete"
echo "============================================================"
echo ""
echo "Expected:"
echo "  Default speaker:    reSpeaker XVF3800"
echo "  Default microphone: deepfilter_mic"
echo "  Link: ReSpeaker capture_FL -> deepfilter_input:playback_MONO"
echo ""
echo "Check status:"
echo "  wpctl status"
echo "  pw-link -l | grep -A3 -B3 deepfilter"
echo ""
echo "Test filtered recording:"
echo "  timeout 10 pw-record --target deepfilter_mic --rate 48000 --channels 1 --format s16 filtered_test.wav"
echo "  pw-play filtered_test.wav"
echo ""
echo "Manual reconnect:"
echo "  ~/connect-deepfilter.sh"
echo ""
echo "Check boot service:"
echo "  systemctl --user status connect-deepfilter.service"
echo ""
echo "Check boot linger:"
echo "  loginctl show-user $(whoami) | grep Linger"
